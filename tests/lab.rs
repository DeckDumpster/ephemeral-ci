//! Tests for the lab launch (src/bin/lab-launch.rs), the program
//! .github/workflows/lab.yml runs. AWS calls are answered by tests/aws-stub.sh
//! and Tailscale API calls by tests/curl-stub.sh, both on PATH.

use std::collections::HashMap;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::{Command, Output};

const ROOT: &str = env!("CARGO_MANIFEST_DIR");
const KEY: &str = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f concierge@box";
const OAUTH_SECRET: &str = "tskey-client-oauthsecretvalue";
const FQDN: &str = "spira-idle-lab-2.tailb4a728.ts.net";

struct Lab {
    dir: PathBuf,
    env: HashMap<String, String>,
}

impl Drop for Lab {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.dir).ok();
    }
}

impl Lab {
    fn new(test: &str) -> Lab {
        let dir = std::env::temp_dir().join(format!("lab-{test}-{}", std::process::id()));
        let stub = dir.join("stub");
        fs::create_dir_all(&stub).unwrap();
        // fs::copy keeps the mode bits.
        fs::copy(
            PathBuf::from(ROOT).join("tests/aws-stub.sh"),
            stub.join("aws"),
        )
        .unwrap();
        fs::copy(
            PathBuf::from(ROOT).join("tests/curl-stub.sh"),
            stub.join("curl"),
        )
        .unwrap();
        let path = format!("{}:{}", stub.display(), std::env::var("PATH").unwrap());
        let file = |name: &str| dir.join(name).display().to_string();
        let env = [
            ("PATH", path),
            ("LAB_SSH_PUBLIC_KEY", KEY.to_string()),
            // The workflow's input defaults.
            ("LAB_UBUNTU_RELEASE", "26.04".to_string()),
            ("LAB_FROM_CANONICAL", "false".to_string()),
            ("TS_OAUTH_CLIENT_ID", "client-id".to_string()),
            ("TS_OAUTH_SECRET", OAUTH_SECRET.to_string()),
            ("STUB_EC2_INSTANCES", "[]".to_string()),
            ("STUB_AWS_ARGV", file("aws-argv")),
            ("STUB_ARGV", file("curl-argv")),
            ("STUB_STDIN", file("curl-stdin")),
            ("STUB_RUN_ARGV", file("run-argv")),
            ("STUB_USERDATA", file("userdata")),
            ("STUB_TERMINATED", file("terminated")),
            ("STUB_JOIN_FQDN", FQDN.to_string()),
            ("GITHUB_STEP_SUMMARY", file("summary")),
            ("GITHUB_OUTPUT", file("output")),
            ("RUNNER_TEMP", dir.display().to_string()),
        ]
        .into_iter()
        .map(|(k, v)| (k.to_string(), v))
        .collect();
        Lab { dir, env }
    }

    fn set(&mut self, k: &str, v: &str) {
        self.env.insert(k.to_string(), v.to_string());
    }

    fn run(&self) -> Output {
        self.command().output().unwrap()
    }

    fn command(&self) -> Command {
        let mut c = Command::new(env!("CARGO_BIN_EXE_lab-launch"));
        c.current_dir(ROOT).envs(&self.env);
        c
    }

    fn read(&self, name: &str) -> String {
        fs::read_to_string(self.dir.join(name)).unwrap_or_default()
    }

    /// The value following `flag` in the accepted run-instances call.
    fn launch_arg(&self, flag: &str) -> String {
        let argv = self.read("run-argv");
        let mut lines = argv.lines();
        lines
            .find(|l| *l == flag)
            .unwrap_or_else(|| panic!("no {flag} in {argv}"));
        lines.next().unwrap().to_string()
    }
}

fn text(o: &Output) -> String {
    String::from_utf8_lossy(&o.stdout).into_owned() + &String::from_utf8_lossy(&o.stderr)
}

#[test]
fn launches_one_on_demand_lab_from_the_spill_template() {
    let lab = Lab::new("launch");
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));

    assert_eq!(
        lab.launch_arg("--launch-template"),
        "LaunchTemplateName=ephemeral-ci-spill,Version=$Latest"
    );
    assert_eq!(lab.launch_arg("--instance-type"), "m7i.xlarge");
    assert_eq!(lab.launch_arg("--image-id"), "ami-lab");
    assert_eq!(lab.launch_arg("--subnet-id"), "subnet-a");
    assert_eq!(lab.launch_arg("--security-group-ids"), "sg-1");
    assert_eq!(
        lab.launch_arg("--instance-initiated-shutdown-behavior"),
        "terminate"
    );
    let disk = lab.launch_arg("--block-device-mappings");
    for want in [
        r#""DeviceName":"/dev/sda1""#,
        r#""VolumeSize":60"#,
        r#""VolumeType":"gp3""#,
        r#""Encrypted":true"#,
    ] {
        assert!(disk.contains(want), "{want} not in {disk}");
    }

    let argv = lab.read("run-argv");
    assert!(!argv.contains("--instance-market-options"), "{argv}");
    for resource in ["instance", "volume"] {
        let spec = argv
            .lines()
            .find(|l| l.starts_with(&format!("ResourceType={resource},")))
            .unwrap_or_else(|| panic!("no {resource} tags in {argv}"));
        for want in [
            "{Key=spill:owner,Value=ephemeral-ci}",
            "{Key=ephemeral-ci:lab,Value=spira-idle-lab}",
            "{Key=Name,Value=spira-idle-lab}",
        ] {
            assert!(spec.contains(want), "{want} not in {spec}");
        }
    }
    for never in [
        "ephemeral-ci:runner",
        "ephemeral-ci:vmtoken",
        "ephemeral-ci:repo",
    ] {
        assert!(!argv.contains(never), "{never} in {argv}");
    }
}

#[test]
fn the_lab_image_parameter_names_the_image_and_canonicals_is_not_read() {
    let lab = Lab::new("labimage");
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));
    assert_eq!(lab.launch_arg("--image-id"), "ami-lab");
    let calls = lab.read("aws-argv");
    assert!(!calls.contains("/aws/service/canonical/"), "{calls}");
}

#[test]
fn the_value_canonical_launches_the_image_canonicals_parameter_returns() {
    let mut lab = Lab::new("canonical");
    lab.set("STUB_LAB_IMAGE", "canonical");
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));
    assert_eq!(lab.launch_arg("--image-id"), "ami-canonical-26.04");
    let calls = lab.read("aws-argv");
    assert!(calls.contains("/ubuntu/server/26.04/"), "{calls}");
    assert!(!calls.contains("/ubuntu/server/24.04/"), "{calls}");
}

#[test]
fn the_value_canonical_resolves_to_the_release_asked() {
    let mut lab = Lab::new("canonical24");
    lab.set("STUB_LAB_IMAGE", "canonical");
    lab.set("LAB_UBUNTU_RELEASE", "24.04");
    lab.set("STUB_JOIN_RELEASE", "24.04");
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));
    assert_eq!(lab.launch_arg("--image-id"), "ami-canonical-24.04");
    let calls = lab.read("aws-argv");
    assert!(!calls.contains("/ubuntu/server/26.04/"), "{calls}");
}

#[test]
fn from_canonical_launches_canonicals_image_not_the_one_named() {
    let mut lab = Lab::new("fromcanonical");
    lab.set("LAB_FROM_CANONICAL", "true");
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));
    assert_eq!(lab.launch_arg("--image-id"), "ami-canonical-26.04");
}

#[test]
fn a_host_on_another_release_fails_the_run_and_is_terminated() {
    let mut lab = Lab::new("wrongrelease");
    lab.set("STUB_JOIN_RELEASE", "24.04");
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    let said = text(&out);
    for want in [
        "24.04",
        "26.04",
        "ubuntu-release",
        "from-canonical",
        "lab-image.yml",
    ] {
        assert!(said.contains(want), "{want} not in {said}");
    }
    assert!(!said.contains("lab-host:"), "{said}");
    assert!(lab.read("terminated").contains("--instance-ids i-lab"));
    let calls = lab.read("aws-argv");
    assert_eq!(calls.matches("run-instances").count(), 1, "{calls}");
    assert!(!calls.contains("/aws/service/canonical/"), "{calls}");
}

#[test]
fn a_join_output_without_a_release_line_fails_the_run_and_is_terminated() {
    let mut lab = Lab::new("norelease");
    lab.set("STUB_JOIN_RELEASE", "");
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    assert!(text(&out).contains("ubuntu-release"), "{}", text(&out));
    assert!(lab.read("terminated").contains("--instance-ids i-lab"));
}

#[test]
fn a_missing_or_unusable_lab_image_is_refused_before_any_launch_or_tailnet_call() {
    for (i, value) in ["", "ami-", "latest", "Canonical", "ami-a b"]
        .iter()
        .enumerate()
    {
        let mut lab = Lab::new(&format!("noimage{i}"));
        lab.set("STUB_LAB_IMAGE", value);
        let out = lab.run();
        let said = text(&out);
        assert!(!out.status.success(), "{value:?}: {said}");
        for want in ["LabImageId", "terraform apply", "infra/terraform"] {
            assert!(said.contains(want), "{value:?}: {want} not in {said}");
        }
        let calls = lab.read("aws-argv");
        assert!(!calls.contains("run-instances"), "{value:?}: {calls}");
        assert!(
            !calls.contains("/aws/service/canonical/"),
            "{value:?}: {calls}"
        );
        assert_eq!(lab.read("curl-argv"), "", "{value:?}");
    }
}

#[test]
fn a_given_instance_type_and_name_are_used() {
    let mut lab = Lab::new("type");
    lab.set("LAB_INSTANCE_TYPE", "c7i.2xlarge");
    lab.set("LAB_NAME", "idle-lab-b");
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));
    assert_eq!(lab.launch_arg("--instance-type"), "c7i.2xlarge");
    assert!(lab
        .read("run-argv")
        .contains("{Key=ephemeral-ci:lab,Value=idle-lab-b}"));
    assert!(lab.read("userdata").contains("--hostname='idle-lab-b'"));
}

#[test]
fn user_data_admits_the_key_and_joins_with_the_minted_key_only() {
    let lab = Lab::new("userdata");
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));
    let ud = lab.read("userdata");
    for want in [
        KEY,
        "/home/ubuntu/.ssh/authorized_keys",
        "tskey-auth-stubminted",
        "--hostname='spira-idle-lab'",
    ] {
        assert!(ud.contains(want), "{want} not in {ud}");
    }
    assert!(!ud.contains(OAUTH_SECRET), "{ud}");
}

#[test]
fn neither_secret_reaches_the_log_the_summary_or_a_command_line() {
    let lab = Lab::new("secrets");
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));
    assert!(
        lab.read("curl-argv").contains("/api/v2/tailnet/-/keys"),
        "positive control"
    );
    assert_eq!(
        lab.read("curl-stdin"),
        OAUTH_SECRET,
        "the secret goes to curl on stdin"
    );
    let seen = text(&out) + &lab.read("summary") + &lab.read("curl-argv") + &lab.read("aws-argv");
    for secret in [OAUTH_SECRET, "tskey-auth-stubminted"] {
        assert!(!seen.contains(secret), "{secret} in {seen}");
    }
    let left: Vec<_> = fs::read_dir(&lab.dir)
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .filter(|n| n.starts_with("lab-userdata"))
        .collect();
    assert!(left.is_empty(), "user-data file left behind: {left:?}");
}

#[test]
fn success_prints_the_host_the_instance_reports_and_when_it_may_be_reaped() {
    // The stub launches at 10:00; the reaper's own cutoff decides the rest.
    let reap = fs::read_to_string(PathBuf::from(ROOT).join("scripts/reap.sh")).unwrap();
    let max_age: u32 = reap
        .lines()
        .find_map(|l| l.strip_prefix("MAX_AGE_HOURS="))
        .and_then(|v| v.parse().ok())
        .expect("MAX_AGE_HOURS in scripts/reap.sh");
    assert!(
        max_age < 14,
        "the expected time below stays on the launch day"
    );
    let reapable = format!("2026-12-07T{}:00:00Z", 10 + max_age);
    let lab = Lab::new("report");
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));
    let stdout = String::from_utf8_lossy(&out.stdout).into_owned();
    for said in [stdout, lab.read("summary")] {
        for want in [
            &format!("lab-host: ubuntu@{FQDN}"),
            "ubuntu-release: 26.04",
            "i-lab",
            "m7i.xlarge",
            "2026-12-07T10:00:00",
            &reapable,
        ] {
            assert!(said.contains(want), "{want} not in {said}");
        }
    }
    assert_eq!(
        lab.read("terminated"),
        "",
        "a joined lab must be left running"
    );
}

#[test]
fn a_zone_without_capacity_moves_to_the_next() {
    let mut lab = Lab::new("capacity");
    lab.set("STUB_FULL_SUBNET", "subnet-a");
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));
    assert_eq!(lab.launch_arg("--subnet-id"), "subnet-b");
}

#[test]
fn bad_inputs_are_refused_before_any_aws_or_curl_call() {
    let two_lines = format!("{KEY}\n{KEY}");
    // An ed25519 key cut short at a base64 boundary, and an invented type.
    let truncated = &KEY[..52];
    let cases: [(&str, &str); 14] = [
        ("LAB_NAME", "spill-x"),
        ("LAB_NAME", "Lab_One"),
        ("LAB_SSH_PUBLIC_KEY", ""),
        ("LAB_SSH_PUBLIC_KEY", "not a key"),
        ("LAB_SSH_PUBLIC_KEY", "ssh-ed25519 AAAA!!!!"),
        (
            "LAB_SSH_PUBLIC_KEY",
            "ssh-rsa AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f",
        ),
        ("LAB_SSH_PUBLIC_KEY", &two_lines),
        ("LAB_SSH_PUBLIC_KEY", truncated),
        ("LAB_SSH_PUBLIC_KEY", "sk-x AAAABHNrLXgAAAAB"),
        ("LAB_INSTANCE_TYPE", "m7i.xlarge --dry-run"),
        ("LAB_UBUNTU_RELEASE", "22.04"),
        ("LAB_UBUNTU_RELEASE", ""),
        ("LAB_UBUNTU_RELEASE", "26.04 "),
        ("LAB_FROM_CANONICAL", "yes"),
    ];
    for (i, (var, value)) in cases.iter().enumerate() {
        let mut lab = Lab::new(&format!("refused{i}"));
        lab.set(var, value);
        let out = lab.run();
        assert!(!out.status.success(), "{var}={value:?}: {}", text(&out));
        assert_eq!(
            lab.read("aws-argv") + &lab.read("curl-argv"),
            "",
            "{var}={value:?}"
        );
    }
}

#[test]
fn check_only_validates_the_inputs_and_calls_nothing() {
    let lab = Lab::new("checkonly");
    let out = lab.command().arg("--check").output().unwrap();
    assert!(out.status.success(), "{}", text(&out));
    assert_eq!(lab.read("aws-argv") + &lab.read("curl-argv"), "");
}

#[test]
fn an_unconfirmed_join_fails_naming_it_and_terminates_the_instance() {
    let mut lab = Lab::new("nojoin");
    lab.set("STUB_JOIN_STATUS", "Failed");
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    assert!(text(&out).contains("tailnet join"), "{}", text(&out));
    assert!(
        lab.read("terminated").contains("--instance-ids i-lab"),
        "{}",
        lab.read("terminated")
    );
    assert!(!text(&out).contains("lab-host:"), "{}", text(&out));
}

#[test]
fn a_waiter_that_runs_out_of_attempts_is_waited_on_again() {
    let mut lab = Lab::new("rearm");
    let expired = lab.dir.join("expired").display().to_string();
    lab.set("STUB_WAITER_EXPIRES", &expired);
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));
    assert_eq!(lab.read("aws-argv").matches("ssm wait").count(), 2);
}

#[test]
fn a_waiter_error_is_not_retried() {
    let mut lab = Lab::new("waiterror");
    lab.set("STUB_JOIN_STATUS", "InProgress");
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    assert_eq!(lab.read("aws-argv").matches("ssm wait").count(), 1);
}

#[test]
fn a_call_still_blocked_at_the_deadline_is_ended_and_the_instance_terminated() {
    for (call, step) in [
        ("ssm send-command", "send the join check"),
        ("ssm wait", "wait for the join check"),
    ] {
        let mut lab = Lab::new(&format!("deadline-{}", &call[4..]));
        lab.set("STUB_WAITER_BLOCKS", call);
        lab.set("LAB_JOIN_DEADLINE_SECONDS", "1");
        let out = lab.run();
        assert!(!out.status.success(), "{call}: {}", text(&out));
        assert!(text(&out).contains("tailnet join"), "{}", text(&out));
        assert!(text(&out).contains(step), "{step}: {}", text(&out));
        assert!(lab.read("terminated").contains("--instance-ids i-lab"));
    }
}

#[test]
fn the_report_waits_on_the_join_and_not_on_the_ec2_status_checks() {
    let lab = Lab::new("nostatus");
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));
    assert!(text(&out).contains("lab-host:"), "{}", text(&out));
    let calls = lab.read("aws-argv");
    assert!(!calls.contains("instance-status-ok"), "{calls}");
}

#[test]
fn the_join_check_is_sent_again_until_the_ssm_agent_has_registered() {
    let mut lab = Lab::new("agentlate");
    let late = lab.dir.join("late").display().to_string();
    lab.set("STUB_AGENT_LATE", &late);
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));
    assert_eq!(lab.read("aws-argv").matches("ssm send-command").count(), 2);
    assert_eq!(lab.read("terminated"), "");
}

#[test]
fn an_ssm_agent_that_never_registers_fails_the_send_and_terminates_the_instance() {
    let mut lab = Lab::new("agentabsent");
    lab.set("STUB_AGENT_ABSENT", "1");
    lab.set("LAB_JOIN_DEADLINE_SECONDS", "1");
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    for want in ["send the join check", "InvalidInstanceId"] {
        assert!(text(&out).contains(want), "{want}: {}", text(&out));
    }
    assert!(lab.read("terminated").contains("--instance-ids i-lab"));
}

/// Runs the launch's user-data and then the lab-join document's commands, as
/// the instance would, with `/home/ubuntu` and `/run` moved under the test
/// directory and the host's tools stubbed. Returns the document's run.
fn first_boot_then_join_check(lab: &Lab, tailscale_up_exit: u8) -> Output {
    let os_release = lab.dir.join("os-release");
    fs::write(
        &os_release,
        "NAME=\"Ubuntu\"\nVERSION_ID=\"26.04\"\nVERSION=\"26.04 LTS\"\n",
    )
    .unwrap();
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));
    let root = lab.dir.join("instance");
    let (bin, run, home) = (root.join("bin"), root.join("run"), root.join("home"));
    for dir in [&bin, &run, &home] {
        fs::create_dir_all(dir).unwrap();
    }
    let tailscale = format!(
        r#"case "$1" in
up) exit {tailscale_up_exit} ;;
status) echo '{{"Self": {{"DNSName": "spira-idle-lab-1.tail.ts.net."}}}}' ;;
esac"#
    );
    for (name, body) in [
        ("install", r#"mkdir -p "${@: -1}""#),
        ("chown", ":"),
        ("systemctl", ":"),
        ("cloud-init", ":"),
        ("tailscale", tailscale.as_str()),
    ] {
        let path = bin.join(name);
        fs::write(&path, format!("#!/bin/bash\n{body}\n")).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
    }
    let path = format!("{}:{}", bin.display(), std::env::var("PATH").unwrap());
    let bash = |script: String| {
        // `/run/` first: the test directory's own path may contain it.
        let moved = script
            .replace("/run/", &format!("{}/", run.display()))
            .replace("/home/ubuntu", &home.display().to_string())
            .replace("/etc/os-release", &os_release.display().to_string());
        Command::new("bash")
            .args(["-c", &moved])
            .env("PATH", &path)
            .output()
            .unwrap()
    };
    let boot = bash(lab.read("userdata"));
    assert!(boot.status.success(), "{}", text(&boot));
    let admitted = fs::read_to_string(home.join(".ssh/authorized_keys")).unwrap();
    assert_eq!(admitted.trim(), KEY);
    assert!(
        !run.join("lab-authkey").exists(),
        "auth key file left behind"
    );

    let commands = Command::new("python3")
        .args([
            "-c",
            "import json,sys; d = json.load(open(sys.argv[1])); \
             print(*d['mainSteps'][0]['inputs']['runCommand'], sep=chr(10))",
        ])
        .arg(PathBuf::from(ROOT).join("infra/terraform/documents/lab-join.json"))
        .output()
        .unwrap();
    // SSM runs the commands as one script.
    bash(String::from_utf8(commands.stdout).unwrap())
}

#[test]
fn the_join_check_reports_the_name_the_tailnet_assigned() {
    let lab = Lab::new("document");
    let out = first_boot_then_join_check(&lab, 0);
    assert!(out.status.success(), "{}", text(&out));
    assert_eq!(
        String::from_utf8_lossy(&out.stdout),
        "ubuntu-release: 26.04\ntailnet-fqdn: spira-idle-lab-1.tail.ts.net\n"
    );
}

#[test]
fn the_join_check_fails_when_the_first_boot_join_did() {
    let lab = Lab::new("document-failed");
    let out = first_boot_then_join_check(&lab, 1);
    assert!(!out.status.success(), "{}", text(&out));
    assert!(!text(&out).contains("tailnet-fqdn:"), "{}", text(&out));
}

#[test]
fn a_failure_after_launch_names_the_step_and_terminates_the_instance() {
    let mut lab = Lab::new("stepfail");
    lab.set("STUB_AWS_FAIL", "send-command");
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    assert!(text(&out).contains("send the join check"), "{}", text(&out));
    // Only InvalidInstanceId is sent again; any other refusal is final.
    assert_eq!(lab.read("aws-argv").matches("ssm send-command").count(), 1);
    assert!(
        lab.read("terminated").contains("--instance-ids i-lab"),
        "{}",
        lab.read("terminated")
    );
}
