//! Tests for scripts/reap.sh (originally deckdumpster db-hqp).
//!
//! Each test plants a specific offender and verifies the reaper's verdict. A
//! test that asserts "kept" also includes a second VM that IS reaped, proving
//! the reaper ran and made a decision.
//!
//! All API calls (Proxmox + GitHub) are answered by tests/curl-stub.sh and all
//! AWS calls by tests/aws-stub.sh on PATH. No hypervisor, AWS account or
//! network required.

use std::collections::{BTreeSet, HashMap};
use std::fs;
use std::path::PathBuf;
use std::process::{Command, Output};
use std::time::{SystemTime, UNIX_EPOCH};

struct Host {
    dir: PathBuf,
    env: HashMap<String, String>,
    destroyed: PathBuf,
}

impl Drop for Host {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.dir).ok();
    }
}

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64
}

fn iso(epoch: i64) -> String {
    let out = Command::new("date")
        .args(["-u", "-d", &format!("@{epoch}"), "+%Y-%m-%dT%H:%M:%SZ"])
        .output()
        .unwrap();
    String::from_utf8(out.stdout).unwrap().trim().to_string()
}

fn vm_list(entries: &[(i64, &str)]) -> String {
    let items: Vec<String> = entries
        .iter()
        .map(|(v, n)| format!(r#"{{"vmid": {v}, "name": "{n}", "status": "running"}}"#))
        .collect();
    format!(r#"{{"data": [{}]}}"#, items.join(","))
}

fn runner_list(vmid: i64) -> String {
    vm_list(&[(vmid, &format!("gh-runner-{vmid}"))])
}

impl Host {
    fn new(test: &str) -> Host {
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        let dir = std::env::temp_dir().join(format!("reap-{test}-{}", std::process::id()));
        let stub_dir = dir.join("stub");
        fs::create_dir_all(&stub_dir).unwrap();
        fs::copy(root.join("tests/curl-stub.sh"), stub_dir.join("curl")).unwrap();
        fs::copy(root.join("tests/aws-stub.sh"), stub_dir.join("aws")).unwrap();
        // fs::copy keeps the mode bits.
        let terminated = dir.join("terminated.txt");
        let destroyed = dir.join("destroyed.txt");
        let path = format!("{}:{}", stub_dir.display(), std::env::var("PATH").unwrap());
        let env = [
            ("PATH", path.as_str()),
            ("PVE_NODE", "pve"),
            ("PVE_TOKEN_ID", "test@pam!token"),
            ("PVE_TOKEN_SECRET", "secret123"),
            ("TEMPLATE_VMID", "101"),
            ("STUB_DESTROYED", destroyed.to_str().unwrap()),
            ("GITHUB_TOKEN", "gh-test-token"),
            ("GH_REPO", "owner/repo"),
            ("STUB_RUNNERS", r#"{"runners": []}"#),
            ("STUB_TERMINATED", terminated.to_str().unwrap()),
        ]
        .iter()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();
        Host {
            dir,
            env,
            destroyed,
        }
    }

    fn set(&mut self, k: impl Into<String>, v: impl Into<String>) {
        self.env.insert(k.into(), v.into());
    }

    /// Plant a VM's creation time in the config the stub returns. ctime is the
    /// only age source since the ledger was removed (db-ulfv); the format is
    /// the one observed on the real hypervisor.
    fn set_age(&mut self, vmid: i64, epoch: i64) {
        self.set(
            format!("STUB_VM_{vmid}_CONFIG"),
            format!(
                r#"{{"data": {{"name": "gh-runner-{vmid}", "meta": "creation-qemu=11.0.0,ctime={epoch}"}}}}"#
            ),
        );
    }

    /// Plant a VM young by ctime, owned by workflow run `run_id`.
    fn set_owned(&mut self, vmid: i64, age_secs: i64, run_id: u64) {
        let t = now() - age_secs;
        self.set(
            format!("STUB_VM_{vmid}_CONFIG"),
            format!(
                r#"{{"data": {{"name": "gh-runner-{vmid}", "meta": "creation-qemu=11.0.0,ctime={t}", "description": "runner=ci-spira-{run_id}-1 provision_time={t}"}}}}"#
            ),
        );
    }

    /// Plant one young, running spill instance whose owning run finished long
    /// ago: the EC2 rules select it by early collection.
    fn orphan_instance(&mut self) {
        let launch = iso(now() - 600);
        self.set(
            "STUB_EC2_INSTANCES",
            format!(
                r#"[[{{"id": "i-orphan", "state": "running", "launch": "{launch}", "type": "c7i.4xlarge", "tags": [{{"Key": "ephemeral-ci:runner", "Value": "ci-deckdumpster-900100-1"}}]}}]]"#
            ),
        );
        let finished = iso(now() - 3600);
        self.set(
            "STUB_RUN_900100",
            format!(r#"{{"status": "completed", "updated_at": "{finished}"}}"#),
        );
        self.set("GH_ORG", "DeckDumpster");
    }

    /// Plant one spill instance launched `age_secs` ago, tagged
    /// spill:owner=ephemeral-ci plus `tags`.
    fn spill_instance(&mut self, state: &str, age_secs: i64, tags: &[(&str, &str)]) {
        let launch = iso(now() - age_secs);
        let tags: String = tags
            .iter()
            .map(|(k, v)| format!(r#", {{"Key": "{k}", "Value": "{v}"}}"#))
            .collect();
        self.set(
            "STUB_EC2_INSTANCES",
            format!(
                r#"[[{{"id": "i-spill", "state": "{state}", "launch": "{launch}", "type": "c7i.4xlarge", "tags": [{{"Key": "spill:owner", "Value": "ephemeral-ci"}}{tags}]}}]]"#
            ),
        );
    }

    fn terminated(&self) -> String {
        fs::read_to_string(self.dir.join("terminated.txt")).unwrap_or_default()
    }

    fn run(&self, max_age_hours: u32) -> Output {
        Command::new("bash")
            .arg(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("scripts/reap.sh"))
            .args(["--max-age-hours", &max_age_hours.to_string()])
            // The caller's own AWS identity must not decide a verdict.
            .env_remove("AWS_ACCESS_KEY_ID")
            .env_remove("AWS_PROFILE")
            .env_remove("AWS_ROLE_ARN")
            .env_remove("AWS_WEB_IDENTITY_TOKEN_FILE")
            .envs(&self.env)
            .output()
            .unwrap()
    }

    fn reaped(&self) -> BTreeSet<String> {
        fs::read_to_string(&self.destroyed)
            .map(|s| s.split_whitespace().map(String::from).collect())
            .unwrap_or_default()
    }
}

fn stderr(o: &Output) -> String {
    String::from_utf8_lossy(&o.stderr).into_owned()
}

/// A VM whose ctime has not reached the cutoff is kept; a second one past the
/// cutoff is reaped in the same run, proving the age check was reached.
#[test]
fn young_vm_kept() {
    let mut h = Host::new("young");
    h.set_age(200, now() + 7200);
    h.set_age(201, now() - 5 * 3600);
    h.set(
        "STUB_VM_LIST",
        vm_list(&[(200, "gh-runner-200"), (201, "gh-runner-201")]),
    );
    let r = h.run(4);
    assert!(r.status.success(), "{}", stderr(&r));
    assert!(
        !h.reaped().contains("200"),
        "young VM must not be destroyed"
    );
    assert!(h.reaped().contains("201"), "old VM must be destroyed");
}

#[test]
fn old_vm_reaped() {
    let mut h = Host::new("old");
    h.set_age(202, now() - 5 * 3600);
    h.set("STUB_VM_LIST", runner_list(202));
    let r = h.run(4);
    assert!(r.status.success(), "{}", stderr(&r));
    assert!(h.reaped().contains("202"));
}

/// No parseable ctime: skipped, exit non-zero, VM named on stderr. VM_EPOCH=0
/// (the old behaviour) would reap it as a 1970 orphan.
#[test]
fn no_age_record_skipped_exit_nonzero() {
    let mut h = Host::new("noage");
    h.set("STUB_VM_LIST", runner_list(203));
    h.set(
        "STUB_VM_203_CONFIG",
        r#"{"data": {"name": "gh-runner-203", "meta": ""}}"#,
    );
    let r = h.run(4);
    assert!(
        !r.status.success(),
        "unknown age must produce a non-zero exit"
    );
    assert!(!h.reaped().contains("203"));
    assert!(stderr(&r).contains("203"));
}

/// The real Proxmox meta string (host-verified 2026-09-14) is
/// `creation-qemu=11.0.0,ctime=1789270996`; the old awk -F'creation=' never
/// matched it.
#[test]
fn config_ctime_parsed() {
    let mut h = Host::new("ctime");
    h.set("STUB_VM_LIST", runner_list(204));
    h.set_age(204, now() - 5 * 3600);
    let r = h.run(4);
    assert!(r.status.success(), "{}", stderr(&r));
    assert!(h.reaped().contains("204"), "stderr: {}", stderr(&r));
}

/// A failed enumeration is not "no VMs found".
#[test]
fn enumeration_failure_exits_nonzero() {
    let mut h = Host::new("enumfail");
    h.set("STUB_FAIL_URL", "/qemu$");
    let r = h.run(4);
    let err = stderr(&r);
    assert!(
        !r.status.success(),
        "enumeration failure must produce a non-zero exit"
    );
    assert!(!err.contains("no gh-runner"), "{err}");
    assert!(
        err.contains("failed") || err.to_lowercase().contains("error"),
        "{err}"
    );
}

/// Age alone must not authorise destruction of a runner GitHub reports busy.
#[test]
fn busy_runner_kept() {
    let mut h = Host::new("busy");
    h.set_age(205, now() - 5 * 3600);
    h.set("STUB_VM_LIST", runner_list(205));
    h.set(
        "STUB_RUNNERS",
        r#"{"runners": [{"name": "gh-runner-205", "busy": true, "status": "online"}]}"#,
    );
    let r = h.run(4);
    assert!(r.status.success(), "{}", stderr(&r));
    assert!(
        !h.reaped().contains("205"),
        "busy runner VM must not be destroyed"
    );
    assert!(stderr(&r).contains("busy"));
}

/// VMs not named gh-runner-* (Agent-Swarm = 100, Prod-Services = 102) are
/// never selected, whatever their age.
#[test]
fn non_runner_vms_never_selected() {
    let mut h = Host::new("nonrunner");
    h.set(
        "STUB_VM_LIST",
        vm_list(&[
            (100, "Agent-Swarm"),
            (102, "Prod-Services"),
            (206, "gh-runner-206"),
        ]),
    );
    h.set_age(206, now() - 5 * 3600);
    let r = h.run(4);
    assert!(r.status.success(), "{}", stderr(&r));
    let reaped = h.reaped();
    assert!(!reaped.contains("100") && !reaped.contains("102"));
    assert!(reaped.contains("206"), "runner VM should be reaped");
}

/// The template is never destroyed even if named gh-runner-* and old.
#[test]
fn template_never_reaped() {
    let mut h = Host::new("template");
    h.set("STUB_VM_LIST", vm_list(&[(101, "gh-runner-101")]));
    h.set_age(101, now() - 5 * 3600);
    h.set("TEMPLATE_VMID", "101");
    let r = h.run(4);
    assert!(r.status.success(), "{}", stderr(&r));
    assert!(!h.reaped().contains("101"));
}

/// A young VM whose owning run has finished is reaped early; one whose run is
/// still going is kept.
#[test]
fn young_vm_with_finished_run_is_reaped() {
    let mut h = Host::new("finishedrun");
    h.set_owned(300, 600, 900001);
    h.set_owned(301, 600, 900002);
    let finished = iso(now() - 3600);
    h.set(
        "STUB_RUN_900001",
        format!(r#"{{"status": "completed", "updated_at": "{finished}"}}"#),
    );
    h.set(
        "STUB_RUN_900002",
        format!(r#"{{"status": "in_progress", "updated_at": "{finished}"}}"#),
    );
    h.set("GH_ORG", "DeckDumpster");
    h.set(
        "STUB_VM_LIST",
        vm_list(&[(300, "gh-runner-300"), (301, "gh-runner-301")]),
    );
    let r = h.run(8);
    assert!(r.status.success(), "{}", stderr(&r));
    assert!(
        h.reaped().contains("300"),
        "a young VM whose run has finished must be reaped"
    );
    assert!(
        !h.reaped().contains("301"),
        "a young VM whose run is live must be kept"
    );
}

/// A run reports completed before its `if: always()` teardown has finished;
/// the grace window keeps the reaper behind teardown.
#[test]
fn run_finished_inside_grace_is_kept() {
    let mut h = Host::new("grace");
    h.set_owned(310, 300, 900003);
    h.set_age(311, now() - 9 * 3600);
    h.set(
        "STUB_RUN_900003",
        format!(
            r#"{{"status": "completed", "updated_at": "{}"}}"#,
            iso(now() - 10)
        ),
    );
    h.set("GH_ORG", "DeckDumpster");
    h.set(
        "STUB_VM_LIST",
        vm_list(&[(310, "gh-runner-310"), (311, "gh-runner-311")]),
    );

    h.set("GH_RUN_GRACE", "300");
    let r = h.run(8);
    assert!(r.status.success(), "{}", stderr(&r));
    assert!(
        !h.reaped().contains("310"),
        "a run that just finished must stay inside the grace window"
    );
    assert!(
        h.reaped().contains("311"),
        "positive control: the aged VM must still be reaped"
    );

    // Control that gives the keep above meaning (law-absence-needs-a-positive-control):
    // a reaper ignoring the owning run also keeps this VM, because it is young.
    // Closing the grace window must flip the verdict.
    fs::remove_file(&h.destroyed).ok();
    h.set("GH_RUN_GRACE", "0");
    let r = h.run(8);
    assert!(r.status.success(), "{}", stderr(&r));
    assert!(
        h.reaped().contains("310"),
        "with the grace window closed the finished run must license the reap"
    );
}

/// A hypervisor outage must not keep an orphaned EC2 runner alive.
#[test]
fn unreachable_proxmox_does_not_stop_the_ec2_leg() {
    let mut h = Host::new("pvedown");
    h.orphan_instance();
    h.set("STUB_FAIL_URL", "/qemu$");
    let r = h.run(8);
    let err = stderr(&r);
    assert!(h.terminated().contains("i-orphan"), "{err}");
    assert!(!r.status.success(), "{err}");
    assert!(err.contains("curl: (6) Could not resolve host"), "{err}");
    assert!(
        err.contains("failed to enumerate VMs from Proxmox API"),
        "{err}"
    );
    assert!(err.contains("failed leg(s): Proxmox\n"), "{err}");
    assert!(h.reaped().is_empty());
}

#[test]
fn proxmox_http_error_does_not_stop_the_ec2_leg() {
    let mut h = Host::new("pve500");
    h.orphan_instance();
    h.set("STUB_HTTP500_URL", "/qemu$");
    let r = h.run(8);
    let err = stderr(&r);
    assert!(h.terminated().contains("i-orphan"), "{err}");
    assert!(!r.status.success(), "{err}");
    assert!(err.contains("(HTTP 500)"), "{err}");
    assert!(err.contains("stub internal error"), "{err}");
    assert!(err.contains("failed leg(s): Proxmox\n"), "{err}");
    assert!(h.reaped().is_empty());
}

#[test]
fn unknown_age_vm_does_not_stop_the_ec2_leg() {
    let mut h = Host::new("noageec2");
    h.orphan_instance();
    h.set("STUB_VM_LIST", runner_list(205));
    h.set(
        "STUB_VM_205_CONFIG",
        r#"{"data": {"name": "gh-runner-205", "meta": ""}}"#,
    );
    let r = h.run(8);
    let err = stderr(&r);
    assert!(h.terminated().contains("i-orphan"), "{err}");
    assert!(!r.status.success(), "{err}");
    assert!(err.contains("VM 205"), "{err}");
    assert!(err.contains("failed leg(s): Proxmox\n"), "{err}");
    assert!(h.reaped().is_empty());
}

#[test]
fn ec2_describe_failure_does_not_hide_the_proxmox_reap() {
    let mut h = Host::new("ec2down");
    h.set_age(206, now() - 9 * 3600);
    h.set("STUB_VM_LIST", runner_list(206));
    h.set("STUB_EC2_INSTANCES", "[]");
    h.set("STUB_AWS_FAIL", "describe-instances");
    let r = h.run(8);
    let err = stderr(&r);
    assert!(h.reaped().contains("206"), "{err}");
    assert!(!r.status.success(), "{err}");
    assert!(err.contains("stub describe-instances refused"), "{err}");
    assert!(err.contains("failed leg(s): EC2\n"), "{err}");
}

/// A volume listing that fails is not "no orphaned volumes".
#[test]
fn ec2_volume_listing_failure_exits_nonzero() {
    let mut h = Host::new("voldown");
    h.set("STUB_EC2_INSTANCES", "[]");
    h.set("STUB_AWS_FAIL", "describe-volumes");
    let r = h.run(8);
    let err = stderr(&r);
    assert!(!r.status.success(), "{err}");
    assert!(err.contains("stub describe-volumes refused"), "{err}");
    assert!(err.contains("failed leg(s): EC2\n"), "{err}");
}

#[test]
fn failed_terminate_keeps_the_aws_error() {
    let mut h = Host::new("termfail");
    h.orphan_instance();
    h.set("STUB_AWS_FAIL", "terminate-instances");
    let r = h.run(8);
    let err = stderr(&r);
    assert!(err.contains("stub terminate-instances refused"), "{err}");
}

#[test]
fn both_legs_failing_are_both_named() {
    let mut h = Host::new("bothdown");
    h.set("STUB_FAIL_URL", "/qemu$");
    h.set("STUB_EC2_INSTANCES", "[]");
    h.set("STUB_AWS_FAIL", "describe-instances");
    let r = h.run(8);
    let err = stderr(&r);
    assert!(!r.status.success(), "{err}");
    assert!(err.contains("failed leg(s): Proxmox EC2\n"), "{err}");
}

#[test]
fn clean_pass_with_nothing_to_reap_exits_zero() {
    let mut h = Host::new("clean");
    h.set("STUB_EC2_INSTANCES", "[]");
    let r = h.run(8);
    assert!(r.status.success(), "{}", stderr(&r));
    assert!(h.terminated().is_empty());
}

/// Credentials that were supplied and do not work are a leg that cannot
/// enumerate, not a host without AWS.
#[test]
fn rejected_aws_credentials_fail_the_ec2_leg() {
    let mut h = Host::new("stsfail");
    h.set("AWS_ACCESS_KEY_ID", "AKIASTUB");
    let r = h.run(8);
    let err = stderr(&r);
    assert!(!r.status.success(), "{err}");
    assert!(err.contains("stub sts refused"), "{err}");
    assert!(err.contains("failed leg(s): EC2\n"), "{err}");
}

#[test]
fn unparseable_launch_time_fails_the_ec2_leg() {
    let mut h = Host::new("badlaunch");
    h.set(
        "STUB_EC2_INSTANCES",
        r#"[[{"id": "i-badlaunch", "state": "running", "launch": "yesterday", "tags": []}]]"#,
    );
    let r = h.run(8);
    let err = stderr(&r);
    assert!(!r.status.success(), "{err}");
    assert!(err.contains("unparseable launch time"), "{err}");
    assert!(err.contains("failed leg(s): EC2\n"), "{err}");
    assert!(h.terminated().is_empty());
}

#[test]
fn missing_pve_node_does_not_stop_the_ec2_leg() {
    let mut h = Host::new("nonode");
    h.orphan_instance();
    h.set("PVE_NODE", "");
    let r = h.run(8);
    let err = stderr(&r);
    assert!(h.terminated().contains("i-orphan"), "{err}");
    assert!(!r.status.success(), "{err}");
    assert!(err.contains("PVE_NODE is required"), "{err}");
    assert!(err.contains("failed leg(s): Proxmox\n"), "{err}");
}

#[test]
fn proxmox_leg_off_calls_no_proxmox_and_the_pass_succeeds() {
    let mut h = Host::new("pveoff");
    h.orphan_instance();
    h.set("REAP_PROXMOX", "false");
    h.set("STUB_VM_LIST", runner_list(207));
    let argv = h.dir.join("argv.txt");
    h.set("STUB_ARGV", argv.to_str().unwrap());
    let r = h.run(8);
    let err = stderr(&r);
    assert!(r.status.success(), "{err}");
    assert!(h.terminated().contains("i-orphan"), "{err}");
    let calls = fs::read_to_string(&argv).unwrap_or_default();
    assert!(!calls.contains(":8006"), "{calls}");
}

/// A Proxmox API that accepts and then stalls must not hold the EC2 leg: every
/// call the reaper makes to it is bounded.
#[test]
fn every_proxmox_call_is_time_bounded() {
    let mut h = Host::new("bounded");
    h.set_age(207, now() - 9 * 3600);
    h.set("STUB_VM_LIST", runner_list(207));
    let argv = h.dir.join("argv.txt");
    h.set("STUB_ARGV", argv.to_str().unwrap());
    let r = h.run(8);
    assert!(h.reaped().contains("207"), "{}", stderr(&r));
    let calls = fs::read_to_string(&argv).unwrap();
    let proxmox: Vec<&str> = calls.lines().filter(|l| l.contains("/api2/json")).collect();
    assert!(proxmox.iter().any(|l| l.contains("DELETE")), "{calls}");
    for call in proxmox {
        assert!(call.contains("--max-time"), "unbounded: {call}");
    }
}

const LAB: (&str, &str) = ("ephemeral-ci:lab", "spira-idle-lab");

#[test]
fn young_lab_is_kept_past_the_orphan_grace() {
    let mut h = Host::new("younglab");
    h.spill_instance("running", 1800, &[LAB]);
    let r = h.run(8);
    let err = stderr(&r);
    assert!(r.status.success(), "{err}");
    assert!(h.terminated().is_empty(), "{err}");
    assert!(
        err.contains("EC2 i-spill (lab spira-idle-lab, 0h, ~$"),
        "{err}"
    );
    assert!(err.contains("within age cutoff — keeping"), "{err}");
}

#[test]
fn lab_past_the_age_cutoff_is_terminated() {
    let mut h = Host::new("oldlab");
    h.spill_instance("running", 9 * 3600, &[LAB]);
    let r = h.run(8);
    let err = stderr(&r);
    assert!(r.status.success(), "{err}");
    assert!(h.terminated().contains("i-spill"), "{err}");
    assert!(
        err.contains("EC2 i-spill (lab spira-idle-lab, 9h, ~$"),
        "{err}"
    );
}

#[test]
fn stopped_young_lab_is_terminated_and_named_a_lab() {
    let mut h = Host::new("stoppedlab");
    h.spill_instance("stopped", 1800, &[LAB]);
    let r = h.run(8);
    let err = stderr(&r);
    assert!(h.terminated().contains("i-spill"), "{err}");
    assert!(err.contains("i-spill (lab spira-idle-lab, 0h, ~$"), "{err}");
}

/// The Name tag AMI builders carry does not take a lab out of the lab rules.
#[test]
fn lab_named_like_a_builder_is_still_a_lab() {
    let mut h = Host::new("buildernamedlab");
    h.spill_instance("running", 1800, &[LAB, ("Name", "ephemeral-ci-runner")]);
    let r = h.run(8);
    let err = stderr(&r);
    assert!(h.terminated().is_empty(), "{err}");
    assert!(err.contains("EC2 i-spill (lab spira-idle-lab"), "{err}");
}

#[test]
fn instance_with_only_the_owner_tag_is_still_an_orphan() {
    let mut h = Host::new("bareorphan");
    h.spill_instance("running", 1800, &[]);
    let r = h.run(8);
    let err = stderr(&r);
    assert!(r.status.success(), "{err}");
    assert!(h.terminated().contains("i-spill"), "{err}");
    assert!(err.contains("past 15m launch grace — orphan"), "{err}");
}

#[test]
fn runner_tag_outranks_the_lab_tag() {
    let mut h = Host::new("runnerlab");
    h.spill_instance(
        "running",
        1800,
        &[LAB, ("ephemeral-ci:runner", "ci-spira-900200-1")],
    );
    h.set(
        "STUB_RUNNERS",
        r#"{"runners": [{"name": "ci-spira-900200-1", "busy": true, "status": "online"}]}"#,
    );
    let r = h.run(8);
    let err = stderr(&r);
    assert!(r.status.success(), "{err}");
    assert!(h.terminated().is_empty(), "{err}");
    assert!(err.contains("runner busy — keeping"), "{err}");
    assert!(!err.contains("lab spira-idle-lab"), "{err}");
}

/// The same Name tag does not make a runner into an age-only builder.
#[test]
fn runner_named_like_a_builder_is_judged_as_a_runner() {
    let mut h = Host::new("buildernamedrunner");
    h.spill_instance(
        "running",
        1800,
        &[
            ("Name", "ephemeral-ci-runner"),
            ("ephemeral-ci:runner", "ci-spira-900201-1"),
        ],
    );
    h.set(
        "STUB_RUNNERS",
        r#"{"runners": [{"name": "ci-spira-900201-1", "busy": true, "status": "online"}]}"#,
    );
    let r = h.run(8);
    let err = stderr(&r);
    assert!(r.status.success(), "{err}");
    assert!(h.terminated().is_empty(), "{err}");
    assert!(err.contains("runner busy — keeping"), "{err}");
}
