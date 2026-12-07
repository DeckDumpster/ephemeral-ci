//! Tests for src/bin/lab-image.rs, the program .github/workflows/lab-image.yml
//! runs, and for the prep document it sends. AWS calls are answered by
//! tests/aws-stub.sh on PATH.

use std::collections::{BTreeSet, HashMap};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::{Command, Output};

const ROOT: &str = env!("CARGO_MANIFEST_DIR");
const NAME: &str = "spira-idle-lab";
const LAB_TAGS: &str = r#"{"Key":"spill:owner","Value":"ephemeral-ci"},{"Key":"ephemeral-ci:lab","Value":"spira-idle-lab"},{"Key":"Name","Value":"spira-idle-lab"}"#;
const ITEMS: [&str; 7] = [
    "tailscaled.state",
    "/home/ubuntu/spira",
    "authorized_keys",
    "/etc/ssh/ssh_host_*",
    "machine-id",
    "cloud-init instance state",
    "other install trees",
];

fn clean_prep() -> String {
    ITEMS.map(|i| format!("check: {i} absent")).join("\n")
}

fn instance(state: &str, tags: &str) -> String {
    format!(
        r#"{{"Reservations":[{{"Instances":[{{"InstanceId":"i-lab","State":{{"Name":"{state}"}},"Tags":[{tags}]}}]}}]}}"#
    )
}

fn image(id: &str, name: &str, lab_tagged: bool) -> String {
    let tags = if lab_tagged {
        r#"{"Key":"ephemeral-ci:lab-image","Value":"true"}"#
    } else {
        r#"{"Key":"spill:owner","Value":"ephemeral-ci"}"#
    };
    format!(
        r#"{{"ImageId":"{id}","Name":"{name}","Tags":[{tags}],"BlockDeviceMappings":[{{"Ebs":{{"SnapshotId":"snap-{id}"}}}},{{"VirtualName":"ephemeral0"}}]}}"#
    )
}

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
    /// A running lab, a clean prep, and a listing that holds the new image, the
    /// one LabImageId names (ami-lab), two older ones and two runner images,
    /// one of them wrongly carrying the lab-image tag.
    fn new(test: &str) -> Lab {
        let dir = std::env::temp_dir().join(format!("lab-image-{test}-{}", std::process::id()));
        let stub = dir.join("stub");
        fs::create_dir_all(&stub).unwrap();
        // fs::copy keeps the mode bits.
        fs::copy(
            PathBuf::from(ROOT).join("tests/aws-stub.sh"),
            stub.join("aws"),
        )
        .unwrap();
        let images = [
            image("ami-new", "spira-lab-20261210T0000Z", true),
            image("ami-lab", "spira-lab-20261209T0000Z", true),
            image("ami-old1", "spira-lab-20261208T0000Z", true),
            image("ami-old2", "spira-lab-20261207T1829Z", true),
            image("ami-runner", "ephemeral-ci-runner-1", false),
            image("ami-runner-mistagged", "ephemeral-ci-runner-2", true),
        ];
        fs::write(
            dir.join("images.json"),
            format!(r#"{{"Images":[{}]}}"#, images.join(",")),
        )
        .unwrap();
        let snapshots = ["ami-new", "ami-lab", "ami-old1", "ami-old2", "orphan"].map(|id| {
            format!(
                r#"{{"SnapshotId":"snap-{id}","Tags":[{{"Key":"ephemeral-ci:lab-image","Value":"true"}}]}}"#
            )
        });
        fs::write(
            dir.join("snapshots.json"),
            format!(r#"{{"Snapshots":[{}]}}"#, snapshots.join(",")),
        )
        .unwrap();
        let path = format!("{}:{}", stub.display(), std::env::var("PATH").unwrap());
        let file = |name: &str| dir.join(name).display().to_string();
        let env = [
            ("PATH", path),
            ("LAB_NAME", NAME.to_string()),
            ("STUB_EC2_INSTANCES", instance("running", LAB_TAGS)),
            ("STUB_PREP_OUTPUT", clean_prep()),
            ("STUB_IMAGES", file("images.json")),
            ("STUB_SNAPSHOTS", file("snapshots.json")),
            ("GITHUB_OUTPUT", file("output")),
            ("STUB_AWS_ARGV", file("aws-argv")),
            ("STUB_TERMINATED", file("terminated")),
            ("STUB_PUT_PARAMETER", file("parameter")),
            ("GITHUB_STEP_SUMMARY", file("summary")),
            ("AMI_POLL_SECONDS", "0".to_string()),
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
        let mut c = Command::new(env!("CARGO_BIN_EXE_lab-image"));
        c.current_dir(ROOT).envs(&self.env);
        c
    }

    fn read(&self, name: &str) -> String {
        fs::read_to_string(self.dir.join(name)).unwrap_or_default()
    }

    fn calls(&self, prefix: &str) -> Vec<String> {
        self.read("aws-argv")
            .lines()
            .filter(|l| l.starts_with(prefix))
            .map(String::from)
            .collect()
    }

    /// The word following `flag` in every call starting with `prefix`.
    fn args(&self, prefix: &str, flag: &str) -> BTreeSet<String> {
        self.calls(prefix)
            .iter()
            .map(|c| {
                let mut words = c.split_whitespace();
                words.find(|w| *w == flag).unwrap();
                words.next().unwrap().to_string()
            })
            .collect()
    }
}

fn text(o: &Output) -> String {
    String::from_utf8_lossy(&o.stdout).into_owned() + &String::from_utf8_lossy(&o.stderr)
}

fn set(items: &[&str]) -> BTreeSet<String> {
    items.iter().map(|s| s.to_string()).collect()
}

const CHANGES: [&str; 7] = [
    "ec2 create-image",
    "ec2 stop-instances",
    "ec2 terminate-instances",
    "ec2 deregister-image",
    "ec2 delete-snapshot",
    "ssm put-parameter",
    "ssm send-command",
];

#[test]
fn an_instance_that_is_not_a_running_lab_of_that_name_is_refused_untouched() {
    let owner = r#"{"Key":"spill:owner","Value":"ephemeral-ci"}"#;
    let named = r#"{"Key":"ephemeral-ci:lab","Value":"spira-idle-lab"}"#;
    let other = r#"{"Key":"ephemeral-ci:lab","Value":"another"}"#;
    let cases = [
        instance("running", ""),
        instance("running", owner),
        instance("running", named),
        instance("running", &format!("{owner},{other}")),
        instance("stopped", LAB_TAGS),
        r#"{"Reservations":[]}"#.to_string(),
    ];
    for (i, instances) in cases.iter().enumerate() {
        let mut lab = Lab::new(&format!("notalab{i}"));
        lab.set("STUB_EC2_INSTANCES", instances);
        let out = lab.run();
        assert!(!out.status.success(), "{instances}: {}", text(&out));
        assert!(text(&out).contains("refused"), "{}", text(&out));
        for change in CHANGES {
            assert_eq!(
                lab.calls(change),
                Vec::<String>::new(),
                "{instances}: {}",
                text(&out)
            );
        }
    }
}

#[test]
fn two_running_labs_of_one_name_are_refused() {
    let mut lab = Lab::new("twins");
    let one = format!(r#"{{"InstanceId":"i-a","State":{{"Name":"running"}},"Tags":[{LAB_TAGS}]}}"#);
    let two = one.replace("i-a", "i-b");
    lab.set(
        "STUB_EC2_INSTANCES",
        &format!(r#"{{"Reservations":[{{"Instances":[{one},{two}]}}]}}"#),
    );
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    assert!(lab.calls("ssm send-command").is_empty(), "{}", text(&out));
}

#[test]
fn a_name_that_is_not_a_lab_name_is_refused_before_any_aws_call() {
    for (i, name) in ["", "*", "a b", "-x", "spira-idle-*"].iter().enumerate() {
        let mut lab = Lab::new(&format!("badname{i}"));
        lab.set("LAB_NAME", name);
        let out = lab.run();
        assert!(!out.status.success(), "{name:?}: {}", text(&out));
        assert_eq!(lab.read("aws-argv"), "", "{name:?}");
    }
}

#[test]
fn a_leftover_the_prep_reports_is_named_and_nothing_is_imaged_or_terminated() {
    let mut lab = Lab::new("leftover");
    lab.set(
        "STUB_PREP_OUTPUT",
        &clean_prep().replace("tailscaled.state absent", "tailscaled.state present"),
    );
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    assert!(
        text(&out).contains("tailscaled.state present"),
        "{}",
        text(&out)
    );
    for change in CHANGES.iter().filter(|c| **c != "ssm send-command") {
        assert!(lab.calls(change).is_empty(), "{change}: {}", text(&out));
    }
}

#[test]
fn a_prep_output_missing_an_item_is_refused() {
    for (i, missing) in ITEMS.iter().enumerate() {
        let mut lab = Lab::new(&format!("silent{i}"));
        let output = clean_prep().replace(&format!("check: {missing} absent"), "");
        lab.set("STUB_PREP_OUTPUT", &output);
        let out = lab.run();
        assert!(!out.status.success(), "{missing}: {}", text(&out));
        assert!(text(&out).contains(missing), "{missing}: {}", text(&out));
        assert!(lab.calls("ec2 create-image").is_empty(), "{missing}");
        assert!(lab.calls("ec2 terminate-instances").is_empty(), "{missing}");
    }
}

#[test]
fn a_prep_command_that_fails_is_refused() {
    let mut lab = Lab::new("prepfail");
    lab.set("STUB_JOIN_STATUS", "Failed");
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    assert!(lab.calls("ec2 stop-instances").is_empty(), "{}", text(&out));
    assert!(lab.calls("ec2 terminate-instances").is_empty());
}

#[test]
fn success_images_the_stopped_lab_names_it_and_terminates_the_source() {
    let lab = Lab::new("success");
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));

    let sent = &lab.calls("ssm send-command")[0];
    assert!(
        sent.contains("--instance-ids i-lab")
            && sent.contains("--document-name ephemeral-ci-lab-image-prep"),
        "{sent}"
    );

    let calls = lab.read("aws-argv");
    let at = |prefix: &str| {
        calls
            .lines()
            .position(|l| l.starts_with(prefix))
            .unwrap_or_else(|| panic!("no {prefix} in {calls}"))
    };
    let order = [
        "ssm send-command",
        "ec2 stop-instances",
        "ec2 wait instance-stopped",
        "ec2 create-image",
        "ssm put-parameter",
        "ec2 terminate-instances",
        "ec2 deregister-image",
    ];
    assert!(order.map(at).is_sorted(), "{calls}");

    let create = &lab.calls("ec2 create-image")[0];
    assert!(create.contains("--instance-id i-lab"), "{create}");
    let name = create
        .split_whitespace()
        .skip_while(|w| *w != "--name")
        .nth(1)
        .unwrap();
    assert!(
        name.starts_with("spira-lab-") && name.ends_with('Z'),
        "{name}"
    );
    for resource in ["image", "snapshot"] {
        let spec = format!(
            "ResourceType={resource},Tags=[{{Key=ephemeral-ci:lab-image,Value=true}},{{Key=Name,Value={name}}}]"
        );
        assert!(create.contains(&spec), "{spec} not in {create}");
    }
    assert!(!create.contains("substrate-sha"), "{create}");

    assert_eq!(lab.read("parameter"), "ami-new");
    let put = &lab.calls("ssm put-parameter")[0];
    assert!(
        put.contains("--name /ephemeral-ci/spill/LabImageId") && put.contains("--overwrite"),
        "{put}"
    );
    assert!(
        lab.read("terminated").contains("--instance-ids i-lab"),
        "{}",
        lab.read("terminated")
    );

    assert_eq!(
        lab.args("ec2 deregister-image", "--image-id"),
        set(&["ami-old1", "ami-old2"])
    );
    assert_eq!(
        lab.args("ec2 delete-snapshot", "--snapshot-id"),
        set(&["snap-ami-old1", "snap-ami-old2", "snap-orphan"])
    );
    let listing = lab
        .calls("ec2 describe-images")
        .into_iter()
        .find(|c| c.contains("--owners self"))
        .unwrap();
    assert!(
        listing.contains("Name=tag:ephemeral-ci:lab-image,Values=true"),
        "{listing}"
    );

    let summary = lab.read("summary");
    for want in [
        "new image: ami-new",
        "replaced: ami-lab",
        "removed: ami-old1",
        "removed: ami-old2",
    ] {
        assert!(summary.contains(want), "{want} not in {summary}");
    }
}

#[test]
fn a_failed_image_listing_removes_nothing_and_fails_the_run() {
    let mut lab = Lab::new("listfail");
    lab.set("STUB_IMAGE_LIST_FAILS", "1");
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    assert!(text(&out).contains("nothing removed"), "{}", text(&out));
    assert!(lab.calls("ec2 deregister-image").is_empty());
    assert!(lab.calls("ec2 delete-snapshot").is_empty());
    assert_eq!(lab.read("parameter"), "ami-new");
}

#[test]
fn a_failed_snapshot_listing_removes_nothing() {
    let mut lab = Lab::new("snaplistfail");
    lab.set("STUB_AWS_FAIL", "describe-snapshots");
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    assert!(text(&out).contains("nothing removed"), "{}", text(&out));
    assert!(lab.calls("ec2 deregister-image").is_empty());
    assert!(lab.calls("ec2 delete-snapshot").is_empty());
}

#[test]
fn a_prep_that_outlasts_one_waiter_is_waited_on_again() {
    let mut lab = Lab::new("rearm");
    let expired = lab.dir.join("expired").display().to_string();
    lab.set("STUB_WAITER_EXPIRES", &expired);
    let out = lab.run();
    assert!(out.status.success(), "{}", text(&out));
    assert_eq!(lab.calls("ssm wait").len(), 2);
}

#[test]
fn a_prep_still_running_at_its_deadline_is_refused_untouched() {
    let mut lab = Lab::new("deadline");
    lab.set("STUB_WAITER_BLOCKS", "ssm wait");
    lab.set("LAB_PREP_DEADLINE_SECONDS", "1");
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    assert!(lab.calls("ec2 create-image").is_empty(), "{}", text(&out));
    assert!(lab.calls("ec2 terminate-instances").is_empty());
}

#[test]
fn a_cancelled_runs_cleanup_removes_its_unpublished_image_and_the_lab() {
    let mut lab = Lab::new("cancelled");
    lab.set("LAB_INSTANCE_ID", "i-lab");
    lab.set("LAB_NEW_IMAGE", "ami-new");
    let out = lab.command().arg("--cleanup").output().unwrap();
    assert!(out.status.success(), "{}", text(&out));
    assert_eq!(
        lab.args("ec2 deregister-image", "--image-id"),
        set(&["ami-new"])
    );
    assert!(lab.read("terminated").contains("--instance-ids i-lab"));
}

#[test]
fn a_failure_after_the_parameter_is_written_still_prunes() {
    let mut lab = Lab::new("terminatefail");
    lab.set("STUB_AWS_FAIL", "terminate-instances");
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    assert_eq!(
        lab.args("ec2 deregister-image", "--image-id"),
        set(&["ami-old1", "ami-old2"])
    );
}

#[test]
fn a_cleanup_after_publication_prunes_and_keeps_the_new_and_replaced_images() {
    let mut lab = Lab::new("cancelled-late");
    fs::write(lab.dir.join("parameter"), "ami-new").unwrap();
    lab.set("LAB_INSTANCE_ID", "i-lab");
    lab.set("LAB_NEW_IMAGE", "ami-new");
    lab.set("LAB_PREVIOUS_IMAGE", "ami-lab");
    let out = lab.command().arg("--cleanup").output().unwrap();
    assert!(out.status.success(), "{}", text(&out));
    assert_eq!(
        lab.args("ec2 deregister-image", "--image-id"),
        set(&["ami-old1", "ami-old2"])
    );
}

#[test]
fn a_cleanup_keeps_the_image_the_parameter_names() {
    let mut lab = Lab::new("cancelled-published");
    lab.set("LAB_INSTANCE_ID", "i-lab");
    lab.set("LAB_NEW_IMAGE", "ami-lab");
    let out = lab.command().arg("--cleanup").output().unwrap();
    assert!(out.status.success(), "{}", text(&out));
    assert!(lab.calls("ec2 deregister-image").is_empty());
}

#[test]
fn an_image_that_never_becomes_available_is_removed_with_the_stopped_lab() {
    let mut lab = Lab::new("imagefail");
    lab.set("STUB_IMAGE_STATE", "failed");
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    assert!(lab.calls("ssm put-parameter").is_empty(), "{}", text(&out));
    assert_eq!(
        lab.args("ec2 deregister-image", "--image-id"),
        set(&["ami-new"])
    );
    assert_eq!(
        lab.args("ec2 delete-snapshot", "--snapshot-id"),
        set(&["snap-ami-new"])
    );
    assert!(lab.read("terminated").contains("--instance-ids i-lab"));
}

#[test]
fn an_unwritten_parameter_removes_the_new_image_and_keeps_the_old_ones() {
    let mut lab = Lab::new("putfail");
    lab.set("STUB_AWS_FAIL", "put-parameter");
    let out = lab.run();
    assert!(!out.status.success(), "{}", text(&out));
    assert_eq!(
        lab.args("ec2 deregister-image", "--image-id"),
        set(&["ami-new"])
    );
    assert!(lab.read("terminated").contains("--instance-ids i-lab"));
}

/// Runs the prep document's commands with sh, as SSM would, on a used lab laid
/// out under the test directory, with the host's tools stubbed. `tools` names
/// stubs that replace the default no-ops. Returns the output with the test
/// directory taken out of the paths.
fn prep(lab: &Lab, tools: &[(&str, &str)]) -> (Output, PathBuf) {
    let root = lab.dir.join("instance");
    for file in [
        "home/ubuntu/spira/db/data",
        "home/ubuntu/.config/spira/spira.toml",
        "home/ubuntu/.config/systemd/user/spira-runtime.service",
        "home/ubuntu/.claude/settings.json",
        "home/ubuntu/.claude.json",
        "home/ubuntu/.local/lib/spira-env/bin/jq",
        "home/ubuntu/.local/bin/claude",
        "home/ubuntu/.ssh/authorized_keys",
        "root/.ssh/authorized_keys",
        "home/operator/spira/run/log",
        "srv/spira-dolt/data",
        "var/lib/tailscale/tailscaled.state",
        "etc/ssh/ssh_host_ed25519_key",
        "etc/ssh/sshd_config",
        "etc/machine-id",
        "var/lib/cloud/instances/i-lab/user-data.txt",
        "var/log/syslog",
        "run/user/1000/spira-sock",
    ] {
        let path = root.join(file);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, "x\n").unwrap();
    }
    let bin = root.join("bin");
    fs::create_dir_all(&bin).unwrap();
    let cloud_init = format!("rm -rf '{}/var/lib/cloud/instances'", root.display());
    // Records what would run as ubuntu, and has one Spira unit loaded.
    let runuser = format!(
        r#"echo "$*" >> '{}/as-ubuntu'
case "$*" in *list-units*) echo "spira-runtime.service loaded active running x" ;; esac"#,
        root.display()
    );
    let mut stubs: HashMap<&str, &str> = [
        ("id", "echo 1000"),
        ("runuser", runuser.as_str()),
        ("pkill", ":"),
        ("mountpoint", "exit 1"),
        ("tailscale", ":"),
        ("systemctl", ":"),
        ("cloud-init", cloud_init.as_str()),
    ]
    .into();
    stubs.extend(tools.iter().copied());
    for (name, body) in stubs {
        let path = bin.join(name);
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
    }
    let commands = Command::new("jq")
        .args(["-r", ".mainSteps[0].inputs.runCommand[]"])
        .arg(PathBuf::from(ROOT).join("infra/terraform/documents/lab-image-prep.json"))
        .output()
        .unwrap();
    assert!(commands.status.success(), "{}", text(&commands));
    let mut script = String::from_utf8(commands.stdout).unwrap();
    for path in ["/home", "/root", "/srv", "/etc/", "/var/", "/run/user"] {
        script = script.replace(path, &format!("@ROOT@{path}"));
    }
    let script = script.replace("@ROOT@", &root.display().to_string());
    let path = format!("{}:{}", bin.display(), std::env::var("PATH").unwrap());
    let mut out = Command::new("sh")
        .args(["-c", &script])
        .env("PATH", path)
        .output()
        .unwrap();
    out.stdout = String::from_utf8_lossy(&out.stdout)
        .replace(&root.display().to_string(), "")
        .into_bytes();
    (out, root)
}

#[test]
fn the_prep_removes_the_install_and_identity_keeps_the_tools_and_the_run_accepts_it() {
    let lab = Lab::new("document");
    let (out, root) = prep(&lab, &[]);
    assert!(out.status.success(), "{}", text(&out));
    for gone in [
        "home/ubuntu/spira",
        "home/ubuntu/.config/spira",
        "home/ubuntu/.config/systemd/user/spira-runtime.service",
        "home/ubuntu/.claude",
        "home/ubuntu/.claude.json",
        "home/ubuntu/.ssh/authorized_keys",
        "root/.ssh/authorized_keys",
        "home/operator",
        "srv/spira-dolt",
        "var/lib/tailscale/tailscaled.state",
        "etc/ssh/ssh_host_ed25519_key",
        "run/user/1000/spira-sock",
    ] {
        assert!(!root.join(gone).exists(), "{gone} left: {}", text(&out));
    }
    for kept in [
        "home/ubuntu/.local/lib/spira-env/bin/jq",
        "home/ubuntu/.local/bin/claude",
        "etc/ssh/sshd_config",
        "var/log/lab-image-prep.done",
    ] {
        assert!(root.join(kept).exists(), "{kept} missing: {}", text(&out));
    }
    assert_eq!(fs::read(root.join("etc/machine-id")).unwrap(), b"");
    let as_ubuntu = fs::read_to_string(root.join("as-ubuntu")).unwrap();
    for want in [
        "systemctl --user disable --now spira-runtime.service",
        "podman rm -af",
    ] {
        assert!(as_ubuntu.contains(want), "{want} not in {as_ubuntu}");
    }

    // What the document prints is what the run accepts.
    let mut run = Lab::new("document-run");
    run.set("STUB_PREP_OUTPUT", &String::from_utf8_lossy(&out.stdout));
    let accepted = run.run();
    assert!(accepted.status.success(), "{}", text(&accepted));
}

#[test]
fn the_prep_names_what_it_could_not_remove() {
    let lab = Lab::new("document-left");
    // cloud-init clean does nothing and the tailnet state cannot be removed.
    let rm =
        r#"for a; do case "$a" in */tailscaled.state) exit 1 ;; esac; done; exec /bin/rm "$@""#;
    let (out, _) = prep(&lab, &[("cloud-init", ":"), ("rm", rm)]);
    let said = String::from_utf8_lossy(&out.stdout).into_owned();
    for want in [
        "check: tailscaled.state present",
        "check: cloud-init instance state present",
        "check: authorized_keys absent",
    ] {
        assert!(said.contains(want), "{want} not in {}", text(&out));
    }
}
