//! Makes a prepared lab the lab image. `.github/workflows/lab-image.yml` runs it
//! under the spill role.
//!
//! It cleans the lab with the lab-image-prep SSM document and refuses to image
//! it unless every item the document checks is reported absent. Then it stops
//! the lab, images it, points /ephemeral-ci/spill/LabImageId at the image,
//! terminates the lab, and removes every lab image (tagged
//! ephemeral-ci:lab-image=true) except the new one and the one the parameter
//! named before, along with lab snapshots no image uses.
//!
//! Until the prep is accepted a failure leaves the instance alone. After it, the
//! lab has no identity left and is terminated. A new image the parameter does not
//! name is removed; once the parameter names it, the other images are pruned even
//! if the run fails.
//!
//!   lab-image [--cleanup]     --cleanup does that removal for a cancelled run
//!
//! Run from the repository root: it sources scripts/ from there.
//!
//! Environment:
//!   LAB_NAME                   the running lab to image
//!   LAB_PREP_DEADLINE_SECONDS  default 660
//!   LAB_INSTANCE_ID, LAB_NEW_IMAGE, LAB_PREVIOUS_IMAGE   what --cleanup works on
//!   AMI_WAIT_SECONDS           default 1800; AMI_POLL_SECONDS (scripts/ami-wait.sh)

use std::env;
use std::io::Write;
use std::process::{Command, ExitCode, Stdio};
use std::time::{Duration, Instant};

use ephemeral_ci_tests::{
    append, await_command, aws, check_lab_name, command_invocation, run, spill_values, var_or,
    REGION,
};

const IMAGE_TAG: &str = "ephemeral-ci:lab-image";
const PARAMETER: &str = "/ephemeral-ci/spill/LabImageId";
const AMI_WAIT_SH: &str = "scripts/ami-wait.sh";
/// The items infra/terraform/documents/lab-image-prep.json reports.
const PREP_ITEMS: [&str; 7] = [
    "tailscaled.state",
    "/home/ubuntu/spira",
    "authorized_keys",
    "/etc/ssh/ssh_host_*",
    "machine-id",
    "cloud-init instance state",
    "other install trees",
];

fn main() -> ExitCode {
    let result = if env::args().nth(1).as_deref() == Some("--cleanup") {
        cleanup()
    } else {
        image_lab()
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            println!("::error::lab-image: {}", e.trim().replace('\n', " | "));
            ExitCode::FAILURE
        }
    }
}

fn image_lab() -> Result<(), String> {
    let name = var_or("LAB_NAME", "");
    check_lab_name(&name)?;
    let values = spill_values(&["LabImageId", "LabImagePrepDocumentName"])?;
    let [previous, document] = &values[..] else {
        return Err(format!("unexpected spill parameters: {values:?}"));
    };
    let instance = running_lab(&name)?;
    prep(&instance, document)?;

    let mut new = None;
    let published = publish(&instance, previous, &mut new);
    if let Err(e) = published {
        let left = abandon(Some(&instance), new.as_deref(), Some(previous));
        return Err(match left {
            Ok(()) => e,
            Err(l) => format!("{e}; {l}"),
        });
    }
    prune(&new.unwrap_or_default(), previous)
}

/// The one running instance tagged as this lab.
fn running_lab(name: &str) -> Result<String, String> {
    let filter = format!("Name=tag:Name,Values={name}");
    let listed = aws(&[
        "ec2",
        "describe-instances",
        "--filters",
        &filter,
        "--output",
        "json",
    ])?;
    let found = jq(
        r#".Reservations[].Instances[]
           | select(.State.Name == "running")
           | select((.Tags // []) | from_entries
                    | .["spill:owner"] == "ephemeral-ci" and .["ephemeral-ci:lab"] == $name)
           | .InstanceId"#,
        &[("name", name)],
        &listed,
    )?;
    match &found[..] {
        [one] => Ok(one.clone()),
        _ => Err(format!(
            "refused: want exactly one running instance tagged spill:owner=ephemeral-ci \
             and ephemeral-ci:lab={name}, found: {found:?}"
        )),
    }
}

/// Clean the lab, and refuse it unless every identity item is reported absent.
fn prep(instance: &str, document: &str) -> Result<(), String> {
    let limit = var_or("LAB_PREP_DEADLINE_SECONDS", "660");
    let limit: u64 = limit
        .parse()
        .map_err(|_| format!("LAB_PREP_DEADLINE_SECONDS={limit} is not a number"))?;
    let deadline = Instant::now() + Duration::from_secs(limit);
    let command = aws(&[
        "ssm",
        "send-command",
        "--instance-ids",
        instance,
        "--document-name",
        document,
        "--query",
        "Command.CommandId",
        "--output",
        "text",
    ])
    .map_err(|e| format!("could not send the prep to {instance}: {e}"))?;
    await_command(&command, instance, deadline).map_err(|e| format!("the prep failed: {e}"))?;
    let output = command_invocation(&command, instance, "StandardOutputContent")?;
    println!("{output}");

    let mut refused: Vec<String> = output
        .lines()
        .filter_map(|l| l.strip_prefix("check: "))
        .filter(|l| l.ends_with(" present"))
        .map(String::from)
        .collect();
    for item in PREP_ITEMS {
        let reported = ["absent", "present"].iter().any(|state| {
            output
                .lines()
                .any(|l| l == format!("check: {item} {state}"))
        });
        if !reported {
            refused.push(format!("{item} not reported"));
        }
    }
    if refused.is_empty() {
        return Ok(());
    }
    Err(format!(
        "refused to image {instance}: {}",
        refused.join("; ")
    ))
}

/// Stop, image, point the parameter at the image and terminate the source.
/// `new` is set as soon as the image exists.
fn publish(instance: &str, previous: &str, new: &mut Option<String>) -> Result<(), String> {
    // The workflow's cancellation step reads these.
    append(
        "GITHUB_OUTPUT",
        &format!("instance-id={instance}\nprevious-image={previous}\n"),
    )?;
    // Stopped, so no boot gives it an identity again before the snapshot.
    println!("lab-image: stopping {instance}");
    aws(&["ec2", "stop-instances", "--instance-ids", instance])?;
    aws(&[
        "ec2",
        "wait",
        "instance-stopped",
        "--instance-ids",
        instance,
    ])?;

    let name = format!("spira-lab-{}", run("date", &["-u", "+%Y%m%dT%H%M%SZ"])?);
    let tags = format!("Tags=[{{Key={IMAGE_TAG},Value=true}},{{Key=Name,Value={name}}}]");
    let id = aws(&[
        "ec2",
        "create-image",
        "--instance-id",
        instance,
        "--name",
        &name,
        "--tag-specifications",
        &format!("ResourceType=image,{tags}"),
        &format!("ResourceType=snapshot,{tags}"),
        "--query",
        "ImageId",
        "--output",
        "text",
    ])?;
    if !id.starts_with("ami-") {
        return Err(format!("create-image returned no image id: {id:?}"));
    }
    *new = Some(id.clone());
    append("GITHUB_OUTPUT", &format!("image-id={id}\n"))?;
    wait_for_image(&id)?;

    aws(&[
        "ssm",
        "put-parameter",
        "--name",
        PARAMETER,
        "--type",
        "String",
        "--value",
        &id,
        "--overwrite",
    ])?;
    summary(&format!("new image: {id} ({name})"))?;
    summary(&format!("replaced: {previous}"))?;
    terminate(instance)?;
    summary(&format!("terminated: {instance}"))
}

/// scripts/ami-wait.sh's wait, which the runner image build also uses.
fn wait_for_image(id: &str) -> Result<(), String> {
    let script = r#"note() { echo "lab-image: $*" >&2; }
REGION="$2"
AMI_WAIT_SECONDS="${AMI_WAIT_SECONDS:-1800}"
. "$1" && wait_for_ami "$3""#;
    run("bash", &["-c", script, "lab", AMI_WAIT_SH, REGION, id])
        .map(drop)
        .map_err(|e| format!("the image {id} did not become available: {e}"))
}

fn terminate(instance: &str) -> Result<(), String> {
    aws(&["ec2", "terminate-instances", "--instance-ids", instance]).map(drop)
}

fn cleanup() -> Result<(), String> {
    let set = |name| Some(var_or(name, "")).filter(|v| !v.is_empty());
    abandon(
        set("LAB_INSTANCE_ID").as_deref(),
        set("LAB_NEW_IMAGE").as_deref(),
        set("LAB_PREVIOUS_IMAGE").as_deref(),
    )
}

/// Finish off a run that did not: terminate the lab, then remove the new image
/// if the parameter does not name it, or prune the others if it does.
fn abandon(
    instance: Option<&str>,
    new: Option<&str>,
    previous: Option<&str>,
) -> Result<(), String> {
    let mut left = Vec::new();
    if let Some(instance) = instance {
        if let Err(e) = terminate(instance) {
            left.push(format!("{instance} could NOT be terminated: {e}"));
        }
    }
    if let Some(id) = new {
        let settle = || -> Result<(), String> {
            if spill_values(&["LabImageId"])? == [id] {
                // Without the replaced image's id a prune could remove it.
                return previous.map_or(Ok(()), |previous| prune(id, previous));
            }
            let listing = aws(&[
                "ec2",
                "describe-images",
                "--image-ids",
                id,
                "--output",
                "json",
            ])?;
            remove_image(id, &listing)
        };
        if let Err(e) = settle() {
            left.push(format!("images could NOT be cleaned up after {id}: {e}"));
        }
    }
    if left.is_empty() {
        Ok(())
    } else {
        Err(left.join("; "))
    }
}

/// Fail closed: a listing that cannot be made or read removes nothing.
fn prune(new: &str, previous: &str) -> Result<(), String> {
    let closed = |e: String| format!("{e}; nothing removed");
    let filter = format!("Name=tag:{IMAGE_TAG},Values=true");
    let images = aws(&[
        "ec2",
        "describe-images",
        "--owners",
        "self",
        "--filters",
        &filter,
        "--output",
        "json",
    ])
    .map_err(closed)?;
    let snapshots = aws(&[
        "ec2",
        "describe-snapshots",
        "--owner-ids",
        "self",
        "--filters",
        &filter,
        "--output",
        "json",
    ])
    .map_err(closed)?;
    let superseded = jq(
        r#".Images[]
           | select((.Tags // []) | any(.Key == $tag and .Value == "true"))
           | select((.Name // "") | startswith("ephemeral-ci-runner") | not)
           | select(.ImageId != $new and .ImageId != $previous)
           | .ImageId"#,
        &[("tag", IMAGE_TAG), ("new", new), ("previous", previous)],
        &images,
    )
    .map_err(closed)?;
    // A snapshot no listed image uses was left by a removal that failed.
    let orphans = jq(
        r#"[$images | fromjson | .Images[].BlockDeviceMappings[]?.Ebs.SnapshotId] as $used
           | .Snapshots[]
           | select((.Tags // []) | any(.Key == $tag and .Value == "true"))
           | .SnapshotId | select(IN($used[]) | not)"#,
        &[("tag", IMAGE_TAG), ("images", &images)],
        &snapshots,
    )
    .map_err(closed)?;
    for id in superseded {
        remove_image(&id, &images)?;
    }
    for snapshot in orphans {
        delete_snapshot(&snapshot)?;
        summary(&format!("removed: orphan snapshot {snapshot}"))?;
    }
    Ok(())
}

fn delete_snapshot(id: &str) -> Result<(), String> {
    aws(&["ec2", "delete-snapshot", "--snapshot-id", id]).map(drop)
}

/// Deregister an image and delete the snapshots `listing` says it holds.
fn remove_image(id: &str, listing: &str) -> Result<(), String> {
    let snapshots = jq(
        ".Images[] | select(.ImageId == $id) | .BlockDeviceMappings[]?.Ebs.SnapshotId // empty",
        &[("id", id)],
        listing,
    )?;
    aws(&["ec2", "deregister-image", "--image-id", id])?;
    for snapshot in &snapshots {
        delete_snapshot(snapshot)?;
    }
    summary(&format!(
        "removed: {id} (snapshots: {})",
        snapshots.join(" ")
    ))
}

fn summary(line: &str) -> Result<(), String> {
    println!("lab-image: {line}");
    append("GITHUB_STEP_SUMMARY", &format!("{line}  \n"))
}

/// The lines `jq -r` prints for `input`.
fn jq(filter: &str, args: &[(&str, &str)], input: &str) -> Result<Vec<String>, String> {
    let mut command = Command::new("jq");
    command.arg("-r");
    for (name, value) in args {
        command.args(["--arg", name, value]);
    }
    let mut child = command
        .arg(filter)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("cannot run jq: {e}"))?;
    // jq reads all of stdin before these filters print, so this cannot deadlock.
    child
        .stdin
        .take()
        .ok_or("jq has no stdin")?
        .write_all(input.as_bytes())
        .map_err(|e| format!("cannot write to jq: {e}"))?;
    let out = child
        .wait_with_output()
        .map_err(|e| format!("cannot read from jq: {e}"))?;
    if !out.status.success() {
        return Err(format!(
            "jq could not read the listing: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&out.stdout)
        .lines()
        .map(String::from)
        .collect())
}
