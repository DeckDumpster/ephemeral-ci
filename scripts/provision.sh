#!/usr/bin/env bash
#
# Provision an ephemeral GitHub Actions runner on Proxmox via the HTTP API.
#
# Output contract (stdout):
#   Two lines are written to stdout after the clone and before any step that
#   can fail post-clone:
#     vmid=<n>        — VMID of the cloned VM
#     vmtoken=<hex>   — 32-char hex ownership token stamped into the VM
#                       description; teardown.sh requires it (db-ogjn)
#   Callers MUST capture stdout and parse BEFORE checking exit status, because
#   a failure in a later step (agent delivery, start) still exits non-zero
#   while the VMID has already been emitted. A caller written as
#     VMID=$(ssh proxmox provision.sh ...)
#   loses the VMID on any non-zero exit. Use instead:
#     OUT=$(ssh proxmox provision.sh ...); rc=$?
#     VMID=$(printf '%s\n' "$OUT" | grep -oP 'vmid=\K[0-9]+')
#     VMTOKEN=$(printf '%s\n' "$OUT" | grep -oP 'vmtoken=\K[a-f0-9]+')
#   Everything else (progress, errors) goes to stderr.
#
# Usage:
#   provision.sh <runner-label> <registration-token> <registration-url>
#
# <registration-url> must match the scope the token was minted for. An
# organization registration token requires the ORG url; passing the repository
# url with an org token fails at config.sh with a 404 that reads like a bad
# token. Registration is org-level so the PAT can hold only "Self-hosted
# runners" rather than repository Administration; the runner is confined to one
# repository by RUNNER_GROUP instead.
#
# The registration token is delivered by writing /run/gh-runner-init inside
# the guest via the qemu guest agent (POST .../agent/file-write). provision.sh
# never opens an SSH connection to the guest and writes no files to the
# hypervisor filesystem. The token must not appear in any curl process argv --
# visible to ps aux on the hypervisor -- so the content is written to a temp
# file and passed as --data-urlencode "content@FILE" rather than inline.
# The file lands root:root in the guest; the path unit must chown it before
# starting the runner service (see db-wd43).
#
# Proxmox credentials (from $CRED_FILE, mode 0600, owned by gh-runner):
#   PVE_TOKEN_ID     -- Proxmox API token id (user@realm!tokenname)
#   PVE_TOKEN_SECRET -- Proxmox API token secret
#   PVE_NODE         -- Proxmox node name
#
# These three are never accepted as command-line arguments -- an unset variable
# and a dead API produce identical symptoms at the curl layer, and naming the
# missing one at startup is the only way to distinguish them.
#
# Environment variables:
#   TEMPLATE_VMID  -- source VM template id (default: 101)
#   CLONE_RETRIES  -- attempts before giving up on VMID collision (default: 5)
#   TASK_TIMEOUT   -- seconds to wait for a UPID task to complete (default: 120)
#   AGENT_TIMEOUT  -- seconds to wait for the guest agent to become ready (default: 120)
#   BOOT_ATTEMPTS  -- clone-and-boot attempts when the guest agent never answers (default: 2).
#                   Each failed attempt destroys the stuck VM; after the last, the job
#                   spills to EC2 if SPILL=ec2, else fails naming every attempt (sp-g0rbff).
#   BOOT_LOCK_TIMEOUT -- seconds to wait for the per-template boot lock (default: 600).
#                   Linked clones from the same template share a base volume; concurrent
#                   boots contend on it and can stall long enough to miss AGENT_TIMEOUT
#                   (sp-bmim8). The lock serialises start-through-agent-ready so each
#                   boot has the base volume mostly to itself.
#   CRED_FILE      -- credential file to source (default: /etc/gh-ephemeral-runner/token)
#   PVE_API_HOST   -- Proxmox API hostname or IP (default: localhost)
#   PVE_API_PORT   -- Proxmox API port (default: 8006)
#   PVE_API_HOSTNAME -- Hostname as it appears in the Proxmox TLS certificate.
#                   When set, pvapi() connects to PVE_API_HOST but validates TLS
#                   against this name. Required when PVE_API_HOST is an IP address
#                   (the certificate carries no SAN for IPs).
#   PVE_CA_CERT_FILE -- Path to the Proxmox cluster CA certificate (PEM).
#                   Defaults to /etc/pve/pve-root-ca.pem (exists on the
#                   hypervisor). Callers running off-node (e.g. GitHub-hosted
#                   runners) must set this to a temp file written from
#                   vars.PVE_CA_CERT.
#   RUNNER_GROUP   -- runner group the guest registers into (default: ephemeral-ci)
#   CAPACITY_UNCAPPED -- set to "1" to provision without any capacity check.
#                   Must be set by the caller; provision.sh never sets it from a
#                   failed permission check. A missing privilege and a deliberate
#                   decision to run uncapped must not produce the same behaviour.
#   REPO_SLUG      -- "owner/repo" identifier (e.g. "ryangantt/ephemeral-ci").
#                   When set, a sanitised tag is derived from it and stamped on
#                   cloned VMs so the per-repo admission count can identify them.
#                   Unset or empty -> per-repo cap is not enforced.
#   FLEET_SHARE_PER_REPO -- maximum concurrent runner VMs from this repo.
#                   Counts ALL gh-runner VMs tagged with this repo's derived tag
#                   (any state, including stopped/cloning) before cloning. If at
#                   or above this ceiling, waits. 0 disables the cap entirely.
#                   Default 1: one install cannot take the whole fleet while
#                   another install is waiting for a slot.
#   CPU_OVERCOMMIT_RATIO -- vCPUs to allocate per physical CPU thread (default: 4).
#                   CPU overcommit is legitimate where memory overcommit is not: a
#                   guest that gets less CPU than it expects slows down; a guest that
#                   gets less memory than it expects crashes. 4 vCPUs per thread is
#                   conservative for CI: runners burst hard for seconds and idle the
#                   rest of a job.
#   NODE_CPU_RESERVE_VCPUS -- vCPUs withheld for the hypervisor and non-guest work
#                   (default: 0). Analogous to NODE_MEM_RESERVE_MIB.
#
# API transport notes:
#   --cacert: TLS verification uses the cluster CA at $PVE_CA_CERT_FILE
#       (default: /etc/pve/pve-root-ca.pem, which exists on the hypervisor;
#       callers running off-node must set this to a temp file written from
#       vars.PVE_CA_CERT). The token authenticates the caller; TLS verification
#       authenticates the server the token is sent to. Neither substitutes for
#       the other.
#   --resolve: when PVE_API_HOSTNAME is set, curl connects to PVE_API_HOST (the
#       tailnet IP) but validates the certificate against PVE_API_HOSTNAME (the
#       node name in the cert). Required when PVE_API_HOST is an IP — the
#       certificate carries no SAN for the IP address.
#   -sS: -s suppresses the progress meter; -S restores curl's transport-error
#       messages to stderr. Never use -s alone -- connection refused, TLS
#       failure, and a malformed URL from an unset variable all produce empty
#       output and HTTP 000 with no indication of cause.
#   Never -f/--fail: it discards the response body on HTTP >=400. The Proxmox
#       API returns its error reason in that body; discarding it makes every
#       auth and validation failure arrive as a bare exit code with nothing to
#       act on.
#
set -euo pipefail

TEMPLATE_VMID="${TEMPLATE_VMID:-101}"
# Per-consumer VM size. Empty means the template's own memory / cores. Applied to
# the clone (PUT /config) after the clone task and before start, and used in place
# of the template's size by the capacity check.
RUNNER_MEMORY_MIB="${RUNNER_MEMORY_MIB:-}"
RUNNER_CORES="${RUNNER_CORES:-}"
for _sz in RUNNER_MEMORY_MIB RUNNER_CORES; do
    if [ -n "${!_sz}" ] && ! [[ "${!_sz}" =~ ^[1-9][0-9]*$ ]]; then
        printf 'provision.sh: %s=%s is not a positive integer\n' "$_sz" "${!_sz}" >&2
        exit 1
    fi
done
CLONE_RETRIES="${CLONE_RETRIES:-5}"
TASK_TIMEOUT="${TASK_TIMEOUT:-120}"
AGENT_TIMEOUT="${AGENT_TIMEOUT:-120}"
BOOT_ATTEMPTS="${BOOT_ATTEMPTS:-2}"
BOOT_LOCK_TIMEOUT="${BOOT_LOCK_TIMEOUT:-600}"
CRED_FILE="${CRED_FILE:-/etc/gh-ephemeral-runner/token}"
# Where the Proxmox API lives. These default to loopback because that is right
# when the script runs on the hypervisor, but it no longer does: provision runs
# on a GitHub-hosted runner that reaches the host over the tailnet, and a
# hardcoded localhost made this script unable to provision anything from there
# at all (db-323).
PVE_API_HOST="${PVE_API_HOST:-localhost}"
PVE_API_PORT="${PVE_API_PORT:-8006}"
# The runner group the guest registers into. Org-level registration puts a
# runner in "Default" unless a group is named, and Default is visible to every
# repository in the organisation.
RUNNER_GROUP="${RUNNER_GROUP:-ephemeral-ci}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=run-record.sh
. "$SCRIPT_DIR/run-record.sh"
# shellcheck source=spill-params.sh
. "$SCRIPT_DIR/spill-params.sh"

if [ $# -ne 3 ]; then
    printf 'Usage: provision.sh <runner-label> <registration-token> <repo-url>\n' >&2
    exit 1
fi

LABEL="$1"
TOKEN="$2"
REPO_URL="$3"

# Validate label before any network step. Characters outside this set have no
# legitimate use in a runner label.
if ! printf '%s' "$LABEL" | grep -qE '^[A-Za-z0-9._-]+$'; then
    printf 'provision.sh: label contains invalid characters (allowed: A-Za-z0-9._-)\n' >&2
    exit 1
fi

# Source credentials. Fail fast with a named cause before calling curl --
# an unset variable and a dead API look the same at the curl layer.
if [ -f "$CRED_FILE" ]; then
    # shellcheck source=/dev/null
    . "$CRED_FILE"
fi
: "${PVE_TOKEN_ID:?credential not set -- is $CRED_FILE sourced and readable?}"
: "${PVE_TOKEN_SECRET:?credential not set -- is $CRED_FILE sourced and readable?}"
: "${PVE_NODE:?credential not set -- is $CRED_FILE sourced and readable?}"

# ---------------------------------------------------------------------------
# pvapi <METHOD> <path> [curl-args...]
#
# Calls the Proxmox REST API. Writes the response body to stdout. Returns 0
# on 2xx, 1 on any HTTP error or curl transport failure. On non-2xx, logs
# METHOD, path, and the HTTP status to stderr; the body (which contains the
# API's reason) is still emitted so the caller can log it.
#
# -o to a temp file separates body from the -w status code, so the body
# always reaches stdout regardless of HTTP status.
# ---------------------------------------------------------------------------
pvapi() {
    local method="$1" path="$2"; shift 2
    local body_file code _pvapi_body _url_host _resolve_args
    _url_host="${PVE_API_HOST}"
    _resolve_args=()
    if [ -n "${PVE_API_HOSTNAME:-}" ]; then
        _url_host="${PVE_API_HOSTNAME}"
        _resolve_args=(--resolve "${PVE_API_HOSTNAME}:${PVE_API_PORT}:${PVE_API_HOST}")
    fi
    body_file="$(mktemp)"
    code="$(curl -sS \
        --cacert "${PVE_CA_CERT_FILE:-/etc/pve/pve-root-ca.pem}" \
        ${_resolve_args[@]+"${_resolve_args[@]}"} \
        -o "$body_file" -w '%{http_code}' -X "$method" \
        -H "Authorization: PVEAPIToken=${PVE_TOKEN_ID}=${PVE_TOKEN_SECRET}" \
        "https://${_url_host}:${PVE_API_PORT}/api2/json${path}" "$@")" || {
        rm -f "$body_file"
        printf 'provision.sh: curl transport error (%s %s)\n' "$method" "$path" >&2
        return 1
    }
    _pvapi_body="$(cat "$body_file")"
    printf '%s' "$_pvapi_body"
    rm -f "$body_file"
    case "$code" in 2??) return 0 ;; esac
    # The API puts its reason in the body. Printing only the status is how an
    # intermittent agent failure became unreadable: "HTTP 500" and nothing else.
    printf 'provision.sh: pvapi %s %s -> HTTP %s\n' "$method" "$path" "$code" >&2
    printf 'provision.sh: response: %s\n' "$_pvapi_body" >&2
    return 1
}

# ---------------------------------------------------------------------------
# agent_retry <attempts> <METHOD> <path> [curl-args...]
#
# Guest-agent calls are intermittently unavailable for the first seconds after
# the agent starts answering ping: the channel is up before every command is
# serviceable, and the API surfaces that as HTTP 500 rather than a retryable
# status. One such 500 on a file-write failed a whole provision, and the same
# call had succeeded on the previous run -- so it is flaky, not wrong.
#
# Retries with a short backoff and reports every attempt, so a persistent
# failure is still visible rather than smoothed away.
# ---------------------------------------------------------------------------
agent_retry() {
    local attempts="$1"; shift
    local i
    for i in $(seq 1 "$attempts"); do
        if pvapi "$@"; then
            return 0
        fi
        printf 'provision.sh: guest agent call failed (attempt %s/%s), retrying\n' \
            "$i" "$attempts" >&2
        sleep 3
    done
    printf 'provision.sh: guest agent call failed after %s attempts\n' "$attempts" >&2
    return 1
}

# ---------------------------------------------------------------------------
# poll_exec <vmid> <timeout_s> [exec POST args...]
#
# Runs a command in the guest via agent/exec and waits for it to finish.
# Forwards the command's stdout and stderr to this script's stderr so the
# operator can read them in the job log. Returns the command's exit code, or
# 1 on API error or timeout.
#
# WHY THIS EXISTS. agent/exec fires and forgets: it returns a pid, not output.
# The result lives in exec-status and is not ready immediately. A caller that
# trusts the fire-and-forget return code is reading the API call's success, not
# the command's. guest-diag.sh uses the same poll pattern; see that file for
# the prior state (it returned nothing useful).
# ---------------------------------------------------------------------------
poll_exec() {
    local vmid="$1" timeout_s="$2"; shift 2
    local pid body exited exitcode out_data err_data deadline
    body="$(pvapi POST "/nodes/${PVE_NODE}/qemu/${vmid}/agent/exec" "$@")" || return 1
    pid="$(printf '%s' "$body" | python3 -c \
        'import json,sys; print(json.load(sys.stdin).get("data",{}).get("pid",""))')"
    [ -n "$pid" ] || { printf 'provision.sh: agent/exec returned no pid\n' >&2; return 1; }
    deadline=$(( $(date +%s) + timeout_s ))
    while true; do
        body="$(pvapi GET "/nodes/${PVE_NODE}/qemu/${vmid}/agent/exec-status?pid=${pid}")" || return 1
        exited="$(printf '%s' "$body" | python3 -c \
            'import json,sys; print(json.load(sys.stdin).get("data",{}).get("exited",0))')"
        if [ "$exited" = "1" ]; then
            exitcode="$(printf '%s' "$body" | python3 -c \
                'import json,sys; print(json.load(sys.stdin).get("data",{}).get("exitcode",1))')"
            out_data="$(printf '%s' "$body" | python3 -c \
                'import json,sys; d=json.load(sys.stdin).get("data",{}); sys.stdout.write(d.get("out-data",""))')"
            err_data="$(printf '%s' "$body" | python3 -c \
                'import json,sys; d=json.load(sys.stdin).get("data",{}); sys.stdout.write(d.get("err-data",""))')"
            [ -n "$out_data" ] && printf '%s\n' "$out_data" >&2
            [ -n "$err_data" ] && printf '%s\n' "$err_data" >&2
            return "$exitcode"
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            printf 'provision.sh: poll_exec timed out waiting for pid %s (%ss)\n' "$pid" "$timeout_s" >&2
            return 1
        fi
        sleep 2
    done
}

# ---------------------------------------------------------------------------
# poll_task <upid>
#
# Waits for a Proxmox async task to reach status=stopped. Returns 0 when
# exitstatus=OK, 1 when exitstatus is anything else or when TASK_TIMEOUT
# expires. Every POST to a Proxmox action endpoint returns a UPID immediately
# and the work happens afterwards -- a script that fires the clone and proceeds
# straight to config injection races intermittently. That is the defect class
# this bead exists to remove.
# ---------------------------------------------------------------------------
poll_task() {
    local upid="$1"
    local encoded deadline body status exitstatus
    encoded="$(printf '%s' "$upid" | python3 -c \
        'import sys,urllib.parse; print(urllib.parse.quote(sys.stdin.read().strip(),safe=""))')"
    deadline=$(( $(date +%s) + TASK_TIMEOUT ))
    while true; do
        body="$(pvapi GET "/nodes/${PVE_NODE}/tasks/${encoded}/status")" || return 1
        status="$(printf '%s\n' "$body" | python3 -c \
            'import json,sys; print(json.load(sys.stdin).get("data",{}).get("status",""))')"
        if [ "$status" = "stopped" ]; then
            exitstatus="$(printf '%s\n' "$body" | python3 -c \
                'import json,sys; print(json.load(sys.stdin).get("data",{}).get("exitstatus",""))')"
            if [ "$exitstatus" = "OK" ]; then
                return 0
            fi
            printf 'provision.sh: task %s failed (exitstatus=%s)\n' "$upid" "$exitstatus" >&2
            return 1
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            printf 'provision.sh: timed out waiting for task %s (%ss)\n' "$upid" "$TASK_TIMEOUT" >&2
            return 1
        fi
        sleep 2
    done
}

# ---------------------------------------------------------------------------
# pick_vmid
#
# Returns the id from /cluster/nextid. That value is authoritative: nextid is
# existence-aware and will not hand back an id that is in use.
#
# THERE IS DELIBERATELY NO "IS IT FREE?" PROBE. The obvious check --
# GET /nodes/<node>/qemu/<id>/config and treat 404 as free -- cannot work with
# a pool-scoped API token. Proxmox evaluates path permission BEFORE existence,
# so a token holding rights only on /pool/ephemeral-ci receives 403 for every
# id outside that pool, including ids where no VM exists at all. Free and
# occupied are indistinguishable to this caller, and the probe rejected every
# candidate in turn until it ran out of retries.
#
# The race the probe was guarding against is real but is better caught by the
# clone itself: Proxmox refuses to clone onto an existing VMID, which is an
# authoritative answer requiring no extra permission. See the clone retry loop.

# ---------------------------------------------------------------------------
pick_vmid() {
    local body vmid
    body="$(pvapi GET "/cluster/nextid")" || return 1
    vmid="$(printf '%s\n' "$body" | python3 -c \
        'import json,sys; print(json.load(sys.stdin).get("data",""))')"
    if [ -z "$vmid" ]; then
        printf 'provision.sh: /cluster/nextid returned empty data\n' >&2
        return 1
    fi
    printf '%s' "$vmid"
}

# --- Wait for the node to have room -------------------------------------------
#
# WHY THIS IS HERE AND NOT IN THE GUEST. By the time a runner VM exists its
# memory is already committed, so a limit enforced inside the runner is a
# limit enforced too late. This is the last point at which not starting is
# still free.
#
# WHY NOT A GITHUB `concurrency:` GROUP. GitHub holds exactly one PENDING run
# per group and every newer arrival evicts the previous one, so several pull
# requests pushed together do not queue -- one runs, one waits, and the rest
# are CANCELLED. A consumer of this action has that written up in its own
# workflow after four runs disappeared that way. A cancelled run looks
# identical to one that has not started, which is the worst property a
# capacity control can have.
#
# ALLOCATION, NOT USAGE. This sums maxmem over running VMs rather than reading
# the node's free memory. Ballooning and KSM make "used" an understatement: a
# guest holding 16 GiB that has touched 4 reports 4, and memory is precisely
# the resource that cannot be overcommitted. The conservative number is the
# only correct one here.
#
# Summing EVERY running VM, not just this pool's, is the point. A hypervisor
# that also carries production services and other fleets has those in the sum
# for free, so nobody has to declare their sizes here or remember to update a
# constant when one of them grows. A budget written as a number goes stale in
# silence; a budget derived from the node does not.
#
# IT WAITS, IT DOES NOT FAIL. A red pull request for a capacity reason is
# indistinguishable from a broken test, and costs someone the diagnosis before
# they can discover it was never about their change.
#
# THE RACE IS ABSORBED, NOT COORDINATED. Two provision jobs can both observe
# room and both clone; the API offers no atomic reserve, and inventing one
# across GitHub-hosted runners would be far more machinery than the failure
# deserves. Requiring room for this runner plus CAPACITY_SLACK_RUNNERS more
# bounds the overshoot at exactly that many. It is the same instinct as the
# clone-is-the-collision-check below: lean on what the API makes authoritative
# and size the slack for what it does not.
#
# EVERYTHING HERE PRINTS TO STDERR. stdout carries the vmid= output contract.
CAPACITY_TIMEOUT="${CAPACITY_TIMEOUT:-3600}"
CAPACITY_POLL="${CAPACITY_POLL:-15}"
CAPACITY_SLACK_RUNNERS="${CAPACITY_SLACK_RUNNERS:-0}"
CAPACITY_UNCAPPED="${CAPACITY_UNCAPPED:-0}"
# Left for the hypervisor itself -- ZFS ARC, the kernel, and whatever is not a
# guest. Not a safety margin for the guests; that is what the slack is for.
NODE_MEM_RESERVE_MIB="${NODE_MEM_RESERVE_MIB:-8192}"
# CPU overcommit ratio: how many vCPUs to allocate per physical CPU thread.
# CPU overcommit is legitimate where memory overcommit is not: a guest that is
# allocated 8 vCPUs on a node with 8 threads slows down under contention; a
# guest allocated 8 GiB on a node with 6 GiB crashes. 4:1 is conservative for
# CI runners that burst hard for seconds and idle the rest of the job.
CPU_OVERCOMMIT_RATIO="${CPU_OVERCOMMIT_RATIO:-4}"
# vCPUs reserved for the hypervisor itself and any non-guest workloads.
NODE_CPU_RESERVE_VCPUS="${NODE_CPU_RESERVE_VCPUS:-0}"
# Per-repo admission cap. REPO_SLUG must be set to enable it; derive a
# Proxmox tag by lowercasing and replacing non-alphanumeric chars with '-'.
# OFF BY DEFAULT (per Ryan, 2026-09-23). A per-repo share enforced by each repo's own
# provision counts only itself; no consumer sees the whole fleet, so fairness cannot be
# enforced this way. Shipped at 1, it held spira to one runner with ~34 GiB free on the
# node and four runs queued behind it. The node-wide memory and vCPU gate above is the limit
# that protects the hypervisor; burst beyond it is the EC2 spill design's job.
FLEET_SHARE_PER_REPO="${FLEET_SHARE_PER_REPO:-0}"
REPO_TAG=""
if [ -n "${REPO_SLUG:-}" ]; then
    _slug_sanitized="$(printf '%s' "${REPO_SLUG}" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9-' '-')"
    REPO_TAG="repo-${_slug_sanitized#-}"
fi

# ── EC2 spill settings ────────────────────────────────────────────────────────
#   SPILL               off | ec2 | ec2-only
#                       ec2-only skips the Proxmox attempt entirely; use only
#                       for probes -- a caller that sets it pays for every run
#   SPILL_AFTER_SECONDS seconds of Proxmox capacity wait before falling through
#                       to EC2; 0 means exhaust the full CAPACITY_TIMEOUT first
#   SPILL_MAX_INSTANCES global ceiling on concurrently running spill instances;
#                       provision blocks (with a ceiling message) when at the cap
#   SPILL_REGION        AWS region where the spill infrastructure lives
#   SPILL_INSTANCE_TYPE EC2 instance type; must match the IAM policy allowlist
#                       (c7i.* or c8i.* families as of the SpillStack)
#   SPILL_SSM_WAIT_SECONDS how long to wait for the SSM agent to go Online after
#                       launch before giving up and terminating the instance
SPILL="${SPILL:-off}"
SPILL_AFTER_SECONDS="${SPILL_AFTER_SECONDS:-0}"
SPILL_MAX_INSTANCES="${SPILL_MAX_INSTANCES:-4}"
SPILL_REGION="${SPILL_REGION:-us-west-2}"
# Seconds of AWS role session to trust, counted from provision.sh's start. The
# default session is 3600s; the margin leaves room to launch after the wait.
SPILL_SESSION_SECONDS="${SPILL_SESSION_SECONDS:-3000}"
SPILL_INSTANCE_TYPE="${SPILL_INSTANCE_TYPE:-c7i.2xlarge}"
# Same families the spill role's ec2:InstanceType condition admits (infra/terraform/policies/spill-role.policy.json.tftpl).
# Refused here, up front, rather than as an opaque RunInstances AccessDenied
# after the Proxmox wait has already been spent.
case "$SPILL_INSTANCE_TYPE" in
    c7i.*|c8i.*) ;;
    *) printf 'provision.sh: SPILL_INSTANCE_TYPE=%s is outside the allowed families (c7i.*, c8i.*)\n' \
           "$SPILL_INSTANCE_TYPE" >&2; exit 1 ;;
esac
SPILL_SSM_WAIT_SECONDS="${SPILL_SSM_WAIT_SECONDS:-300}"
#   SPILL_TAILNET       true | false (default true). When true the instance
#                       joins the tailnet as tag:round-vm before the runner
#                       registers, so a spilled job reaches the caller's warm
#                       build cache. Needs TS_OAUTH_CLIENT_ID / TS_OAUTH_SECRET.
#   SPILL_TAILNET_WAIT_SECONDS how long registration waits for the join; on
#                       timeout the runner registers anyway (job runs cold).
SPILL_TAILNET="${SPILL_TAILNET:-true}"
#   SPILL_AMI_ID        Launch exactly this AMI instead of the newest promoted
#                       one. Only the spill probe sets it, to run a freshly built
#                       AMI before it is promoted. The substrate-sha check still
#                       applies.
SPILL_AMI_ID="${SPILL_AMI_ID:-}"
#   SPILL_MARKET        spot | on-demand (default spot). Spot is about a third
#                       of the on-demand price; when it is refused for capacity
#                       or price the launch retries on-demand. A spot instance
#                       can be reclaimed mid-job, and the job then ends as an
#                       ordinary red with no defect behind it (sp-vh7mju: run
#                       38285573902, Server.SpotInstanceTermination); the job
#                       is re-run, the accepted cost. A job that cannot be
#                       re-run sets on-demand.
SPILL_MARKET="${SPILL_MARKET:-spot}"
case "$SPILL_MARKET" in
    on-demand|spot) ;;
    *) printf 'provision.sh: SPILL_MARKET=%s must be on-demand or spot\n' "$SPILL_MARKET" >&2; exit 1 ;;
esac
#   SPILL_ROOT_GIB      Root volume size of the spilled instance, in GiB. The
#                       default is the free-space floor (60) + what the AMI
#                       occupies (25) + margin (15), the same sum as
#                       spill_root_gib in infra/terraform/spill.tf; the Proxmox
#                       runner (template 107, a 79G root) set the 60G floor, because the same job must fit on either:
#                       at 32 GiB pokedumpster's parallel gates hit the disk floor
#                       and 7 never started (sp-6rzyjn, run 38286350182). The spill
#                       probe asserts the free space this buys (SPILL_MIN_FREE_GIB
#                       in spill-probe.yml repeats it: keep the two together).
SPILL_ROOT_GIB="${SPILL_ROOT_GIB:-100}"
SPILL_MIN_FREE_GIB=60
case "$SPILL_ROOT_GIB" in
    ''|*[!0-9]*) printf 'provision.sh: SPILL_ROOT_GIB=%s must be a whole number of GiB\n' "$SPILL_ROOT_GIB" >&2; exit 1 ;;
esac
SPILL_TAILNET_WAIT_SECONDS="${SPILL_TAILNET_WAIT_SECONDS:-90}"

# Prints "<total_mib> <total_cpus> <alloc_mib> <template_mib> <alloc_cpus> <template_cpus>"
# for the node, or nothing if the token cannot see them.
#
# TWO CALLS, AND NEVER /config. scripts/test-provision.sh asserts that nothing
# reads a VM's /config before the clone -- that probe is what pick_vmid was
# rewritten to remove, because a pool-scoped token cannot do it and the clone
# is the authoritative collision check instead. The template's maxmem and cpus
# are already in the /qemu list this reads, so taking them from there keeps the
# invariant AND costs one call fewer than asking for them separately.
node_resources() {
    # This file's own pvapi() prints the body on stdout and returns non-zero on
    # anything but 2xx -- it is NOT the pvapi.sh that exports PVAPI_STATUS.
    # stderr is NOT suppressed here: pvapi already logs the failing call and its
    # HTTP status to stderr (e.g. "pvapi GET /nodes/x/status -> HTTP 403"), and
    # that message is the actionable signal when the token lacks the grant.
    local status_body qemu_body status_vals rest
    status_body="$(pvapi GET "/nodes/${PVE_NODE}/status")" || return 1
    status_vals="$(printf '%s' "$status_body" | python3 -c \
        'import json,sys; d=json.load(sys.stdin)["data"]
print(d["memory"]["total"]//1048576, d["cpuinfo"]["cpus"])' 2>/dev/null)" || return 1
    [ -n "$status_vals" ] || return 1

    qemu_body="$(pvapi GET "/nodes/${PVE_NODE}/qemu")" || return 1
    rest="$(printf '%s' "$qemu_body" | TEMPLATE_VMID="$TEMPLATE_VMID" REPO_TAG="${REPO_TAG:-}" python3 -c \
        'import json,os,sys
d=json.load(sys.stdin)["data"]
tid=str(os.environ["TEMPLATE_VMID"])
repo_tag=os.environ.get("REPO_TAG","")
run_mem=sum(v.get("maxmem",0) for v in d if v.get("status")=="running")//1048576
run_cpu=sum(int(v.get("cpus",0)) for v in d if v.get("status")=="running")
tpl=[v for v in d if str(v.get("vmid"))==tid]
tpl_mem=tpl[0].get("maxmem",0)//1048576 if tpl else 0
tpl_cpu=int(tpl[0].get("cpus",0)) if tpl else 0
repo_count=0
if repo_tag:
 repo_count=sum(1 for v in d if (v.get("name","") or "").startswith("gh-runner-") and str(v.get("vmid",""))!=tid and repo_tag in [t.strip() for t in (v.get("tags","") or "").split(";")])
print(run_mem, tpl_mem, run_cpu, tpl_cpu, repo_count)' 2>/dev/null)" || return 1
    [ -n "$rest" ] || return 1
    printf '%s %s' "$status_vals" "$rest"
}

# --- A running Spira round VM holds the hypervisor ---------------------------
#
# Spira certifies a landing round by running its full suite in a VM on this
# node, and two full-suite runs must not share the hypervisor: on 2026-10-13 a
# CI VM overlapped round r-auto-59, whose suites ran 906s against a 900s cap and
# lost the VM (sp-ht90zd). The signal is the Proxmox tag ROUND_VM_TAG (default
# "round-vm") on a RUNNING VM, read from the same /qemu list the capacity gate
# reads -- no reach into Spira's store. Spira's round-VM provisioning is what
# sets the tag. Prints the vmids of tagged running VMs (space separated) and
# returns 0 when there is at least one; returns 1 when none or unreadable.
ROUND_VM_TAG="${ROUND_VM_TAG:-round-vm}"
round_vm_active() {
    local body ids
    body="$(pvapi GET "/nodes/${PVE_NODE}/qemu" 2>/dev/null)" || return 1
    ids="$(printf '%s' "$body" | ROUND_VM_TAG="$ROUND_VM_TAG" python3 -c \
        'import json,os,sys
t=os.environ["ROUND_VM_TAG"]
d=json.load(sys.stdin)["data"]
print(" ".join(str(v.get("vmid")) for v in d if v.get("status")=="running" and t in [x.strip() for x in (v.get("tags","") or "").split(";")]))' 2>/dev/null)" || return 1
    [ -n "$ids" ] || return 1
    printf '%s' "$ids"
}

# One line naming every running VM on the node: "vmid name maxmem". A capacity
# wait that reports only totals leaves the reader unable to tell what holds the
# memory (dumpstar PRs 29/30 sat 40+ min behind two idle warm round VMs, 48 GiB,
# invisible from the job log; sp-ucal1j). Diagnostic only: any failure prints
# nothing and never changes the wait.
capacity_holders() {
    local body
    body="$(pvapi GET "/nodes/${PVE_NODE}/qemu" 2>/dev/null)" || return 0
    printf '%s' "$body" | python3 -c \
        'import json,sys
d=json.load(sys.stdin)["data"]
r=sorted((v for v in d if v.get("status")=="running"), key=lambda v:-v.get("maxmem",0))
print("; ".join("%s %s %sMiB" % (v.get("vmid"), v.get("name") or "-", v.get("maxmem",0)//1048576) for v in r) or "none")' 2>/dev/null || true
}

wait_for_capacity() {
    local total_mib total_cpus alloc_mib want_mib alloc_cpus want_cpus \
          free_mib need_mib free_cpus need_cpus repo_count _repo_at_cap \
          waited=0 resources _round_ids
    while :; do
        # A round VM holds the hypervisor: wait, exactly as for capacity.
        if _round_ids="$(round_vm_active)"; then
            if [ "$waited" -ge "$CAPACITY_TIMEOUT" ]; then
                printf '::error::provision.sh: waited %ss; round VM %s still holds %s\n' \
                    "$waited" "$_round_ids" "$PVE_NODE" >&2
                return 1
            fi
            printf 'provision.sh: round VM %s active on %s -- waiting (%ss/%ss)\n' \
                "$_round_ids" "$PVE_NODE" "$waited" "$CAPACITY_TIMEOUT" >&2
            sleep "$CAPACITY_POLL"
            waited=$(( waited + CAPACITY_POLL ))
            continue
        fi
        if ! resources="$(node_resources)" || [ -z "$resources" ]; then
            # node_resources() already printed the failing call and HTTP status
            # to stderr via pvapi(). Naming the call (not just the required
            # grants) is what lets an operator distinguish a token with the
            # wrong ACL from one whose ACL never intersected with the user's
            # rows -- the same symptom, the same message, two different fixes.
            # 'pvapi GET /nodes/x/status -> HTTP 403' points at one call;
            # 'needs Sys.Audit AND VM.Audit' points at neither (sp-7zzni note).
            if [ "${CAPACITY_UNCAPPED:-0}" = "1" ]; then
                printf '::warning::provision.sh: CAPACITY_UNCAPPED=1 -- proceeding with NO capacity cap\n' >&2
                return 0
            fi
            printf '::error::provision.sh: cannot read node resources (see pvapi error above for the failing call) -- refusing to clone without a capacity check. Grant the token Sys.Audit on /nodes/%s and VM.Audit on /vms, or set CAPACITY_UNCAPPED=1 for a deliberately uncapped deployment.\n' "$PVE_NODE" >&2
            return 1
        fi
        # $resources is "total_mib total_cpus alloc_mib template_mib alloc_cpus template_cpus repo_count"
        # shellcheck disable=SC2086
        set -- $resources
        total_mib="$1"; total_cpus="$2"; alloc_mib="$3"; want_mib="$4"
        alloc_cpus="$5"; want_cpus="$6"; repo_count="${7:-0}"
        # The requested size, not the template's, is what this runner will hold.
        [ -z "$RUNNER_MEMORY_MIB" ] || want_mib="$RUNNER_MEMORY_MIB"
        [ -z "$RUNNER_CORES" ] || want_cpus="$RUNNER_CORES"
        if [ "${want_mib:-0}" -le 0 ]; then
            printf '::warning::provision.sh: template %s reports no memory -- proceeding with NO capacity cap\n' "$TEMPLATE_VMID" >&2
            return 0
        fi
        need_mib=$(( want_mib * (1 + CAPACITY_SLACK_RUNNERS) ))
        free_mib=$(( total_mib - alloc_mib - NODE_MEM_RESERVE_MIB ))
        # vCPU budget = physical threads * overcommit ratio, minus the reserve.
        # ALLOCATION, NOT USAGE: sum configured cpus of running VMs, not load
        # average. Load is a lagging measure; this gate runs before trouble
        # starts. If the template reports 0 cpus the CPU check is skipped.
        need_cpus=$(( want_cpus * (1 + CAPACITY_SLACK_RUNNERS) ))
        free_cpus=$(( total_cpus * CPU_OVERCOMMIT_RATIO - alloc_cpus - NODE_CPU_RESERVE_VCPUS ))
        _repo_at_cap=0
        if [ "${FLEET_SHARE_PER_REPO:-0}" -gt 0 ] && [ -n "${REPO_TAG:-}" ] \
           && [ "$repo_count" -ge "$FLEET_SHARE_PER_REPO" ]; then
            _repo_at_cap=1
        fi
        if [ "$free_mib" -ge "$need_mib" ] \
           && { [ "${want_cpus:-0}" -le 0 ] || [ "$free_cpus" -ge "$need_cpus" ]; } \
           && [ "$_repo_at_cap" -eq 0 ]; then
            printf 'provision.sh: %s has %s MiB free of %s (reserve %s, VMs allocate %s); %s vCPUs free (budget %s x %s = %s, reserve %s, VMs allocate %s); this runner wants %s MiB / %s vCPUs; per-repo (%s): %s/%s\n' \
                "$PVE_NODE" "$free_mib" "$total_mib" "$NODE_MEM_RESERVE_MIB" "$alloc_mib" \
                "$free_cpus" "$total_cpus" "$CPU_OVERCOMMIT_RATIO" \
                "$(( total_cpus * CPU_OVERCOMMIT_RATIO ))" \
                "$NODE_CPU_RESERVE_VCPUS" "$alloc_cpus" \
                "$want_mib" "$want_cpus" \
                "${REPO_TAG:-none}" "$repo_count" "${FLEET_SHARE_PER_REPO:-0}" >&2
            return 0
        fi
        if [ "$waited" -ge "$CAPACITY_TIMEOUT" ]; then
            printf '::error::provision.sh: waited %ss for room on %s. Memory: %s MiB free of %s (reserve %s, VMs allocate %s, need %s). CPU: %s vCPUs free of %s (budget %s x %s, reserve %s, VMs allocate %s, need %s). Slack: %s concurrent clone(s). Per-repo (%s): %s/%s.\n' \
                "$waited" "$PVE_NODE" \
                "$free_mib" "$total_mib" "$NODE_MEM_RESERVE_MIB" "$alloc_mib" "$need_mib" \
                "$free_cpus" "$(( total_cpus * CPU_OVERCOMMIT_RATIO ))" \
                "$total_cpus" "$CPU_OVERCOMMIT_RATIO" "$NODE_CPU_RESERVE_VCPUS" "$alloc_cpus" "$need_cpus" \
                "$CAPACITY_SLACK_RUNNERS" \
                "${REPO_TAG:-none}" "$repo_count" "${FLEET_SHARE_PER_REPO:-0}" >&2
            return 1
        fi
        printf 'provision.sh: %s: memory %s MiB free (need %s), cpu %s vCPUs free (need %s), per-repo (%s): %s/%s -- waiting (%ss/%ss)\n' \
            "$PVE_NODE" "$free_mib" "$need_mib" "$free_cpus" "$need_cpus" \
            "${REPO_TAG:-none}" "$repo_count" "${FLEET_SHARE_PER_REPO:-0}" \
            "$waited" "$CAPACITY_TIMEOUT" >&2
        printf 'provision.sh: %s running VMs holding the node (vmid name maxmem): %s\n' \
            "$PVE_NODE" "$(capacity_holders)" >&2
        sleep "$CAPACITY_POLL"
        waited=$(( waited + CAPACITY_POLL ))
    done
}

# ── EC2 spill functions ───────────────────────────────────────────────────────
# These functions are only called when SPILL=ec2 AND Proxmox capacity is
# exhausted.  All AWS CLI calls use SPILL_REGION so they are region-agnostic.

# Load the spill ids (SubnetIds, SecurityGroupId, LaunchTemplateId,
# DeliverDocumentName) from the SSM parameters under /ephemeral-ci/spill/ into
# SPILL_SUBNET_IDS, SPILL_SG_ID, SPILL_LT_ID, SPILL_DELIVER_DOCUMENT_NAME.
# SPILL_SUBNET_IDS is a comma-separated list of subnet IDs in multiple AZs.
ec2_load_stack() {
    spill_params_load "$SPILL_REGION" || {
        printf '::error::provision.sh: %s\n' "$SPILL_PARAMS_ERR" >&2
        return 1
    }
    SPILL_SUBNET_IDS="$(spill_param SubnetIds)"
    SPILL_SG_ID="$(spill_param SecurityGroupId)"
    SPILL_LT_ID="$(spill_param LaunchTemplateId)"
    SPILL_DELIVER_DOCUMENT_NAME="$(spill_param DeliverDocumentName)"
    local k v
    for k in SUBNET_IDS SG_ID LT_ID DELIVER_DOCUMENT_NAME; do
        v="SPILL_$k"
        [ -n "${!v}" ] || {
            printf '::error::provision.sh: SSM parameter for %s missing under /ephemeral-ci/spill/\n' "$k" >&2
            return 1
        }
    done
    printf 'provision.sh: spill parameters loaded (subnets=%s sg=%s lt=%s doc=%s)\n' \
        "$SPILL_SUBNET_IDS" "$SPILL_SG_ID" "$SPILL_LT_ID" "$SPILL_DELIVER_DOCUMENT_NAME" >&2
}

# Extra instance tag the ceiling counts by; empty when REPO_SLUG is unset.
SPILL_REPO_TAG_SPEC=""
[ -z "${REPO_TAG:-}" ] || SPILL_REPO_TAG_SPEC=",{Key=ephemeral-ci:repo,Value=${REPO_TAG}}"

# Print the count of pending/running spill instances belonging to THIS repo.
# The ceiling is per repo: instances tagged with another repo's tag (or leaked
# by one) must not block this one (sp-3lkson). Without REPO_SLUG there is no
# repo tag to count by, so the count is account-wide as before.
ec2_count_instances() {
    local n repo_filter=()
    [ -z "${REPO_TAG:-}" ] || repo_filter=("Name=tag:ephemeral-ci:repo,Values=${REPO_TAG}")
    n="$(aws ec2 describe-instances \
             --region "$SPILL_REGION" \
             --filters \
               'Name=tag:spill:owner,Values=ephemeral-ci' \
               'Name=instance-state-name,Values=pending,running' \
               "${repo_filter[@]}" \
             --query 'length(Reservations[].Instances[])' \
             --output text 2>&1)" || {
        printf '::error::provision.sh: cannot count spill instances (aws ec2 describe-instances failed; expired credentials look like this): %s\n' "$n" >&2
        return 1
    }
    case "$n" in
        ''|None) printf '0' ;;
        *)       printf '%s' "$n" ;;
    esac
}

# One non-waiting pass of the Proxmox capacity gate: 0 when a clone would be
# admitted now. A node whose resources cannot be read is not "has room" here
# (CAPACITY_UNCAPPED must not turn a failing API into a Proxmox placement).
proxmox_has_room_now() {
    ( CAPACITY_TIMEOUT=0 CAPACITY_UNCAPPED=0 wait_for_capacity ) >/dev/null 2>&1
}

# One line naming every pending/running spill instance of this repo:
# "instance-id runner-label repo". Diagnostic only; a failure prints nothing.
ec2_holders() {
    local repo_filter=()
    [ -z "${REPO_TAG:-}" ] || repo_filter=("Name=tag:ephemeral-ci:repo,Values=${REPO_TAG}")
    aws ec2 describe-instances \
        --region "$SPILL_REGION" \
        --filters \
          'Name=tag:spill:owner,Values=ephemeral-ci' \
          'Name=instance-state-name,Values=pending,running' \
          "${repo_filter[@]}" \
        --query 'Reservations[].Instances[].[InstanceId,Tags[?Key==`ephemeral-ci:runner`]|[0].Value,Tags[?Key==`ephemeral-ci:repo`]|[0].Value]' \
        --output text 2>/dev/null | awk 'NF{printf "%s%s %s %s", (n++?"; ":""), $1, ($2==""?"-":$2), ($3==""?"-":$3)}' || true
}

# Block until there is room under SPILL_MAX_INSTANCES. Returns 2 instead when
# SPILL_RECHECK_PROXMOX=1 and Proxmox gained room while waiting.
#
# The AWS credentials were assumed before provision.sh started and cannot be
# re-acquired from here (the OIDC token belongs to the action step), so the
# wait is bounded below the role session: SPILL_SESSION_SECONDS is measured
# from provision.sh's start, and the wait gives up before the session can
# expire rather than polling with dead credentials (sp-3psa7i).
ec2_wait_ceiling() {
    local waited=0 count limit="$CAPACITY_TIMEOUT" session_left
    session_left=$(( SPILL_SESSION_SECONDS - SECONDS ))
    [ "$session_left" -lt 0 ] && session_left=0
    if [ "$session_left" -lt "$limit" ]; then
        limit="$session_left"
    fi
    while true; do
        count="$(ec2_count_instances)" || return 1
        if [ "${count:-0}" -lt "$SPILL_MAX_INSTANCES" ]; then
            return 0
        fi
        if [ "$waited" -ge "$limit" ]; then
            printf '::error::provision.sh: EC2 spill ceiling reached (%s/%s running); waited %ss (limit %ss; capped below the %ss AWS session). Raise spill-max-instances or wait for instances to terminate.\n' \
                "$count" "$SPILL_MAX_INSTANCES" "$waited" "$limit" "$SPILL_SESSION_SECONDS" >&2
            return 1
        fi
        # Proxmox may have freed up since we spilled: take it as soon as it has
        # room rather than waiting on EC2 (sp-3lkson).
        if [ "${SPILL_RECHECK_PROXMOX:-0}" = "1" ] && proxmox_has_room_now; then
            printf 'provision.sh: Proxmox capacity freed while waiting on the EC2 ceiling (%s/%s); placing the runner on Proxmox\n' \
                "$count" "$SPILL_MAX_INSTANCES" >&2
            return 2
        fi
        printf 'provision.sh: EC2 spill ceiling reached (%s/%s instances running); waiting (%ss/%ss)\n' \
            "$count" "$SPILL_MAX_INSTANCES" "$waited" "$limit" >&2
        printf 'provision.sh: spill instances holding the ceiling (instance runner repo): %s\n' \
            "$(ec2_holders)" >&2
        sleep "$CAPACITY_POLL"
        waited=$(( waited + CAPACITY_POLL ))
    done
}

# Print the AMI id of the newest probe-passed AMI tagged spill:owner=ephemeral-ci
# whose substrate-sha tag equals the sha256 of the AMI inputs at this provision
# ref. Selecting by recipe (not "newest, then compare") keeps a newer main
# image from shadowing the one this ref's recipe built. When none matches, the
# job fails here naming the hash looked for, rather than later in a consumer's
# "Install runner dependencies" step.
ec2_find_ami() {
    local out want ami newest
    local -a sel
    if [ -n "$SPILL_AMI_ID" ]; then
        sel=(--image-ids "$SPILL_AMI_ID"
             --filters 'Name=tag:spill:owner,Values=ephemeral-ci' 'Name=state,Values=available')
    else
        # Promotion is the spill:probe=passed tag, set by spill-probe.yml only
        # after the AMI ran a container and every consumer's runner-deps.
        sel=(--filters 'Name=tag:spill:owner,Values=ephemeral-ci'
                       'Name=tag:spill:probe,Values=passed'
                       'Name=state,Values=available')
    fi
    out="$(aws ec2 describe-images \
               --region "$SPILL_REGION" \
               "${sel[@]}" \
               --query 'Images[].[ImageId, Tags[?Key==`substrate-sha`]|[0].Value, CreationDate]' \
               --output text 2>&1)" || {
        printf '::error::provision.sh: cannot find spill AMI: aws ec2 describe-images failed: %s\n' "$out" >&2
        return 1
    }
    if [ -z "$out" ]; then
        printf '::error::provision.sh: no available probe-passed AMI (spill:owner=ephemeral-ci, spill:probe=passed) in %s; run the ami-build workflow and let the spill probe promote it\n' \
            "$SPILL_REGION" >&2
        return 1
    fi
    # Same inputs as ami_inputs_sha in ami-wait.sh (kept inline: provision.sh is
    # also shipped without its siblings); test-ami-build.sh asserts they agree.
    want="$(cat "${SCRIPT_DIR}/template-substrate.sh" "${SCRIPT_DIR}/ami-build.sh" "${SCRIPT_DIR}/runner-env.sh" "${SCRIPT_DIR}/../nix/flake.nix" | sha256sum | cut -d' ' -f1)"
    ami="$(printf '%s\n' "$out" | awk -F'\t' -v w="$want" '$2 == w' | sort -t"$(printf '\t')" -k3,3 | tail -n 1 | cut -f1)"
    if [ -z "$ami" ]; then
        newest="$(printf '%s\n' "$out" | sort -t"$(printf '\t')" -k3,3 | tail -n 1 | cut -f1,2 | tr '\t' ' ')"
        printf '::error::provision.sh: no probe-passed spill AMI has substrate-sha=%s (template-substrate.sh + ami-build.sh + runner-env.sh + flake.nix at this ref); newest probe-passed is %s; rebuild with the ami-build workflow\n' \
            "$want" "${newest:-none}" >&2
        return 1
    fi
    printf '%s' "$ami"
}

# Launch a spot instance, or an on-demand one when SPILL_MARKET=on-demand
# (on-demand fallback on capacity error).
# Receives the AMI id and the per-run vmtoken; tags the instance with the
# vmtoken so the instance role's IAM condition can bind parameter access.
#
# SPILL_SUBNET_IDS is a comma-separated list (one per AZ). Spot is tried in
# each subnet in order; InsufficientInstanceCapacity advances to the next AZ
# rather than falling through to on-demand in the same zone. Other errors
# (UnauthorizedOperation etc.) are zone-independent and break out immediately.
# On-demand follows the same per-subnet loop after all spot attempts fail.
ec2_launch() {
    local ami="$1" vmtoken="$2"
    local spot_opts='{"MarketType":"spot","SpotOptions":{"SpotInstanceType":"one-time","InstanceInterruptionBehavior":"terminate"}}'
    local iid subnet
    local -a subnets
    IFS=',' read -ra subnets <<< "$SPILL_SUBNET_IDS"

    # Spot pass: try each AZ; advance on capacity shortage, abort on other errors.
    # Skipped when SPILL_MARKET=on-demand.
    for subnet in "${subnets[@]}"; do
        [ "$SPILL_MARKET" = "spot" ] || break
        rr_mark attempt spot "$subnet"
        if iid="$(aws ec2 run-instances \
                       --region "$SPILL_REGION" \
                       --launch-template "LaunchTemplateId=${SPILL_LT_ID},Version=\$Latest" \
                       --instance-type "$SPILL_INSTANCE_TYPE" \
                       --image-id "$ami" \
                       --block-device-mappings "[{\"DeviceName\":\"/dev/sda1\",\"Ebs\":{\"VolumeSize\":${SPILL_ROOT_GIB},\"VolumeType\":\"gp3\",\"DeleteOnTermination\":true,\"Encrypted\":true}}]" \
                       --subnet-id "$subnet" \
                       --security-group-ids "$SPILL_SG_ID" \
                       --instance-initiated-shutdown-behavior terminate \
                       "${SPILL_USERDATA_ARGS[@]}" \
                       --instance-market-options "$spot_opts" \
                       --tag-specifications \
                           "ResourceType=instance,Tags=[{Key=spill:owner,Value=ephemeral-ci},{Key=Name,Value=ephemeral-ci-spill},{Key=ephemeral-ci:vmtoken,Value=${vmtoken}},{Key=ephemeral-ci:runner,Value=${RUNNER_LABEL}}${SPILL_REPO_TAG_SPEC}]" \
                       --query 'Instances[0].InstanceId' \
                       --output text 2>&1)"; then
            rr_mark accepted spot "$subnet"
            printf '%s' "$iid"
            return 0
        fi
        rr_mark refused spot "$subnet" "$(rr_refusal_reason "$iid")"
        case "$iid" in
            *InsufficientInstanceCapacity*)
                printf 'provision.sh: spot launch in subnet %s failed (InsufficientInstanceCapacity); trying next subnet\n' \
                    "$subnet" >&2
                ;;
            *)
                printf 'provision.sh: spot launch in subnet %s failed (non-capacity error); falling through to on-demand\n' \
                    "$subnet" >&2
                printf 'provision.sh: spot error: %s\n' "$iid" >&2
                break
                ;;
        esac
    done

    # On-demand pass: same per-AZ loop.
    if [ "$SPILL_MARKET" = "spot" ]; then
        printf 'provision.sh: spot refused in every subnet (capacity or price); falling back to on-demand\n' >&2
    else
        printf 'provision.sh: launching on-demand (SPILL_MARKET=on-demand; a spot reclaim would fail the job as a red)\n' >&2
    fi
    for subnet in "${subnets[@]}"; do
        rr_mark attempt on-demand "$subnet"
        if iid="$(aws ec2 run-instances \
                       --region "$SPILL_REGION" \
                       --launch-template "LaunchTemplateId=${SPILL_LT_ID},Version=\$Latest" \
                       --instance-type "$SPILL_INSTANCE_TYPE" \
                       --image-id "$ami" \
                       --block-device-mappings "[{\"DeviceName\":\"/dev/sda1\",\"Ebs\":{\"VolumeSize\":${SPILL_ROOT_GIB},\"VolumeType\":\"gp3\",\"DeleteOnTermination\":true,\"Encrypted\":true}}]" \
                       --subnet-id "$subnet" \
                       --security-group-ids "$SPILL_SG_ID" \
                       --instance-initiated-shutdown-behavior terminate \
                       "${SPILL_USERDATA_ARGS[@]}" \
                       --tag-specifications \
                           "ResourceType=instance,Tags=[{Key=spill:owner,Value=ephemeral-ci},{Key=Name,Value=ephemeral-ci-spill},{Key=ephemeral-ci:vmtoken,Value=${vmtoken}},{Key=ephemeral-ci:runner,Value=${RUNNER_LABEL}}${SPILL_REPO_TAG_SPEC}]" \
                       --query 'Instances[0].InstanceId' \
                       --output text 2>&1)"; then
            rr_mark accepted on-demand "$subnet"
            printf '%s' "$iid"
            return 0
        fi
        rr_mark refused on-demand "$subnet" "$(rr_refusal_reason "$iid")"
        case "$iid" in
            *InsufficientInstanceCapacity*)
                printf 'provision.sh: on-demand launch in subnet %s failed (InsufficientInstanceCapacity); trying next subnet\n' \
                    "$subnet" >&2
                ;;
            *)
                printf '::error::provision.sh: on-demand launch in subnet %s failed: %s\n' "$subnet" "$iid" >&2
                return 1
                ;;
        esac
    done
    printf '::error::provision.sh: on-demand launch failed in all subnets (InsufficientInstanceCapacity)\n' >&2
    return 1
}

# ── User-data: the run watcher and the tailnet join ───────────────────────────
# cloud-init runs it at first boot. The watcher (guest/run-watch.sh) powers the
# instance off when its run attempt completes, however it completed, including
# when no job or teardown ever reached the instance. It starts from user-data so
# that a provision that dies before delivering the token is covered too.
#
# With SPILL_TAILNET the instance also joins the tailnet, in parallel with the SSM agent coming Online. The auth key is
# single-use, ephemeral, pre-approved and tagged tag:round-vm, and expires in
# 15 minutes unused. The script reports its outcome in /run/ephemeral-ci-tailnet
# ("up" or "failed"); the token-delivery SSM document waits on that file, bounded
# by SPILL_TAILNET_WAIT_SECONDS, before it lets the runner register.
#
# The user-data travels as a 0600 file rather than on the command line so the
# key is not in the process list of the calling runner.
SPILL_USERDATA_ARGS=()
SPILL_USERDATA_FILE=""
SPILL_TAILNET_JOIN=""

ec2_tailnet_userdata() {
    local authkey="$1" hostname="$2"
    cat <<UDEOF
ST=/run/ephemeral-ci-tailnet
done_with() { echo "\$1" > "\$ST.partial" && mv "\$ST.partial" "\$ST"; }
if ! command -v tailscale >/dev/null 2>&1; then
    curl -fsSL https://tailscale.com/install.sh | sh || { done_with failed; exit 0; }
fi
systemctl enable --now tailscaled || { done_with failed; exit 0; }
if tailscale up --auth-key='${authkey}' --hostname='${hostname}' --timeout=60s; then
    done_with up
else
    done_with failed
fi
exit 0
UDEOF
}

ec2_prepare_tailnet() {
    local vmtoken="$1" authkey
    # shellcheck source=tailnet.sh
    . "${TAILNET_SH:-${SCRIPT_DIR}/tailnet.sh}"
    if [ -z "${TS_OAUTH_CLIENT_ID:-}" ] || [ -z "${TS_OAUTH_SECRET:-}" ]; then
        printf '::warning::provision.sh: spill-tailnet is true but no Tailscale OAuth client is set; tailnet: unavailable\n' >&2
        return 0
    fi
    if ! authkey="$(tailnet_mint_key)" || [ -z "$authkey" ]; then
        printf '::warning::provision.sh: could not mint a tag:round-vm auth key; tailnet: unavailable\n' >&2
        return 0
    fi
    SPILL_TAILNET_JOIN="$(ec2_tailnet_userdata "$authkey" "$(tailnet_hostname "$vmtoken")")"
}

ec2_watch_userdata() {
    local url="https://api.github.com/repos/${REPO_SLUG}/actions/runs/${GITHUB_RUN_ID}/attempts/${GITHUB_RUN_ATTEMPT}"
    printf "cat > /usr/local/bin/run-watch <<'RUNWATCH'\n"
    cat "${SCRIPT_DIR}/guest/run-watch.sh"
    printf 'RUNWATCH\nchmod 755 /usr/local/bin/run-watch\n'
    printf "systemd-run --unit=run-watch /usr/local/bin/run-watch '%s'\n" "$url"
}

# The watcher goes first: the tailnet part ends the script with exit 0.
ec2_prepare_userdata() {
    local watch=""
    if [ -n "${REPO_SLUG:-}" ] && [ -n "${GITHUB_RUN_ID:-}" ] && [ -n "${GITHUB_RUN_ATTEMPT:-}" ]; then
        watch="$(ec2_watch_userdata)"
    else
        printf '::warning::provision.sh: not inside a workflow run; the instance will not end itself\n' >&2
    fi
    [ -n "$watch$SPILL_TAILNET_JOIN" ] || return 0
    SPILL_USERDATA_FILE="$(mktemp)"
    chmod 600 "$SPILL_USERDATA_FILE"
    printf '#!/bin/bash\n%s\n%s\n' "$watch" "$SPILL_TAILNET_JOIN" > "$SPILL_USERDATA_FILE"
    SPILL_USERDATA_ARGS=(--user-data "file://${SPILL_USERDATA_FILE}")
}

# A launched instance whose provision then fails has no owner: the failure
# exits non-zero, the caller may never see the instance-id output, and the
# spill ceiling counts it until the reaper finds it (sp-3grl9x). So the script
# that launched it terminates it on any non-zero exit after launch.
SPILL_LAUNCHED_ID=""
ec2_exit_cleanup() {
    local rc=$?
    [ -z "$SPILL_USERDATA_FILE" ] || rm -f "$SPILL_USERDATA_FILE"
    SPILL_INSTANCE_ID="${SPILL_INSTANCE_ID:-}" VMID="${VMID:-}" rr_emit_provision "$rc"
    if [ "$rc" -ne 0 ] && [ -n "$SPILL_LAUNCHED_ID" ]; then
        printf 'provision.sh: provision failed after launch; terminating %s\n' \
            "$SPILL_LAUNCHED_ID" >&2
        aws ec2 terminate-instances --region "$SPILL_REGION" \
            --instance-ids "$SPILL_LAUNCHED_ID" >/dev/null 2>&1 || true
    fi
}
RR_STATE="$(mktemp)"
trap ec2_exit_cleanup EXIT

# Wait until the SSM agent on the given instance reports Online.
ec2_wait_ssm() {
    local iid="$1" waited=0
    while true; do
        local status
        status="$(aws ssm describe-instance-information \
                      --region "$SPILL_REGION" \
                      --filters "Key=InstanceIds,Values=${iid}" \
                      --query 'InstanceInformationList[0].PingStatus' \
                      --output text 2>/dev/null || true)"
        if [ "$status" = "Online" ]; then
            printf 'provision.sh: SSM agent on %s is Online after %ss\n' "$iid" "$waited" >&2
            return 0
        fi
        if [ "$waited" -ge "$SPILL_SSM_WAIT_SECONDS" ]; then
            printf '::error::provision.sh: SSM agent on %s never came Online after %ss (last status: %s)\n' \
                "$iid" "$waited" "${status:-none}" >&2
            aws ec2 terminate-instances --region "$SPILL_REGION" \
                --instance-ids "$iid" >/dev/null 2>&1 || true
            return 1
        fi
        printf 'provision.sh: waiting for SSM agent on %s (status=%s, %ss/%ss)\n' \
            "$iid" "${status:-none}" "$waited" "$SPILL_SSM_WAIT_SECONDS" >&2
        sleep 10
        waited=$(( waited + 10 ))
    done
}

# Deliver the runner token to the instance via SSM Send Command.  The token
# is passed as a plain String parameter directly in --parameters.  The value
# is recorded in SSM command history; see the residual note in infra/terraform/spill.tf
# (instance role comment) for the accepted exposure and its bounds.
#
# The custom document name is read from the DeliverDocumentName SSM parameter
# by ec2_load_stack (SPILL_DELIVER_DOCUMENT_NAME).  The instance never calls
# the SSM API directly.
ec2_deliver_token() {
    local iid="$1"
    # 0 tells the document not to wait for (or mention) the tailnet at all.
    local tailnet_wait=0
    [ -n "$SPILL_TAILNET_JOIN" ] \
        && tailnet_wait="$SPILL_TAILNET_WAIT_SECONDS"

    # TailnetWaitSeconds is sent only when there is a join to wait for. The
    # document defaults it to 0, so omitting it is the same request, and it
    # works against a document revision that predates the parameter; a run with
    # no tailnet (spill-tailnet false, or the key could not be minted) therefore
    # sends exactly the original four parameters.
    local params
    params="$(python3 - "$RUNNER_TOKEN" "$RUNNER_LABEL" "$RUNNER_URL" \
              "${RUNNER_GROUP:-ephemeral-ci}" "$tailnet_wait" <<'PYEOF'
import json, sys
token, label, url, grp, wait = sys.argv[1:6]
params = {
    'RunnerToken': [token],
    'RunnerLabel': [label],
    'RunnerUrl': [url],
    'RunnerGroup': [grp],
}
if int(wait) > 0:
    params['TailnetWaitSeconds'] = [wait]
print(json.dumps(params))
PYEOF
)"

    local cmd_id
    cmd_id="$(aws ssm send-command \
                  --region "$SPILL_REGION" \
                  --instance-ids "$iid" \
                  --document-name "$SPILL_DELIVER_DOCUMENT_NAME" \
                  --parameters "$params" \
                  --query 'Command.CommandId' \
                  --output text 2>&1)" || {
        printf '::error::provision.sh: failed to send SSM command to %s: %s\n' "$iid" "$cmd_id" >&2
        return 1
    }

    local waited=0
    while true; do
        local status
        status="$(aws ssm get-command-invocation \
                      --region "$SPILL_REGION" \
                      --command-id "$cmd_id" \
                      --instance-id "$iid" \
                      --query 'Status' \
                      --output text 2>/dev/null || printf 'Pending')"
        case "$status" in
            Success)
                if [ "$tailnet_wait" -gt 0 ]; then
                    local out
                    out="$(aws ssm get-command-invocation \
                               --region "$SPILL_REGION" \
                               --command-id "$cmd_id" \
                               --instance-id "$iid" \
                               --query 'StandardOutputContent' \
                               --output text 2>/dev/null || true)"
                    if printf '%s' "$out" | grep -q '^tailnet: up$'; then
                        printf 'tailnet=up\n'
                    else
                        printf 'tailnet=unavailable\n'
                        printf '::warning::provision.sh: tailnet: unavailable on %s; the job will run cold\n' "$iid" >&2
                    fi
                fi
                return 0
                ;;
            Failed|Cancelled|TimedOut|Undeliverable|Terminated)
                printf '::error::provision.sh: SSM command %s on %s finished with status %s\n' \
                    "$cmd_id" "$iid" "$status" >&2
                return 1
                ;;
        esac
        if [ "$waited" -ge 120 ]; then
            printf '::error::provision.sh: SSM command %s on %s did not finish within 120s\n' \
                "$cmd_id" "$iid" >&2
            return 1
        fi
        sleep 5
        waited=$(( waited + 5 ))
    done
}

# ─────────────────────────────────────────────────────────────────────────────

# Reduce CAPACITY_TIMEOUT when spilling: only wait SPILL_AFTER_SECONDS on
# Proxmox before falling through to EC2.  Restore afterwards so
# ec2_wait_ceiling can use the full budget.
_cap_timeout_orig="$CAPACITY_TIMEOUT"
if [ "${SPILL:-off}" = "ec2" ] \
   && [ "${SPILL_AFTER_SECONDS:-0}" -gt 0 ] \
   && [ "${SPILL_AFTER_SECONDS}" -lt "$CAPACITY_TIMEOUT" ]; then
    CAPACITY_TIMEOUT="$SPILL_AFTER_SECONDS"
fi

_spill_triggered=0
if [ "${SPILL:-off}" = "ec2-only" ]; then
    _spill_triggered=1
elif [ "${SPILL:-off}" = "ec2" ] && _round_ids_spill="$(round_vm_active)"; then
    _spill_reason="spilled: round VM ${_round_ids_spill} active"
    _spill_triggered=1
elif rr_mark pve_wait_start; ! wait_for_capacity; then
    rr_mark pve_wait_end
    CAPACITY_TIMEOUT="$_cap_timeout_orig"
    if [ "${SPILL:-off}" = "ec2" ]; then
        _spill_triggered=1
    else
        exit 1
    fi
fi
CAPACITY_TIMEOUT="$_cap_timeout_orig"
rr_mark pve_wait_end

# The EC2 spill path. Called when Proxmox has no room, and again when a Proxmox
# clone never brings its guest agent up on either attempt (sp-g0rbff). Always exits.
run_ec2_spill() {
    # ── EC2 spill path ────────────────────────────────────────────────────────
    if [ "${SPILL:-off}" = "ec2-only" ]; then
        printf 'provision.sh: SPILL=ec2-only; bypassing Proxmox capacity wait (type=%s)\n' \
            "$SPILL_INSTANCE_TYPE" >&2
    else
        printf 'provision.sh: %s; spilling to EC2 (type=%s)\n' \
            "${_spill_reason:-Proxmox capacity exhausted}" "$SPILL_INSTANCE_TYPE" >&2
    fi

    rr_mark backend ec2
    ec2_load_stack   || exit 1
    local _wc=0
    ec2_wait_ceiling || _wc=$?
    [ "$_wc" -ne 2 ] || return 0
    [ "$_wc" -eq 0 ] || exit 1
    SPILL_AMI="$(ec2_find_ami)" || exit 1

    RUNNER_TOKEN="$2"
    RUNNER_LABEL="$1"
    RUNNER_URL="$3"

    # Generate vmtoken before launch: it must tag both the instance and the
    # SSM parameter so the IAM condition binds each instance to its own token.
    SPILL_VMTOKEN="$(python3 -c 'import os,binascii; print(binascii.hexlify(os.urandom(16)).decode())')"

    if [ "$SPILL_TAILNET" = "true" ]; then
        ec2_prepare_tailnet "$SPILL_VMTOKEN"
    fi
    ec2_prepare_userdata

    SPILL_INSTANCE_ID="$(ec2_launch "$SPILL_AMI" "$SPILL_VMTOKEN")" || exit 1

    SPILL_LAUNCHED_ID="$SPILL_INSTANCE_ID"

    # Emit outputs before SSM delivery so teardown can terminate even on failure.
    printf 'vmid=\n'
    printf 'vmtoken=%s\n' "$SPILL_VMTOKEN"
    printf 'backend=ec2\n'
    printf 'instance-id=%s\n' "$SPILL_INSTANCE_ID"

    if [ "$SPILL_TAILNET" = "true" ] && [ -z "$SPILL_TAILNET_JOIN" ]; then
        printf 'tailnet=unavailable\n'
    fi

    ec2_wait_ssm "$SPILL_INSTANCE_ID"                    || exit 1
    rr_mark boot_end
    ec2_deliver_token "$SPILL_INSTANCE_ID" || exit 1

    printf 'provision.sh: EC2 runner %s ready; token delivered via SSM\n' \
        "$SPILL_INSTANCE_ID" >&2
    exit 0
}

if [ "$_spill_triggered" -eq 1 ]; then
    # Proxmox was full a moment ago, so re-ask it while the EC2 ceiling holds
    # us. ec2-only never wanted Proxmox. run_ec2_spill returns (instead of
    # exiting) only when Proxmox freed up; we then fall through to the clone.
    [ "${SPILL:-off}" != "ec2" ] || SPILL_RECHECK_PROXMOX=1
    # Called bare, not under `|| true`: that would switch set -e off inside it.
    run_ec2_spill "$@"
    SPILL_RECHECK_PROXMOX=0
fi

# --- Generate an ownership token ---
#
# A random hex token stamped into the VM description at clone time.  Teardown
# refuses to destroy unless the caller presents the same token (db-ogjn).
# Using Python avoids the SIGPIPE that `tr ... | head` triggers under
# set -euo pipefail when head closes the pipe early.
VM_TOKEN=$(python3 -c 'import os,binascii; print(binascii.hexlify(os.urandom(16)).decode())')

# --- Pick a VMID ---
VMID="$(pick_vmid)" || exit 1
rr_mark backend proxmox

# Capture the wall-clock epoch once before the clone loop. provision_time is
# written into the VM description so reap.sh can use it as the authoritative
# age source rather than meta.ctime, which Proxmox may copy verbatim from the
# template instead of updating at clone time (db-e1we).
PROVISION_TIMESTAMP="$(date +%s)"

# --- Clone, boot, wait for the guest agent: at most BOOT_ATTEMPTS times ---
#
# A clone whose guest agent never answers is almost always a hypervisor whose
# disk is saturated, not a bad VM (sp-g0rbff: two CI jobs failed before any
# test this way). The stuck VM is destroyed and the clone retried once; if the
# retry also fails the job spills to EC2 when the consumer enabled it, and
# otherwise fails naming both attempts. The VMID and ownership token are
# reused: the destroyed id is free again, so the caller's vmid= stays valid.
destroy_stuck_vm() {
    local id="$1" upid
    printf 'provision.sh: destroying stuck VM %s\n' "$id" >&2
    if upid="$(pvapi POST "/nodes/${PVE_NODE}/qemu/${id}/status/stop" 2>/dev/null \
            | python3 -c 'import json,sys; print(json.load(sys.stdin).get("data",""))' 2>/dev/null)" \
       && [ -n "$upid" ]; then
        poll_task "$upid" || printf 'provision.sh: stop of VM %s did not complete cleanly; deleting anyway\n' "$id" >&2
    fi
    if ! upid="$(pvapi DELETE "/nodes/${PVE_NODE}/qemu/${id}?purge=1&destroy-unreferenced-disks=1" \
            | python3 -c 'import json,sys; print(json.load(sys.stdin).get("data",""))')"; then
        printf 'provision.sh: could not destroy stuck VM %s; teardown must remove it\n' "$id" >&2
        return 1
    fi
    if [ -n "$upid" ]; then
        poll_task "$upid" || { printf 'provision.sh: destroy of VM %s failed\n' "$id" >&2; return 1; }
    fi
    printf 'provision.sh: stuck VM %s destroyed\n' "$id" >&2
}

_emitted_vmid=""
_boot_exhausted=0
for _boot_attempt in $(seq 1 "$BOOT_ATTEMPTS"); do
    # --- Clone ---
    #
    # THE DESCRIPTION CARRIES THE RUNNER NAME, AND IT IS LOAD-BEARING.
    #
    # The VM is named gh-runner-<vmid> -- teardown.sh refuses to destroy anything
    # whose name does not match that exactly, which is the guard that stops a
    # mistyped id from destroying an unrelated machine. The RUNNER is registered
    # with GitHub under $LABEL, which is a different string entirely.
    #
    # So nothing on the hypervisor said which runner a VM was, and reap.sh's
    # GitHub busy check -- which looks the VM's name up in the runner list -- could
    # never match. Every VM read as idle and age was the only real guard, while the
    # check still reported a clean result.
    #
    # Recording the label in the VM description fixes the correlation without
    # touching the name, so teardown's guard is unchanged. reap.sh already fetches
    # /qemu/<vmid>/config for ctime and the description arrives in that same
    # payload, so it costs no extra API call.
    #
    # pool=ephemeral-ci is required. A pool-scoped grant cannot allocate outside
    # its pool, so omitting it causes the clone to fail with a permissions error
    # even if the token has VM.Clone on the template.
    # THE CLONE IS THE COLLISION CHECK. Proxmox refuses to clone onto an existing
    # VMID, and that refusal is authoritative and needs no permission the token
    # lacks -- unlike probing the id first, which a pool-scoped token cannot do
    # (see pick_vmid). On refusal, ask nextid again: if the id was taken by a
    # concurrent provision, nextid has moved past it.

    clone_upid=""
    for _clone_try in $(seq 1 "$CLONE_RETRIES"); do
        printf 'provision.sh: cloning template %s -> VMID %s (attempt %s/%s)\n' \
            "$TEMPLATE_VMID" "$VMID" "$_clone_try" "$CLONE_RETRIES" >&2
        if clone_body="$(pvapi POST "/nodes/${PVE_NODE}/qemu/${TEMPLATE_VMID}/clone" \
            --data-urlencode "newid=${VMID}" \
            --data-urlencode "name=gh-runner-${VMID}" \
            --data-urlencode "description=runner=${LABEL} vmtoken=${VM_TOKEN} provision_time=${PROVISION_TIMESTAMP}" \
            --data-urlencode "full=0" \
            --data-urlencode "pool=ephemeral-ci")"; then
            clone_upid="$(printf '%s\n' "$clone_body" | python3 -c \
                'import json,sys; print(json.load(sys.stdin).get("data",""))')"
            [ -n "$clone_upid" ] && break
            printf 'provision.sh: clone POST returned no UPID\n' >&2
            exit 1
        fi
        # pvapi already logged HTTP status and raw body above. Parse the body for
        # "Permission check failed (/vms/<id>, <perm>)" so we name the actual
        # refused object rather than always blaming the target VMID (db-g8po).
        _refused_info="$(printf '%s' "$clone_body" | python3 -c \
            'import json,sys,re
b=sys.stdin.read()
try: text=json.dumps(json.loads(b))
except: text=b
m=re.search(r"Permission check failed \(/vms/(\d+),\s*([^)]+)\)", text)
if m: print(m.group(1)+" "+m.group(2).strip())
    ' 2>/dev/null)" || true
        _refused_vmid="${_refused_info%% *}"
        _refused_perm="${_refused_info#* }"
        if [ "${_refused_vmid:-}" = "$TEMPLATE_VMID" ]; then
            printf 'provision.sh: clone refused: %s denied on template %s -- is template %s in the ephemeral-ci pool?\n' \
                "${_refused_perm:-VM.Clone}" "$TEMPLATE_VMID" "$TEMPLATE_VMID" >&2
        elif [ -n "${_refused_vmid:-}" ]; then
            printf 'provision.sh: clone onto VMID %s refused (%s denied on /vms/%s); asking for a new id\n' \
                "$VMID" "${_refused_perm:-permission}" "$_refused_vmid" >&2
        else
            printf 'provision.sh: clone onto VMID %s refused; asking for a new id\n' "$VMID" >&2
        fi
        VMID="$(pick_vmid)" || exit 1
        sleep 1
    done
    if [ -z "$clone_upid" ]; then
        printf 'provision.sh: could not clone after %s attempts\n' "$CLONE_RETRIES" >&2
        exit 1
    fi

    # Emit the VMID and ownership token before polling the async clone task.
    # The clone request is accepted: the VM carries vmtoken in its description,
    # and any post-clone failure still leaves a VM the caller must be able to
    # identify and destroy. Teardown is idempotent against a partially-provisioned
    # VMID. Mirror of the EC2 path above.
    #
    # There is deliberately no ledger write here. A file on this machine's disk
    # cannot be read by teardown.sh, which runs in a different job on a different
    # ephemeral runner. Ownership is established from the hypervisor instead: the
    # VM's name, its pool membership, its template flag, and the token.
    if [ "$VMID" != "$_emitted_vmid" ]; then
        printf 'vmid=%s\n' "$VMID"
        _emitted_vmid="$VMID"
    fi
    if [ "$_boot_attempt" -eq 1 ]; then
        printf 'vmtoken=%s\n' "$VM_TOKEN"
    fi

    # Poll the clone task. A non-OK exitstatus means the clone failed on the
    # server; do not proceed to start the VM.
    poll_task "$clone_upid" || exit 1

    # --- Per-repo tag, set on the CONFIG, never on the clone ---
    #
    # THE CLONE ENDPOINT HAS NO tags PROPERTY. Proxmox 9.2.2 answers a clone POST
    # carrying one with HTTP 400 and refuses the whole request:
    #
    #   {"errors":{"tags":"property is not defined in schema and the schema does
    #    not allow additional properties"}}
    #
    # and since the clone is also the VMID collision check, all CLONE_RETRIES
    # attempts fail identically and provisioning stops dead. That is what happened
    # on 2026-09-23 when v1 moved onto the commit that added the parameter: every
    # consumer pinned to @v1 lost CI until the tag was moved again.
    #
    # tags IS accepted on PUT .../config, and the qemu LIST endpoint returns it —
    # which is the only thing the per-repo cap needs, since it counts from the
    # list (see the repo_count expression above). Verified against the live
    # hypervisor, Proxmox 9.2.2, before this change was written.
    #
    # SET AFTER THE CLONE TASK COMPLETES, not before the VM exists, and treated as
    # NON-FATAL. An untagged runner makes the per-repo cap undercount by one for
    # this VM's lifetime, which costs a little fairness; refusing to provision
    # because a label did not stick would cost the whole job. The failure is
    # logged loudly so an undercount is never silent.
    if [ -n "${REPO_TAG:-}" ]; then
        if pvapi PUT "/nodes/${PVE_NODE}/qemu/${VMID}/config" \
            --data-urlencode "tags=${REPO_TAG}" >/dev/null; then
            printf 'provision.sh: tagged VM %s with %s\n' "$VMID" "$REPO_TAG" >&2
        else
            printf 'provision.sh: WARNING could not tag VM %s with %s — the per-repo cap will undercount this runner\n' \
                "$VMID" "$REPO_TAG" >&2
        fi
    fi

    # --- Size the clone ---
    #
    # FATAL, unlike the tag: a runner left at the template's size is the OOM this
    # input exists to prevent, so proceeding silently would hide the failure until
    # the consumer's link step is killed.
    if [ -n "$RUNNER_MEMORY_MIB" ] || [ -n "$RUNNER_CORES" ]; then
        _size_args=()
        [ -z "$RUNNER_MEMORY_MIB" ] || _size_args+=(--data-urlencode "memory=${RUNNER_MEMORY_MIB}")
        [ -z "$RUNNER_CORES" ] || _size_args+=(--data-urlencode "cores=${RUNNER_CORES}")
        if ! pvapi PUT "/nodes/${PVE_NODE}/qemu/${VMID}/config" "${_size_args[@]}" >/dev/null; then
            printf 'provision.sh: could not size VM %s (memory=%s cores=%s)\n' \
                "$VMID" "${RUNNER_MEMORY_MIB:-template}" "${RUNNER_CORES:-template}" >&2
            exit 1
        fi
        printf 'provision.sh: sized VM %s: memory=%s MiB cores=%s\n' \
            "$VMID" "${RUNNER_MEMORY_MIB:-template}" "${RUNNER_CORES:-template}" >&2
    fi

    # --- Serialize boot by template ---
    #
    # Linked clones from template N all share base-N's volume. Two clones booting
    # at once both fault in blocks from that volume; the second can stall long
    # enough to miss AGENT_TIMEOUT (sp-bmim8). Hold a per-template lock from VM
    # start through agent-ready so at most one clone per template is booting at
    # any moment. The lock is released before credential delivery, which does not
    # touch the disk path that causes contention.
    _BOOT_LOCK_FILE="/var/lock/pve-clone-${TEMPLATE_VMID}.lock"
    exec {_boot_lock_fd}>>"$_BOOT_LOCK_FILE" || {
        printf 'provision.sh: cannot open boot lock file %s\n' "$_BOOT_LOCK_FILE" >&2
        exit 1
    }
    if ! flock -w "$BOOT_LOCK_TIMEOUT" "$_boot_lock_fd"; then
        printf 'provision.sh: timed out waiting for boot lock for template %s (%ss)\n' \
            "$TEMPLATE_VMID" "$BOOT_LOCK_TIMEOUT" >&2
        exit 1
    fi
    printf 'provision.sh: acquired boot lock for template %s\n' "$TEMPLATE_VMID" >&2

    # --- Start ---
    printf 'provision.sh: starting VM %s\n' "$VMID" >&2
    rr_mark boot_start
    start_body="$(pvapi POST "/nodes/${PVE_NODE}/qemu/${VMID}/status/start")" || exit 1
    start_upid="$(printf '%s\n' "$start_body" | python3 -c \
        'import json,sys; print(json.load(sys.stdin).get("data",""))')"
    if [ -z "$start_upid" ]; then
        printf 'provision.sh: start POST returned no UPID\n' >&2
        exit 1
    fi
    poll_task "$start_upid" || exit 1

    # --- Wait for guest agent ---
    #
    # The guest agent needs time to start after the VM boots. Poll /agent/ping
    # until it responds before attempting file-write, which would fail immediately
    # if the agent is not yet running.
    printf 'provision.sh: waiting for guest agent on VM %s (timeout %ss)\n' "$VMID" "$AGENT_TIMEOUT" >&2
    _agent_failed=0
    agent_deadline=$(( $(date +%s) + AGENT_TIMEOUT ))
    while true; do
        # The inline pvapi() returns non-0 on non-2xx. If pvapi.sh is ever
        # sourced here instead, pvapi() returns 0 even on 500 but sets
        # PVAPI_STATUS. The PVAPI_STATUS:-200 default makes both work: the
        # inline version leaves PVAPI_STATUS unset, so it defaults to 200 on
        # any successful return (which the inline version only does on 2xx).
        _ping_ok=0
        if pvapi POST "/nodes/${PVE_NODE}/qemu/${VMID}/agent/ping" >/dev/null 2>&1; then
            case "${PVAPI_STATUS:-200}" in 2??) _ping_ok=1 ;; esac
        fi
        if [ "$_ping_ok" -eq 1 ]; then rr_mark boot_end; break; fi
        if [ "$(date +%s)" -ge "$agent_deadline" ]; then
            printf 'provision.sh: timed out waiting for guest agent on VM %s (%ss) (boot attempt %s/%s)\n' \
                "$VMID" "$AGENT_TIMEOUT" "$_boot_attempt" "$BOOT_ATTEMPTS" >&2
            _agent_failed=1
            break
        fi
        sleep 2
    done

    if [ "$_agent_failed" -eq 1 ]; then
        destroy_stuck_vm "$VMID" || exit 1
        exec {_boot_lock_fd}>&-
        printf 'provision.sh: released boot lock for template %s\n' "$TEMPLATE_VMID" >&2
        if [ "$_boot_attempt" -lt "$BOOT_ATTEMPTS" ]; then
            printf 'provision.sh: destroyed stuck VM %s; retrying the clone (attempt %s/%s)\n' \
                "$VMID" "$((_boot_attempt + 1))" "$BOOT_ATTEMPTS" >&2
            continue
        fi
        _boot_exhausted=1
        break
    fi

    # Release the boot lock. The bulk of the base-volume I/O is done once the
    # agent answers; subsequent steps (apt masking, credential delivery) touch
    # only the clone's own volume.
    exec {_boot_lock_fd}>&-
    printf 'provision.sh: released boot lock for template %s\n' "$TEMPLATE_VMID" >&2
    break
done

if [ "$_boot_exhausted" -eq 1 ]; then
    if [ "${SPILL:-off}" = "ec2" ]; then
        _spill_reason="Proxmox guest agent never answered on $BOOT_ATTEMPTS clone attempts"
        run_ec2_spill "$@"
    fi
    printf 'provision.sh: guest agent never answered on VM %s after %s clone attempts (%ss each); spill is not enabled, failing\n' \
        "$VMID" "$BOOT_ATTEMPTS" "$AGENT_TIMEOUT" >&2
    exit 1
fi

# --- Mask apt automation ---
#
# A fresh clone inherits the template's systemd unit state. If apt timers are
# enabled, unattended-upgrades or apt-daily-upgrade fires at a random point in
# the first hour and needrestart can restart the runner's service, killing the
# job mid-suite with "The runner has received a shutdown signal". Mask before
# credentials land: the runner never starts on a node where an upgrade can
# interrupt it.
#
# If the template was drifted (timers enabled), refuse: a warning that succeeds
# cannot surface a fault that appears 20 minutes later as a dpkg-lock failure
# (law-a-control-that-cannot-check-must-refuse). The guest's units are masked
# before the check exits so the running clone is safe regardless, but a drifted
# template must be resealed (bash scripts/template-substrate.sh inside the
# template VM, then convert) before CI can provision again.
# If the mask call itself fails, also refuse.
#
# Guest script exit codes:
#   0: all units were already masked/disabled -- template is clean
#   2: one or more were enabled; all are now masked -- template is drifted: refuse
#   1 (or other non-zero): mask or post-mask verify failed -- refuse
printf 'provision.sh: masking apt automation in guest %s\n' "$VMID" >&2
_apt_rc=0
# shellcheck disable=SC2016
poll_exec "$VMID" 60 \
    --data-urlencode "command=/bin/bash" \
    --data-urlencode "command=-c" \
    --data-urlencode 'command=drifted=0; for u in unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer; do s=$(systemctl is-enabled "$u" 2>/dev/null); case "$s" in ""|masked|disabled|not-found|linked-runtime) ;; *) drifted=1;; esac; done; systemctl mask --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer || exit 1; for u in unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer; do s=$(systemctl is-enabled "$u" 2>/dev/null); [ "$s" = "masked" ] || { printf "verify: %s is %s\n" "$u" "$s" >&2; exit 1; }; done; [ "$drifted" -eq 0 ] && exit 0 || exit 2' \
    || _apt_rc=$?
case "$_apt_rc" in
    0) ;;
    2) printf '::error::provision.sh: template %s has apt automation enabled; reseal the template (bash scripts/template-substrate.sh) before provisioning\n' "$TEMPLATE_VMID" >&2; exit 1 ;;
    *) printf 'provision.sh: failed to mask apt automation in guest %s\n' "$VMID" >&2; exit 1 ;;
esac

# --- Deliver the guest script, then the token ---
#
# ORDER IS LOAD-BEARING. The guest's ephemeral-runner.path unit watches
# /run/gh-runner-init and starts the service the moment that file appears, so
# start-runner.sh must already be in place. Writing the script first and the
# token second is what makes that safe.
#
# The script is shipped from this repository on every run rather than baked
# into the VM template. That keeps it version-controlled and reviewable, and
# means changing it never requires cloning, editing and resealing the template.
# REFUSE NON-ASCII BEFORE SENDING. Proxmox's agent/file-write dies on any byte
# above 0x7F with "Wide character in subroutine entry at .../Qemu/Agent.pm" and
# returns HTTP 500 with no mention of encoding. A single em dash in a comment
# broke every provision, and the failure named the hypervisor's Perl rather
# than the file that caused it. Checking here puts the message where the fix is.
if LC_ALL=C grep -qP '[^\x00-\x7F]' "${SCRIPT_DIR}/guest/start-runner.sh" 2>/dev/null; then
    printf 'provision.sh: guest/start-runner.sh contains non-ASCII bytes; agent/file-write cannot carry them\n' >&2
    LC_ALL=C grep -nP '[^\x00-\x7F]' "${SCRIPT_DIR}/guest/start-runner.sh" >&2
    exit 1
fi

printf 'provision.sh: delivering guest script to VM %s\n' "$VMID" >&2
agent_retry 5 POST "/nodes/${PVE_NODE}/qemu/${VMID}/agent/file-write" \
    --data-urlencode "file=/home/runner/start-runner.sh" \
    --data-urlencode "content@${SCRIPT_DIR}/guest/start-runner.sh" >/dev/null || exit 1

# file-write lands the file root:root and non-executable. The service runs as
# User=runner and execs this path, so both have to be corrected before the
# token arrives and the path unit fires.
agent_retry 5 POST "/nodes/${PVE_NODE}/qemu/${VMID}/agent/exec" \
    --data-urlencode "command=/bin/chown" \
    --data-urlencode "command=runner:runner" \
    --data-urlencode "command=/home/runner/start-runner.sh" >/dev/null || exit 1
agent_retry 5 POST "/nodes/${PVE_NODE}/qemu/${VMID}/agent/exec" \
    --data-urlencode "command=/bin/chmod" \
    --data-urlencode "command=0755" \
    --data-urlencode "command=/home/runner/start-runner.sh" >/dev/null || exit 1

# Write the token content to a temp file so it never appears in any curl
# process argv (visible to ps aux). The file lands root:root in the guest; the
# path unit chowns it before starting the runner service.
# THE FINAL FILE MUST APPEAR ATOMICALLY. The guest's ephemeral-runner.path unit
# triggers on PathExists, which fires the instant the path comes into being --
# not when writing to it finishes. Writing straight to /run/gh-runner-init let
# the service start and source a partially written file, so RUNNER_LABEL was
# unset, the script exited, the path unit retriggered, and systemd rate-limited
# it five failures later. The file was complete by the time anyone looked,
# which made it read like a delivery failure rather than a race.
#
# Write to a temp path the path unit is not watching, then rename. rename(2) is
# atomic within a filesystem, so the watched path only ever appears complete.
printf 'provision.sh: delivering token to VM %s via guest agent\n' "$VMID" >&2
_token_file="$(mktemp)"
printf 'RUNNER_LABEL=%s\nRUNNER_TOKEN=%s\nRUNNER_URL=%s\nRUNNER_GROUP=%s\n' \
    "$LABEL" "$TOKEN" "$REPO_URL" "$RUNNER_GROUP" > "$_token_file"
agent_retry 5 POST "/nodes/${PVE_NODE}/qemu/${VMID}/agent/file-write" \
    --data-urlencode "file=/run/gh-runner-init.partial" \
    --data-urlencode "content@${_token_file}" >/dev/null || { rm -f "$_token_file"; exit 1; }
rm -f "$_token_file"

agent_retry 5 POST "/nodes/${PVE_NODE}/qemu/${VMID}/agent/exec" \
    --data-urlencode "command=/bin/mv" \
    --data-urlencode "command=/run/gh-runner-init.partial" \
    --data-urlencode "command=/run/gh-runner-init" >/dev/null || exit 1

printf 'provision.sh: VM %s started; runner credentials delivered via guest agent\n' "$VMID" >&2
printf 'backend=proxmox\n'
