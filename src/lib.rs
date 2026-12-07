//! What the lab programs (src/bin/) share: calling AWS, reading the spill
//! parameters and waiting on an SSM command. Run from the repository root.

use std::env;
use std::fs::OpenOptions;
use std::io::Write;
use std::process::{Command, Stdio};
use std::time::Instant;

pub const REGION: &str = "us-west-2";
pub const SPILL_PARAMS_SH: &str = "scripts/spill-params.sh";

pub fn var_or(name: &str, default: &str) -> String {
    env::var(name)
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| default.to_string())
}

/// A lab's name: also its tailnet hostname and the value of its tags.
pub fn check_lab_name(name: &str) -> Result<(), String> {
    let name_chars = |c: char| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-';
    if name.is_empty() || name.len() > 63 || name.starts_with('-') || !name.chars().all(name_chars)
    {
        return Err(format!(
            "name {name:?} refused: lowercase letters, digits and hyphens only, \
             at most 63, not starting with a hyphen"
        ));
    }
    if name.starts_with("spill-") {
        return Err(format!(
            "name {name:?} refused: spill-* names spill runners, which the reaper \
             deletes from the tailnet"
        ));
    }
    Ok(())
}

/// Run a program and return its trimmed stdout, or its stderr as the error.
pub fn run(program: &str, args: &[&str]) -> Result<String, String> {
    let out = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .output()
        .map_err(|e| format!("cannot run {program}: {e}"))?;
    if out.status.success() {
        return Ok(String::from_utf8_lossy(&out.stdout).trim().to_string());
    }
    Err(format!(
        "{program} {} exited {}: {}",
        args.iter().take(2).copied().collect::<Vec<_>>().join(" "),
        out.status,
        String::from_utf8_lossy(&out.stderr).trim()
    ))
}

pub fn aws(args: &[&str]) -> Result<String, String> {
    let mut all = args.to_vec();
    all.extend(["--region", REGION]);
    run("aws", &all)
}

/// An AWS call, ended at the deadline.
pub fn aws_by(deadline: Instant, args: &[&str]) -> Result<String, String> {
    let left = deadline.saturating_duration_since(Instant::now());
    if left.is_zero() {
        return Err("the deadline passed".to_string());
    }
    // `timeout 0` means no limit, so round up.
    let seconds = (left.as_secs() + 1).to_string();
    let mut all = vec![seconds.as_str(), "aws"];
    all.extend_from_slice(args);
    all.extend(["--region", REGION]);
    run("timeout", &all)
}

/// The named spill parameters, in order, each non-empty. Read through
/// scripts/spill-params.sh, the shared reader.
pub fn spill_values(names: &[&str]) -> Result<Vec<String>, String> {
    let script = r#". "$1"
spill_params_load "$2" || { echo "$SPILL_PARAMS_ERR" >&2; exit 1; }
shift 2
for name; do
    value="$(spill_param "$name")"
    [ -n "$value" ] || { echo "SSM parameter $name missing under $SPILL_PARAMS_PATH (terraform apply in infra/terraform writes it)" >&2; exit 1; }
    printf '%s\n' "$value"
done"#;
    let mut args = vec!["-c", script, "lab", SPILL_PARAMS_SH, REGION];
    args.extend_from_slice(names);
    let out = run("bash", &args)?;
    let values: Vec<String> = out.lines().map(String::from).collect();
    if values.len() != names.len() {
        return Err(format!("unexpected spill parameters: {out:?}"));
    }
    Ok(values)
}

pub fn command_invocation(command: &str, instance: &str, query: &str) -> Result<String, String> {
    aws(&[
        "ssm",
        "get-command-invocation",
        "--command-id",
        command,
        "--instance-id",
        instance,
        "--query",
        query,
        "--output",
        "text",
    ])
}

/// Block until the SSM command succeeds, or fail at the deadline.
pub fn await_command(command: &str, instance: &str, deadline: Instant) -> Result<(), String> {
    let waiter = [
        "ssm",
        "wait",
        "command-executed",
        "--command-id",
        command,
        "--instance-id",
        instance,
    ];
    // The CLI waiter gives up after 100s; while the command is still running,
    // wait again until the deadline. Any other waiter failure is final.
    while let Err(e) = aws_by(deadline, &waiter) {
        let status = command_invocation(command, instance, "Status")?;
        let running = matches!(status.as_str(), "Pending" | "InProgress" | "Delayed");
        if !running || !e.contains("Max attempts exceeded") {
            let output =
                command_invocation(command, instance, "StandardOutputContent").unwrap_or_default();
            return Err(format!("status {status}: {output} ({e})"));
        }
    }
    Ok(())
}

/// Append to the file a GitHub Actions variable names, if it is set.
pub fn append(var: &str, text: &str) -> Result<(), String> {
    let Some(path) = env::var_os(var) else {
        return Ok(());
    };
    OpenOptions::new()
        .append(true)
        .create(true)
        .open(path)
        .and_then(|mut f| f.write_all(text.as_bytes()))
        .map_err(|e| format!("cannot write {var}: {e}"))
}
