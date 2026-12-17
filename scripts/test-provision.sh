#!/usr/bin/env bash
# covers: scripts/provision.sh
#
# Tests for the cloud-init/API rewrite in db-oh4.
# No hypervisor required. curl is stubbed on PATH.
#
# Test cases:
#   1. clone POST carries pool=ephemeral-ci
#   2. clone task with exitstatus != OK -> script fails before inject or start
#   3. registration token never appears in any curl argv
#   4. failure after the clone -> non-zero exit AND vmid=<n> still on stdout,
#      so the caller can tear the VM down
#   5. PVE_TOKEN_SECRET unset -> fails before calling curl, naming the cause
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROVISION="$SCRIPT_DIR/provision.sh"

pass=0
fail=0

ok() { echo "PASS: $1"; (( pass++ )) || true; }
ko() { echo "FAIL: $1"; (( fail++ )) || true; }

SCRATCH=$(mktemp -d)
mkdir -p "$SCRATCH/bin"
trap 'rm -rf "$SCRATCH"' EXIT

export PATH="$SCRATCH/bin:$PATH"
export TASK_TIMEOUT=5
export AGENT_TIMEOUT=5
export CLONE_RETRIES=3
# Point CRED_FILE at a non-existent path; tests export credentials directly.
export CRED_FILE="$SCRATCH/no-such-cred-file"
# Credentials
export PVE_TOKEN_ID="test-user@pve!provision"
export PVE_TOKEN_SECRET="test-secret-abc123"
export PVE_NODE="pve"

# CURL_ARGV_FILE collects every curl invocation (one arg per line, calls
# separated by ---). Tests reset it between runs.
export CURL_ARGV_FILE="$SCRATCH/curl-argv"

# ---------------------------------------------------------------------------
# Stub: curl
#
# Dispatches responses based on the URL path extracted from argv.
# Behaviour overrides:
#   CURL_CLONE_EXITSTATUS   -- exitstatus in clone task poll response (default: OK)
#   CURL_START_EXITSTATUS   -- exitstatus in start task poll response (default: OK)
#   CURL_VMID_FREE_CODE     -- HTTP code for status/current (default: 500, the real API's
#                              response for a free VMID; provision.sh no longer uses this
#                              path for the free check — see db-ueon)
#   CURL_VMID_403_UNTIL     -- vmid probes for ids <= this return 403 (pool ACL)
#   CURL_FILEWRITE_FAIL_N   -- first N agent/file-write calls return HTTP 500
#   CURL_AGENT_PING_FAIL    -- if "1", agent/ping returns 500 (agent not ready)
#   CURL_CLONE_FAIL_N       -- first N clone POSTs return 403 (collision), then succeed
# ---------------------------------------------------------------------------
cat >"$SCRATCH/bin/curl" <<'SH'
#!/usr/bin/env bash
# Record this invocation to the argv file.
{
    printf '%s\n' "$@"
    echo '---'
} >> "${CURL_ARGV_FILE:?CURL_ARGV_FILE not set}"

# Parse argv for method, URL, output file, and whether -w was requested.
method="GET"
url=""
output_file=""
want_http_code=0
prev=""
for arg in "$@"; do
    case "$prev" in
        -X) method="$arg" ;;
        -o) output_file="$arg" ;;
        -w) want_http_code=1 ;;
    esac
    case "$arg" in https://*) url="$arg" ;; esac
    prev="$arg"
done

path="${url#https://localhost:8006/api2/json}"

# Generate response body and HTTP code based on path and method.
http_code=200
body=""

case "$path" in
    /cluster/nextid | /cluster/nextid[?]*)
        # With no vmid param: return the next free id (200).
        # With ?vmid=<n>: validate that id. If CURL_VMID_OCCUPIED matches, return
        # HTTP 500 "already used" — mirroring the real Proxmox API's response when
        # the VMID is taken. (db-ueon: assert_vmid_free was rewritten to use this
        # endpoint instead of status/current, which the real API answers with 500
        # for free VMIDs, not 404.)
        _nextid_req_vmid=""
        case "$path" in
            *[?]vmid=*) _nextid_req_vmid="$(printf '%s' "${path#*[?]vmid=}" | sed 's/&.*//')" ;;
        esac
        if [ -n "${_nextid_req_vmid:-}" ] \
           && [ -n "${CURL_VMID_OCCUPIED:-}" ] \
           && [ "$_nextid_req_vmid" = "${CURL_VMID_OCCUPIED}" ]; then
            http_code=500
            body="{\"errors\":{\"vmid\":\"vmid ${_nextid_req_vmid} already used\"}}"
        else
            body='{"data":200}'
        fi
        ;;
    /nodes/*/qemu/*/config)
        case "$method" in
            GET)
                # A pool-scoped token gets 403, not 404, for a VM outside its
                # pool. CURL_VMID_403_UNTIL models a host where the low ids are
                # occupied by VMs this token cannot see.
                _probe_vmid="${path#/nodes/}"; _probe_vmid="${_probe_vmid#*/qemu/}"; _probe_vmid="${_probe_vmid%%/*}"
                if [ -n "${CURL_VMID_403_UNTIL:-}" ] \
                   && [ "$_probe_vmid" -le "${CURL_VMID_403_UNTIL}" ] 2>/dev/null; then
                    http_code=403
                    body='{"errors":{"vmid":"Permission check failed"}}'
                else
                    http_code="${CURL_VMID_FREE_CODE:-404}"
                    body='{"errors":{"vmid":"VM not found"}}'
                fi
                ;;
            POST|PUT)
                body='{"data":null}'
                ;;
            *)
                http_code=405
                body='{"errors":{"method":"not allowed"}}'
                ;;
        esac
        ;;
    /nodes/*/qemu/*/clone)
        if [ -n "${CURL_CLONE_403_VMID:-}" ]; then
            http_code=403
            body="{\"errors\":{\"authorization\":\"Permission check failed (/vms/${CURL_CLONE_403_VMID}, VM.Clone)\"}}"
        elif [ -n "${CURL_CLONE_FAIL_N:-}" ]; then
            _cf_state="${TMPDIR:-/tmp}/clone-fail-count"
            _cf_n=$(cat "$_cf_state" 2>/dev/null || echo 0)
            _cf_n=$(( _cf_n + 1 ))
            printf '%s' "$_cf_n" > "$_cf_state"
            if [ "$_cf_n" -le "${CURL_CLONE_FAIL_N}" ]; then
                http_code=403
                body='{"errors":{"authorization":"Permission check failed (/vms/200, VM.Clone)"}}'
            else
                body='{"data":"UPID:pve:00001:00001:00000066:qmclone:101:root@pam:"}'
            fi
        else
            body='{"data":"UPID:pve:00001:00001:00000066:qmclone:101:root@pam:"}'
        fi
        ;;
    /nodes/*/tasks/*qmclone*/status)
        body="{\"data\":{\"status\":\"stopped\",\"exitstatus\":\"${CURL_CLONE_EXITSTATUS:-OK}\"}}"
        ;;
    /nodes/*/tasks/*/status)
        # Catch-all for task polls (covers start and config tasks).
        body="{\"data\":{\"status\":\"stopped\",\"exitstatus\":\"${CURL_START_EXITSTATUS:-OK}\"}}"
        ;;
    /nodes/*/qemu/*/status/stop)
        body='{"data":"UPID:pve:00003:00003:00000066:qmstop:200:root@pam:"}'
        ;;
    /nodes/*/qemu/*[?]purge=1*)
        body='{"data":"UPID:pve:00004:00004:00000066:qmdestroy:200:root@pam:"}'
        ;;
    /nodes/*/qemu/*/status/start)
        body='{"data":"UPID:pve:00002:00002:00000066:qmstart:200:root@pam:"}'
        ;;
    /nodes/*/qemu/*/status/current)
        # The real Proxmox API returns HTTP 500 with "Configuration file '...'
        # does not exist" for a VMID with no VM, not 404. db-ueon fixed
        # assert_vmid_free to use /cluster/nextid?vmid=<n> instead, so
        # provision.sh no longer calls this path for the free check.
        # CURL_VMID_FREE_CODE overrides the default. CURL_VMID_OCCUPIED still
        # makes the matched id return 200 for tests that exercise this path.
        _cur_vmid="${path#/nodes/}"; _cur_vmid="${_cur_vmid#*/qemu/}"; _cur_vmid="${_cur_vmid%%/*}"
        if [ -n "${CURL_VMID_OCCUPIED:-}" ] && [ "$_cur_vmid" = "${CURL_VMID_OCCUPIED}" ]; then
            http_code=200
            body='{"data":{"status":"stopped","vmid":'"$_cur_vmid"'}}'
        else
            http_code="${CURL_VMID_FREE_CODE:-500}"
            body='{"errors":{"vmid":"does not exist"}}'
        fi
        ;;
    /nodes/*/qemu/*/agent/ping)
        # CURL_AGENT_PING_FAIL_CLONES=N: the agent never answers on the first N
        # clones (counted from the argv log) and answers on the next.
        _ping_clones=$(grep -c '/clone$' "$CURL_ARGV_FILE" 2>/dev/null || true)
        if [ "${CURL_AGENT_PING_FAIL:-0}" = "1" ] \
           || { [ -n "${CURL_AGENT_PING_FAIL_CLONES:-}" ] && [ "${_ping_clones:-0}" -le "${CURL_AGENT_PING_FAIL_CLONES}" ]; }; then
            http_code=500
            body='{"errors":{"exc":"qemu guest agent is not running"}}'
        else
            body='{"data":null}'
        fi
        ;;
    /nodes/*/qemu/*/agent/file-write)
        # Guest-agent calls intermittently 500 for the first seconds after the
        # agent starts answering ping. CURL_FILEWRITE_FAIL_N models that.
        if [ -n "${CURL_FILEWRITE_FAIL_N:-}" ]; then
            _fw_state="${TMPDIR:-/tmp}/fw-count"
            _fw_n=$(cat "$_fw_state" 2>/dev/null || echo 0)
            _fw_n=$(( _fw_n + 1 ))
            printf '%s' "$_fw_n" > "$_fw_state"
            if [ "$_fw_n" -le "${CURL_FILEWRITE_FAIL_N}" ]; then
                http_code=500
                body='{"errors":{"exc":"QEMU guest agent is not available"}}'
            else
                body='{"data":null}'
            fi
        else
            body='{"data":null}'
        fi
        ;;
    /nodes/*/qemu/*/agent/exec-status*)
        body="{\"data\":{\"exited\":1,\"exitcode\":${CURL_EXEC_CHECK_RC:-0},\"out-data\":\"\",\"err-data\":\"\"}}"
        ;;
    /nodes/*/qemu/*/agent/exec)
        body='{"data":{"pid":1234}}'
        ;;
    # Node-level reads for the capacity wait. LAST on purpose: a case glob's
    # * spans /, so /nodes/*/status also matches /nodes/<node>/tasks/<upid>/status
    # and would hand poll_task a memory blob instead of an exitstatus. Every
    # specific pattern above must get first refusal.
    #   CURL_NODE_CODE          -- HTTP code for both (default 200; 403 models a
    #                              pool-scoped token that cannot see the node)
    #   CURL_NODE_TOTAL_MIB     -- node RAM in MiB (default 131072)
    #   CURL_NODE_ALLOC_MIB     -- summed maxmem of running VMs in MiB (default 0)
    #   CURL_TEMPLATE_MIB       -- the template's maxmem in MiB (default 8192)
    #   CURL_NODE_CPUS          -- node physical CPU thread count (default 32)
    #   CURL_NODE_ALLOC_CPUS    -- summed cpus of running VMs (default 0)
    #   CURL_TEMPLATE_CPUS      -- the template's cpus (default 8)
    #   CURL_CPU_TIGHT_POLLS    -- if set to N, the first N /qemu list calls
    #                              return CURL_CPU_TIGHT_ALLOC_CPUS (default 120)
    #                              for the running VM's cpus, then revert to
    #                              CURL_NODE_ALLOC_CPUS. Models a concurrent VM
    #                              finishing and freeing cores mid-wait.
    #   CURL_REPO_RUNNER_COUNT  -- if set to N, inject N extra gh-runner-* VMs
    #                              tagged with CURL_NODE_REPO_TAG in the /qemu
    #                              list. Models runners from the same repo that
    #                              are already running.
    #   CURL_NODE_REPO_TAG      -- tag string to set on the injected repo VMs.
    #   CURL_REPO_TIGHT_POLLS   -- if set to N, the first N /qemu list calls
    #                              inject CURL_REPO_RUNNER_COUNT repo VMs; after
    #                              N calls they are omitted. Models a repo runner
    #                              finishing and freeing its slot mid-wait.
    /nodes/*/status)
        http_code="${CURL_NODE_CODE:-200}"
        body="{\"data\":{\"memory\":{\"total\":$(( ${CURL_NODE_TOTAL_MIB:-131072} * 1048576 ))},\"cpuinfo\":{\"cpus\":${CURL_NODE_CPUS:-32}}}}"
        ;;
    /nodes/*/qemu)
        http_code="${CURL_NODE_CODE:-200}"
        _eff_alloc_cpus="${CURL_NODE_ALLOC_CPUS:-0}"
        if [ -n "${CURL_CPU_TIGHT_POLLS:-}" ]; then
            _qemu_list_state="${TMPDIR:-/tmp}/qemu-list-count"
            _qcnt=$(cat "$_qemu_list_state" 2>/dev/null || echo 0)
            _qcnt=$(( _qcnt + 1 ))
            printf '%s' "$_qcnt" > "$_qemu_list_state"
            if [ "$_qcnt" -le "${CURL_CPU_TIGHT_POLLS}" ]; then
                _eff_alloc_cpus="${CURL_CPU_TIGHT_ALLOC_CPUS:-120}"
            fi
        fi
        # Inject gh-runner-* VMs for per-repo count testing.
        _eff_repo_count="${CURL_REPO_RUNNER_COUNT:-0}"
        if [ -n "${CURL_REPO_TIGHT_POLLS:-}" ] && [ "${_eff_repo_count:-0}" -gt 0 ]; then
            _repo_tight_state="${TMPDIR:-/tmp}/repo-tight-count"
            _rtcnt=$(cat "$_repo_tight_state" 2>/dev/null || echo 0)
            _rtcnt=$(( _rtcnt + 1 ))
            printf '%s' "$_rtcnt" > "$_repo_tight_state"
            if [ "$_rtcnt" -gt "${CURL_REPO_TIGHT_POLLS}" ]; then
                _eff_repo_count=0
            fi
        fi
        _repo_runners_json=""
        if [ "${_eff_repo_count:-0}" -gt 0 ] && [ -n "${CURL_NODE_REPO_TAG:-}" ]; then
            for _rn in $(seq 1 "${_eff_repo_count}"); do
                _rvm=$((1000 + _rn))
                _repo_runners_json="${_repo_runners_json},{\"vmid\":${_rvm},\"name\":\"gh-runner-${_rvm}\",\"status\":\"running\",\"maxmem\":$(( ${CURL_TEMPLATE_MIB:-8192} * 1048576 )),\"cpus\":${CURL_TEMPLATE_CPUS:-8},\"tags\":\"${CURL_NODE_REPO_TAG}\"}"
            done
        fi
        # CURL_NAMED_VMS="vmid:name:mib,..." -- extra running named VMs.
        for _nv in $(printf '%s' "${CURL_NAMED_VMS:-}" | tr ',' ' '); do
            IFS=: read -r _nvid _nname _nmib <<<"$_nv"
            _repo_runners_json="${_repo_runners_json},{\"vmid\":${_nvid},\"name\":\"${_nname}\",\"status\":\"running\",\"maxmem\":$(( _nmib * 1048576 )),\"cpus\":1}"
        done
        _round_json=""
        [ -z "${CURL_ROUND_VM:-}" ] || _round_json=",{\"vmid\":${CURL_ROUND_VM},\"name\":\"round-vm\",\"status\":\"running\",\"maxmem\":1048576,\"cpus\":1,\"tags\":\"round-vm\"}"
        body="{\"data\":[{\"vmid\":900,\"status\":\"running\",\"maxmem\":$(( $( [ -n "${CURL_ALLOC_FILE:-}" ] && [ -s "$CURL_ALLOC_FILE" ] && cat "$CURL_ALLOC_FILE" || echo "${CURL_NODE_ALLOC_MIB:-0}" ) * 1048576 )),\"cpus\":${_eff_alloc_cpus}}${_repo_runners_json}${_round_json},{\"vmid\":${TEMPLATE_VMID:-101},\"status\":\"stopped\",\"maxmem\":$(( ${CURL_TEMPLATE_MIB:-8192} * 1048576 )),\"cpus\":${CURL_TEMPLATE_CPUS:-8}}]}"
        ;;
    *)
        printf 'curl stub: unhandled path: %s\n' "$path" >&2
        exit 1
        ;;
esac

# Write body to -o target (or stdout if no -o).
if [ -n "$output_file" ]; then
    printf '%s' "$body" > "$output_file"
else
    printf '%s' "$body"
fi

# Print HTTP code if -w was supplied.
if [ "$want_http_code" -eq 1 ]; then
    printf '%s' "$http_code"
fi
SH
chmod +x "$SCRATCH/bin/curl"

# ---------------------------------------------------------------------------
# Helper: run provision.sh with the given args, capturing stdout and rc.
# Stderr is discarded to keep test output clean.
# ---------------------------------------------------------------------------
run_provision() {
    local out rc
    out=$(bash "$PROVISION" "$@" 2>/dev/null) && rc=0 || rc=$?
    printf '%s\n' "$out"
    return "$rc"
}

# ---------------------------------------------------------------------------
# Test 1 -- clone POST must carry pool=ephemeral-ci
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE"
# REPO_SLUG is set for this case only, so the tag assertions below have a tag to
# find. provision.sh derives REPO_TAG="repo-owner-repo" from it; every later test
# in this file runs without it, as before.
REPO_SLUG="owner/repo" run_provision valid-label test-token https://github.com/owner/repo >/dev/null

if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-1: clone POST carries pool=ephemeral-ci"
else
    ko "test-1: pool=ephemeral-ci not found in curl argv"
fi

# Prove the check is grounded: the clone URL must also be present.
if grep -q '/clone' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-1: clone endpoint URL recorded in curl argv"
else
    ko "test-1: clone URL missing from curl argv (stub may not have been called)"
fi

# PER-CALL, NOT PER-FILE. The stub appends every invocation to one file with a
# "---" terminator, so a bare grep over the whole file cannot tell the clone POST
# from the config PUT that legitimately carries the tag. This reads one record at
# a time and asks each question of the call it belongs to.
_argv_record_has() {   # _argv_record_has <url-substr> <exact-arg>  -> 0 if found together
    awk -v u="$1" -v a="$2" '
        /^---$/ { if (hasu && hasa) { found = 1 }; hasu = 0; hasa = 0; next }
        index($0, u) { hasu = 1 }
        $0 == a      { hasa = 1 }
        END { exit(found ? 0 : 1) }' "$CURL_ARGV_FILE" 2>/dev/null
}
_argv_record_any() {   # _argv_record_any <url-substr> -> 0 if any record hits that url
    awk -v u="$1" 'index($0, u) { found = 1 } END { exit(found ? 0 : 1) }' \
        "$CURL_ARGV_FILE" 2>/dev/null
}
_argv_clone_has_tags() {
    awk '
        /^---$/ { if (isclone && hastag) { found = 1 }; isclone = 0; hastag = 0; next }
        index($0, "/clone") { isclone = 1 }
        /^tags=/            { hastag = 1 }
        END { exit(found ? 0 : 1) }' "$CURL_ARGV_FILE" 2>/dev/null
}

# THE CLONE POST MUST NOT CARRY tags. Proxmox 9.2.2's clone endpoint has no such
# property and answers HTTP 400 for the whole request; because the clone is also
# the VMID collision check, every retry fails identically and provisioning stops
# dead. On 2026-09-23 that took CI down on every consumer pinned to @v1.
if _argv_clone_has_tags; then
    ko "test-1: clone POST carries a tags parameter — Proxmox rejects the whole request"
else
    ok "test-1: clone POST carries no tags parameter"
fi

# AND THE TAG MUST STILL BE SET, on the config, or the per-repo cap undercounts
# every runner. Asserting only the absence above would pass just as well if the
# tag had been dropped entirely (law-absence-needs-a-positive-control).
if _argv_record_has "/config" "tags=repo-owner-repo"; then
    ok "test-1: the repo tag is set on the VM config instead"
else
    ko "test-1: no config call carrying the repo tag — the per-repo cap will undercount"
fi

# ---------------------------------------------------------------------------
# Test 2 -- clone task exitstatus != OK -> fail; vmid= and vmtoken= still emitted
#
# The clone POST succeeded (UPID obtained), so the VM exists with the token in
# its description. Teardown must be able to clean it up even though provision
# failed. Both outputs must appear and the script must exit non-zero.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE"
export CURL_CLONE_EXITSTATUS=FAILED
OUT=$(bash "$PROVISION" valid-label test-token https://github.com/owner/repo 2>/dev/null) && rc2=0 || rc2=$?
unset CURL_CLONE_EXITSTATUS

if [ "$rc2" -ne 0 ]; then
    ok "test-2: provision.sh exits non-zero when clone task fails"
else
    ko "test-2: provision.sh should exit non-zero on clone task failure"
fi

# vmid= must appear: the clone POST succeeded so the VM exists and teardown
# must be able to identify and destroy it.
if grep -qE '^vmid=[0-9]+$' <<<"$OUT"; then
    ok "test-2: vmid= present on stdout despite clone task failure"
else
    ko "test-2: vmid= missing from stdout when clone task fails — caller cannot clean up"
fi

# vmtoken= must also appear for the same reason.
if grep -qE '^vmtoken=[a-f0-9]+$' <<<"$OUT"; then
    ok "test-2: vmtoken= present on stdout despite clone task failure"
else
    ko "test-2: vmtoken= missing from stdout when clone task fails — caller cannot clean up"
fi

# The start endpoint must NOT have been called.
if grep -q '/status/start' "$CURL_ARGV_FILE" 2>/dev/null; then
    ko "test-2: start was called despite clone task failure"
else
    ok "test-2: start not called after clone task failure"
fi

# ---------------------------------------------------------------------------
# Test 3 -- registration token must not appear in any curl argv
# ---------------------------------------------------------------------------
SECRET_TOKEN="SUPERSECRETTOKEN99"
rm -f "$CURL_ARGV_FILE"
run_provision valid-label "$SECRET_TOKEN" https://github.com/owner/repo >/dev/null

if grep -qF "$SECRET_TOKEN" "$CURL_ARGV_FILE" 2>/dev/null; then
    ko "test-3: registration token found in curl argv"
else
    ok "test-3: registration token not present in any curl argv"
fi

# Prove the stub recorded something (so the absence above is meaningful).
if [ -s "$CURL_ARGV_FILE" ]; then
    ok "test-3: curl argv file is non-empty (stub was called)"
else
    ko "test-3: curl argv file is empty -- stub may not have been invoked"
fi

# ---------------------------------------------------------------------------
# Test 4 -- failure after the clone -> non-zero exit AND vmid= on stdout
#
# The VMID must reach the caller even though provision.sh failed, because the
# teardown job is the only thing that can destroy the VM that was created. That
# is the whole point of the output contract at the top of provision.sh.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE"
export CURL_START_EXITSTATUS=FAILED
OUT4=$(bash "$PROVISION" valid-label test-token https://github.com/owner/repo 2>/dev/null) && rc4=0 || rc4=$?
unset CURL_START_EXITSTATUS

if [ "$rc4" -ne 0 ]; then
    ok "test-4: provision.sh exits non-zero when start task fails"
else
    ko "test-4: provision.sh should exit non-zero on start task failure"
fi

if grep -qE '^vmid=[0-9]+$' <<<"$OUT4"; then
    ok "test-4: vmid=<n> present on stdout despite start failure"
else
    ko "test-4: vmid=<n> missing from stdout on start failure (got: '$OUT4')"
fi

# No ledger assertion: provision.sh deliberately writes no ledger file. A file
# on this runner's disk cannot be read by the teardown job, which runs on a
# different ephemeral runner (db-ulfv). Ownership is established from the
# hypervisor instead — name, pool membership and the template flag.
if grep -q '/clone' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-4: the VM really was created before the failure"
else
    ko "test-4: no clone call recorded — the failure happened too early to test"
fi

# ---------------------------------------------------------------------------
# Test 5 -- PVE_TOKEN_SECRET unset -> fails before calling curl
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE"
(
    unset PVE_TOKEN_SECRET
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo >/dev/null 2>/dev/null
) && rc5=0 || rc5=$?

if [ "$rc5" -ne 0 ]; then
    ok "test-5: provision.sh exits non-zero when PVE_TOKEN_SECRET is unset"
else
    ko "test-5: provision.sh should fail when PVE_TOKEN_SECRET is unset"
fi

if [ -f "$CURL_ARGV_FILE" ] && [ -s "$CURL_ARGV_FILE" ]; then
    ko "test-5: curl was called despite unset credentials"
else
    ok "test-5: curl not called when credentials are missing"
fi

# ---------------------------------------------------------------------------
# Test 6 -- agent/file-write must target /run/gh-runner-init
#
# provision.sh delivers the runner credentials by writing /run/gh-runner-init
# inside the guest via the qemu guest agent. Verify that the file-write call
# is made to the correct path.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE"
run_provision valid-label test-token https://github.com/owner/repo >/dev/null

if grep -qF '/agent/file-write' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-6: agent/file-write endpoint called"
else
    ko "test-6: agent/file-write not found in curl argv (delivery did not happen)"
fi

# Prove the check is grounded: the target path must also be present in args.
if grep -qF 'file=/run/gh-runner-init' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-6: file=/run/gh-runner-init passed to file-write"
else
    ko "test-6: file=/run/gh-runner-init not found in curl argv (wrong target path)"
fi

# ---------------------------------------------------------------------------
# Test 7 -- guest agent must be polled before file-write
#
# provision.sh waits for /agent/ping to succeed before calling file-write.
# Verify that agent/ping appears in the curl argv, proving the wait happened.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE"
run_provision valid-label test-token https://github.com/owner/repo >/dev/null

if grep -qF '/agent/ping' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-7: agent/ping called to wait for guest agent"
else
    ko "test-7: agent/ping not found in curl argv (agent wait was skipped)"
fi

# Prove the check is grounded: file-write must have followed ping.
if grep -qF '/agent/file-write' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-7: agent/file-write followed the ping (stub was live)"
else
    ko "test-7: agent/file-write missing (stub may not have been called at all)"
fi

# ---------------------------------------------------------------------------
# Test 8 -- agent timeout causes non-zero exit
#
# If the guest agent never responds within AGENT_TIMEOUT seconds,
# provision.sh must exit non-zero without calling file-write.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE"
export CURL_AGENT_PING_FAIL=1
OUT8=$(bash "$PROVISION" valid-label test-token https://github.com/owner/repo 2>/dev/null) && rc8=0 || rc8=$?
unset CURL_AGENT_PING_FAIL

if [ "$rc8" -ne 0 ]; then
    ok "test-8: provision.sh exits non-zero when agent does not become ready"
else
    ko "test-8: provision.sh should exit non-zero when agent times out"
fi

if ! grep -qF '/agent/file-write' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-8: file-write not called when agent ping times out"
else
    ko "test-8: file-write was called despite agent ping failure"
fi

# ---------------------------------------------------------------------------
# Test 9 -- PVE_API_HOST is honoured
#
# provision.sh no longer runs on the hypervisor. It runs in a GitHub-hosted job
# that reaches the host over the tailnet, so a hardcoded https://localhost:8006
# meant it could not provision anything at all from where it now runs. This
# asserts the configured host reaches curl, and that loopback does not.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE"
PVE_API_HOST=hv.example.test PVE_API_PORT=9999     bash "$PROVISION" valid-label test-token https://github.com/owner/repo     >/dev/null 2>&1 || true

if grep -qF 'hv.example.test:9999' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-9: PVE_API_HOST/PVE_API_PORT reach the API URL"
else
    ko "test-9: configured API host absent from curl argv"
fi

if grep -qF 'localhost:8006' "$CURL_ARGV_FILE" 2>/dev/null; then
    ko "test-9: loopback still hardcoded somewhere in the API path"
else
    ok "test-9: no hardcoded loopback in the API path"
fi

# ---------------------------------------------------------------------------
# Test 10 -- the guest script is delivered, made runnable, and lands BEFORE
#            the token
#
# start-runner.sh ships from this repository on every run rather than being
# baked into the VM template, so changing it never requires resealing the
# template. Ordering is load-bearing: the guest's ephemeral-runner.path unit
# fires the moment /run/gh-runner-init appears, so the script must already be
# in place and executable when it does.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE"
run_provision valid-label test-token https://github.com/owner/repo >/dev/null

if grep -qF 'file=/home/runner/start-runner.sh' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-10: guest start-runner.sh delivered"
else
    ko "test-10: guest start-runner.sh was never written"
fi

if grep -qF 'command=/bin/chmod' "$CURL_ARGV_FILE" 2>/dev/null \
   && grep -qF 'command=/bin/chown' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-10: guest script chowned and made executable"
else
    ko "test-10: guest script left root-owned or non-executable"
fi

# Ordering, by line number in the recorded argv.
_script_at=$(grep -nF 'file=/home/runner/start-runner.sh' "$CURL_ARGV_FILE" | head -1 | cut -d: -f1)
_token_at=$(grep -nF 'file=/run/gh-runner-init' "$CURL_ARGV_FILE" | head -1 | cut -d: -f1)
if [ -n "$_script_at" ] && [ -n "$_token_at" ] && [ "$_script_at" -lt "$_token_at" ]; then
    ok "test-10: script written before the token (path unit cannot fire early)"
else
    ko "test-10: token written before the script — the path unit can fire with no script present"
fi

if grep -qF 'RUNNER_GROUP' "$CURL_ARGV_FILE" 2>/dev/null \
   || grep -q 'content@' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-10: token payload delivered via a file, not inline argv"
else
    ko "test-10: token payload not delivered through content@FILE"
fi

# ---------------------------------------------------------------------------
# Test 11 -- a pool-scoped token cannot probe an id, so provisioning must not
#            depend on being able to
#
# Proxmox evaluates path permission BEFORE existence, so a token scoped to
# /pool/ephemeral-ci receives 403 for every id outside that pool — including
# ids where no VM exists. Free and occupied are indistinguishable, which is why
# there is no pre-clone probe: it rejected every candidate in turn and then
# gave up. /cluster/nextid is authoritative instead, and the clone itself is
# the collision check.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE"
CURL_VMID_403_UNTIL=99999 run_provision valid-label test-token https://github.com/DeckDumpster >/dev/null 2>&1 || true

if grep -qF '/clone' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-11: provisioning proceeds when every id probe would 403"
else
    ko "test-11: never reached the clone — provisioning still depends on probing an id"
fi

if grep -qF '/cluster/nextid' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-11: the id came from /cluster/nextid"
else
    ko "test-11: /cluster/nextid was not consulted"
fi

_probe_count=$(grep -cF '/config' "$CURL_ARGV_FILE" 2>/dev/null || true)
if [ "${_probe_count:-0}" -eq 0 ]; then
    ok "test-11: no pre-clone config probe is attempted"
else
    ko "test-11: still probing /config before cloning ($_probe_count call(s))"
fi

# ---------------------------------------------------------------------------
# Test 12 -- the token file appears atomically
#
# ephemeral-runner.path triggers on PathExists, which fires when the path comes
# into being rather than when writing to it finishes. Writing straight to the
# watched path let the guest source a partial file: RUNNER_LABEL was unset, the
# service failed, the path unit retriggered, and systemd rate-limited it after
# five failures in one second. So the payload goes to a path nothing watches
# and is renamed into place.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE"
run_provision valid-label test-token https://github.com/DeckDumpster >/dev/null

if grep -qF 'file=/run/gh-runner-init.partial' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-12: payload written to an unwatched path"
else
    ko "test-12: payload written straight to the watched path (race)"
fi

_part_at=$(grep -nF 'file=/run/gh-runner-init.partial' "$CURL_ARGV_FILE" | head -1 | cut -d: -f1)
_mv_at=$(grep -nF 'command=/bin/mv' "$CURL_ARGV_FILE" | head -1 | cut -d: -f1)
if [ -n "$_part_at" ] && [ -n "$_mv_at" ] && [ "$_part_at" -lt "$_mv_at" ]; then
    ok "test-12: renamed into place after the write completed"
else
    ko "test-12: rename did not follow the write"
fi

# ---------------------------------------------------------------------------
# Test 13 -- a transient guest-agent 500 is retried, not fatal
#
# agent/file-write returned HTTP 500 on one run and succeeded on the next with
# identical inputs: the agent channel answers ping before every command is
# serviceable, and the API surfaces that as 500 rather than anything retryable.
# One such response failed an entire provision.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE" "${TMPDIR:-/tmp}/fw-count"
CURL_FILEWRITE_FAIL_N=2 run_provision valid-label test-token https://github.com/DeckDumpster >/dev/null 2>&1
_rc13=$?
rm -f "${TMPDIR:-/tmp}/fw-count"

if [ "$_rc13" -eq 0 ]; then
    ok "test-13: provision survives transient agent 500s"
else
    ko "test-13: a transient agent 500 still fails the provision (rc=$_rc13)"
fi

if grep -qF 'file=/run/gh-runner-init.partial' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-13: reached the token delivery after the retries"
else
    ko "test-13: never reached token delivery"
fi

# ---------------------------------------------------------------------------
# Test 14 -- the delivered guest script must be pure ASCII
#
# Proxmox's agent/file-write dies on any byte above 0x7F:
#   Wide character in subroutine entry at /usr/share/perl5/PVE/API2/Qemu/Agent.pm
# returned as HTTP 500 with no mention of encoding. A single em dash in a
# comment broke every provision, and the message named the hypervisor's Perl
# rather than the file responsible.
# ---------------------------------------------------------------------------
if LC_ALL=C grep -qP '[^\x00-\x7F]' "$SCRIPT_DIR/guest/start-runner.sh" 2>/dev/null; then
    ko "test-14: guest/start-runner.sh contains non-ASCII bytes"
    LC_ALL=C grep -nP '[^\x00-\x7F]' "$SCRIPT_DIR/guest/start-runner.sh" >&2
else
    ok "test-14: guest/start-runner.sh is pure ASCII"
fi

# And provision.sh must refuse rather than let the hypervisor report it.
_ascii_probe="$SCRATCH/ascii-probe.sh"
cp "$SCRIPT_DIR/guest/start-runner.sh" "$_ascii_probe"
printf '# em dash \xe2\x80\x94 here\n' >> "$_ascii_probe"
if LC_ALL=C grep -qP '[^\x00-\x7F]' "$_ascii_probe"; then
    ok "test-14: the probe itself is detectable (positive control)"
else
    ko "test-14: probe file has no non-ASCII — the check proves nothing"
fi
rm -f "$_ascii_probe"

# ---------------------------------------------------------------------------
# Test 15 -- the capacity wait: it gates on ALLOCATION, it waits rather than
# failing, and a permission gap never blocks a run.
#
# Node 131072 MiB, reserve 8192 (the default), template 16384. So with the
# other guests allocating 65536 the node has 57344 free and a runner needing
# 32768 (itself plus one slack, set explicitly: the default slack is 0) starts; the arithmetic is stated here rather
# than computed so a change to the formula shows up as a failing test.
# ---------------------------------------------------------------------------
export CURL_NODE_TOTAL_MIB=131072
export CURL_TEMPLATE_MIB=16384
export CAPACITY_POLL=1
export CAPACITY_TIMEOUT=3

# (a) room -- provisioning reaches the clone
rm -f "$CURL_ARGV_FILE"
CURL_NODE_ALLOC_MIB=65536 CAPACITY_SLACK_RUNNERS=1 run_provision valid-label test-token https://github.com/owner/repo >/dev/null
if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-15: with room on the node, the clone goes ahead"
else
    ko "test-15: the capacity wait blocked a clone that fits"
fi

# (b) no room -- it waits, then fails WITHOUT cloning. A capacity control that
# clones anyway is decoration.
rm -f "$CURL_ARGV_FILE"
_cap_err="$SCRATCH/cap-err"
CURL_NAMED_VMS="111:warm-round-a:24576,112:warm-round-b:24576" CURL_NODE_ALLOC_MIB=120000 bash "$PROVISION" valid-label test-token \
    https://github.com/owner/repo >/dev/null 2>"$_cap_err" && _cap_rc=0 || _cap_rc=$?
if [ "$_cap_rc" -ne 0 ]; then
    ok "test-15: a node with no room fails the provision"
else
    ko "test-15: provisioned onto a node with no room"
fi
if grep -qF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ko "test-15: cloned anyway — the wait did not gate the clone"
else
    ok "test-15: and NOTHING was cloned"
fi
# law-escalations-carry-their-evidence: the error has to carry the numbers, not
# point at the hypervisor. Whoever reads it is reading a job log, not a console.
if grep -q '::error::' "$_cap_err" && grep -q '131072' "$_cap_err" \
   && grep -q '120000' "$_cap_err"; then
    ok "test-15: the timeout names the node total and what is allocated"
else
    ko "test-15: timeout error does not carry the numbers it decided on"
fi

# The wait names what holds the node (sp-ucal1j): every running VM by vmid,
# name and maxmem, not just totals.
if grep -q 'running VMs holding the node' "$_cap_err" \
   && grep -q '111 warm-round-a 24576MiB' "$_cap_err" \
   && grep -q '112 warm-round-b 24576MiB' "$_cap_err"; then
    ok "test-15: the capacity wait lists the running VMs by vmid, name and maxmem"
else
    ko "test-15: capacity wait does not name its holders (err: $(cat "$_cap_err"))"
fi

# (c) the token cannot read the node -- REFUSE (law-a-control-that-cannot-check-must-refuse).
# warn-and-proceed was the original defect (sp-7zzni): a capacity control that disables
# itself on a permission gap is worse than none at all. One red job with an actionable
# message costs less than a hypervisor and an afternoon.
rm -f "$CURL_ARGV_FILE"
CURL_NODE_CODE=403 CURL_NODE_ALLOC_MIB=0 bash "$PROVISION" valid-label test-token \
    https://github.com/owner/repo >/dev/null 2>"$_cap_err" && _cap_rc=0 || _cap_rc=$?
if [ "$_cap_rc" -ne 0 ]; then
    ok "test-15: a missing node-read grant fails the provision"
else
    ko "test-15: a missing grant proceeded -- capacity cap silently disabled"
fi
if ! grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-15: and nothing was cloned without a capacity check"
else
    ko "test-15: cloned without a capacity check (law-a-control-that-cannot-check-must-refuse)"
fi
# law-alerts-must-be-actionable: name the failing call and HTTP status, not the
# privileges needed in general. 'GET /nodes/x/status -> 403' is actionable;
# 'needs Sys.Audit AND VM.Audit' is a restatement of the documentation and cannot
# discriminate between two calls where only one is unauthorised (sp-7zzni note).
if grep -q '403' "$_cap_err"; then
    ok "test-15: the error names the HTTP status from the failing call"
else
    ko "test-15: error does not name the HTTP status"
fi

# (d) the slack is load-bearing. Exactly one runner's worth free is NOT enough:
# two provisions can observe it at once and the API has no atomic reserve.
rm -f "$CURL_ARGV_FILE"
CURL_NODE_ALLOC_MIB=106496 CAPACITY_SLACK_RUNNERS=1 bash "$PROVISION" valid-label test-token \
    https://github.com/owner/repo >/dev/null 2>"$_cap_err" && _cap_rc=0 || _cap_rc=$?
if grep -qF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ko "test-15: room for exactly one runner was treated as room — no slack"
else
    ok "test-15: room for exactly one runner is not enough (slack held)"
fi
# The default is slack 0 (sp-hriycm): with NO input set, a runner clones when
# free memory is exactly one runner's worth (131072 - 8192 - 106496 = 16384).
rm -f "$CURL_ARGV_FILE"
( unset CAPACITY_SLACK_RUNNERS; CURL_NODE_ALLOC_MIB=106496 run_provision valid-label \
    test-token https://github.com/owner/repo >/dev/null )
if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-15: by default (no slack input) exactly one runner's worth free clones"
else
    ko "test-15: default slack still demands more than one runner's worth"
fi
# Positive control: the same node WITH the slack disabled does clone, so the
# case above proves the slack and not merely that the arithmetic is off.
rm -f "$CURL_ARGV_FILE"
CURL_NODE_ALLOC_MIB=106496 CAPACITY_SLACK_RUNNERS=0 run_provision valid-label \
    test-token https://github.com/owner/repo >/dev/null
if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-15: and CAPACITY_SLACK_RUNNERS=0 on the same node does clone"
else
    ko "test-15: slack=0 still refused — the refusal was not about slack"
fi

# (e) CAPACITY_UNCAPPED=1 is the explicit opt-out for a deliberately uncapped
# deployment. A missing privilege and a deliberate decision to run uncapped must
# not produce the same behaviour; a caller who wants no cap must say so.
rm -f "$CURL_ARGV_FILE"
CURL_NODE_CODE=403 CAPACITY_UNCAPPED=1 run_provision valid-label test-token \
    https://github.com/owner/repo >/dev/null
if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-15: CAPACITY_UNCAPPED=1 allows provisioning despite unreadable node"
else
    ko "test-15: CAPACITY_UNCAPPED=1 did not bypass the capacity check"
fi

unset CURL_NODE_TOTAL_MIB CURL_TEMPLATE_MIB CURL_NODE_ALLOC_MIB
unset CAPACITY_POLL CAPACITY_TIMEOUT

# ---------------------------------------------------------------------------
# Test 16 -- apt automation: drifted template is refused, not masked-and-warned
#
# provision.sh masks unattended-upgrades.service, apt-daily.timer, and
# apt-daily-upgrade.timer in the clone before delivering credentials. If the
# guest script returns 2 (units were enabled before masking), provision exits 1
# naming the template -- a warning that succeeds cannot surface a fault that
# appears 20 minutes later as a dpkg-lock failure. If it returns any other
# non-zero value (mask or verify failed), provision exits 1.
#
# The sp-vp0me version warned-and-proceeded on exit code 2. This case must now
# fail: law-a-control-that-cannot-check-must-refuse.
# ---------------------------------------------------------------------------

# (a) drifted template: guest script returns 2 (was enabled, now masked).
# provision must refuse with ::error:: and not deliver credentials.
rm -f "$CURL_ARGV_FILE"
export CURL_EXEC_CHECK_RC=2
_err16="$SCRATCH/err16"
bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>"$_err16" && _rc16=0 || _rc16=$?
unset CURL_EXEC_CHECK_RC

if [ "$_rc16" -ne 0 ]; then
    ok "test-16a: provision refuses a drifted template"
else
    ko "test-16a: provision proceeded despite drifted template (rc=$_rc16)"
fi

if ! grep -qF 'file=/run/gh-runner-init' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-16a: credentials not delivered when template is drifted"
else
    ko "test-16a: credentials delivered despite drifted template"
fi

if grep -q '::error::' "$_err16" 2>/dev/null; then
    ok "test-16a: ::error:: issued for drifted template"
else
    ko "test-16a: no ::error:: for drifted template (got: $(cat "$_err16"))"
fi

if grep -q '101' "$_err16" 2>/dev/null; then
    ok "test-16a: error names the template"
else
    ko "test-16a: error does not name the template (got: $(cat "$_err16"))"
fi

# (b) mask call fails: guest script returns 1. provision must exit non-zero
# and must not deliver credentials.
rm -f "$CURL_ARGV_FILE"
export CURL_EXEC_CHECK_RC=1
_err16b="$SCRATCH/err16b"
bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>"$_err16b" && _rc16b=0 || _rc16b=$?
unset CURL_EXEC_CHECK_RC

if [ "$_rc16b" -ne 0 ]; then
    ok "test-16b: provision exits non-zero when mask fails"
else
    ko "test-16b: provision succeeded despite mask failure"
fi

if grep -qF 'file=/run/gh-runner-init' "$CURL_ARGV_FILE" 2>/dev/null; then
    ko "test-16b: credentials delivered despite mask failure"
else
    ok "test-16b: credentials not delivered when mask fails"
fi

# ---------------------------------------------------------------------------
# Test 17 -- CPU is the binding constraint when memory has room
#
# The memory gate guards one dimension; the CPU gate guards another. A node
# with RAM to spare but no vCPU budget must block even though the memory check
# alone would pass. This was the actual failure mode on 2026-09-22: four PRs
# arrived together, each got a VM because the node had memory for all of them,
# and the jobs starved each other on cores.
#
# Arithmetic:
#   Node 131072 MiB / 32 CPUs; CPU_OVERCOMMIT_RATIO=4 -> budget 128 vCPUs
#   Template 16384 MiB / 8 vCPUs; CAPACITY_SLACK_RUNNERS=1
#   Running VMs allocate 8192 MiB / 116 vCPUs
#
#   Memory: free = 131072 - 8192 - 8192 = 114688 MiB, need = 32768 -> OK
#   CPU:    free = 128 - 116 - 0 = 12 vCPUs,          need = 16    -> blocked
# ---------------------------------------------------------------------------
export CURL_NODE_TOTAL_MIB=131072
export CURL_TEMPLATE_MIB=16384
export CURL_NODE_CPUS=32
export CURL_TEMPLATE_CPUS=8
export CPU_OVERCOMMIT_RATIO=4
export CAPACITY_POLL=1
export CAPACITY_TIMEOUT=3

rm -f "$CURL_ARGV_FILE"
_err17="$SCRATCH/err17"
CURL_NODE_ALLOC_MIB=8192 CURL_NODE_ALLOC_CPUS=116 CAPACITY_SLACK_RUNNERS=1 bash "$PROVISION" \
    valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>"$_err17" && _rc17=0 || _rc17=$?

if [ "$_rc17" -ne 0 ]; then
    ok "test-17: CPU-bound node blocks the provision"
else
    ko "test-17: provision proceeded despite insufficient vCPU budget"
fi

if ! grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-17: nothing cloned when CPU is the binding constraint"
else
    ko "test-17: a VM was cloned despite the CPU gate"
fi

if grep -q '::error::' "$_err17" && grep -q '116' "$_err17"; then
    ok "test-17: timeout error names the allocated CPU count"
else
    ko "test-17: timeout error does not carry the CPU numbers (got: $(cat "$_err17"))"
fi

# Positive control: the same node with enough CPU does proceed.
rm -f "$CURL_ARGV_FILE"
CURL_NODE_ALLOC_MIB=8192 CURL_NODE_ALLOC_CPUS=0 run_provision \
    valid-label test-token https://github.com/owner/repo >/dev/null
if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-17: same node with CPU free clones successfully"
else
    ko "test-17: positive control failed -- CPU gate blocked when it should pass"
fi

unset CURL_NODE_TOTAL_MIB CURL_TEMPLATE_MIB CURL_NODE_CPUS CURL_TEMPLATE_CPUS
unset CPU_OVERCOMMIT_RATIO CAPACITY_POLL CAPACITY_TIMEOUT

# ---------------------------------------------------------------------------
# Test 18 -- the CPU gate WAITS and proceeds when a VM goes away
#
# A capacity gate that only fails is useless: a queue that never advances is
# a queue. This test verifies the wait loop actually loops: after two polls
# that see the CPU budget exhausted, the third sees it clear and proceeds.
#
# CURL_CPU_TIGHT_POLLS=2 makes the stub return 120 allocated vCPUs for the
# first two /qemu list calls, then revert to CURL_NODE_ALLOC_CPUS=0.
# With budget 128 and template_cpus=8, need=16: 128-120=8 < 16 for two polls,
# then 128-0=128 >= 16 on the third.
# ---------------------------------------------------------------------------
export CURL_NODE_TOTAL_MIB=131072
export CURL_TEMPLATE_MIB=16384
export CURL_NODE_CPUS=32
export CURL_TEMPLATE_CPUS=8
export CURL_NODE_ALLOC_CPUS=0
export CPU_OVERCOMMIT_RATIO=4
export CAPACITY_POLL=1
export CAPACITY_TIMEOUT=15

rm -f "$CURL_ARGV_FILE" "${TMPDIR:-/tmp}/qemu-list-count"
CURL_CPU_TIGHT_POLLS=2 CURL_CPU_TIGHT_ALLOC_CPUS=120 CAPACITY_SLACK_RUNNERS=1 run_provision \
    valid-label test-token https://github.com/owner/repo >/dev/null
_rc18=$?
rm -f "${TMPDIR:-/tmp}/qemu-list-count"

if [ "$_rc18" -eq 0 ]; then
    ok "test-18: provision waits and proceeds when CPU clears mid-wait"
else
    ko "test-18: provision did not proceed after CPU budget freed (rc=$_rc18)"
fi

if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-18: a VM was cloned after the CPU wait resolved"
else
    ko "test-18: clone never happened after the CPU wait"
fi

unset CURL_NODE_TOTAL_MIB CURL_TEMPLATE_MIB CURL_NODE_CPUS CURL_TEMPLATE_CPUS
unset CURL_NODE_ALLOC_CPUS CPU_OVERCOMMIT_RATIO CAPACITY_POLL CAPACITY_TIMEOUT

# ---------------------------------------------------------------------------
# Test 19 -- CAPACITY_SLACK_RUNNERS still bounds overshoot for the CPU gate
#
# Two provision jobs can both observe a free vCPU slot at the same time; the
# API has no atomic reserve. CAPACITY_SLACK_RUNNERS demands room for this
# runner plus slack more, so both can clone without exhausting the budget.
#
# Arithmetic (CPU, slack=1):
#   budget 128, alloc 116, free 12 < need 16 -> blocked
#   budget 128, alloc 116, free 12 >= need 8 (slack=0) -> clones
# ---------------------------------------------------------------------------
export CURL_NODE_TOTAL_MIB=131072
export CURL_TEMPLATE_MIB=16384
export CURL_NODE_CPUS=32
export CURL_TEMPLATE_CPUS=8
export CPU_OVERCOMMIT_RATIO=4
export CAPACITY_POLL=1
export CAPACITY_TIMEOUT=3

rm -f "$CURL_ARGV_FILE"
CURL_NODE_ALLOC_CPUS=116 CAPACITY_SLACK_RUNNERS=1 bash "$PROVISION" valid-label test-token \
    https://github.com/owner/repo >/dev/null 2>/dev/null && _cap19=0 || _cap19=$?
if ! grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-19: room for exactly one vCPU slot is not enough (CPU slack held)"
else
    ko "test-19: room for exactly one vCPU slot was treated as enough -- no slack"
fi

# Positive control: slack=0 on the same node does clone.
rm -f "$CURL_ARGV_FILE"
CURL_NODE_ALLOC_CPUS=116 CAPACITY_SLACK_RUNNERS=0 run_provision \
    valid-label test-token https://github.com/owner/repo >/dev/null
if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-19: CAPACITY_SLACK_RUNNERS=0 on the same CPU budget does clone"
else
    ko "test-19: slack=0 still refused -- the refusal was not about CPU slack"
fi

unset CURL_NODE_TOTAL_MIB CURL_TEMPLATE_MIB CURL_NODE_CPUS CURL_TEMPLATE_CPUS
unset CPU_OVERCOMMIT_RATIO CAPACITY_POLL CAPACITY_TIMEOUT

# ---------------------------------------------------------------------------
# Test 20 -- vmtoken= appears on stdout alongside vmid= (db-ogjn)
#
# provision.sh stamps a random hex token into the VM description and emits it
# on stdout so callers can pass it to teardown.sh. Both lines must appear in
# a single successful provision run.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE"
OUT20=$(run_provision valid-label test-token https://github.com/owner/repo 2>/dev/null)
_rc20=$?

if [ "$_rc20" -eq 0 ]; then
    ok "test-20: provision exits 0 (sanity)"
else
    ko "test-20: provision exited non-zero ($_rc20) — cannot check vmtoken"
fi

if grep -qE '^vmtoken=[a-f0-9]{32}$' <<<"$OUT20"; then
    ok "test-20: vmtoken=<32 hex chars> appears on stdout"
else
    ko "test-20: vmtoken= line missing or not 32 hex chars (got: $(printf '%s\n' "$OUT20" | grep vmtoken || echo '<nothing>'))"
fi

if grep -qE '^vmid=[0-9]+$' <<<"$OUT20"; then
    ok "test-20: vmid= still present on stdout alongside vmtoken"
else
    ko "test-20: vmid= missing from stdout"
fi

# ---------------------------------------------------------------------------
# Test 21 -- the token in the description matches what is on stdout (db-ogjn)
#
# The clone POST carries description=runner=<label> vmtoken=<token>.  The token
# in that description must be the same value emitted on stdout, otherwise a
# caller that captures the stdout token cannot verify it against the VM.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE"
OUT21=$(run_provision valid-label test-token https://github.com/owner/repo 2>/dev/null)

_stdout_token=$(printf '%s\n' "$OUT21" | grep -oE 'vmtoken=[a-f0-9]+' | cut -d= -f2 || true)
_desc_token=$(grep -oE 'vmtoken=[a-f0-9]+' "$CURL_ARGV_FILE" 2>/dev/null | head -1 | cut -d= -f2 || true)

if [ -n "$_stdout_token" ] && [ -n "$_desc_token" ] && [ "$_stdout_token" = "$_desc_token" ]; then
    ok "test-21: vmtoken on stdout matches vmtoken in clone description"
else
    ko "test-21: token mismatch or missing (stdout='$_stdout_token', description='$_desc_token')"
fi

# The description field must appear in the clone POST argv (not in a task or
# status poll), proving the token is part of the creation call itself.
if grep -qF 'vmtoken=' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-21: vmtoken= carried in a curl argv (recorded in the clone call)"
else
    ko "test-21: vmtoken= never appeared in any curl argv"
fi

# ---------------------------------------------------------------------------
# Test 22 -- provision_time= appears in the clone description (db-e1we)
#
# provision.sh stamps the clone epoch in the VM description so reap.sh can
# use it as an authoritative age source instead of meta.ctime, which Proxmox
# may copy verbatim from the template rather than updating at clone time. The
# value must be a numeric Unix epoch.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE"
run_provision valid-label test-token https://github.com/owner/repo >/dev/null

if grep -qP 'provision_time=\d+' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-22: provision_time=<epoch> in clone description"
else
    ko "test-22: provision_time= missing or non-numeric in clone description"
fi

# ---------------------------------------------------------------------------
# Test 23 -- per-repo admission cap (FLEET_SHARE_PER_REPO)
#
# REPO_SLUG="owner/repo" causes provision.sh to derive REPO_TAG="repo-owner-repo"
# and count ALL gh-runner-* VMs bearing that tag before cloning. If the count
# is at or above FLEET_SHARE_PER_REPO the provision waits, not fails; it
# proceeds once the count drops below the cap.
#
# Counting stopped VMs (not just running ones) catches VMs that have been
# cloned but not yet started, narrowing the race window between concurrent
# provisions from the same repository.
# ---------------------------------------------------------------------------
export CURL_NODE_TOTAL_MIB=131072
export CURL_TEMPLATE_MIB=16384
export CURL_NODE_CPUS=32
export CURL_TEMPLATE_CPUS=8
export CURL_NODE_ALLOC_MIB=0
export CURL_NODE_ALLOC_CPUS=0
export CPU_OVERCOMMIT_RATIO=4
export CAPACITY_POLL=1
export CAPACITY_TIMEOUT=5
export FLEET_SHARE_PER_REPO=1
export REPO_SLUG="owner/repo"
# provision.sh derives REPO_TAG="repo-owner-repo" from REPO_SLUG="owner/repo"

# (a) cap hit: one repo runner already running -> provision waits, then times out
rm -f "$CURL_ARGV_FILE"
_err23="$SCRATCH/err23a"
CURL_REPO_RUNNER_COUNT=1 CURL_NODE_REPO_TAG="repo-owner-repo" bash "$PROVISION" \
    valid-label test-token https://github.com/owner/repo >/dev/null 2>"$_err23" && _rc23a=0 || _rc23a=$?
if [ "$_rc23a" -ne 0 ]; then
    ok "test-23a: per-repo cap blocks provision when at limit"
else
    ko "test-23a: provision proceeded despite per-repo cap being hit"
fi
if ! grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-23a: nothing cloned while per-repo cap is at limit"
else
    ko "test-23a: clone happened despite per-repo cap"
fi

# (b) cap not hit: zero runners for this repo -> provision proceeds
rm -f "$CURL_ARGV_FILE"
run_provision valid-label test-token https://github.com/owner/repo >/dev/null
if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-23b: provision proceeds when per-repo count is below cap"
else
    ko "test-23b: provision did not proceed with per-repo count below cap"
fi

# (c) FLEET_SHARE_PER_REPO=0 disables the cap
rm -f "$CURL_ARGV_FILE"
CURL_REPO_RUNNER_COUNT=5 CURL_NODE_REPO_TAG="repo-owner-repo" FLEET_SHARE_PER_REPO=0 \
    run_provision valid-label test-token https://github.com/owner/repo >/dev/null
if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-23c: FLEET_SHARE_PER_REPO=0 disables the cap"
else
    ko "test-23c: per-repo cap not disabled by FLEET_SHARE_PER_REPO=0"
fi

# (d) at exact threshold: two running, cap=2 -> blocked; cap=3 -> proceeds
rm -f "$CURL_ARGV_FILE"
_err23d="$SCRATCH/err23d"
CURL_REPO_RUNNER_COUNT=2 CURL_NODE_REPO_TAG="repo-owner-repo" FLEET_SHARE_PER_REPO=2 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>"$_err23d" && _rc23d=0 || _rc23d=$?
if [ "$_rc23d" -ne 0 ]; then
    ok "test-23d: cap at exact threshold blocks provision (count=cap -> blocked)"
else
    ko "test-23d: provision proceeded at exact threshold (off-by-one in cap check)"
fi

rm -f "$CURL_ARGV_FILE"
CURL_REPO_RUNNER_COUNT=2 CURL_NODE_REPO_TAG="repo-owner-repo" FLEET_SHARE_PER_REPO=3 \
    run_provision valid-label test-token https://github.com/owner/repo >/dev/null
if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-23d: count below cap (2 < 3) allows clone"
else
    ko "test-23d: clone blocked despite count being below cap"
fi

# (e) provision waits and proceeds once a repo runner goes away
rm -f "$CURL_ARGV_FILE" "${TMPDIR:-/tmp}/repo-tight-count"
CURL_REPO_RUNNER_COUNT=1 CURL_NODE_REPO_TAG="repo-owner-repo" FLEET_SHARE_PER_REPO=1 \
    CURL_REPO_TIGHT_POLLS=2 CAPACITY_TIMEOUT=15 \
    run_provision valid-label test-token https://github.com/owner/repo >/dev/null
_rc23e=$?
rm -f "${TMPDIR:-/tmp}/repo-tight-count"
if [ "$_rc23e" -eq 0 ]; then
    ok "test-23e: provision waits and proceeds when per-repo cap clears"
else
    ko "test-23e: provision did not proceed after per-repo cap cleared (rc=$_rc23e)"
fi
if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-23e: a VM was cloned after the per-repo wait resolved"
else
    ko "test-23e: clone never happened after per-repo wait"
fi

# (f) no REPO_SLUG -> per-repo cap is skipped regardless of FLEET_SHARE_PER_REPO
unset REPO_SLUG
rm -f "$CURL_ARGV_FILE"
CURL_REPO_RUNNER_COUNT=5 CURL_NODE_REPO_TAG="repo-owner-repo" FLEET_SHARE_PER_REPO=1 \
    run_provision valid-label test-token https://github.com/owner/repo >/dev/null
if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-23f: without REPO_SLUG the per-repo cap is not enforced"
else
    ko "test-23f: per-repo cap enforced despite REPO_SLUG being unset"
fi

# (g) tag goes on config PUT, not clone POST, when REPO_SLUG is set
#
# The clone endpoint (Proxmox 9.2.2) has no tags property and rejects
# the whole request with HTTP 400. The tag is set via PUT .../config
# after the clone task completes. The per-repo count comes from the qemu
# LIST endpoint, which returns tags however they were set.
#
# The pre-fix version of this sub-test used a bare grep over the whole
# argv file and was labelled "clone POST carries the repo tag". It passed
# only because the config PUT carried the tag — the grep found tags
# anywhere in the file, not specifically in the clone record. Using the
# per-call helpers added in sp-s0wdr makes the distinction explicit.
export REPO_SLUG="owner/repo"
rm -f "$CURL_ARGV_FILE"
run_provision valid-label test-token https://github.com/owner/repo >/dev/null
if _argv_clone_has_tags; then
    ko "test-23g: clone POST carries tags= — Proxmox 9.2.2 rejects the whole request"
else
    ok "test-23g: clone POST carries no tags= when REPO_SLUG is set"
fi
if _argv_record_has "/config" "tags=repo-owner-repo"; then
    ok "test-23g: the repo tag is set on the config PUT instead"
else
    ko "test-23g: repo tag missing from the config PUT"
fi
# Positive control: without REPO_SLUG neither call carries tags
unset REPO_SLUG
rm -f "$CURL_ARGV_FILE"
run_provision valid-label test-token https://github.com/owner/repo >/dev/null
if ! grep -qF 'tags=' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-23g: no tags= anywhere when REPO_SLUG is unset"
else
    ko "test-23g: tags= appeared despite REPO_SLUG being unset"
fi

# (h) THE DEFAULT IS OFF. FLEET_SHARE_PER_REPO unset, five runners already carry this
# repo's tag, and the node has room -> provision proceeds. Shipped at 1, the default held
# spira to a single runner with ~34 GiB free on the node (2026-09-23). The action input
# must default to 0 too: it is always passed, so its default is the one consumers get.
export REPO_SLUG="owner/repo"
unset FLEET_SHARE_PER_REPO
rm -f "$CURL_ARGV_FILE"
CURL_REPO_RUNNER_COUNT=5 CURL_NODE_REPO_TAG="repo-owner-repo" \
    run_provision valid-label test-token https://github.com/owner/repo >/dev/null
if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-23h: with FLEET_SHARE_PER_REPO unset the per-repo cap is off"
else
    ko "test-23h: per-repo cap enforced by default"
fi
_share_default="$(awk '/^  fleet-share-per-repo:/{f=1;next} f&&/^  [a-z]/{exit} f&&/^ *default:/{gsub(/[^0-9]/,"");print;exit}' "$SCRIPT_DIR/../provision/action.yml")"
if [ "$_share_default" = "0" ]; then
    ok "test-23h: provision action's fleet-share-per-repo defaults to 0"
else
    ko "test-23h: provision action's fleet-share-per-repo default is [${_share_default}], want 0"
fi

unset CURL_NODE_TOTAL_MIB CURL_TEMPLATE_MIB CURL_NODE_CPUS CURL_TEMPLATE_CPUS
unset CURL_NODE_ALLOC_MIB CURL_NODE_ALLOC_CPUS CPU_OVERCOMMIT_RATIO
unset CAPACITY_POLL CAPACITY_TIMEOUT FLEET_SHARE_PER_REPO REPO_SLUG

# ---------------------------------------------------------------------------
# Test 24 -- per-template boot lock serialises concurrent starts (sp-bmim8)
#
# Linked clones from the same template share a base volume. Two booting at
# once contend on that volume and can both miss the 120s agent window.
# provision.sh holds a flock(2) from VM start through agent-ready, so only
# one clone per template boots at a time.
#
# (a) flock timeout: when the lock cannot be acquired within BOOT_LOCK_TIMEOUT,
#     provision exits non-zero and names the template in the error message.
# (b) happy path: the lock is acquired and released; the provision succeeds
#     and the lock file is left on disk (flock semantics -- the fd is closed,
#     not the file).
# ---------------------------------------------------------------------------

# Stub flock to exit 1 immediately (models lock held by another process).
cat >"$SCRATCH/bin/flock" <<'SH'
#!/usr/bin/env bash
# When FLOCK_FAIL=1 act as if the lock could not be acquired.
if [ "${FLOCK_FAIL:-0}" = "1" ]; then
    exit 1
fi
# Otherwise delegate to the real flock.
exec /usr/bin/flock "$@"
SH
chmod +x "$SCRATCH/bin/flock"

# (a) lock held by another -- provision must exit non-zero naming the template
rm -f "$CURL_ARGV_FILE"
_err24="$SCRATCH/err24a"
FLOCK_FAIL=1 BOOT_LOCK_TIMEOUT=1 TEMPLATE_VMID=107 bash "$PROVISION" \
    valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>"$_err24" && _rc24a=0 || _rc24a=$?

if [ "$_rc24a" -ne 0 ]; then
    ok "test-24a: provision exits non-zero when boot lock times out"
else
    ko "test-24a: provision succeeded despite boot lock timeout"
fi

if grep -q '107' "$_err24" 2>/dev/null; then
    ok "test-24a: error message names the template"
else
    ko "test-24a: error message does not name the template (got: $(cat "$_err24"))"
fi

if ! grep -q '/status/start' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-24a: VM was not started while lock was blocked"
else
    ko "test-24a: start was called despite lock timeout (lock must guard start, not clone)"
fi

# (b) happy path -- lock is acquired, provision completes normally
rm -f "$CURL_ARGV_FILE"
TEMPLATE_VMID=107 run_provision valid-label test-token \
    https://github.com/owner/repo >/dev/null
_rc24b=$?
if [ "$_rc24b" -eq 0 ]; then
    ok "test-24b: provision succeeds when boot lock can be acquired"
else
    ko "test-24b: provision failed with real flock (rc=$_rc24b)"
fi
if grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-24b: clone proceeded after boot lock acquisition"
else
    ko "test-24b: clone did not happen on the happy path"
fi

# (c) the lock path is per-template -- template 107 and template 101 use
#     different lock files, so they do not block each other.
_lock107="/var/lock/pve-clone-107.lock"
_lock101="/var/lock/pve-clone-101.lock"
rm -f "$_lock107" "$_lock101"
TEMPLATE_VMID=107 run_provision valid-label test-token \
    https://github.com/owner/repo >/dev/null 2>/dev/null || true
TEMPLATE_VMID=101 run_provision valid-label test-token \
    https://github.com/owner/repo >/dev/null 2>/dev/null || true
if [ -f "$_lock107" ] && [ -f "$_lock101" ]; then
    ok "test-24c: separate lock files for template 107 and 101"
else
    ko "test-24c: lock files not distinct per template (_lock107=$([ -f "$_lock107" ] && echo exists || echo missing) _lock101=$([ -f "$_lock101" ] && echo exists || echo missing))"
fi

# Restore default TEMPLATE_VMID for any tests that follow.
export TEMPLATE_VMID=101

# ---------------------------------------------------------------------------
# Test 25 -- provision makes no per-VMID existence probe before the clone (db-zzon)
#
# pick_vmid calls /cluster/nextid (no ?vmid= parameter) to get the next id.
# That is the only pre-clone VMID call. No subsequent probe —
# /cluster/nextid?vmid=<n> (db-spsp/db-ueon) or /status/current (db-spsp) —
# may appear before the clone. The clone itself is the authoritative collision
# check: Proxmox refuses to clone onto an existing VMID, and that refusal
# requires no permission the pool-scoped token lacks. See pick_vmid.
#
# (a) normal run: neither nextid?vmid= nor status/current appears before the clone
# (b) positive control: the clone IS reached (so the absence above is grounded)
# (c) even with CURL_VMID_OCCUPIED set (which would make the old probe fail),
#     provision reaches the clone because the probe no longer exists
# (d) clone-refusal retry: a collision caught by the clone triggers a fresh
#     nextid call and a retry; the second attempt succeeds
# ---------------------------------------------------------------------------

# (a) + (b): no per-VMID probe, clone is still reached
rm -f "$CURL_ARGV_FILE"
run_provision valid-label test-token https://github.com/owner/repo >/dev/null

_vmid_probe_count=$(grep -cF '/cluster/nextid?vmid=' "$CURL_ARGV_FILE" 2>/dev/null) || _vmid_probe_count=0
_status_cur_count=$(grep -cF '/status/current' "$CURL_ARGV_FILE" 2>/dev/null) || _status_cur_count=0
_total_probes=$(( _vmid_probe_count + _status_cur_count ))

if [ "$_total_probes" -eq 0 ]; then
    ok "test-25a: no per-VMID existence probe before the clone"
else
    ko "test-25a: per-VMID probe found (nextid?vmid=$_vmid_probe_count, status/current=$_status_cur_count)"
fi

if grep -qF '/clone' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-25b: clone endpoint was reached (assertion is grounded)"
else
    ko "test-25b: clone endpoint not reached -- the absence above proves nothing"
fi

# (c) CURL_VMID_OCCUPIED=200 makes nextid?vmid=200 return 500, but provision
# no longer makes that call, so the provision reaches the clone normally.
rm -f "$CURL_ARGV_FILE"
CURL_VMID_OCCUPIED=200 run_provision valid-label test-token \
    https://github.com/owner/repo >/dev/null 2>/dev/null
if grep -qF '/clone' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-25c: provision reaches the clone even when nextid?vmid= would 500"
else
    ko "test-25c: provision failed on a VMID that would have failed the old probe"
fi

# (d) clone-refusal retry: first clone returns 403 (collision), provision
# calls nextid again and retries; the second attempt succeeds.
rm -f "$CURL_ARGV_FILE" "${TMPDIR:-/tmp}/clone-fail-count"
CURL_CLONE_FAIL_N=1 run_provision valid-label test-token \
    https://github.com/owner/repo >/dev/null 2>/dev/null
_rc25d=$?
rm -f "${TMPDIR:-/tmp}/clone-fail-count"

if [ "$_rc25d" -eq 0 ]; then
    ok "test-25d: provision retries and succeeds after a clone collision"
else
    ko "test-25d: provision did not recover from a clone collision (rc=$_rc25d)"
fi

_clone_calls=$(grep -cF '/clone' "$CURL_ARGV_FILE" 2>/dev/null) || _clone_calls=0
if [ "${_clone_calls:-0}" -ge 2 ]; then
    ok "test-25d: clone was attempted more than once (retry happened)"
else
    ko "test-25d: clone called only once — retry did not happen ($_clone_calls call(s))"
fi

# ---------------------------------------------------------------------------
# Test 26 -- a 403 on the clone names the refused object, not just the target
#
# The Proxmox API returns "403 Permission check failed (/vms/<id>, <perm>)"
# when a token lacks a right on a specific object. provision.sh used to print
# "clone onto VMID <target> refused" regardless, which sent the reader to the
# wrong VM when the template was what the API actually denied (db-g8po).
#
# (a) 403 names the template (freshly created template not yet in the pool):
#     message must say "template <id>" and name the permission, not target VMID.
# (b) 403 names the target VMID (a collision):
#     message must name the target VMID.
# ---------------------------------------------------------------------------

# (a) refused object is the template
rm -f "$CURL_ARGV_FILE"
_err26a="$SCRATCH/err26a"
CLONE_RETRIES=1 TEMPLATE_VMID=107 CURL_CLONE_403_VMID=107 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>"$_err26a" && _rc26a=0 || _rc26a=$?

if [ "$_rc26a" -ne 0 ]; then
    ok "test-26a: provision fails when all clone attempts return 403 on the template"
else
    ko "test-26a: provision succeeded despite 403 on every clone attempt"
fi
if grep -q "template 107" "$_err26a"; then
    ok "test-26a: error names the template"
else
    ko "test-26a: error does not name the template (got: $(cat "$_err26a"))"
fi
if grep -q "VM.Clone" "$_err26a"; then
    ok "test-26a: error names the refused permission"
else
    ko "test-26a: error does not name the permission (got: $(cat "$_err26a"))"
fi
if ! grep -q "clone onto VMID 200" "$_err26a"; then
    ok "test-26a: error does not blame the target VMID for a template permission failure"
else
    ko "test-26a: error blames the target VMID instead of the template: $(cat "$_err26a")"
fi

# Restore TEMPLATE_VMID for subsequent tests.
export TEMPLATE_VMID=101

# (b) refused object is the target VMID (/cluster/nextid returns 200)
rm -f "$CURL_ARGV_FILE"
_err26b="$SCRATCH/err26b"
CLONE_RETRIES=1 CURL_CLONE_403_VMID=200 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>"$_err26b" && _rc26b=0 || _rc26b=$?

if [ "$_rc26b" -ne 0 ]; then
    ok "test-26b: provision fails when all clone attempts return 403 on the target"
else
    ko "test-26b: provision succeeded despite 403 on every clone attempt"
fi
if grep -q "VMID 200" "$_err26b"; then
    ok "test-26b: error names the target VMID"
else
    ko "test-26b: error does not name the target VMID 200 (got: $(cat "$_err26b"))"
fi
if ! grep -q "in the ephemeral-ci pool" "$_err26b"; then
    ok "test-26b: template pool hint absent when the target VMID was refused"
else
    ko "test-26b: template pool hint appeared for a target-VMID refusal"
fi

# ---------------------------------------------------------------------------
# Tests 27-29: EC2 spill path
#
# These tests stub the AWS CLI so no real AWS calls are made.  Each invocation
# is recorded to AWS_ARGV_FILE so assertions can inspect what was passed.
# ---------------------------------------------------------------------------

# AWS CLI stub: records every invocation to $AWS_ARGV_FILE, one line per arg
# (separated by a record separator, \x1e), then returns canned output based on
# the first few arguments.
AWS_ARGV_FILE="$SCRATCH/aws-argv"
AWS_BIN="$SCRATCH/aws"
_d="$(dirname "${BASH_SOURCE[0]}")"
AWS_AMI_SUBSTRATE_SHA="$(cat "$_d/template-substrate.sh" "$_d/ami-build.sh" "$_d/runner-env.sh" "$_d/../nix/flake.nix" | sha256sum | cut -d' ' -f1)"
export AWS_AMI_SUBSTRATE_SHA
cat > "$AWS_BIN" << 'AWSSTUB'
#!/bin/sh
SEP=$(printf '\x1e')
printf '%s\n' "$*" >> "$AWS_ARGV_FILE"
# Route by subcommand
case "$1 $2" in
    "ssm get-parameters-by-path")
        printf '/ephemeral-ci/spill/SubnetIds\tsubnet-test-a,subnet-test-b,subnet-test-c\n/ephemeral-ci/spill/SecurityGroupId\tsg-test456\n/ephemeral-ci/spill/LaunchTemplateId\tlt-test789\n/ephemeral-ci/spill/DeliverDocumentName\tssm-doc-from-parameter\n'
        ;;
    "cloudformation describe-stacks")
        printf 'describe-stacks must not be called: the spill ids come from SSM parameters\n' >&2
        exit 99
        ;;
    "ec2 describe-instances")
        case "$*" in
            *InstanceId*) printf '%b\n' "${AWS_HOLDERS:-}" ;;
            *) printf '0\n' ;;
        esac
        ;;
    "ec2 describe-images")
        if [ -n "${AWS_IMAGES:-}" ]; then
            printf '%b\n' "$AWS_IMAGES"
        else
            printf 'ami-testdeadbeef\t%s\t2026-01-01T00:00:00.000Z\n' "${AWS_AMI_SUBSTRATE_SHA}"
        fi
        ;;
    "ec2 run-instances")
        # Keep a copy of any user-data file: provision.sh deletes it on exit.
        for _a in "$@"; do
            case "$_a" in file://*) cp "${_a#file://}" "$AWS_USERDATA_COPY" ;; esac
        done
        if [ -n "${AWS_RUN_INSTANCES_FAIL_N:-}" ]; then
            _ri_state="${TMPDIR:-/tmp}/ri-count"
            _ri_n=$(cat "$_ri_state" 2>/dev/null || echo 0)
            _ri_n=$(( _ri_n + 1 ))
            printf '%s' "$_ri_n" > "$_ri_state"
            if [ "$_ri_n" -le "${AWS_RUN_INSTANCES_FAIL_N}" ]; then
                printf 'An error occurred (InsufficientInstanceCapacity) when calling the RunInstances operation: insufficient capacity.\n' >&2
                sleep "${AWS_RUN_INSTANCES_FAIL_SLEEP:-0}"
                exit 1
            fi
        fi
        printf 'i-testinstance001\n'
        ;;
    "ssm describe-instance-information")
        printf 'Online\n'
        ;;
    "ssm put-parameter")
        ;;
    "ssm send-command")
        if [ -n "${AWS_SEND_COMMAND_FAIL:-}" ]; then
            printf 'An error occurred (AccessDeniedException) when calling the SendCommand operation\n' >&2
            exit 1
        fi
        printf 'cmd-testcmd001\n'
        ;;
    "ssm get-command-invocation")
        case "$*" in
            *StandardOutputContent*) printf '%s\n' "${AWS_SSM_STDOUT:-}" ;;
            *) printf 'Success\n' ;;
        esac
        ;;
    "ssm delete-parameter")
        ;;
    "ec2 terminate-instances")
        ;;
    *)
        printf 'aws-stub: unhandled: %s\n' "$*" >&2
        exit 1
        ;;
esac
AWSSTUB
chmod +x "$AWS_BIN"
export PATH="$SCRATCH:$PATH"
export AWS_ARGV_FILE
AWS_USERDATA_COPY="$SCRATCH/userdata-copy"
export AWS_USERDATA_COPY

# ---------------------------------------------------------------------------
# Test 27: SPILL=off — capacity failure exits non-zero, no AWS calls
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
_out27="$SCRATCH/out27"
_err27="$SCRATCH/err27"
# Node is at capacity: CURL_NODE_ALLOC_MIB=131072 exhausts all memory.
CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=off \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$_out27" 2>"$_err27" && _rc27=0 || _rc27=$?

if [ "$_rc27" -ne 0 ]; then
    ok "test-27: SPILL=off capacity failure exits non-zero"
else
    ko "test-27: SPILL=off capacity failure should exit non-zero"
fi
if [ ! -f "$AWS_ARGV_FILE" ] || [ ! -s "$AWS_ARGV_FILE" ]; then
    ok "test-27: SPILL=off makes no AWS calls"
else
    ko "test-27: SPILL=off made unexpected AWS calls: $(cat "$AWS_ARGV_FILE")"
fi

# ---------------------------------------------------------------------------
# Test 28: SPILL=ec2, Proxmox has room → uses Proxmox, no AWS calls,
#          backend=proxmox on stdout
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
_out28="$SCRATCH/out28"
_err28="$SCRATCH/err28"
SPILL=ec2 SPILL_AFTER_SECONDS=0 CAPACITY_TIMEOUT=3600 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$_out28" 2>"$_err28" && _rc28=0 || _rc28=$?

if [ "$_rc28" -eq 0 ]; then
    ok "test-28: SPILL=ec2 with Proxmox room succeeds"
else
    ko "test-28: SPILL=ec2 with Proxmox room failed (rc=$_rc28; err: $(cat "$_err28"))"
fi
if [ ! -f "$AWS_ARGV_FILE" ] || [ ! -s "$AWS_ARGV_FILE" ]; then
    ok "test-28: Proxmox path makes no AWS calls"
else
    ko "test-28: Proxmox path made unexpected AWS calls: $(cat "$AWS_ARGV_FILE")"
fi
if grep -q "^backend=proxmox$" "$_out28"; then
    ok "test-28: stdout contains backend=proxmox"
else
    ko "test-28: stdout missing backend=proxmox (got: $(cat "$_out28"))"
fi

# ---------------------------------------------------------------------------
# Test 29: SPILL=ec2, Proxmox exhausted → EC2 path
# SSM documents cannot reference SecureString parameters (only the tokenInfo
# plugin field can), so the token is passed as a plain String directly in
# send-command --parameters. No Parameter Store involved.
#   - backend=ec2 on stdout
#   - instance-id on stdout
#   - vmid= empty (not a Proxmox VMID)
#   - vmtoken on stdout
#   - no user-data carries the registration token
#   - run-instances carries ephemeral-ci:vmtoken tag matching stdout vmtoken
#   - send-command called with document name from the SSM parameter (DeliverDocumentName)
#   - send-command --parameters carry RunnerToken, RunnerLabel, RunnerUrl, RunnerGroup
#   - RunnerToken value is the token itself (no ssm-secure reference)
#   - put-parameter NOT called (token is not stored in Parameter Store)
#   - delete-parameter NOT called (nothing to clean up)
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
_out29="$SCRATCH/out29"
_err29="$SCRATCH/err29"
# Node is at capacity: CURL_NODE_ALLOC_MIB=131072 exhausts all memory.
CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2 SPILL_SSM_WAIT_SECONDS=60 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$_out29" 2>"$_err29" && _rc29=0 || _rc29=$?

if [ "$_rc29" -eq 0 ]; then
    ok "test-29: EC2 spill path exits zero"
else
    ko "test-29: EC2 spill path failed (rc=$_rc29; err: $(cat "$_err29"))"
fi

_vmtoken29="$(grep "^vmtoken=" "$_out29" | sed 's/^vmtoken=//')"
_iid29="$(grep "^instance-id=" "$_out29" | sed 's/^instance-id=//')"
_vmid29="$(grep "^vmid=" "$_out29" | sed 's/^vmid=//')"
_backend29="$(grep "^backend=" "$_out29" | sed 's/^backend=//')"

if [ "$_backend29" = "ec2" ]; then
    ok "test-29: backend=ec2 on stdout"
else
    ko "test-29: expected backend=ec2, got '${_backend29}' (stdout: $(cat "$_out29"))"
fi
if [ -n "$_iid29" ]; then
    ok "test-29: instance-id on stdout (${_iid29})"
else
    ko "test-29: instance-id missing from stdout"
fi
if [ -z "$_vmid29" ]; then
    ok "test-29: vmid= is empty (EC2 path)"
else
    ko "test-29: expected empty vmid=, got '${_vmid29}'"
fi
if [ -n "$_vmtoken29" ]; then
    ok "test-29: vmtoken on stdout"
else
    ko "test-29: vmtoken missing from stdout"
fi

if [ -f "$AWS_ARGV_FILE" ]; then
    # user-data is readable from the instance by the job: never the token
    if [ -f "$AWS_USERDATA_COPY" ] && grep -q "test-token" "$AWS_USERDATA_COPY"; then
        ko "test-29: user-data carries the registration token (it must travel via SSM)"
    else
        ok "test-29: user-data does not carry the registration token"
    fi

    # run-instances must carry the vmtoken tag
    if [ -n "$_vmtoken29" ] && grep "run-instances" "$AWS_ARGV_FILE" | grep -q "ephemeral-ci:vmtoken,Value=${_vmtoken29}"; then
        ok "test-29: run-instances carries ephemeral-ci:vmtoken tag matching stdout vmtoken"
    else
        ko "test-29: run-instances missing ephemeral-ci:vmtoken tag (vmtoken=${_vmtoken29}; args: $(grep run-instances "$AWS_ARGV_FILE" || true))"
    fi

    # The guest powers itself off when its job ends; 'stop' would leave a
    # billing instance behind (sp-51zmax).
    if grep "run-instances" "$AWS_ARGV_FILE" | grep -q -- "--instance-initiated-shutdown-behavior terminate"; then
        ok "test-29: run-instances carries shutdown-behavior terminate"
    else
        ko "test-29: run-instances missing --instance-initiated-shutdown-behavior terminate"
    fi

    # The instance must carry the runner label it registers, so the reaper and
    # a cancelled run's teardown can find it (sp-v8v0qd).
    if grep "run-instances" "$AWS_ARGV_FILE" | grep -q "ephemeral-ci:runner,Value=valid-label"; then
        ok "test-29: run-instances carries ephemeral-ci:runner tag matching the label"
    else
        ko "test-29: run-instances missing ephemeral-ci:runner tag"
    fi

    # send-command must be called (positive control for delivery path)
    if grep -q "send-command" "$AWS_ARGV_FILE" 2>/dev/null; then
        ok "test-29: send-command called to deliver token"
    else
        ko "test-29: send-command not called — token delivery did not happen"
    fi

    # send-command must use the document name from the SSM parameter, not a hardcoded string.
    # The stub returns "ssm-doc-from-parameter" as DeliverDocumentName; if provision.sh
    # hardcodes the old name it will not match and this test fails on unfixed code.
    if grep "send-command" "$AWS_ARGV_FILE" | grep -q "ssm-doc-from-parameter"; then
        ok "test-29: send-command uses document name from the SSM parameter"
    else
        ko "test-29: send-command did not use document name from the SSM parameter (expected ssm-doc-from-parameter; got: $(grep send-command "$AWS_ARGV_FILE" || true))"
    fi

    # The ids come from /ephemeral-ci/spill/ SSM parameters, never from the stack.
    if grep -q '^ssm get-parameters-by-path .*--path /ephemeral-ci/spill/' "$AWS_ARGV_FILE" \
       && ! grep -q 'describe-stacks' "$AWS_ARGV_FILE"; then
        ok "test-29: spill ids read from SSM parameters, no describe-stacks"
    else
        ko "test-29: spill ids not read from SSM parameters or describe-stacks called (got: $(cat "$AWS_ARGV_FILE"))"
    fi

    # send-command --parameters must carry all four keys
    for _param29 in RunnerToken RunnerLabel RunnerUrl RunnerGroup; do
        if grep "send-command" "$AWS_ARGV_FILE" | grep -q "$_param29"; then
            ok "test-29: send-command --parameters contain ${_param29}"
        else
            ko "test-29: send-command --parameters missing ${_param29}"
        fi
    done

    # RunnerToken value must be the token itself, not an ssm-secure reference.
    # SSM documents cannot reference SecureString parameters; only the tokenInfo
    # plugin field can. Passing {{ssm-secure:...}} fails with InvalidParameters.
    if grep "send-command" "$AWS_ARGV_FILE" | grep -q "test-token"; then
        ok "test-29: RunnerToken value is the token itself"
    else
        ko "test-29: RunnerToken value missing — token not delivered in send-command parameters"
    fi
    if grep "send-command" "$AWS_ARGV_FILE" | grep -q "ssm-secure:"; then
        ko "test-29: send-command uses ssm-secure reference — SSM documents cannot expand these (InvalidParameters)"
    else
        ok "test-29: send-command carries no ssm-secure reference"
    fi

    # put-parameter must NOT be called: token travels via send-command parameters,
    # not Parameter Store. Reintroducing Parameter Store rebuilds the dead end from db-7wnu.
    if grep -q "put-parameter" "$AWS_ARGV_FILE" 2>/dev/null; then
        ko "test-29: put-parameter called — token must not be written to Parameter Store"
    else
        ok "test-29: put-parameter not called — token travels via send-command parameters only"
    fi

    # delete-parameter must NOT be called: nothing was written to Parameter Store.
    if grep -q "delete-parameter" "$AWS_ARGV_FILE" 2>/dev/null; then
        ko "test-29: delete-parameter called — nothing to clean up when Parameter Store is not used"
    else
        ok "test-29: delete-parameter not called — no Parameter Store cleanup needed"
    fi
else
    ko "test-29: no AWS calls were made on EC2 spill path"
fi

# ---------------------------------------------------------------------------
# Test 29b (sp-7wpit3): the default market is spot; SPILL_MARKET=on-demand opts
# out; a refused spot launch in every subnet falls back to on-demand.
# ---------------------------------------------------------------------------
_run29b() {
    rm -f "$AWS_ARGV_FILE" "${TMPDIR:-/tmp}/ri-count"
    env "$@" CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2-only SPILL_SSM_WAIT_SECONDS=60 \
        bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
        >/dev/null 2>&1 || true
    rm -f "${TMPDIR:-/tmp}/ri-count"
}
_spot_calls() { grep "run-instances" "$AWS_ARGV_FILE" | grep -c -- "--instance-market-options" || true; }
_ri_calls() { grep -c "run-instances" "$AWS_ARGV_FILE" || true; }
_run29b
[ "$(_spot_calls)" -ge 1 ] && ok "test-29b: unset market launches spot" || ko "test-29b: unset market did not launch spot"
_run29b SPILL_MARKET=on-demand
[ "$(_spot_calls)" -eq 0 ] && [ "$(_ri_calls)" -ge 1 ] \
    && ok "test-29b: SPILL_MARKET=on-demand launches on-demand" || ko "test-29b: SPILL_MARKET=on-demand launched spot"
_run29b SPILL_MARKET=spot AWS_RUN_INSTANCES_FAIL_N=3
if [ "$(_spot_calls)" -ge 1 ] && [ "$(_ri_calls)" -gt "$(_spot_calls)" ]; then
    ok "test-29b: refused spot falls back to on-demand"
else
    ko "test-29b: no on-demand fallback after refused spot (spot=$(_spot_calls) total=$(_ri_calls))"
fi

# ---------------------------------------------------------------------------
# Test 29c (sp-6rzyjn): the spill launch sizes the root volume to match the
# Proxmox runner (default 100 GiB), overridable by SPILL_ROOT_GIB.
# ---------------------------------------------------------------------------
rm -f "$AWS_ARGV_FILE"
CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2-only SPILL_SSM_WAIT_SECONDS=60 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>&1 || true
if grep "run-instances" "$AWS_ARGV_FILE" | grep -q 'VolumeSize[^0-9]*100'; then
    ok "test-29c: default spill root volume is 100 GiB"
else
    ko "test-29c: default spill root volume is not 100 GiB"
fi
rm -f "$AWS_ARGV_FILE"
SPILL_ROOT_GIB=120 CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2-only SPILL_SSM_WAIT_SECONDS=60 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>&1 || true
if grep "run-instances" "$AWS_ARGV_FILE" | grep -q 'VolumeSize[^0-9]*120'; then
    ok "test-29c: SPILL_ROOT_GIB=120 sizes the root volume"
else
    ko "test-29c: SPILL_ROOT_GIB=120 ignored"
fi

# ---------------------------------------------------------------------------
# Test 30: SPILL=ec2-only → EC2 path without any Proxmox capacity check
#   - Exits zero even though node is at capacity
#   - backend=ec2 on stdout
#   - instance-id on stdout
#   - vmid= empty (EC2 path)
#   - vmtoken on stdout
#   - No curl calls (Proxmox API never contacted)
#   - AWS run-instances called
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
_out30="$SCRATCH/out30"
_err30="$SCRATCH/err30"
# Node is at full capacity; ec2-only must not block on the capacity check.
CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2-only SPILL_SSM_WAIT_SECONDS=60 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$_out30" 2>"$_err30" && _rc30=0 || _rc30=$?

if [ "$_rc30" -eq 0 ]; then
    ok "test-30: SPILL=ec2-only exits zero"
else
    ko "test-30: SPILL=ec2-only failed (rc=$_rc30; err: $(cat "$_err30"))"
fi

_backend30="$(grep "^backend=" "$_out30" | sed 's/^backend=//')"
_iid30="$(grep "^instance-id=" "$_out30" | sed 's/^instance-id=//')"
_vmid30="$(grep "^vmid=" "$_out30" | sed 's/^vmid=//')"
_vmtoken30="$(grep "^vmtoken=" "$_out30" | sed 's/^vmtoken=//')"

if [ "$_backend30" = "ec2" ]; then
    ok "test-30: backend=ec2 on stdout"
else
    ko "test-30: expected backend=ec2, got '${_backend30}' (stdout: $(cat "$_out30"))"
fi
if [ -n "$_iid30" ]; then
    ok "test-30: instance-id on stdout"
else
    ko "test-30: instance-id missing from stdout"
fi
if [ -z "$_vmid30" ]; then
    ok "test-30: vmid= is empty (EC2 path)"
else
    ko "test-30: expected empty vmid=, got '${_vmid30}'"
fi
if [ -n "$_vmtoken30" ]; then
    ok "test-30: vmtoken on stdout"
else
    ko "test-30: vmtoken missing from stdout"
fi
if [ ! -f "$CURL_ARGV_FILE" ] || [ ! -s "$CURL_ARGV_FILE" ]; then
    ok "test-30: no curl calls — Proxmox capacity check skipped"
else
    ko "test-30: unexpected curl calls on ec2-only path: $(head -5 "$CURL_ARGV_FILE")"
fi
if [ -f "$AWS_ARGV_FILE" ] && grep -q "run-instances" "$AWS_ARGV_FILE" 2>/dev/null; then
    ok "test-30: AWS run-instances called on ec2-only path"
else
    ko "test-30: run-instances not found in AWS calls (ec2-only must call EC2)"
fi

# ---------------------------------------------------------------------------
# Test 31 -- ec2_launch passes Version=$Latest to --launch-template (db-hq79)
#
# CloudFormation creates a new launch template version on every deploy but
# never promotes the default; version 1 remains default while the newest
# version (with db-t226's block device fix) goes unused. Version=$Latest
# resolves to the newest deployed version without requiring the stack to
# promote the default. Removing Version= silently regresses to the default
# and must fail this test — check for Version= as a positive assertion.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
_out31="$SCRATCH/out31"
_err31="$SCRATCH/err31"
CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2 SPILL_SSM_WAIT_SECONDS=60 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$_out31" 2>"$_err31" && _rc31=0 || _rc31=$?

if [ "$_rc31" -eq 0 ]; then
    ok "test-31: EC2 spill succeeds (positive control)"
else
    ko "test-31: EC2 spill failed (rc=$_rc31; err: $(cat "$_err31"))"
fi

if [ -f "$AWS_ARGV_FILE" ] && grep "run-instances" "$AWS_ARGV_FILE" | grep -q "Version="; then
    ok "test-31: --launch-template argument contains Version= (will fail if removed)"
else
    ko "test-31: --launch-template argument missing Version= -- EC2 resolves to the default version, not \$Latest"
fi

# ---------------------------------------------------------------------------
# Test 32 -- on InsufficientInstanceCapacity, the retry uses a DIFFERENT subnet
#
# The error is AZ-specific; retrying in the same subnet is pointless. The fix
# (db-5ne2) splits SPILL_SUBNET_IDS across three AZs and advances to the next
# on that error class. This test stubs run-instances to fail once with
# InsufficientInstanceCapacity and asserts the second attempt targets a
# different subnet id — not merely that a retry happened.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE" "${TMPDIR:-/tmp}/ri-count"
_out32="$SCRATCH/out32"
_err32="$SCRATCH/err32"
CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2 SPILL_SSM_WAIT_SECONDS=60 \
    AWS_RUN_INSTANCES_FAIL_N=1 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$_out32" 2>"$_err32" && _rc32=0 || _rc32=$?
rm -f "${TMPDIR:-/tmp}/ri-count"

if [ "$_rc32" -eq 0 ]; then
    ok "test-32: provision succeeds after InsufficientInstanceCapacity on first subnet"
else
    ko "test-32: provision failed despite InsufficientInstanceCapacity being transient (rc=$_rc32; err: $(cat "$_err32"))"
fi

# Extract the subnet IDs from run-instances calls in order.
_subnets_32="$(grep 'run-instances' "$AWS_ARGV_FILE" 2>/dev/null \
    | sed -n 's/.*--subnet-id \([^ ]*\).*/\1/p')"
_first_32="$(printf '%s\n' "$_subnets_32" | sed -n '1p')"
_second_32="$(printf '%s\n' "$_subnets_32" | sed -n '2p')"

if [ -n "$_first_32" ] && [ -n "$_second_32" ] && [ "$_first_32" != "$_second_32" ]; then
    ok "test-32: second run-instances attempt used a different subnet (first=$_first_32, second=$_second_32)"
else
    ko "test-32: retry did not change subnet — still in the same AZ (first=$_first_32, second=$_second_32)"
fi

# ---------------------------------------------------------------------------
# Test 33 -- vmid= and vmtoken= are emitted before poll_task (db-x0aw)
#
# A clone-task failure between VM creation and the emit leaks the VM: the token
# is stamped into the description at clone time, so any post-clone exit must
# still let the caller identify and destroy the VM. The fix moves the emit to
# immediately after the UPID is confirmed, before the async task is polled.
#
# Structural assertion: the emit line must appear before poll_task in source,
# so a later refactor that moves the emit back behind poll_task fails this test
# rather than silently restoring the leak.
# ---------------------------------------------------------------------------

_emit_vmid_line=$(grep -n 'printf.*vmid=.*VMID' "$PROVISION" | head -1 | cut -d: -f1)
_poll_line=$(grep -n 'poll_task.*clone_upid' "$PROVISION" | head -1 | cut -d: -f1)
if [ -n "$_emit_vmid_line" ] && [ -n "$_poll_line" ] && [ "$_emit_vmid_line" -lt "$_poll_line" ]; then
    ok "test-33: emit (line $_emit_vmid_line) precedes poll_task (line $_poll_line) in source"
else
    ko "test-33: emit is at or after poll_task in source — ordering violated (emit=${_emit_vmid_line:-missing}, poll=${_poll_line:-missing})"
fi

# ---------------------------------------------------------------------------
# Tests 34-36: SPILL_TAILNET (sp-7330sk)
#
# The tailnet helper is replaced through TAILNET_SH so no Tailscale API is
# called; the fake mints the key "tskey-auth-FAKE" and fails when told to.
#   34: explicit false -- no tailnet join, no tailnet line, wait parameter 0
#       (the default is true since sp-vnq2ds: every EC2 runner reaches the cache)
#   35: true -- user-data joins as tag:round-vm under spill-<vmtoken>, the
#       document is told to wait, tailnet=up when the guest reports it
#   36: true but the guest reports no join -- tailnet=unavailable and the
#       provision still succeeds (the job runs cold, it does not fail)
#   37: true but the key cannot be minted -- no tailnet join,
#       tailnet=unavailable, provision still succeeds
# ---------------------------------------------------------------------------
FAKE_TAILNET="$SCRATCH/fake-tailnet.sh"
cat > "$FAKE_TAILNET" <<'FAKEEOF'
tailnet_hostname() { printf 'spill-%s' "$1"; }
tailnet_mint_key() {
    [ -z "${FAKE_TAILNET_MINT_FAIL:-}" ] || return 1
    printf 'tskey-auth-FAKE'
}
FAKEEOF

_run_tailnet_provision() {
    # $1 = test number; remaining env is set by the caller.
    rm -f "$AWS_ARGV_FILE" "$AWS_USERDATA_COPY"
    mkdir -p "$SCRATCH/tmp$1"
    TMPDIR="$SCRATCH/tmp$1" \
    CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2 SPILL_SSM_WAIT_SECONDS=60 \
        TAILNET_SH="$FAKE_TAILNET" TS_OAUTH_CLIENT_ID=cid TS_OAUTH_SECRET=sec \
        bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
        >"$SCRATCH/out$1" 2>"$SCRATCH/err$1" && return 0 || return $?
}

SPILL_TAILNET=false _run_tailnet_provision 34 && _rc=0 || _rc=$?
[ "$_rc" -eq 0 ] && ok "test-34: spill-tailnet=false provisions" \
    || ko "test-34: provision failed (rc=$_rc; $(cat "$SCRATCH/err34"))"
if ! grep -q "tailscale" "$AWS_USERDATA_COPY" 2>/dev/null; then
    ok "test-34: no tailnet join without spill-tailnet"
else
    ko "test-34: tailnet join present without spill-tailnet"
fi
if ! grep -q "^tailnet=" "$SCRATCH/out34"; then
    ok "test-34: no tailnet= line on stdout"
else
    ko "test-34: unexpected tailnet= line: $(grep '^tailnet=' "$SCRATCH/out34")"
fi
if grep "send-command" "$AWS_ARGV_FILE" | grep -q '"RunnerGroup"' \
   && ! grep "send-command" "$AWS_ARGV_FILE" | grep -q 'TailnetWaitSeconds'; then
    ok "test-34: document sent without a tailnet wait parameter"
else
    ko "test-34: TailnetWaitSeconds should be absent (got: $(grep send-command "$AWS_ARGV_FILE" || true))"
fi

SPILL_TAILNET=true AWS_SSM_STDOUT="tailnet: up" _run_tailnet_provision 35 && _rc=0 || _rc=$?
[ "$_rc" -eq 0 ] && ok "test-35: spill-tailnet=true provisions" \
    || ko "test-35: provision failed (rc=$_rc; $(cat "$SCRATCH/err35"))"
_vmt35="$(sed -n 's/^vmtoken=//p' "$SCRATCH/out35")"
if grep "run-instances" "$AWS_ARGV_FILE" | grep -q -- "--user-data file://"; then
    ok "test-35: run-instances carries --user-data from a file (key not on argv)"
else
    ko "test-35: run-instances has no --user-data file"
fi
if grep -q "tskey-auth-FAKE" "$AWS_ARGV_FILE"; then
    ko "test-35: the auth key leaked onto the aws command line"
else
    ok "test-35: auth key is not on the aws command line"
fi
if [ -f "$AWS_USERDATA_COPY" ] \
   && grep -q "tailscale up --auth-key='tskey-auth-FAKE'" "$AWS_USERDATA_COPY" \
   && grep -q "\-\-hostname='spill-${_vmt35}'" "$AWS_USERDATA_COPY" \
   && grep -q "/run/ephemeral-ci-tailnet" "$AWS_USERDATA_COPY"; then
    ok "test-35: user-data joins with the minted key under spill-<vmtoken>"
else
    ko "test-35: user-data wrong: $(cat "$AWS_USERDATA_COPY" 2>/dev/null || echo missing)"
fi
if grep "send-command" "$AWS_ARGV_FILE" | grep -q '"TailnetWaitSeconds": \["90"\]'; then
    ok "test-35: document told to wait 90s for the tailnet before registering"
else
    ko "test-35: TailnetWaitSeconds should be 90 (got: $(grep send-command "$AWS_ARGV_FILE" || true))"
fi
grep -q "^tailnet=up$" "$SCRATCH/out35" && ok "test-35: tailnet=up on stdout" \
    || ko "test-35: expected tailnet=up (stdout: $(cat "$SCRATCH/out35"))"
# A leftover user-data file would keep the auth key on the caller's disk.
if [ -n "$(ls -A "$SCRATCH/tmp35")" ]; then
    ko "test-35: user-data temp file with the auth key survived provision"
else
    ok "test-35: user-data temp file removed on exit"
fi

SPILL_TAILNET=true AWS_SSM_STDOUT="tailnet: unavailable" _run_tailnet_provision 36 && _rc=0 || _rc=$?
[ "$_rc" -eq 0 ] && ok "test-36: provision succeeds when the tailnet does not come up" \
    || ko "test-36: provision failed (rc=$_rc; $(cat "$SCRATCH/err36"))"
grep -q "^tailnet=unavailable$" "$SCRATCH/out36" && ok "test-36: tailnet=unavailable on stdout" \
    || ko "test-36: expected tailnet=unavailable (stdout: $(cat "$SCRATCH/out36"))"
grep -q "tailnet: unavailable" "$SCRATCH/err36" && ok "test-36: warning annotated" \
    || ko "test-36: no tailnet: unavailable warning"

SPILL_TAILNET=true FAKE_TAILNET_MINT_FAIL=1 _run_tailnet_provision 37 && _rc=0 || _rc=$?
[ "$_rc" -eq 0 ] && ok "test-37: provision succeeds when the key cannot be minted" \
    || ko "test-37: provision failed (rc=$_rc; $(cat "$SCRATCH/err37"))"
if ! grep -q "tailscale" "$AWS_USERDATA_COPY" 2>/dev/null; then
    ok "test-37: no tailnet join when there is no key"
else
    ko "test-37: tailnet join present despite mint failure"
fi
grep -q "^tailnet=unavailable$" "$SCRATCH/out37" && ok "test-37: tailnet=unavailable on stdout" \
    || ko "test-37: expected tailnet=unavailable (stdout: $(cat "$SCRATCH/out37"))"
# sp-k9fhgr: the degraded SSM send must be the same request a no-tailnet run
# makes -- no TailnetWaitSeconds -- so it is valid against any document revision.
if grep "send-command" "$AWS_ARGV_FILE" | grep -q '"RunnerToken"' \
   && ! grep "send-command" "$AWS_ARGV_FILE" | grep -q 'TailnetWaitSeconds'; then
    ok "test-37: SSM document sent as a no-tailnet run sends it"
else
    ko "test-37: degraded send carries a tailnet parameter (got: $(grep send-command "$AWS_ARGV_FILE" || true))"
fi

# ---------------------------------------------------------------------------
# test-37b: inside a workflow run every instance starts the watcher for its own
# run attempt, and the watcher powers off only on an explicit "completed".
# ---------------------------------------------------------------------------
REPO_SLUG=owner/repo GITHUB_RUN_ID=4242 GITHUB_RUN_ATTEMPT=2 SPILL_TAILNET=false \
    _run_tailnet_provision 37b && _rc=0 || _rc=$?
if [ "$_rc" -eq 0 ] && bash -n "$AWS_USERDATA_COPY" \
   && grep -qF "systemd-run --unit=run-watch /usr/local/bin/run-watch 'https://api.github.com/repos/owner/repo/actions/runs/4242/attempts/2'" "$AWS_USERDATA_COPY"; then
    ok "test-37b: user-data starts the watcher for this run attempt"
else
    ko "test-37b: no watcher in user-data (rc=$_rc: $(cat "$AWS_USERDATA_COPY" 2>/dev/null || echo missing))"
fi

_w="$SCRATCH/watch"
mkdir -p "$_w"
sed -n "/<<'RUNWATCH'$/,/^RUNWATCH$/p" "$AWS_USERDATA_COPY" | sed '1d;$d' > "$_w/run-watch"
# curl answers from $_w/answers, one line a call; "fail" is a failed request.
cat > "$_w/curl" <<'STUB'
#!/bin/sh
d="$(dirname "$0")"
a="$(head -n1 "$d/answers")"
sed -i 1d "$d/answers"
echo x >> "$d/calls"
[ "$a" != fail ] || exit 22
printf '%s\n' "$a"
STUB
printf '#!/bin/sh\necho "$*" >> "$(dirname "$0")/shutdown-calls"\n' > "$_w/shutdown"
chmod +x "$_w/curl" "$_w/shutdown"
printf '%s\n' fail 'not json' '{"message":"rate limit"}' '{"status":"queued"}' \
    '{"status":"in_progress"}' '{"status":"completed"}' > "$_w/answers"
PATH="$_w:$PATH" RUN_WATCH_SECONDS=0 timeout 30 bash "$_w/run-watch" url >/dev/null 2>&1 || true
if [ "$(wc -l < "$_w/calls")" -eq 6 ] && [ "$(cat "$_w/shutdown-calls")" = "-h now" ]; then
    ok "test-37b: the watcher keeps the machine until the run is completed, then powers off"
else
    ko "test-37b: watcher ended after $(wc -l < "$_w/calls") answers (shutdown: $(cat "$_w/shutdown-calls" 2>/dev/null || echo never))"
fi

# ---------------------------------------------------------------------------
# test-38: the guest raises kernel.threads-max to >= 65536 and verifies it
# BEFORE config.sh registers the runner (sp-1737ar: testenv refuses to start
# with the template's 26115).
# ---------------------------------------------------------------------------
_g="$SCRIPT_DIR/guest/start-runner.sh"
_l_set=$(grep -n 'sysctl -w "kernel.threads-max=' "$_g" | head -1 | cut -d: -f1)
_l_chk=$(grep -n 'refusing to register' "$_g" | head -1 | cut -d: -f1)
_l_cfg=$(grep -n '^\./config\.sh' "$_g" | head -1 | cut -d: -f1)
if grep -q '^MIN_THREADS_MAX=65536$' "$_g" && [ -n "$_l_set" ] && [ -n "$_l_chk" ] \
   && [ -n "$_l_cfg" ] && [ "$_l_set" -lt "$_l_cfg" ] && [ "$_l_chk" -lt "$_l_cfg" ]; then
    ok "test-38: threads-max raised and verified before the runner registers"
else
    ko "test-38: threads-max step missing or after config.sh (set=$_l_set chk=$_l_chk cfg=$_l_cfg)"
fi

# ---------------------------------------------------------------------------
# test-39: a provision that fails AFTER RunInstances still yields an
# instance-id output and does not leave the instance running (sp-3grl9x).
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
_out39="$SCRATCH/out39"
_err39="$SCRATCH/err39"
AWS_SEND_COMMAND_FAIL=1 CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2-only \
    SPILL_SSM_WAIT_SECONDS=60 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$_out39" 2>"$_err39" && _rc39=0 || _rc39=$?

if [ "$_rc39" -ne 0 ]; then
    ok "test-39: failure at SendCommand exits non-zero"
else
    ko "test-39: SendCommand failure should exit non-zero"
fi
if grep -qx 'instance-id=i-testinstance001' "$_out39"; then
    ok "test-39: instance-id output is emitted although provision failed"
else
    ko "test-39: instance-id missing after a post-launch failure (stdout: $(cat "$_out39"))"
fi
if grep -q 'terminate-instances.*i-testinstance001' "$AWS_ARGV_FILE"; then
    ok "test-39: the launched instance is terminated on failure"
else
    ko "test-39: failed provision left i-testinstance001 running (aws calls: $(cat "$AWS_ARGV_FILE"))"
fi

# A provision that succeeds must NOT terminate what it launched.
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2-only SPILL_SSM_WAIT_SECONDS=60 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>&1 || true
if ! grep -q 'terminate-instances' "$AWS_ARGV_FILE"; then
    ok "test-39: a successful provision terminates nothing"
else
    ko "test-39: successful provision terminated its instance"
fi

# No probe-passed AMI carries the recipe hash at this ref: provision must fail
# loudly, name the hash it looked for, and launch nothing.
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
_err40="$SCRATCH/err40"
AWS_IMAGES='ami-oldrecipe\tstaleoldhash\t2026-01-01T00:00:00.000Z' \
    CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2-only \
    SPILL_SSM_WAIT_SECONDS=60 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>"$_err40" && _rc40=0 || _rc40=$?
if [ "$_rc40" -ne 0 ] && grep -q "substrate-sha=$AWS_AMI_SUBSTRATE_SHA" "$_err40" \
   && grep -q 'ami-oldrecipe staleoldhash' "$_err40"; then
    ok "test-40: no AMI matching the recipe is refused, naming the hash looked for"
else
    ko "test-40: unmatched recipe not refused (rc=$_rc40; err: $(cat "$_err40"))"
fi
if ! grep -q 'run-instances' "$AWS_ARGV_FILE"; then
    ok "test-40: an unmatched recipe launches nothing"
else
    ko "test-40: unmatched recipe was launched"
fi

# Recipe A passed (older), recipe B passed (newer), consumer ref computes A:
# provision selects A, not the newest.
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
AWS_IMAGES="ami-recipeB\totherrecipe\t2026-03-01T00:00:00.000Z\nami-recipeA\t${AWS_AMI_SUBSTRATE_SHA}\t2026-02-01T00:00:00.000Z" \
    CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2-only SPILL_SSM_WAIT_SECONDS=60 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>&1 || true
if grep 'run-instances' "$AWS_ARGV_FILE" | grep -q 'ami-recipeA' \
   && ! grep 'run-instances' "$AWS_ARGV_FILE" | grep -q 'ami-recipeB'; then
    ok "test-40: the older AMI matching the ref's recipe is selected over a newer one"
else
    ko "test-40: wrong AMI selected (aws calls: $(cat "$AWS_ARGV_FILE"))"
fi

# Expired credentials: describe-images fails auth. The error must be surfaced,
# not reported as a bare "cannot find spill AMI".
_aws_real="$SCRATCH/aws.real"; cp "$AWS_BIN" "$_aws_real"
cat > "$AWS_BIN" << 'AWSAUTH'
#!/bin/sh
printf '%s\n' "$*" >> "$AWS_ARGV_FILE"
case "$1 $2" in
    "ssm get-parameters-by-path") exec AWS_REAL_PATH "$@" ;;
    "ec2 describe-instances") case "$*" in *InstanceId*) printf '%b\n' "${AWS_HOLDERS:-}"; exit 0 ;; esac
        if [ -n "${AWS_COUNT:-}" ]; then printf '%s\n' "$AWS_COUNT"; exit 0; fi ;;
esac
printf 'An error occurred (ExpiredToken) when calling the %s operation: The security token included in the request is expired\n' "$2" >&2
exit 254
AWSAUTH
sed -i "s|AWS_REAL_PATH|$_aws_real|" "$AWS_BIN"
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
_err41="$SCRATCH/err41"
AWS_COUNT=0 CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2-only \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>"$_err41" && _rc41=0 || _rc41=$?
if [ "$_rc41" -ne 0 ] && grep -q 'ExpiredToken' "$_err41"; then
    ok "test-41: a failing describe-images surfaces the AWS error"
else
    ko "test-41: AWS error swallowed (rc=$_rc41; err: $(cat "$_err41"))"
fi

# A failing describe-instances during the ceiling wait is an error, not "0 running".
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
_err42="$SCRATCH/err42"
CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2-only \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>"$_err42" && _rc42=0 || _rc42=$?
if [ "$_rc42" -ne 0 ] && grep -q 'ExpiredToken' "$_err42" && ! grep -q 'describe-images' "$AWS_ARGV_FILE"; then
    ok "test-42: failed instance count aborts instead of reading as zero"
else
    ko "test-42: failed count treated as zero (rc=$_rc42; err: $(cat "$_err42"))"
fi

# Ceiling wait is capped below the session: ceiling full, session budget 0.
AWS_COUNT=2
export AWS_COUNT
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
_err43="$SCRATCH/err43"
SPILL_MAX_INSTANCES=2 SPILL_SESSION_SECONDS=0 CAPACITY_POLL=1 CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=3600 SPILL=ec2-only \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>"$_err43" && _rc43=0 || _rc43=$?
unset AWS_COUNT
if [ "$_rc43" -ne 0 ] && grep -q 'below the 0s AWS session' "$_err43"; then
    ok "test-43: ceiling wait is capped below the AWS session"
else
    ko "test-43: ceiling wait not capped (rc=$_rc43; err: $(cat "$_err43"))"
fi

# sp-3lkson: with the EC2 ceiling full and Proxmox capacity appearing mid-wait,
# provision places the runner on Proxmox instead of waiting out the ceiling.
# Proxmox starts full (128 GiB allocated) and is freed only once provision has
# logged that it is waiting on the ceiling, so the test does not race a timer.
AWS_COUNT=2
export AWS_COUNT
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
_alloc44="$SCRATCH/alloc44"; printf '131072' > "$_alloc44"
_out44="$SCRATCH/out44"; _err44="$SCRATCH/err44"; : > "$_err44"
( for _i in $(seq 1 600); do
      grep -q 'EC2 spill ceiling reached' "$_err44" 2>/dev/null && break
      sleep 0.1
  done
  printf '0' > "$_alloc44" ) &
_bg44=$!
AWS_HOLDERS='i-abc1\trun-1\towner-repo' CURL_ALLOC_FILE="$_alloc44" REPO_SLUG="owner/repo" SPILL_MAX_INSTANCES=2 CAPACITY_POLL=1 \
    CAPACITY_TIMEOUT=3600 SPILL_AFTER_SECONDS=1 SPILL=ec2 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$_out44" 2>"$_err44" && _rc44=0 || _rc44=$?
wait "$_bg44" 2>/dev/null || true
unset AWS_COUNT
if grep -q 'spill instances holding the ceiling.*i-abc1 run-1 owner-repo' "$_err44"; then
    ok "test-ceiling-holders: the ceiling wait lists the spill instances by id, runner and repo"
else
    ko "test-ceiling-holders: ceiling wait does not name its holders (err: $(cat "$_err44"))"
fi
if [ "$_rc44" -eq 0 ] && grep -q '^vmid=[0-9]' "$_out44" && ! grep -q 'backend=ec2' "$_out44" \
   && grep -q 'EC2 spill ceiling reached' "$_err44" && grep -q 'Proxmox capacity freed' "$_err44" \
   && ! grep -q 'run-instances' "$AWS_ARGV_FILE"; then
    ok "test-ceiling-recheck: a full EC2 ceiling does not stop a freed Proxmox from taking the runner"
else
    ko "test-ceiling-recheck: runner not placed on Proxmox (rc=$_rc44; out: $(cat "$_out44"); err: $(cat "$_err44"))"
fi

# The ceiling counts only this repo's spill instances: the describe-instances
# filter carries the repo tag, and run-instances stamps it.
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
_aws_real2="$SCRATCH/aws.real2"; cp "$AWS_BIN" "$_aws_real2"
cp "$_aws_real" "$AWS_BIN"
REPO_SLUG="owner/repo" CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2-only SPILL_SSM_WAIT_SECONDS=60 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>&1 || true
if grep 'describe-instances' "$AWS_ARGV_FILE" | grep -q 'tag:ephemeral-ci:repo,Values=repo-owner-repo' \
   && grep 'run-instances' "$AWS_ARGV_FILE" | grep -q 'Key=ephemeral-ci:repo,Value=repo-owner-repo'; then
    ok "test-ceiling-repo: ceiling counts by, and launch stamps, the repo tag"
else
    ko "test-ceiling-repo: repo tag missing (aws calls: $(cat "$AWS_ARGV_FILE"))"
fi
cp "$_aws_real2" "$AWS_BIN"

# ---------------------------------------------------------------------------
# Test 44 -- per-repo runner size (sp-wwihwm)
#   memory-mib / cores are PUT to the clone's config before start, and the
#   capacity check uses the requested size instead of the template's.
# ---------------------------------------------------------------------------
export CURL_NODE_TOTAL_MIB=131072
export CURL_TEMPLATE_MIB=6144
export CAPACITY_POLL=1
export CAPACITY_TIMEOUT=3

_config_put_has() {   # a PUT to .../config whose record carries the exact arg
    awk -v a="$1" '
        /^---$/ { if (isput && hasa) { found = 1 }; isput = 0; hasa = 0; next }
        /\/config$/ { isc = 1 }
        $0 == "PUT" { isput = 1 }
        $0 == a { hasa = 1 }
        END { exit(found ? 0 : 1) }' "$CURL_ARGV_FILE" 2>/dev/null
}

rm -f "$CURL_ARGV_FILE"
RUNNER_MEMORY_MIB=16384 RUNNER_CORES=8 run_provision valid-label test-token https://github.com/owner/repo >/dev/null
if _config_put_has "memory=16384" && _config_put_has "cores=8"; then
    ok "test-44: provision sets the requested memory and cores on the clone"
else
    ko "test-44: no config PUT carrying memory=16384 / cores=8"
fi

rm -f "$CURL_ARGV_FILE"
run_provision valid-label test-token https://github.com/owner/repo >/dev/null
if grep -q '^memory=' "$CURL_ARGV_FILE" 2>/dev/null; then
    ko "test-44: memory set although none was requested"
else
    ok "test-44: default leaves the template's size alone"
fi

# Capacity: 131072 - 8192 reserve - 100000 alloc = 22784 free. The 6144 template
# fits; a 32768 request must not, which proves the request is what is counted.
rm -f "$CURL_ARGV_FILE"
CURL_NODE_ALLOC_MIB=100000 run_provision valid-label test-token https://github.com/owner/repo >/dev/null
grep -qxF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null \
    && ok "test-44: control: the template-sized runner fits" \
    || ko "test-44: control: template-sized runner did not clone"
rm -f "$CURL_ARGV_FILE"
CURL_NODE_ALLOC_MIB=100000 RUNNER_MEMORY_MIB=32768 bash "$PROVISION" valid-label test-token \
    https://github.com/owner/repo >/dev/null 2>&1 && _rc44=0 || _rc44=$?
if [ "$_rc44" -ne 0 ] && ! grep -qF 'pool=ephemeral-ci' "$CURL_ARGV_FILE" 2>/dev/null; then
    ok "test-44: capacity check uses the requested memory, not the template's"
else
    ko "test-44: a 32768 MiB request cloned onto 22784 MiB free (rc=$_rc44)"
fi

RUNNER_MEMORY_MIB=lots bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>&1 && ko "test-44: non-numeric memory accepted" || ok "test-44: non-numeric memory refused"
SPILL_INSTANCE_TYPE=m5.large bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >/dev/null 2>&1 && ko "test-44: disallowed instance family accepted" || ok "test-44: disallowed instance family refused"
unset CURL_NODE_TOTAL_MIB CURL_TEMPLATE_MIB CAPACITY_POLL CAPACITY_TIMEOUT

# ---------------------------------------------------------------------------
# Test 45 -- a clone whose guest agent never answers is destroyed and retried
# once; a second failure spills to EC2 when enabled, else fails naming both
# attempts (sp-g0rbff)
# ---------------------------------------------------------------------------
export AGENT_TIMEOUT=2

# (a) first clone's agent never answers, second does: retry succeeds on Proxmox.
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
CURL_AGENT_PING_FAIL_CLONES=1 bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$SCRATCH/out45a" 2>"$SCRATCH/err45a" && _rc45a=0 || _rc45a=$?
[ "$_rc45a" -eq 0 ] && ok "test-45a: retry after a dead agent succeeds" \
    || ko "test-45a: retry failed (rc=$_rc45a; err: $(tail -5 "$SCRATCH/err45a"))"
[ "$(grep -c '/clone$' "$CURL_ARGV_FILE")" -eq 2 ] && ok "test-45a: cloned exactly twice" \
    || ko "test-45a: expected 2 clones, got $(grep -c '/clone$' "$CURL_ARGV_FILE")"
grep -q 'purge=1' "$CURL_ARGV_FILE" && ok "test-45a: stuck VM destroyed" || ko "test-45a: stuck VM not destroyed"
grep -q '^backend=proxmox$' "$SCRATCH/out45a" && ok "test-45a: stays on proxmox" || ko "test-45a: backend not proxmox"
[ "$(grep -c '^vmid=' "$SCRATCH/out45a")" -eq 1 ] && ok "test-45a: vmid emitted once" || ko "test-45a: vmid emitted $(grep -c '^vmid=' "$SCRATCH/out45a") times"
grep -q 'timed out waiting for guest agent' "$SCRATCH/err45a" && ok "test-45a: timeout logged" || ko "test-45a: timeout not logged"

# (b) both fail, spill enabled: EC2 path. Test 41 swapped in an expired-credentials
# aws stub; put the working one back.
cp "$_aws_real" "$AWS_BIN"
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
CURL_AGENT_PING_FAIL=1 SPILL=ec2 SPILL_SSM_WAIT_SECONDS=60 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$SCRATCH/out45b" 2>"$SCRATCH/err45b" && _rc45b=0 || _rc45b=$?
[ "$_rc45b" -eq 0 ] && ok "test-45b: second failure with spill succeeds" \
    || ko "test-45b: failed (rc=$_rc45b; err: $(tail -5 "$SCRATCH/err45b"))"
[ "$(grep -c '/clone$' "$CURL_ARGV_FILE")" -eq 2 ] && ok "test-45b: cloned exactly twice before spilling" \
    || ko "test-45b: expected 2 clones"
grep -q '^backend=ec2$' "$SCRATCH/out45b" && ok "test-45b: backend=ec2" || ko "test-45b: backend not ec2"
grep -q 'run-instances' "$AWS_ARGV_FILE" 2>/dev/null && ok "test-45b: EC2 instance launched" || ko "test-45b: no run-instances"

# (c) both fail, spill off: fails naming both attempts, no EC2.
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
CURL_AGENT_PING_FAIL=1 bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$SCRATCH/out45c" 2>"$SCRATCH/err45c" && _rc45c=0 || _rc45c=$?
[ "$_rc45c" -ne 0 ] && ok "test-45c: both attempts failing without spill exits non-zero" || ko "test-45c: exited zero"
grep -q 'boot attempt 1/2' "$SCRATCH/err45c" && grep -q 'boot attempt 2/2' "$SCRATCH/err45c" \
    && grep -q 'after 2 clone attempts' "$SCRATCH/err45c" \
    && ok "test-45c: failure names both attempts" || ko "test-45c: attempts not named: $(tail -5 "$SCRATCH/err45c")"
! grep -q 'run-instances' "$AWS_ARGV_FILE" 2>/dev/null && ok "test-45c: no EC2 launch" || ko "test-45c: EC2 launched with spill off"
export AGENT_TIMEOUT=5

# ---------------------------------------------------------------------------
# Test 46 (sp-ht90zd): a running round VM holds the hypervisor. spill=ec2 goes
# straight to EC2 without a clone and logs why; with none active it uses
# Proxmox; spill off waits (and here times out) rather than share.
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
CURL_ROUND_VM=777 CAPACITY_TIMEOUT=600 SPILL=ec2 SPILL_SSM_WAIT_SECONDS=60 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$SCRATCH/out46a" 2>"$SCRATCH/err46a" && _rc46a=0 || _rc46a=$?
[ "$_rc46a" -eq 0 ] && grep -q '^backend=ec2' "$SCRATCH/out46a" \
    && ok "test-46a: round VM active + spill=ec2 chooses EC2" || ko "test-46a: not EC2 (rc=$_rc46a): $(tail -5 "$SCRATCH/err46a")"
grep -q 'spilled: round VM 777 active' "$SCRATCH/err46a" \
    && ok "test-46a: decision logged" || ko "test-46a: no 'spilled: round VM 777 active' log"
! grep -q '/clone' "$CURL_ARGV_FILE" 2>/dev/null \
    && ok "test-46a: Proxmox clone never attempted" || ko "test-46a: Proxmox clone attempted"
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
SPILL=ec2 SPILL_SSM_WAIT_SECONDS=60 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$SCRATCH/out46b" 2>"$SCRATCH/err46b" && _rc46b=0 || _rc46b=$?
[ "$_rc46b" -eq 0 ] && ! grep -q '^backend=ec2' "$SCRATCH/out46b" && grep -q '/clone' "$CURL_ARGV_FILE" \
    && ok "test-46b: no round VM chooses Proxmox" || ko "test-46b: did not use Proxmox (rc=$_rc46b)"
! grep -q 'run-instances' "$AWS_ARGV_FILE" 2>/dev/null \
    && ok "test-46b: no EC2 launch" || ko "test-46b: EC2 launched"
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
CURL_ROUND_VM=777 CAPACITY_TIMEOUT=0 SPILL=off \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$SCRATCH/out46c" 2>"$SCRATCH/err46c" && _rc46c=0 || _rc46c=$?
[ "$_rc46c" -ne 0 ] && grep -q 'round VM 777' "$SCRATCH/err46c" && ! grep -q '/clone' "$CURL_ARGV_FILE" 2>/dev/null \
    && ok "test-46c: spill off waits on the round VM, no clone" || ko "test-46c: spill off did not wait (rc=$_rc46c)"

# ---------------------------------------------------------------------------
# Test 47: the per-run record (sp-i6qrxk)
#   47a: one refused launch then a success -> a parseable run-record= line with
#        the instance type, vCPUs, market, a non-zero capacity wait and the
#        refusal reason; the stderr log line opens with its own UTC stamp only
#        on failure, so here it is the stdout record that carries it
#   47b: a Proxmox run records backend proxmox with no instance type
#   47c: finish adds the register wait and logs the stamped line
# ---------------------------------------------------------------------------
rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE" "${TMPDIR:-/tmp}/ri-count"
CURL_NODE_ALLOC_MIB=131072 CAPACITY_TIMEOUT=0 SPILL=ec2 SPILL_SSM_WAIT_SECONDS=60 \
    SPILL_INSTANCE_TYPE=c7i.4xlarge REPO_SLUG=owner/repo GITHUB_RUN_ID=4242 \
    AWS_RUN_INSTANCES_FAIL_N=1 AWS_RUN_INSTANCES_FAIL_SLEEP=1 \
    bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$SCRATCH/out47a" 2>"$SCRATCH/err47a" && _rc47a=0 || _rc47a=$?
rm -f "${TMPDIR:-/tmp}/ri-count"
_rec47a="$(sed -n 's/^run-record=//p' "$SCRATCH/out47a")"
[ "$(printf '%s\n' "$_rec47a" | grep -c .)" -eq 1 ] \
    && ok "test-47a: exactly one run-record= line on stdout" || ko "test-47a: run-record= lines: '$_rec47a' (rc=$_rc47a)"
_chk47a="$(RR="$_rec47a" python3 -c '
import json, os
r = json.loads(os.environ["RR"])
assert r["event"] == "provision" and r["backend"] == "ec2", r
assert r["instance_type"] == "c7i.4xlarge" and r["vcpus"] == 16, r
assert r["market"] == "spot" and r["outcome"] == "ok", r
assert r["repo"] == "owner/repo" and r["run_id"] == "4242" and r["label"] == "valid-label", r
assert r["capacity_wait_s"] >= 1, r
assert len(r["refusals"]) == 1 and r["refusals"][0]["reason"] == "InsufficientInstanceCapacity", r
assert r["instance_id"] == "i-testinstance001", r
print("ok")' 2>&1)"
[ "$_chk47a" = "ok" ] && ok "test-47a: record parses with type, vCPUs, capacity wait and refusal reason" \
    || ko "test-47a: bad record: $_chk47a ($_rec47a)"

rm -f "$CURL_ARGV_FILE" "$AWS_ARGV_FILE"
SPILL=off bash "$PROVISION" valid-label test-token https://github.com/owner/repo \
    >"$SCRATCH/out47b" 2>"$SCRATCH/err47b" && _rc47b=0 || _rc47b=$?
_rec47b="$(sed -n 's/^run-record=//p' "$SCRATCH/out47b")"
RR="$_rec47b" python3 -c '
import json, os
r = json.loads(os.environ["RR"])
assert r["backend"] == "proxmox" and r["instance_type"] is None and r["refusals"] == [], r
assert r["outcome"] == "ok" and r["vmid"], r' 2>/dev/null \
    && ok "test-47b: Proxmox run records backend proxmox" || ko "test-47b: bad Proxmox record: '$_rec47b' (rc=$_rc47b)"

_fin47="$(GITHUB_OUTPUT="$SCRATCH/gho47" bash "$SCRIPT_DIR/run-record.sh" finish "$_rec47a" 37 ok 2>&1 >/dev/null)"
printf '%s\n' "$_fin47" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z ephemeral-ci-run-record \{' \
    && grep -q '"register_s":37' "$SCRATCH/gho47" \
    && ok "test-47c: finish logs a self-stamped line and publishes register_s" || ko "test-47c: finish output: $_fin47"

_fin47d="$(GITHUB_OUTPUT="$SCRATCH/gho47d" bash "$SCRIPT_DIR/run-record.sh" finish "$_rec47a" 5 ok online 2>/dev/null >/dev/null; cat "$SCRATCH/gho47d")"
_fin47e="$(GITHUB_OUTPUT="$SCRATCH/gho47e" bash "$SCRIPT_DIR/run-record.sh" finish "$_rec47a" 5 ok 2>/dev/null >/dev/null; cat "$SCRATCH/gho47e")"
printf '%s\n' "$_fin47d" | grep -Eq '"registered_at":"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z"' \
    && printf '%s\n' "$_fin47d" | grep -q '"registered_status":"online"' \
    && ! printf '%s\n' "$_fin47e" | grep -q 'registered_' \
    && printf '%s\n' "$_fin47e" | grep -q '"register_s":5' \
    && ok "test-47d: finish with a status stamps registered_at/status; three arguments do not" \
    || ko "test-47d: finish status: '$_fin47d' / '$_fin47e'"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
total=$(( pass + fail ))
echo ""
echo "Results: $pass passed, $fail failed, $total total"
[ "$fail" -eq 0 ]
