//! Launches one throwaway lab instance and returns once it has joined the
//! tailnet. `.github/workflows/lab.yml` runs it under the spill role.
//!
//! The image is the one the LabImageId spill parameter names: an image id, or
//! `canonical` for Canonical's current image of the release asked. With
//! LAB_FROM_CANONICAL true it is Canonical's image whatever the parameter holds.
//! The host must report the release asked (its /etc/os-release VERSION_ID, read
//! by the join check); a host on another release fails the run.
//!
//! The join is awaited with the lab-join SSM document, which blocks on cloud-init
//! and reports the name the tailnet assigned, under `ssm wait command-executed`.
//! It is sent as soon as the SSM agent accepts it.
//! Anything failing after the launch terminates the instance; a joined lab is
//! left for the reaper.
//!
//!   lab-launch [--check]      --check validates the inputs and calls nothing
//!
//! Run from the repository root: it sources scripts/ from there.
//!
//! Environment:
//!   LAB_SSH_PUBLIC_KEY        one OpenSSH public key line (required)
//!   LAB_INSTANCE_TYPE         default m7i.xlarge
//!   LAB_NAME                  default spira-idle-lab
//!   LAB_UBUNTU_RELEASE        24.04 or 26.04 (required; lab.yml's input holds the default)
//!   LAB_FROM_CANONICAL        true or false (required; lab.yml's input holds the default)
//!   TS_OAUTH_CLIENT_ID, TS_OAUTH_SECRET   read by scripts/tailnet.sh
//!   LAB_JOIN_DEADLINE_SECONDS default 600, counted from the launch

use std::env;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::thread;
use std::time::{Duration, Instant};

use ephemeral_ci_tests::{
    append, await_command, aws, aws_by, check_lab_name, command_invocation, run, spill_values,
    var_or, SPILL_PARAMS_SH,
};

/// The releases `ubuntu-release` admits; the spill role may read Canonical's
/// image parameter for each of them (spill-role.policy.json.tftpl).
const RELEASES: [&str; 2] = ["24.04", "26.04"];
const TAILNET_SH: &str = "scripts/tailnet.sh";
const ROOT_GIB: u32 = 60;
/// Between sends of the join check while the SSM agent has yet to register.
const AGENT_RETRY: Duration = Duration::from_secs(2);
/// The reaper's MAX_AGE_HOURS default (scripts/reap.sh).
const REAP_AGE_HOURS: u64 = 8;

struct Inputs {
    ssh_key: String,
    instance_type: String,
    name: String,
    release: String,
    from_canonical: bool,
}

struct Spill {
    image: String,
    subnets: Vec<String>,
    security_group: String,
    launch_template: String,
    join_document: String,
}

struct Instance {
    id: String,
    launch_time: String,
    launched: Instant,
}

fn main() -> ExitCode {
    let check_only = env::args().nth(1).as_deref() == Some("--check");
    let result = inputs().and_then(|i| if check_only { Ok(()) } else { launch_lab(&i) });
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            println!("::error::lab-launch: {}", e.trim().replace('\n', " | "));
            ExitCode::FAILURE
        }
    }
}

fn inputs() -> Result<Inputs, String> {
    let name = var_or("LAB_NAME", "spira-idle-lab");
    check_lab_name(&name)?;
    let name_chars = |c: char| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-';
    let instance_type = var_or("LAB_INSTANCE_TYPE", "m7i.xlarge");
    if !instance_type.chars().all(|c| name_chars(c) || c == '.') {
        return Err(format!("instance type {instance_type:?} refused"));
    }
    let ssh_key = var_or("LAB_SSH_PUBLIC_KEY", "").trim().to_string();
    if !is_public_key(&ssh_key) {
        return Err("ssh-public-key refused: want one OpenSSH public key line".to_string());
    }
    let release = var_or("LAB_UBUNTU_RELEASE", "");
    if !RELEASES.contains(&release.as_str()) {
        return Err(format!(
            "ubuntu-release {release:?} refused: want one of {}",
            RELEASES.join(", ")
        ));
    }
    let from_canonical = match var_or("LAB_FROM_CANONICAL", "").as_str() {
        "true" => true,
        "false" => false,
        other => {
            return Err(format!(
                "from-canonical {other:?} refused: want true or false"
            ))
        }
    };
    Ok(Inputs {
        release,
        from_canonical,
        ssh_key,
        instance_type,
        name,
    })
}

/// `<type> <base64 blob> [comment]`, where the blob is that type's
/// length-prefixed fields and nothing else.
fn is_public_key(line: &str) -> bool {
    if line.chars().any(char::is_control) {
        return false;
    }
    let mut words = line.split_whitespace();
    let (Some(kind), Some(blob)) = (words.next(), words.next()) else {
        return false;
    };
    // Fields in the blob, the type name included.
    let fields = match kind {
        "ssh-ed25519" => 2,
        "ssh-rsa"
        | "ecdsa-sha2-nistp256"
        | "ecdsa-sha2-nistp384"
        | "ecdsa-sha2-nistp521"
        | "sk-ssh-ed25519@openssh.com" => 3,
        "sk-ecdsa-sha2-nistp256@openssh.com" => 4,
        _ => return false,
    };
    decode_base64(blob)
        .and_then(|b| split_fields(&b))
        .is_some_and(|f| f.len() == fields && f[0] == kind.as_bytes())
}

/// SSH wire strings: each a 4-byte length and that many bytes, none empty.
fn split_fields(mut blob: &[u8]) -> Option<Vec<Vec<u8>>> {
    let mut fields = Vec::new();
    while !blob.is_empty() {
        let length = u32::from_be_bytes(blob.get(..4)?.try_into().ok()?) as usize;
        let field = blob.get(4..4usize.checked_add(length)?)?;
        if field.is_empty() {
            return None;
        }
        fields.push(field.to_vec());
        blob = &blob[4 + length..];
    }
    Some(fields)
}

fn decode_base64(text: &str) -> Option<Vec<u8>> {
    let body = text.trim_end_matches('=');
    if !text.len().is_multiple_of(4) || text.len() - body.len() > 2 {
        return None;
    }
    let (mut out, mut acc, mut bits) = (Vec::new(), 0u32, 0u32);
    for c in body.bytes() {
        let six = match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        };
        acc = (acc << 6 | u32::from(six)) & 0xffff;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
        }
    }
    Some(out)
}

fn spill_params() -> Result<Spill, String> {
    let values = spill_values(&[
        "SubnetIds",
        "SecurityGroupId",
        "LaunchTemplateName",
        "LabJoinDocumentName",
        "LabImageId",
    ])?;
    let [subnets, security_group, launch_template, join_document, image] = &values[..] else {
        return Err(format!("unexpected spill parameters: {values:?}"));
    };
    let is_image_id = image
        .strip_prefix("ami-")
        .is_some_and(|id| !id.is_empty() && id.chars().all(|c| c.is_ascii_alphanumeric()));
    if image != "canonical" && !is_image_id {
        return Err(format!(
            "SSM parameter LabImageId holds {image:?}: want an image id or canonical \
             (terraform apply in infra/terraform writes it)"
        ));
    }
    Ok(Spill {
        image: image.to_string(),
        subnets: subnets.split(',').map(String::from).collect(),
        security_group: security_group.to_string(),
        launch_template: launch_template.to_string(),
        join_document: join_document.to_string(),
    })
}

fn image_id(inputs: &Inputs, named: &str) -> Result<String, String> {
    if named != "canonical" && !inputs.from_canonical {
        return Ok(named.to_string());
    }
    let param = format!(
        "/aws/service/canonical/ubuntu/server/{}/stable/current/amd64/hvm/ebs-gp3/ami-id",
        inputs.release
    );
    aws(&[
        "ssm",
        "get-parameter",
        "--name",
        &param,
        "--query",
        "Parameter.Value",
        "--output",
        "text",
    ])
}

/// The same single-use, ephemeral tag:round-vm key a spill runner gets.
fn mint_key() -> Result<String, String> {
    let key = run(
        "bash",
        &["-c", ". \"$1\" && tailnet_mint_key", "lab", TAILNET_SH],
    )
    .map_err(|e| format!("cannot mint a tailnet auth key: {e}"))?;
    if key.is_empty() || !key.chars().all(|c| c.is_ascii_alphanumeric() || c == '-') {
        return Err("cannot mint a tailnet auth key: the API returned no usable key".to_string());
    }
    Ok(key)
}

/// First-boot script. The auth key reaches `tailscale up` as a file so it is on
/// no command line; the outcome file is what the lab-join document reads.
fn user_data(inputs: &Inputs, auth_key: &str) -> String {
    format!(
        r#"#!/bin/bash
ST=/run/ephemeral-ci-tailnet
done_with() {{ echo "$1" > "$ST.partial" && mv "$ST.partial" "$ST"; }}
install -d -m 700 -o ubuntu -g ubuntu /home/ubuntu/.ssh
cat >> /home/ubuntu/.ssh/authorized_keys <<'LAB_PUBLIC_KEY'
{ssh_key}
LAB_PUBLIC_KEY
chown ubuntu:ubuntu /home/ubuntu/.ssh/authorized_keys
chmod 600 /home/ubuntu/.ssh/authorized_keys
if ! command -v tailscale >/dev/null 2>&1; then
    curl -fsSL https://tailscale.com/install.sh | sh || {{ done_with failed; exit 0; }}
fi
systemctl enable --now tailscaled || {{ done_with failed; exit 0; }}
( umask 077; cat > /run/lab-authkey <<'LAB_AUTH_KEY'
{auth_key}
LAB_AUTH_KEY
)
if tailscale up --auth-key=file:/run/lab-authkey --hostname='{name}' --timeout=60s; then
    done_with up
else
    done_with failed
fi
rm -f /run/lab-authkey
exit 0
"#,
        ssh_key = inputs.ssh_key,
        name = inputs.name,
    )
}

/// A 0600 file removed on drop: the user-data carries the auth key.
struct SecretFile(PathBuf);

impl SecretFile {
    fn new(body: &str) -> Result<SecretFile, String> {
        let dir = env::var_os("RUNNER_TEMP")
            .map(PathBuf::from)
            .ok_or("RUNNER_TEMP is not set; the user-data file needs a private directory")?;
        let path = dir.join(format!("lab-userdata-{}", std::process::id()));
        let fail = |e| format!("cannot write the user-data file: {e}");
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
            .map_err(fail)?;
        let guard = SecretFile(path);
        file.write_all(body.as_bytes()).map_err(fail)?;
        Ok(guard)
    }
}

impl Drop for SecretFile {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

/// On-demand, trying each zone's subnet in turn while capacity is the refusal.
fn run_instance(
    inputs: &Inputs,
    spill: &Spill,
    image: &str,
    ud: &SecretFile,
) -> Result<Instance, String> {
    let template = format!(
        "LaunchTemplateName={},Version=$Latest",
        spill.launch_template
    );
    let disk = format!(
        r#"[{{"DeviceName":"/dev/sda1","Ebs":{{"VolumeSize":{ROOT_GIB},"VolumeType":"gp3","DeleteOnTermination":true,"Encrypted":true}}}}]"#
    );
    let name = &inputs.name;
    let tags = format!(
        "Tags=[{{Key=spill:owner,Value=ephemeral-ci}},{{Key=ephemeral-ci:lab,Value={name}}},{{Key=Name,Value={name}}}]"
    );
    let instance_tags = format!("ResourceType=instance,{tags}");
    let volume_tags = format!("ResourceType=volume,{tags}");
    let user_data = format!("file://{}", ud.0.display());

    let mut refused = String::new();
    for subnet in &spill.subnets {
        let launched = Instant::now();
        let result = aws(&[
            "ec2",
            "run-instances",
            "--launch-template",
            &template,
            "--instance-type",
            &inputs.instance_type,
            "--image-id",
            image,
            "--block-device-mappings",
            &disk,
            "--subnet-id",
            subnet,
            "--security-group-ids",
            &spill.security_group,
            "--instance-initiated-shutdown-behavior",
            "terminate",
            "--user-data",
            &user_data,
            "--tag-specifications",
            &instance_tags,
            &volume_tags,
            "--query",
            "Instances[0].[InstanceId,LaunchTime]",
            "--output",
            "text",
        ]);
        match result {
            Ok(out) => {
                let mut words = out.split_whitespace();
                let id = words.next().unwrap_or_default().to_string();
                let launch_time = words.next().unwrap_or_default().to_string();
                if !id.starts_with("i-") {
                    return Err(format!("run-instances returned no instance id: {out:?}"));
                }
                return Ok(Instance {
                    id,
                    launch_time,
                    launched,
                });
            }
            Err(e) if e.contains("InsufficientInstanceCapacity") => {
                println!("lab-launch: no capacity in {subnet}; trying the next zone");
                refused = e;
            }
            Err(e) => return Err(format!("launch failed: {e}")),
        }
    }
    Err(format!("launch failed in every zone: {refused}"))
}

/// Block until the instance reports its tailnet name and its Ubuntu release.
/// Each error names the step.
fn await_join(instance: &Instance, document: &str) -> Result<(String, String), String> {
    let limit = var_or("LAB_JOIN_DEADLINE_SECONDS", "600");
    let limit: u64 = limit
        .parse()
        .map_err(|_| format!("LAB_JOIN_DEADLINE_SECONDS={limit} is not a number"))?;
    let deadline = instance.launched + Duration::from_secs(limit);
    let step =
        |name: &'static str| move |e: String| format!("tailnet join not confirmed: {name}: {e}");
    let id = instance.id.as_str();

    let send = [
        "ssm",
        "send-command",
        "--instance-ids",
        id,
        "--document-name",
        document,
        "--query",
        "Command.CommandId",
        "--output",
        "text",
    ];
    // send-command answers InvalidInstanceId until the instance's SSM agent has
    // registered, and the CLI has no waiter for that. Any other refusal is final.
    let command = loop {
        match aws_by(deadline, &send) {
            Ok(command) => break command,
            Err(e)
                if e.contains("(InvalidInstanceId)") && Instant::now() + AGENT_RETRY < deadline =>
            {
                thread::sleep(AGENT_RETRY);
            }
            Err(e) => return Err(step("send the join check")(e)),
        }
    };

    await_command(&command, id, deadline).map_err(step("wait for the join check"))?;

    let output = command_invocation(&command, id, "StandardOutputContent")
        .map_err(step("read the join check"))?;
    let field = |key: &str, allowed: fn(char) -> bool| {
        output
            .lines()
            .find_map(|l| l.strip_prefix(key))
            .map(str::trim)
            .filter(|f| !f.is_empty() && f.chars().all(allowed))
            .map(String::from)
    };
    let fqdn = field("tailnet-fqdn: ", |c| {
        c.is_ascii_alphanumeric() || c == '-' || c == '.'
    })
    .ok_or_else(|| step("read the join check")(format!("no tailnet name in {output:?}")))?;
    let release =
        field("ubuntu-release: ", |c| c.is_ascii_digit() || c == '.').ok_or_else(|| {
            step("read the join check")(format!("no ubuntu-release line in {output:?}"))
        })?;
    Ok((fqdn, release))
}

fn reap_time(launch_time: &str) -> Result<String, String> {
    let epoch: u64 = run("date", &["-u", "-d", launch_time, "+%s"])?
        .parse()
        .map_err(|e| format!("bad launch time {launch_time:?}: {e}"))?;
    let at = format!("@{}", epoch + REAP_AGE_HOURS * 3600);
    run("date", &["-u", "-d", &at, "+%Y-%m-%dT%H:%M:%SZ"])
}

/// Everything after the launch: a failure here costs the instance.
fn confirm_and_report(inputs: &Inputs, spill: &Spill, instance: &Instance) -> Result<(), String> {
    // The workflow's cancellation step reads this to terminate the instance.
    append("GITHUB_OUTPUT", &format!("instance-id={}\n", instance.id))?;
    println!(
        "lab-launch: launched {}; waiting for it to join the tailnet",
        instance.id
    );
    let (fqdn, release) = await_join(instance, &spill.join_document)?;
    if release != inputs.release {
        return Err(format!(
            "the host runs Ubuntu {release} but the run asked for {asked}: the image is not a \
             {asked} image. Dispatch with ubuntu-release set to {release}, the image's release; \
             or with from-canonical true to launch Canonical's {asked} image, then image that lab \
             with lab-image.yml so LabImageId names a {asked} image",
            asked = inputs.release
        ));
    }
    let report = format!(
        "instance-id: {}\ninstance-type: {}\nlab-host: ubuntu@{fqdn}\nubuntu-release: {release}\n\
         launched: {}\nreaper may terminate it from: {}\n",
        instance.id,
        inputs.instance_type,
        instance.launch_time,
        reap_time(&instance.launch_time).map_err(|e| format!("report: {e}"))?,
    );
    append("GITHUB_STEP_SUMMARY", &format!("```\n{report}```\n"))?;
    print!("{report}");
    Ok(())
}

fn launch_lab(inputs: &Inputs) -> Result<(), String> {
    for script in [SPILL_PARAMS_SH, TAILNET_SH] {
        if !Path::new(script).is_file() {
            return Err(format!("{script} not found: run from the repository root"));
        }
    }
    let spill = spill_params()?;
    let image = image_id(inputs, &spill.image)?;
    let instance = {
        let ud = SecretFile::new(&user_data(inputs, &mint_key()?))?;
        run_instance(inputs, &spill, &image, &ud)?
    };
    confirm_and_report(inputs, &spill, &instance).map_err(|e| {
        println!("lab-launch: terminating {}", instance.id);
        match aws(&["ec2", "terminate-instances", "--instance-ids", &instance.id]) {
            Ok(_) => format!("{e}; terminated {}", instance.id),
            Err(t) => format!("{e}; and {} could NOT be terminated: {t}", instance.id),
        }
    })
}
