#!/usr/bin/env bash
# ==============================================================================
# T3 & T4 — Real Docker Runtime Integration & Connectivity Qualification Suite
# (IT01-IT17, NET01-NET04) — Hardened for R01, R06, R07, R09, R10, R12, R15
#
# Safety & Qualification Guarantees:
#   - R01 / R12: Requires dedicated disposable namespace (`kiq-pr01-it-*`),
#     collision-resistant Run ID, rejects any pre-existing containers/networks/
#     volumes, writes an exclusive per-run ownership manifest (O_CREAT|O_EXCL),
#     and binds IT17 + automatic purge strictly to the verified current run.
#   - R10: Single idempotent global finalization handler covering normal exit,
#     unexpected shell errors (ERR), EXIT, INT, and TERM without recursion;
#     preserves original failure reason & exit code, saves evidence before
#     cleanup, preserves manifest on cleanup failure, and never purges when
#     ownership cannot be verified.
#     Note: SIGKILL (kill -9) or abrupt host failure cannot invoke shell traps;
#     manual recovery after SIGKILL requires inspecting the preserved manifest
#     in ${IT_MANIFEST_DIR:-${TMPDIR:-/tmp}/kiq-pr01-it-manifests} and running:
#       ./scripts/stop-cluster.sh purge --confirm-project <project> \
#         --run-manifest <manifest> --run-id <run_id>
#     Legacy manifests created prior to F01 (lacking docker_daemon_id) are
#     rejected by --run-manifest; operators must verify the target Docker daemon
#     manually and recover with --confirm-project <project> --confirm-volume-only.
#   - R06: Explicit clean-shell initialization & dynamic profile IT14 checks.
#   - R07 / R15: Structured JSON assertions for NET04, exact drift & restore
#     verification for IT09, single status per required ID, unauthorized SKIPPED
#     treated as incomplete, and distinct exit 3 (QUALIFICATION_PENDING).
#
# Exit codes:
#   0   - ALL 21 required tests PASSED (0 FAIL, 0 BLOCKED, 0 NOT_RUN, 0 SKIPPED)
#   1   - One or more tests FAILED, unexpected shell error, or cleanup failed
#   2   - Usage, namespace, ownership collision, or pre-existing resource error
#   3   - Qualification PENDING (0 FAIL, but required tests BLOCKED/NOT_RUN/SKIPPED)
#   130 - Interrupted by SIGINT (finalized and cleaned up)
#   143 - Terminated by SIGTERM (finalized and cleaned up)
# ==============================================================================

set -Eeuo pipefail
# Preserve original stdout on fd 3 so finalize_run never loses summary output if
# an unexpected error occurs inside a `>/dev/null` redirected function call (R10).
exec 3>&1

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

# shellcheck source=scripts/lib/runtime.sh
. "${REPO_ROOT}/scripts/lib/runtime.sh"

# 1. Collision-resistant Run ID & mandatory disposable namespace enforcement (R01)
TEST_TS="$(date -u +%Y%m%d%H%M%S)"
RUN_RAND="$(python3 -c 'import secrets; print(secrets.token_hex(4))' 2>/dev/null || printf "%04x%04x" "$RANDOM" "$RANDOM")"
TEST_RUN_ID="${TEST_TS}-$$-${RUN_RAND}"

TARGET_PROJECT="${IT_PROJECT_NAME:-kiq-pr01-it-${TEST_RUN_ID}}"
if ! [[ "$TARGET_PROJECT" =~ ^kiq-pr01-it-[a-z0-9][a-z0-9_-]*$ ]]; then
    kiq_log_err "Refusing non-disposable project name '${TARGET_PROJECT}': integration runner requires namespace prefix 'kiq-pr01-it-' (R01)."
    exit 2
fi

export COMPOSE_PROJECT_NAME="$TARGET_PROJECT"
export PROFILE="${IT_PROFILE:-local-dev}"
export EXTERNAL_KAFKA_1_HOST="${IT_EXTERNAL_HOST:-localhost}"
export EXTERNAL_KAFKA_2_HOST="${IT_EXTERNAL_HOST:-localhost}"
export EXTERNAL_KAFKA_3_HOST="${IT_EXTERNAL_HOST:-localhost}"
export EXTERNAL_KAFKA_1_PORT="${IT_KAFKA_1_PORT:-19192}"
export EXTERNAL_KAFKA_2_PORT="${IT_KAFKA_2_PORT:-19193}"
export EXTERNAL_KAFKA_3_PORT="${IT_KAFKA_3_PORT:-19194}"
export ZK_1_HOST_PORT="${IT_ZK_1_PORT:-12181}"
export ZK_2_HOST_PORT="${IT_ZK_2_PORT:-12182}"
export ZK_3_HOST_PORT="${IT_ZK_3_PORT:-12183}"
export KAFKA_1_JMX_HOST_PORT="${IT_JMX_1_PORT:-19999}"
export KAFKA_2_JMX_HOST_PORT="${IT_JMX_2_PORT:-20000}"
export KAFKA_3_JMX_HOST_PORT="${IT_JMX_3_PORT:-20001}"
export KAFKA_UI_HOST_PORT="${IT_UI_PORT:-18080}"
export JMX_EXPORTER_HOST_PORT="${IT_JMX_EXP_PORT:-15556}"
export SUBNET="${IT_SUBNET:-172.29.0.0/16}"

# 2. Explicit clean-shell runtime initialization (R06)
kiq_load_runtime_config
kiq_validate_config
kiq_detect_compose_cmd

# Manifest & evidence locations
MANIFEST_DIR="${IT_MANIFEST_DIR:-${TMPDIR:-/tmp}/kiq-pr01-it-manifests}"
EVIDENCE_DIR="${IT_EVIDENCE_DIR:-${TMPDIR:-/tmp}/kiq-pr01-it-evidence}/${COMPOSE_PROJECT_NAME}"
MANIFEST_FILE="${MANIFEST_DIR}/${COMPOSE_PROJECT_NAME}.json"
mkdir -p "$MANIFEST_DIR"

OWNED_BY_CURRENT_RUN=false
MUTATION_STARTED=false
IT_PURGED=false
CLEANUP_FAILED=false
FINALIZED=false
PRE_OWNERSHIP_EXIT_CODE=""
CURRENT_TEST_ID=""
UNEXPECTED_ERROR=false
UNEXPECTED_ERROR_REASON=""
SIGNAL_NAME=""
SIGNAL_EXIT_CODE=0

ALL_TEST_IDS="IT01 IT02 IT03 IT04 IT05 IT06 IT07 IT08 IT09 IT10 IT11 IT12 IT13 IT14 IT15 IT16 IT17 NET01 NET02 NET03 NET04"
STATUS_LEDGER=""

has_test_status() {
    local tid="$1"
    printf "%s\n" "$STATUS_LEDGER" | awk -F'\t' -v id="$tid" '$1 == id {found=1; exit} END {exit found ? 0 : 1}'
}

set_test_status() {
    local tid="$1"
    local st="$2"
    local msg="$3"
    msg="$(printf "%s" "$msg" | tr '\t\r\n' '   ')"
    STATUS_LEDGER="$(printf "%s" "$STATUS_LEDGER" | awk -F'\t' -v id="$tid" '$1 != id')"
    if [ -n "$STATUS_LEDGER" ]; then
        STATUS_LEDGER="${STATUS_LEDGER}"$'\n'"${tid}"$'\t'"${st}"$'\t'"${msg}"
    else
        STATUS_LEDGER="${tid}"$'\t'"${st}"$'\t'"${msg}"
    fi
    case "$st" in
        PASS)    printf "[PASS]    %s — %s\n" "$tid" "$msg" ;;
        FAIL)    printf "[FAIL]    %s — %s\n" "$tid" "$msg" >&2 ;;
        BLOCKED) printf "[BLOCKED] %s — %s\n" "$tid" "$msg" ;;
        NOT_RUN) printf "[NOT_RUN] %s — %s\n" "$tid" "$msg" ;;
        SKIPPED) printf "[SKIPPED] %s — %s\n" "$tid" "$msg" ;;
    esac
}

mark_remaining_status() {
    local status="$1"
    local reason="$2"
    local tid
    for tid in $ALL_TEST_IDS; do
        if ! has_test_status "$tid"; then
            set_test_status "$tid" "$status" "$reason"
        fi
    done
}

# 3. Pre-existing resource & concurrent run collision gate (R01)
verify_fresh_disposable_project() {
    local existing_c existing_n existing_v
    if ! existing_c="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps -a \
        --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
        --format '{{.Names}} ({{.State}})' 2>&1)"; then
        kiq_log_err "Failed to check pre-existing containers for '${COMPOSE_PROJECT_NAME}': ${existing_c}"
        return 2
    fi
    if [ -n "$existing_c" ]; then
        kiq_log_err "Refusing to adopt existing project '${COMPOSE_PROJECT_NAME}': pre-existing container(s) found:"
        printf "%s\n" "$existing_c" >&2
        return 2
    fi

    if ! existing_n="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" network ls --format '{{.Name}}' 2>&1)"; then
        kiq_log_err "Failed to check pre-existing networks for '${COMPOSE_PROJECT_NAME}': ${existing_n}"
        return 2
    fi
    local proj_net
    proj_net="$(kiq_project_network_name)"
    if printf "%s\n" "$existing_n" | awk -v n="$proj_net" '$0 == n {found=1; exit} END {exit found ? 0 : 1}'; then
        kiq_log_err "Refusing to adopt existing project '${COMPOSE_PROJECT_NAME}': network '${proj_net}' already exists."
        return 2
    fi

    if ! existing_v="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls --format '{{.Name}}' 2>&1)"; then
        kiq_log_err "Failed to check pre-existing volumes for '${COMPOSE_PROJECT_NAME}': ${existing_v}"
        return 2
    fi
    local colliding_vols
    colliding_vols="$(printf "%s\n" "$existing_v" | awk -v p="${COMPOSE_PROJECT_NAME}_" 'index($0, p) == 1 {print}')"
    if [ -n "$colliding_vols" ]; then
        kiq_log_err "Refusing to adopt existing project '${COMPOSE_PROJECT_NAME}': pre-existing volume(s) found:"
        printf "%s\n" "$colliding_vols" >&2
        return 2
    fi
    local labeled_vols
    if ! labeled_vols="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls \
        --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
        --format '{{.Name}}' 2>&1)"; then
        kiq_log_err "Failed to check labeled volumes for '${COMPOSE_PROJECT_NAME}': ${labeled_vols}"
        return 2
    fi
    if [ -n "$labeled_vols" ]; then
        kiq_log_err "Refusing to adopt existing project '${COMPOSE_PROJECT_NAME}': labeled volume(s) already exist:"
        printf "%s\n" "$labeled_vols" >&2
        return 2
    fi

    # Resolve verified Docker daemon identity BEFORE creating the ownership manifest (F01)
    local current_daemon_id=""
    if ! current_daemon_id="$(kiq_get_docker_daemon_id)"; then
        kiq_log_err "Refusing to create run ownership manifest: unable to establish verified Docker daemon identity"
        return 2
    fi

    # Atomic exclusive manifest creation (O_CREAT | O_EXCL) bound to Docker daemon ID (F01)
    if ! python3 -c '
import json, os, sys
manifest_path, run_id, project, repo_root, daemon_id, ts = sys.argv[1:7]
flags = os.O_CREAT | os.O_EXCL | os.O_WRONLY
try:
    fd = os.open(manifest_path, flags, 0o600)
except FileExistsError:
    print(f"Concurrent run collision: manifest already exists at {manifest_path}", file=sys.stderr)
    sys.exit(2)
with os.fdopen(fd, "w") as f:
    json.dump({
        "run_id": run_id,
        "project": project,
        "repo_root": repo_root,
        "docker_daemon_id": daemon_id,
        "created_at_utc": ts,
        "owned_by_current_run": True,
    }, f, indent=2)
' "$MANIFEST_FILE" "$TEST_RUN_ID" "$COMPOSE_PROJECT_NAME" "$REPO_ROOT" "$current_daemon_id" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; then
        return 2
    fi

    OWNED_BY_CURRENT_RUN=true
    return 0
}

save_failure_evidence() {
    mkdir -p "$EVIDENCE_DIR"
    printf "%s\n" "$STATUS_LEDGER" > "${EVIDENCE_DIR}/ledger.tsv"
    if [ -n "$UNEXPECTED_ERROR_REASON" ]; then
        printf "%s\n" "$UNEXPECTED_ERROR_REASON" > "${EVIDENCE_DIR}/unexpected_error.txt"
    fi
    if [ -n "$SIGNAL_NAME" ]; then
        printf "Interrupted by SIG%s (exit=%s)\n" "$SIGNAL_NAME" "$SIGNAL_EXIT_CODE" > "${EVIDENCE_DIR}/signal.txt"
    fi
    kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps -a \
        --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
        --format '{{.Names}}\t{{.State}}\t{{.Status}}' > "${EVIDENCE_DIR}/containers.tsv" 2>&1 || true
    kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" logs --tail=50 > "${EVIDENCE_DIR}/compose_tail.log" 2>&1 || true
    kiq_log_warn "Failed-run diagnostic evidence preserved in: ${EVIDENCE_DIR}"
}

cleanup_disposable() {
    if [ "$OWNED_BY_CURRENT_RUN" != "true" ]; then
        return 0
    fi

    # Verify manifest still matches THIS exact run before touching anything (R10, R12)
    if ! kiq_verify_run_manifest "$MANIFEST_FILE" "$TEST_RUN_ID"; then
        kiq_log_err "Ownership manifest verification failed at cleanup time (${MANIFEST_FILE}); refusing automatic purge"
        CLEANUP_FAILED=true
        return 1
    fi

    # Save diagnostic evidence BEFORE cleanup whenever any failure/error/signal occurred (R10)
    if [ "$UNEXPECTED_ERROR" = "true" ] || [ -n "$SIGNAL_NAME" ] || \
       printf "%s\n" "$STATUS_LEDGER" | awk -F'\t' '$2 == "FAIL" {found=1; exit} END {exit found ? 0 : 1}'; then
        save_failure_evidence
    fi

    if [ "$IT_PURGED" = "true" ] || [ "$MUTATION_STARTED" != "true" ]; then
        rm -f "$MANIFEST_FILE"
        return 0
    fi

    if [ "${IT_KEEP_ON_FAILURE:-false}" = "true" ]; then
        kiq_log_warn "IT_KEEP_ON_FAILURE=true: preserving disposable project '${COMPOSE_PROJECT_NAME}' and manifest '${MANIFEST_FILE}'."
        return 0
    fi

    printf "\n--- Cleaning up run-owned disposable project '%s' (run_id=%s) ---\n" "$COMPOSE_PROJECT_NAME" "$TEST_RUN_ID"
    if ! "${REPO_ROOT}/scripts/stop-cluster.sh" purge \
        --confirm-project "$COMPOSE_PROJECT_NAME" \
        --run-manifest "$MANIFEST_FILE" \
        --run-id "$TEST_RUN_ID"; then
        kiq_log_err "CLEANUP FAILURE: Failed to purge disposable test project '${COMPOSE_PROJECT_NAME}'; manifest preserved at '${MANIFEST_FILE}' for manual recovery"
        CLEANUP_FAILED=true
        return 1
    fi
    IT_PURGED=true
    rm -f "$MANIFEST_FILE"
    return 0
}

# Global ERR / INT / TERM / EXIT handlers (R10)
on_err() {
    local err_rc="$1"
    local err_line="$2"
    local err_cmd="$3"
    if [ "$FINALIZED" = "true" ]; then
        return 0
    fi
    err_cmd="$(printf "%s" "$err_cmd" | tr '\r\n' '  ' | cut -c1-120)"
    UNEXPECTED_ERROR=true
    UNEXPECTED_ERROR_REASON="Unexpected command failure at line ${err_line} (exit=${err_rc}): ${err_cmd}"
    kiq_log_err "$UNEXPECTED_ERROR_REASON"
    if [ -n "$CURRENT_TEST_ID" ] && ! has_test_status "$CURRENT_TEST_ID"; then
        set_test_status "$CURRENT_TEST_ID" "FAIL" "$UNEXPECTED_ERROR_REASON"
    fi
}

on_signal() {
    local sig="$1"
    local sig_code="$2"
    if [ "$FINALIZED" = "true" ]; then
        return 0
    fi
    SIGNAL_NAME="$sig"
    SIGNAL_EXIT_CODE="$sig_code"
    kiq_log_err "Received SIG${sig} during test '${CURRENT_TEST_ID:-init}'; finalizing and cleaning up run-owned resources..."
    if [ -n "$CURRENT_TEST_ID" ] && ! has_test_status "$CURRENT_TEST_ID"; then
        set_test_status "$CURRENT_TEST_ID" "FAIL" "Interrupted by SIG${sig}"
    fi
    exit "$sig_code"
}

finalize_run() {
    local trap_rc=$?
    if [ "$FINALIZED" = "true" ]; then
        return 0
    fi
    FINALIZED=true
    trap - EXIT ERR INT TERM
    set +e
    # Restore original stdout in case error occurred inside a redirected function call (preserve stderr!)
    exec 1>&3

    # Early exit before ownership manifest was established (e.g., R01 pre-existing resource rejection)
    if [ -n "$PRE_OWNERSHIP_EXIT_CODE" ]; then
        exit "$PRE_OWNERSHIP_EXIT_CODE"
    fi

    # Record all remaining unexecuted required IDs explicitly (R10)
    if [ -n "$SIGNAL_NAME" ]; then
        mark_remaining_status "NOT_RUN" "Aborted after SIG${SIGNAL_NAME}"
    elif [ "$UNEXPECTED_ERROR" = "true" ]; then
        mark_remaining_status "NOT_RUN" "Aborted after unexpected failure in ${CURRENT_TEST_ID:-runner}"
    else
        mark_remaining_status "NOT_RUN" "Not executed"
    fi

    local cleanup_rc=0
    cleanup_disposable || cleanup_rc=$?
    if [ "$cleanup_rc" -ne 0 ]; then
        CLEANUP_FAILED=true
    fi

    local summary_rc=0
    python3 -c '
import sys
all_ids = sys.argv[1].split()
raw = sys.argv[2]
cleanup_failed = (sys.argv[3] == "true")
unexpected_err = (sys.argv[4] == "true")
sig_name = sys.argv[5]
sig_code = int(sys.argv[6])

seen = {}
for line in raw.splitlines():
    if not line.strip():
        continue
    parts = line.split("\t", 2)
    if len(parts) >= 2:
        seen[parts[0]] = (parts[1], parts[2] if len(parts) > 2 else "")

counts = {"PASS": 0, "FAIL": 0, "BLOCKED": 0, "NOT_RUN": 0, "SKIPPED": 0}
for tid in all_ids:
    st, _ = seen.get(tid, ("NOT_RUN", "not executed"))
    counts[st] = counts.get(st, 0) + 1

print("\n=== T3/T4 Qualification Summary ===")
print(
    "PASS={PASS} FAIL={FAIL} BLOCKED={BLOCKED} NOT_RUN={NOT_RUN} SKIPPED={SKIPPED}".format(**counts)
)
if cleanup_failed:
    print("Verdict: FAIL (cleanup failure occurred; ownership manifest preserved)")
    sys.exit(1)
if sig_name:
    print(f"Verdict: FAIL (interrupted by SIG{sig_name})")
    sys.exit(sig_code if sig_code > 0 else 1)
if unexpected_err or counts["FAIL"] > 0:
    print("Verdict: FAIL")
    sys.exit(1)
if counts["BLOCKED"] > 0 or counts["NOT_RUN"] > 0 or counts["SKIPPED"] > 0:
    print("Verdict: QUALIFICATION_PENDING (required tests remain BLOCKED, NOT_RUN, or SKIPPED)")
    sys.exit(3)
print("Verdict: PASS (all required runtime and connectivity tests passed)")
sys.exit(0)
' "$ALL_TEST_IDS" "$STATUS_LEDGER" "$CLEANUP_FAILED" "$UNEXPECTED_ERROR" "$SIGNAL_NAME" "$SIGNAL_EXIT_CODE" || summary_rc=$?

    exit "$summary_rc"
}

trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR
trap 'on_signal INT 130' INT
trap 'on_signal TERM 143' TERM
trap 'finalize_run' EXIT

printf "=== KIQ-PR01 Real Docker Runtime Qualification ===\n"
printf "Project:         %s\n" "$COMPOSE_PROJECT_NAME"
printf "Run ID:          %s\n" "$TEST_RUN_ID"
printf "Profile:         %s (heap=%s, mem_limit=%s, cpus=%s)\n" "$RESOURCE_PROFILE" "$KAFKA_HEAP_SIZE" "$KAFKA_MEMORY_LIMIT" "$KAFKA_CPU_LIMIT"
printf "Timestamp (UTC): %s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf "Host OS/Arch:    %s\n" "$(uname -srm)"
printf "Docker Context:  %s\n" "${DOCKER_CONTEXT:-$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" context show 2>/dev/null || echo 'unknown')}"
kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" version --format 'Docker Client={{.Client.Version}} Server={{.Server.Version}} Arch={{.Server.Arch}}' 2>/dev/null || true
printf "Compose CLI:     %s (%s)\n" "$KIQ_COMPOSE_MODE" "$KIQ_COMPOSE_VERSION"

# Verify zero pre-existing resources & create exclusive run ownership manifest (R01)
if ! verify_fresh_disposable_project; then
    PRE_OWNERSHIP_EXIT_CODE=2
    exit 2
fi

printf "\n--- Running Preflight Gate ---\n"
preflight_rc=0
if "${REPO_ROOT}/scripts/preflight.sh"; then
    preflight_rc=0
else
    preflight_rc=$?
fi
if [ "$preflight_rc" -ne 0 ]; then
    mark_remaining_status "BLOCKED" "Preflight gate reported FATAL/BLOCKED precondition (exit=${preflight_rc})"
    exit 3
fi

# IT01: Cold start on newly created test volumes
CURRENT_TEST_ID="IT01"
MUTATION_STARTED=true
if "${REPO_ROOT}/scripts/start-cluster.sh"; then
    set_test_status "IT01" "PASS" "Cold start on clean test volumes succeeded"
else
    set_test_status "IT01" "FAIL" "Cold start failed"
    exit 1
fi

# IT02, IT03, IT04: Strict health JSON verifying 3 ZK voting nodes, 3 brokers, HEALTHY
CURRENT_TEST_ID="IT02"
CLUSTER_ID=""
health_json=""
if health_json="$("${REPO_ROOT}/scripts/health-check.sh" --json)"; then
    if CLUSTER_ID="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["state"] == "HEALTHY"
zk = d["zookeeper_ensemble"]
assert len([z for z in zk if z["mode"] == "leader"]) == 1
assert len([z for z in zk if z["mode"] == "follower"]) == 2
assert d["registered_broker_ids"] == [1, 2, 3]
assert d["partitions"]["under_replicated"] == 0
assert d["partitions"]["offline"] == 0
assert d["partitions"]["under_min_isr"] == 0
cid = d.get("cluster_id")
assert cid
print(cid)
' "$health_json")"; then
        set_test_status "IT02" "PASS" "All 3 ZooKeeper voting nodes verified (1 leader + 2 followers)"
        set_test_status "IT03" "PASS" "All 3 Kafka brokers registered (IDs 1, 2, 3, cluster_id=${CLUSTER_ID})"
        set_test_status "IT04" "PASS" "Full cluster strict health gate passed (HEALTHY)"
    else
        set_test_status "IT02" "FAIL" "Health JSON failed ZooKeeper/broker/partition assertions"
        set_test_status "IT03" "FAIL" "Health JSON failed broker registration assertions"
        set_test_status "IT04" "FAIL" "Strict health JSON validation failed"
    fi
else
    set_test_status "IT02" "FAIL" "health-check.sh returned nonzero"
    set_test_status "IT03" "FAIL" "health-check.sh returned nonzero"
    set_test_status "IT04" "FAIL" "health-check.sh returned nonzero"
fi

# IT05 & IT15: Real produce/consume readiness probe + verified deletion (R05, R09, R11)
CURRENT_TEST_ID="IT05"
probe_run_id="it05-${TEST_RUN_ID}"
probe_topic="kiq-readiness-probe-${probe_run_id}"
if [ -n "$CLUSTER_ID" ] && KIQ_PROBE_RUN_ID="$probe_run_id" "${REPO_ROOT}/scripts/readiness-probe.sh" --mode internal --expected-cluster-id "$CLUSTER_ID"; then
    set_test_status "IT05" "PASS" "Real internal produce/consume readiness probe succeeded"
    CURRENT_TEST_ID="IT15"
    if list_after="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 kafka-topics --list --bootstrap-server kafka-1:19092 2>&1)"; then
        if ! printf "%s\n" "$list_after" | awk -v t="$probe_topic" '$0 == t {found=1; exit} END {exit found ? 0 : 1}'; then
            set_test_status "IT15" "PASS" "Probe cleanup left no residual temporary topic"
        else
            set_test_status "IT15" "FAIL" "Residual probe topic '${probe_topic}' still present"
        fi
    else
        set_test_status "IT15" "FAIL" "Failed to list topics during IT15 cleanup verification (fail-closed)"
    fi
else
    set_test_status "IT05" "FAIL" "Internal readiness probe failed"
    set_test_status "IT15" "NOT_RUN" "Skipped because IT05 failed"
fi

# IT06: Repeated startup remains non-destructive and idempotent
CURRENT_TEST_ID="IT06"
if "${REPO_ROOT}/scripts/start-cluster.sh"; then
    set_test_status "IT06" "PASS" "Repeated startup remained non-destructive and idempotent"
else
    set_test_status "IT06" "FAIL" "Repeated startup failed"
fi

# IT07 & IT08: Example topics created & repeated topic setup is idempotent
CURRENT_TEST_ID="IT07"
if "${REPO_ROOT}/scripts/create-topics.sh"; then
    set_test_status "IT07" "PASS" "Example topics created and verified"
else
    set_test_status "IT07" "FAIL" "Initial create-topics.sh failed"
fi

CURRENT_TEST_ID="IT08"
if "${REPO_ROOT}/scripts/create-topics.sh"; then
    set_test_status "IT08" "PASS" "Repeated create-topics.sh is idempotent with zero drift"
else
    set_test_status "IT08" "FAIL" "Repeated create-topics.sh failed"
fi

# IT09: Exact topic configuration drift detection & verified restoration (R15)
CURRENT_TEST_ID="IT09"
if kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 kafka-configs \
    --bootstrap-server kafka-1:19092 \
    --entity-type topics --entity-name low-latency-commands \
    --alter --add-config retention.ms=123456789 >/dev/null; then
    drift_out=""
    drift_rc=0
    if drift_out="$("${REPO_ROOT}/scripts/create-topics.sh" 2>&1)"; then
        drift_rc=0
    else
        drift_rc=$?
    fi

    restore_ok=false
    if kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 kafka-configs \
        --bootstrap-server kafka-1:19092 \
        --entity-type topics --entity-name low-latency-commands \
        --alter --add-config retention.ms=86400000 >/dev/null && \
       "${REPO_ROOT}/scripts/create-topics.sh" --verify-only >/dev/null 2>&1; then
        restore_ok=true
    fi

    if [ "$drift_rc" -ne 0 ] && \
       printf "%s\n" "$drift_out" | grep -Fq "DRIFT [low-latency-commands]: config 'retention.ms' expected='86400000', actual='123456789'" && \
       [ "$restore_ok" = "true" ]; then
        set_test_status "IT09" "PASS" "Exact retention.ms drift detected and topic restoration verified"
    elif [ "$restore_ok" != "true" ]; then
        set_test_status "IT09" "FAIL" "Failed to restore and re-verify low-latency-commands retention.ms=86400000"
    else
        set_test_status "IT09" "FAIL" "create-topics.sh did not report expected retention.ms drift (rc=${drift_rc})"
    fi
else
    set_test_status "IT09" "FAIL" "Failed to inject controlled retention.ms drift for IT09"
fi

# IT10, IT11, IT16: Stop/start and container recreation preserve persistent data
CURRENT_TEST_ID="IT10"
PERSIST_TOPIC="kiq-it-persist-${TEST_RUN_ID}"
PERSIST_MSG="persist-payload-${TEST_RUN_ID}"
kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 kafka-topics --create \
    --bootstrap-server kafka-1:19092 \
    --topic "$PERSIST_TOPIC" --partitions 3 --replication-factor 3 \
    --config min.insync.replicas=2 >/dev/null
printf "%s\n" "$PERSIST_MSG" | kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 kafka-console-producer \
    --bootstrap-server kafka-1:19092 --topic "$PERSIST_TOPIC" --sync --producer-property acks=all >/dev/null

# IT10: stop + start
"${REPO_ROOT}/scripts/stop-cluster.sh" stop
"${REPO_ROOT}/scripts/start-cluster.sh"
got_msg=""
if got_msg="$(kiq_compose_timeout 25 exec -T kafka-1 kafka-console-consumer \
    --bootstrap-server kafka-1:19092 --topic "$PERSIST_TOPIC" \
    --from-beginning --max-messages 1 --timeout-ms 15000 2>/dev/null | head -n 1 | tr -d '\r')" && [ "$got_msg" = "$PERSIST_MSG" ]; then
    set_test_status "IT10" "PASS" "Stop/start preserved committed Kafka messages"
else
    set_test_status "IT10" "FAIL" "Expected '${PERSIST_MSG}' after stop/start, got '${got_msg}'"
fi

# IT16 & IT11: safe down preserves all 9 volumes & recreation preserves data
CURRENT_TEST_ID="IT16"
"${REPO_ROOT}/scripts/stop-cluster.sh" down
vol_cnt="$(kiq_list_owned_volumes strict | awk 'NF{c++} END{print c+0}')"
if [ "$vol_cnt" -eq 9 ]; then
    set_test_status "IT16" "PASS" "Safe down preserved all 9 persistent project volumes"
else
    set_test_status "IT16" "FAIL" "Expected 9 preserved volumes after down, found ${vol_cnt}"
fi
CURRENT_TEST_ID="IT11"
"${REPO_ROOT}/scripts/start-cluster.sh"
got_msg2=""
if got_msg2="$(kiq_compose_timeout 25 exec -T kafka-1 kafka-console-consumer \
    --bootstrap-server kafka-1:19092 --topic "$PERSIST_TOPIC" \
    --from-beginning --max-messages 1 --timeout-ms 15000 2>/dev/null | head -n 1 | tr -d '\r')" && [ "$got_msg2" = "$PERSIST_MSG" ]; then
    set_test_status "IT11" "PASS" "Container recreation preserved named-volume Kafka data"
else
    set_test_status "IT11" "FAIL" "Expected '${PERSIST_MSG}' after down/up, got '${got_msg2}'"
fi

# IT12 & IT13: One stopped broker causes strict health failure; restart restores HEALTHY
CURRENT_TEST_ID="IT12"
kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" stop kafka-3
h_outage_rc=0
if "${REPO_ROOT}/scripts/health-check.sh" --quiet >/dev/null 2>&1; then
    h_outage_rc=0
else
    h_outage_rc=$?
fi
if [ "$h_outage_rc" -eq 1 ]; then
    set_test_status "IT12" "PASS" "Stopped broker kafka-3 triggered strict health failure (exit 1)"
else
    set_test_status "IT12" "FAIL" "Expected exit 1 during kafka-3 outage, got ${h_outage_rc}"
fi
CURRENT_TEST_ID="IT13"
kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" start kafka-3
recovered=false
for _ in $(seq 1 30); do
    if "${REPO_ROOT}/scripts/health-check.sh" --quiet >/dev/null 2>&1; then
        recovered=true
        break
    fi
    sleep 2
done
if [ "$recovered" = "true" ]; then
    set_test_status "IT13" "PASS" "Restarting kafka-3 restored full HEALTHY cluster state"
else
    set_test_status "IT13" "FAIL" "Cluster did not recover to HEALTHY after restarting kafka-3"
fi

# IT14: Verify actual container limits dynamically against active selected profile (R06)
CURRENT_TEST_ID="IT14"
k1_cid="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" ps -q kafka-1)"
exp_mem_bytes="$(kiq_size_to_bytes "$KAFKA_MEMORY_LIMIT")"
if python3 -c '
import json, sys
info = json.loads(sys.argv[1])[0]
exp_mem = int(sys.argv[2])
exp_cpus = float(sys.argv[3])
exp_heap = sys.argv[4]
hc = info["HostConfig"]
actual_mem = hc["Memory"]
actual_cpus = hc["NanoCpus"]
exp_nano = int(round(exp_cpus * 1e9))
assert actual_mem == exp_mem, f"Expected Memory={exp_mem}, got {actual_mem}"
assert abs(actual_cpus - exp_nano) <= 1000, f"Expected NanoCpus={exp_nano}, got {actual_cpus}"
env_list = info["Config"]["Env"]
assert f"KAFKA_HEAP_OPTS=-Xmx{exp_heap} -Xms{exp_heap}" in env_list, f"Missing expected heap {exp_heap}"
' "$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" inspect "$k1_cid")" "$exp_mem_bytes" "$KAFKA_CPU_LIMIT" "$KAFKA_HEAP_SIZE"; then
    set_test_status "IT14" "PASS" "Container limits match active profile (${RESOURCE_PROFILE}: heap=${KAFKA_HEAP_SIZE}, mem=${KAFKA_MEMORY_LIMIT}, cpus=${KAFKA_CPU_LIMIT})"
else
    set_test_status "IT14" "FAIL" "Container resource inspection did not match active profile '${RESOURCE_PROFILE}'"
fi

# NET01: Independent Docker-network ephemeral client container readiness probe
CURRENT_TEST_ID="NET01"
if [ -n "$CLUSTER_ID" ] && "${REPO_ROOT}/scripts/readiness-probe.sh" --mode docker-net --expected-cluster-id "$CLUSTER_ID"; then
    set_test_status "NET01" "PASS" "Docker-network ephemeral client container readiness probe succeeded"
else
    set_test_status "NET01" "FAIL" "Docker-network client probe failed"
fi

# NET02: Host client connectivity probe — distinguish missing client prerequisite from real failure (R07)
CURRENT_TEST_ID="NET02"
HOST_CLIENT_AVAILABLE=false
if command -v kafka-topics >/dev/null 2>&1 || command -v kafka-topics.sh >/dev/null 2>&1 || [ "$(uname -s)" = "Linux" ]; then
    HOST_CLIENT_AVAILABLE=true
fi

if [ "$HOST_CLIENT_AVAILABLE" = "false" ]; then
    set_test_status "NET02" "BLOCKED" "Host client prerequisite unavailable on $(uname -s) (no native kafka CLI and --network host requires Linux)"
else
    if [ -n "$CLUSTER_ID" ] && "${REPO_ROOT}/scripts/readiness-probe.sh" --mode host --expected-cluster-id "$CLUSTER_ID"; then
        set_test_status "NET02" "PASS" "Host client connectivity readiness probe succeeded"
    else
        set_test_status "NET02" "FAIL" "Host client executed and failed connectivity/data-path probe"
    fi
fi

# NET03: Independent remote VM client
CURRENT_TEST_ID="NET03"
set_test_status "NET03" "BLOCKED" "Independent remote client VM not attached; run readiness-probe.sh --mode external --expected-cluster-id <id> from a separate VM"

# NET04: Safe live negative connectivity test with client-context pre-verification & structured assertions (R15, F03)
CURRENT_TEST_ID="NET04"

# Step 1 (F03): Prove the ephemeral Kafka client execution context works for a valid Kafka protocol query
# BEFORE running the unreachable-endpoint negative test (prevents missing image/tool/Docker errors from passing NET04).
net04_pre_rc=0
net04_pre_out=""
if net04_pre_out="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" run --rm -i \
    --network "$(kiq_project_network_name)" \
    "confluentinc/cp-kafka:${KAFKA_VERSION}" \
    kafka-broker-api-versions --bootstrap-server "kafka-1:19092" 2>&1)"; then
    net04_pre_rc=0
else
    net04_pre_rc=$?
fi

if [ "$net04_pre_rc" -ne 0 ] || ! printf "%s\n" "$net04_pre_out" | grep -Eq '\(id:[[:space:]]*1[[:space:]]'; then
    set_test_status "NET04" "FAIL" "NET04 prerequisite failed: client container could not complete baseline Kafka protocol query (rc=${net04_pre_rc})"
else
    net04_bad_ep_rc=0
    net04_bad_ep_json=""
    if net04_bad_ep_json="$("${REPO_ROOT}/scripts/readiness-probe.sh" --mode docker-net \
        --bootstrap-servers "127.0.0.1:$((EXTERNAL_KAFKA_3_PORT + 500))" \
        --expected-cluster-id "${CLUSTER_ID:-invalid}" \
        --json 2>/dev/null)"; then
        net04_bad_ep_rc=0
    else
        net04_bad_ep_rc=$?
    fi

    net04_bad_cid_rc=0
    net04_bad_cid_json=""
    if net04_bad_cid_json="$("${REPO_ROOT}/scripts/readiness-probe.sh" --mode docker-net \
        --expected-cluster-id "wrong-cluster-id-${TEST_RUN_ID}" \
        --json 2>/dev/null)"; then
        net04_bad_cid_rc=0
    else
        net04_bad_cid_rc=$?
    fi

    if net04_err="$(python3 -c '
import json, re, sys
ep_rc, ep_raw, cid_rc, cid_raw = int(sys.argv[1]), sys.argv[2], int(sys.argv[3]), sys.argv[4]
if ep_rc != 1:
    print(f"unreachable endpoint expected rc=1, got {ep_rc}")
    sys.exit(1)
try:
    ep_obj = json.loads(ep_raw)
except Exception as exc:
    print(f"unreachable endpoint did not emit valid JSON: {exc}")
    sys.exit(1)
if ep_obj.get("failed_stage") not in ("connect", "advertised_endpoint"):
    stage = ep_obj.get("failed_stage")
    print(f"unreachable endpoint wrong failed_stage={stage}")
    sys.exit(1)
ep_reason = ep_obj.get("failure_reason") or ""
# Reject Docker/tool/image prerequisite failures disguised as connectivity errors (F03)
prereq_err_re = re.compile(
    r"(Unable to find image|No such image|pull access denied|Cannot connect to the Docker daemon|"
    r"executable file not found|command not found|OCI runtime|permission denied|not found in PATH)",
    re.IGNORECASE,
)
if prereq_err_re.search(ep_reason):
    print(f"unreachable endpoint failed due to client/Docker prerequisite error, not Kafka connectivity: {ep_reason}")
    sys.exit(1)
kafka_conn_re = re.compile(
    r"(Connection|not reachable|Timed out|timed out|disconnected|could not be established|"
    r"refused|NoRouteToHost|UnknownHost|Broker may not be available|Bootstrap broker)",
    re.IGNORECASE,
)
if not kafka_conn_re.search(ep_reason):
    print(f"unreachable endpoint failure_reason lacks Kafka connectivity rejection evidence: {ep_reason}")
    sys.exit(1)

if cid_rc != 1:
    print(f"wrong cluster ID expected rc=1, got {cid_rc}")
    sys.exit(1)
try:
    cid_obj = json.loads(cid_raw)
except Exception as exc:
    print(f"wrong cluster ID did not emit valid JSON: {exc}")
    sys.exit(1)
if cid_obj.get("failed_stage") != "cluster_id":
    stage = cid_obj.get("failed_stage")
    print(f"wrong cluster ID wrong failed_stage={stage}")
    sys.exit(1)
reason = cid_obj.get("failure_reason") or ""
if "Cluster ID mismatch" not in reason:
    print(f"wrong cluster ID missing mismatch reason: {reason}")
    sys.exit(1)
' "$net04_bad_ep_rc" "$net04_bad_ep_json" "$net04_bad_cid_rc" "$net04_bad_cid_json" 2>&1)"; then
        set_test_status "NET04" "PASS" "Client context pre-verified; structured JSON verified Kafka connectivity rejection (connect/advertised_endpoint) and wrong cluster ID rejection (cluster_id)"
    else
        set_test_status "NET04" "FAIL" "Structured NET04 assertion failed: ${net04_err}"
    fi
fi

# IT17: Guarded purge bound to current-run ownership manifest removes ONLY disposable test-owned volumes (R10, R12)
CURRENT_TEST_ID="IT17"
if kiq_verify_run_manifest "$MANIFEST_FILE" "$TEST_RUN_ID" && \
   ! "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "wrong-name" >/dev/null 2>&1 && \
   "${REPO_ROOT}/scripts/stop-cluster.sh" purge \
       --confirm-project "$COMPOSE_PROJECT_NAME" \
       --run-manifest "$MANIFEST_FILE" \
       --run-id "$TEST_RUN_ID"; then
    IT_PURGED=true
    rem_vols="$(kiq_list_owned_volumes strict | awk 'NF{c++} END{print c+0}')"
    if [ "$rem_vols" -eq 0 ]; then
        set_test_status "IT17" "PASS" "Guarded manifest-bound purge removed all disposable run-owned volumes (0 remaining)"
    else
        set_test_status "IT17" "FAIL" "${rem_vols} disposable test volumes remained after purge"
    fi
else
    set_test_status "IT17" "FAIL" "Guarded manifest-bound purge failed"
fi

CURRENT_TEST_ID=""
exit 0
