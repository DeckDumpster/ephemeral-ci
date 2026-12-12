//! The static CI checks run as one script, `scripts/ci-static.sh`, which is
//! also the `static` row of `.spira/checks.toml` and the `static` testenv
//! tier, so `work submit` refuses a non-executable shebang script in seconds
//! (sp-4rim2v).

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Output};

const ROOT: &str = env!("CARGO_MANIFEST_DIR");

fn read(rel: &str) -> String {
    fs::read_to_string(Path::new(ROOT).join(rel)).unwrap_or_else(|e| panic!("read {rel}: {e}"))
}

fn run_static(root: &Path) -> Output {
    Command::new("bash")
        .arg(Path::new(ROOT).join("scripts/ci-static.sh"))
        .arg("--root")
        .arg(root)
        .output()
        .expect("run scripts/ci-static.sh")
}

fn scratch(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("ci-static-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(dir.join("scripts")).unwrap();
    dir
}

fn write_script(path: &Path, body: &str, mode: u32) {
    fs::write(path, body).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
}

#[test]
fn shebang_script_without_execute_bit_fails_naming_it() {
    let dir = scratch("nonexec");
    write_script(
        &dir.join("scripts/good.sh"),
        "#!/usr/bin/env bash\n:\n",
        0o755,
    );
    write_script(
        &dir.join("scripts/bad.sh"),
        "#!/usr/bin/env bash\n:\n",
        0o644,
    );
    let out = run_static(&dir);
    let text =
        String::from_utf8_lossy(&out.stdout).to_string() + &String::from_utf8_lossy(&out.stderr);
    assert!(!out.status.success(), "expected failure: {text}");
    assert!(
        text.contains("scripts/bad.sh"),
        "must name the file: {text}"
    );
    assert!(!text.contains("scripts/good.sh"), "good file named: {text}");
}

#[test]
fn executable_script_without_shebang_fails_naming_it() {
    let dir = scratch("noshebang");
    write_script(&dir.join("scripts/bare.sh"), "echo hi\n", 0o755);
    let out = run_static(&dir);
    let text =
        String::from_utf8_lossy(&out.stdout).to_string() + &String::from_utf8_lossy(&out.stderr);
    assert!(!out.status.success(), "expected failure: {text}");
    assert!(
        text.contains("scripts/bare.sh"),
        "must name the file: {text}"
    );
}

#[test]
fn this_repository_passes_its_own_static_checks() {
    let out = run_static(Path::new(ROOT));
    let text =
        String::from_utf8_lossy(&out.stdout).to_string() + &String::from_utf8_lossy(&out.stderr);
    assert!(out.status.success(), "static checks failed: {text}");
}

#[test]
fn ci_checks_row_and_testenv_tier_all_name_the_script() {
    assert!(
        read(".github/workflows/ci.yml").contains("scripts/ci-static.sh --full"),
        "ci.yml must run the script with --full"
    );
    assert!(
        read(".spira/checks.toml").contains("bash scripts/ci-static.sh"),
        "checks.toml row must run the script"
    );
    assert!(
        read(".spira/testenv.toml").contains("scripts/ci-static.sh"),
        "testenv tier must run the script"
    );
}

fn run_fmt(root: &Path) -> Output {
    Command::new("bash")
        .arg(Path::new(ROOT).join("scripts/ci-terraform-fmt.sh"))
        .arg("--root")
        .arg(root)
        .output()
        .expect("run scripts/ci-terraform-fmt.sh")
}

#[test]
fn misformatted_tftest_under_infra_terraform_fails_naming_it() {
    let dir = scratch("tffmt");
    let tests = dir.join("infra/terraform/tests");
    fs::create_dir_all(&tests).unwrap();
    fs::write(
        tests.join("bad.tftest.hcl"),
        "run \"x\" {\ncommand   =   plan\n}\n",
    )
    .unwrap();
    let out = run_fmt(&dir);
    let text =
        String::from_utf8_lossy(&out.stdout).to_string() + &String::from_utf8_lossy(&out.stderr);
    assert!(!out.status.success(), "expected failure: {text}");
    assert!(
        text.contains("bad.tftest.hcl"),
        "must name the file: {text}"
    );
}

#[test]
fn ci_infra_job_and_checks_row_name_the_terraform_fmt_script() {
    assert!(
        read(".github/workflows/ci.yml").contains("run: bash scripts/ci-terraform-fmt.sh"),
        "ci.yml infra job must run the script"
    );
    assert!(
        read(".spira/checks.toml").contains("bash scripts/ci-terraform-fmt.sh"),
        "checks.toml row must run the script"
    );
}

/// The text of one job in ci.yml: from its `  <name>:` line to the next job.
fn ci_job(name: &str) -> String {
    let yml = read(".github/workflows/ci.yml");
    let body: Vec<&str> = yml
        .lines()
        .skip_while(|l| *l != format!("  {name}:"))
        .skip(1)
        .take_while(|l| l.is_empty() || l.starts_with("   ") || l.starts_with("  #"))
        .collect();
    assert!(!body.is_empty(), "ci.yml has no job {name}");
    body.join("\n")
}

// `cargo test` runs the real format check above, so its job needs the binary.
#[test]
fn ci_job_running_cargo_test_installs_the_infra_jobs_terraform() {
    let setup = |job: &str| {
        let text = ci_job(job);
        let start = text
            .find("uses: hashicorp/setup-terraform@")
            .unwrap_or_else(|| panic!("job {job} installs no terraform"));
        let step: Vec<String> = text[start..]
            .lines()
            .take_while(|l| !l.trim().is_empty() && !l.trim_start().starts_with("- "))
            .map(|l| l.trim().to_string())
            .collect();
        (start, step)
    };
    let (at, step) = setup("test");
    assert_eq!(step, setup("infra").1);
    assert!(
        at < ci_job("test")
            .find("cargo test")
            .expect("test job runs cargo"),
        "terraform must be installed before cargo test"
    );
}
