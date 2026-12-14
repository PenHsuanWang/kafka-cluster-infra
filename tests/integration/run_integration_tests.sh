#!/usr/bin/env bash
# ==============================================================================
# T3 & T4 — Real Docker Runtime Integration & Connectivity Qualification Suite
# (IT01-IT17, NET01-NET04) — Hardened for R01, R06, R07, R09
#
# Safety & Qualification Guarantees:
#   - R01: Requires dedicated disposable namespace (`kiq-pr01-it-*`), generates
#          collision-resistant run ID, rejects any pre-existing containers,
#          networks, or volumes for the target project, writes an exclusive
#          per-run ownership manifest (O_CREAT|O_EXCL), cleans up ONLY resources
#          created by the current run, preserves failed-run evidence, and never
#          suppresses cleanup failures.
#   - R06: Initializes and validates runtime configuration, Compose CLI, and
#          Docker context explicitly inside the runner (works from `env -i`
#          clean shell) and verifies container limits dynamically against the
#          active selected profile.
#   - R07: Assigns every required test ID (IT01-IT17, NET01-NET04) exactly one
#          explicit status (PASS|FAIL|BLOCKED|NOT_RUN|SKIPPED), distinguishes
#          missing host client prerequisites from real connectivity failures,
#          includes live NET04 negative testing, and returns distinct nonzero
#          exit code 3 (QUALIFICATION_PENDING) whenever required tests remain
#          BLOCKED or NOT_RUN.
#
# Exit codes:
#   0 - ALL required runtime & connectivity tests PASSED (0 FAIL, 0 BLOCKED, 0 NOT_RUN)
#   1 - One or more tests FAILED or cleanup failed
#   2 - Usage, namespace, ownership collision, or pre-existing resource rejection
#   3 - Qualification PENDING (0 FAIL, but one or more required tests BLOCKED/NOT_RUN)
# ==============================================================================

set -euo pipefail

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

# Test status ledger: every required ID gets exactly ONE explicit status (R07)
ALL_TEST_IDS="IT01 IT02 IT03 IT04 IT05 IT06 IT07 IT08 IT09 IT10 IT11 IT12 IT13 IT14 IT15 IT16 IT17 NET01 NET02 NET03 NET04"
STATUS_LEDGER=""

set_test_status() {
    local tid="$1"
    local st="$2"
    local msg="$3"
    msg="$(printf "%s" "$msg" | tr '\t\r\n' '   ')"
    # Replace any prior entry for tid so every ID appears exactly once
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
        if ! printf "%s\n" "$STATUS_LEDGER" | awk -F'\t' -v id="$tid" '$1 == id {found=1; exit} END {exit found ? 0 : 1}'; then
            set_test_status "$tid" "$status" "$reason"
        fi
    done
}

# 3. Pre-existing resource & concurrent run collision gate (R01)
# Fail closed if Docker daemon queries fail OR if ANY container/network/volume already exists!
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
    # Also check by Compose project label (catches custom-named volumes labeled with this project)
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

    # Atomic exclusive manifest creation (O_CREAT | O_EXCL) to prevent concurrent test-run collision
    if ! python3 -c '
import json, os, sys
manifest_path, run_id, project, repo_root, ts = sys.argv[1:6]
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
        "created_at_utc": ts,
        "owned_by_current_run": True,
    }, f, indent=2)
' "$MANIFEST_FILE" "$TEST_RUN_ID" "$COMPOSE_PROJECT_NAME" "$REPO_ROOT" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; then
        return 2
    fi

    OWNED_BY_CURRENT_RUN=true
    return 0
}

save_failure_evidence() {
    mkdir -p "$EVIDENCE_DIR"
    printf "%s\n" "$STATUS_LEDGER" > "${EVIDENCE_DIR}/ledger.tsv"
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

    # Verify manifest still matches THIS exact run ID before mutating anything
    if [ ! -f "$MANIFEST_FILE" ]; then
        kiq_log_err "Ownership manifest missing at cleanup time (${MANIFEST_FILE}); refusing automatic purge"
        CLEANUP_FAILED=true
        return 1
    fi
    local m_run_id
    m_run_id="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1])).get("run_id", ""))' "$MANIFEST_FILE" 2>/dev/null || true)"
    if [ "$m_run_id" != "$TEST_RUN_ID" ]; then
        kiq_log_err "Ownership manifest run_id mismatch ('${m_run_id}' != '${TEST_RUN_ID}'); refusing cleanup"
        CLEANUP_FAILED=true
        return 1
    fi

    # Save diagnostic evidence if any failure occurred
    if printf "%s\n" "$STATUS_LEDGER" | awk -F'\t' '$2 == "FAIL" {found=1; exit} END {exit found ? 0 : 1}'; then
        save_failure_evidence
    fi

    if [ "$IT_PURGED" = "true" ] || [ "$MUTATION_STARTED" != "true" ]; then
        rm -f "$MANIFEST_FILE"
        return 0
    fi

    if [ "${IT_KEEP_ON_FAILURE:-false}" = "true" ]; then
        kiq_log_warn "IT_KEEP_ON_FAILURE=true: preserving disposable project '${COMPOSE_PROJECT_NAME}' for inspection."
        return 0
    fi

    printf "\n--- Cleaning up run-owned disposable project '%s' (run_id=%s) ---\n" "$COMPOSE_PROJECT_NAME" "$TEST_RUN_ID"
    if ! "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "$COMPOSE_PROJECT_NAME"; then
        kiq_log_err "CLEANUP FAILURE: Failed to purge disposable test project '${COMPOSE_PROJECT_NAME}'"
        CLEANUP_FAILED=true
        return 1
    fi
    IT_PURGED=true
    rm -f "$MANIFEST_FILE"
    return 0
}

emit_final_summary_and_exit() {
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
    print("Verdict: FAIL (cleanup failure occurred)")
    sys.exit(1)
if counts["FAIL"] > 0:
    print("Verdict: FAIL")
    sys.exit(1)
if counts["BLOCKED"] > 0 or counts["NOT_RUN"] > 0:
    print("Verdict: QUALIFICATION_PENDING (required tests remain BLOCKED or NOT_RUN)")
    sys.exit(3)
print("Verdict: PASS (all required runtime and connectivity tests passed)")
sys.exit(0)
' "$ALL_TEST_IDS" "$STATUS_LEDGER" "$CLEANUP_FAILED" || summary_rc=$?

    exit "$summary_rc"
}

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
verify_fresh_disposable_project || exit 2

printf "\n--- Running Preflight Gate ---\n"
preflight_rc=0
"${REPO_ROOT}/scripts/preflight.sh" || preflight_rc=$?
if [ "$preflight_rc" -ne 0 ]; then
    mark_remaining_status "BLOCKED" "Preflight gate reported FATAL blocker (exit=${preflight_rc})"
    emit_final_summary_and_exit
fi

# IT01: Cold start on newly created test volumes
MUTATION_STARTED=true
if "${REPO_ROOT}/scripts/start-cluster.sh"; then
    set_test_status "IT01" "PASS" "Cold start on clean test volumes succeeded"
else
    set_test_status "IT01" "FAIL" "Cold start failed"
    mark_remaining_status "NOT_RUN" "Aborted after IT01 failure"
    emit_final_summary_and_exit
fi

# IT02, IT03, IT04: Strict health JSON verifying 3 ZK voting nodes, 3 brokers, HEALTHY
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

# IT05 & IT15: Real produce/consume readiness probe + verified deletion (R05, R09)
probe_run_id="it05-${TEST_RUN_ID}"
probe_topic="kiq-readiness-probe-${probe_run_id}"
if [ -n "$CLUSTER_ID" ] && KIQ_PROBE_RUN_ID="$probe_run_id" "${REPO_ROOT}/scripts/readiness-probe.sh" --mode internal --expected-cluster-id "$CLUSTER_ID"; then
    set_test_status "IT05" "PASS" "Real internal produce/consume readiness probe succeeded"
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
if "${REPO_ROOT}/scripts/start-cluster.sh"; then
    set_test_status "IT06" "PASS" "Repeated startup remained non-destructive and idempotent"
else
    set_test_status "IT06" "FAIL" "Repeated startup failed"
fi

# IT07 & IT08: Example topics created & repeated topic setup is idempotent
if "${REPO_ROOT}/scripts/create-topics.sh"; then
    set_test_status "IT07" "PASS" "Example topics created and verified"
else
    set_test_status "IT07" "FAIL" "Initial create-topics.sh failed"
fi

if "${REPO_ROOT}/scripts/create-topics.sh"; then
    set_test_status "IT08" "PASS" "Repeated create-topics.sh is idempotent with zero drift"
else
    set_test_status "IT08" "FAIL" "Repeated create-topics.sh failed"
fi

# IT09: Topic configuration drift is detected
if kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 kafka-configs \
    --bootstrap-server kafka-1:19092 \
    --entity-type topics --entity-name low-latency-commands \
    --alter --add-config retention.ms=123456789 >/dev/null; then
    if ! "${REPO_ROOT}/scripts/create-topics.sh" >/dev/null 2>&1; then
        set_test_status "IT09" "PASS" "Topic configuration drift detected (nonzero exit)"
    else
        set_test_status "IT09" "FAIL" "create-topics.sh failed to detect retention.ms drift"
    fi
    kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 kafka-configs \
        --bootstrap-server kafka-1:19092 \
        --entity-type topics --entity-name low-latency-commands \
        --alter --add-config retention.ms=86400000 >/dev/null || true
else
    set_test_status "IT09" "FAIL" "Failed to inject controlled retention.ms drift for IT09"
fi

# IT10, IT11, IT16: Stop/start and container recreation preserve persistent data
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
"${REPO_ROOT}/scripts/stop-cluster.sh" down
vol_cnt="$(kiq_list_owned_volumes strict | awk 'NF{c++} END{print c+0}')"
if [ "$vol_cnt" -eq 9 ]; then
    set_test_status "IT16" "PASS" "Safe down preserved all 9 persistent project volumes"
else
    set_test_status "IT16" "FAIL" "Expected 9 preserved volumes after down, found ${vol_cnt}"
fi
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
kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" stop kafka-3
h_outage_rc=0
"${REPO_ROOT}/scripts/health-check.sh" --quiet >/dev/null 2>&1 || h_outage_rc=$?
if [ "$h_outage_rc" -eq 1 ]; then
    set_test_status "IT12" "PASS" "Stopped broker kafka-3 triggered strict health failure (exit 1)"
else
    set_test_status "IT12" "FAIL" "Expected exit 1 during kafka-3 outage, got ${h_outage_rc}"
fi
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
if [ -n "$CLUSTER_ID" ] && "${REPO_ROOT}/scripts/readiness-probe.sh" --mode docker-net --expected-cluster-id "$CLUSTER_ID"; then
    set_test_status "NET01" "PASS" "Docker-network ephemeral client container readiness probe succeeded"
else
    set_test_status "NET01" "FAIL" "Docker-network client probe failed"
fi

# NET02: Host client connectivity probe — distinguish missing client prerequisite from real failure (R07)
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
set_test_status "NET03" "BLOCKED" "Independent remote client VM not attached; run readiness-probe.sh --mode external --expected-cluster-id <id> from a separate VM"

# NET04: Safe live negative connectivity test (unreachable endpoint & wrong cluster identity must fail closed) (R07)
net04_bad_ep_rc=0
"${REPO_ROOT}/scripts/readiness-probe.sh" --mode external \
    --bootstrap-servers "127.0.0.1:$((EXTERNAL_KAFKA_3_PORT + 500))" \
    --expected-cluster-id "${CLUSTER_ID:-invalid}" \
    --json >/dev/null 2>&1 || net04_bad_ep_rc=$?
net04_bad_cid_rc=0
"${REPO_ROOT}/scripts/readiness-probe.sh" --mode docker-net \
    --expected-cluster-id "wrong-cluster-id-${TEST_RUN_ID}" \
    --json >/dev/null 2>&1 || net04_bad_cid_rc=$?
if [ "$net04_bad_ep_rc" -ne 0 ] && [ "$net04_bad_cid_rc" -ne 0 ]; then
    set_test_status "NET04" "PASS" "Invalid/unreachable endpoint (rc=${net04_bad_ep_rc}) and wrong cluster ID (rc=${net04_bad_cid_rc}) rejected fail-closed"
else
    set_test_status "NET04" "FAIL" "Negative connectivity probe produced false success (bad_ep_rc=${net04_bad_ep_rc}, bad_cid_rc=${net04_bad_cid_rc})"
fi

# IT17: Guarded purge removes ONLY disposable test-owned volumes
if ! "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "wrong-name" >/dev/null 2>&1 && \
   "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "$COMPOSE_PROJECT_NAME"; then
    IT_PURGED=true
    rem_vols="$(kiq_list_owned_volumes strict | awk 'NF{c++} END{print c+0}')"
    if [ "$rem_vols" -eq 0 ]; then
        set_test_status "IT17" "PASS" "Guarded purge removed all disposable run-owned volumes (0 remaining)"
    else
        set_test_status "IT17" "FAIL" "${rem_vols} disposable test volumes remained after purge"
    fi
else
    set_test_status "IT17" "FAIL" "Guarded purge failed"
fi

emit_final_summary_and_exit
