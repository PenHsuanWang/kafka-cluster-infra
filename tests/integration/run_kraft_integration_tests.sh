#!/usr/bin/env bash
# ==============================================================================
# T3/T4 — Real Docker KRaft Runtime Qualification Runner (KI01-KI20, KN01-KN05)
#
# Executes real KRaft Docker Compose runtime, transactional, persistence,
# outage/recovery, cross-mode safety, and connectivity qualification against a
# strictly disposable test project (`kiq-pr02-it-*`).
#
# Safety & Qualification Guarantees (inherited from PR01 + extended for PR02):
#   - Self-initializes from a clean shell with KAFKA_RUNTIME=kraft.
#   - Enforces disposable namespace (`kiq-pr02-it-*`), atomic O_CREAT|O_EXCL
#     ownership manifest bound to (run_id, project, repo_root, docker_daemon_id,
#     runtime_mode="kraft"), and zero adoption of pre-existing resources.
#   - Global idempotent finalize_run covers EXIT, ERR, INT (130), TERM (143).
#   - Returns exit 0 ONLY when all 25 cases (KI01-KI20, KN01-KN05) PASS;
#     exit 1 on any FAIL or cleanup failure; exit 2 on setup/ownership refusal;
#     exit 3 (QUALIFICATION_PENDING) when any test is BLOCKED/NOT_RUN/SKIPPED.
# ==============================================================================

set -Eeuo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${REPO_ROOT}/scripts/lib/runtime.sh"
# shellcheck source=scripts/lib/kraft-storage.sh
. "${REPO_ROOT}/scripts/lib/kraft-storage.sh"

# Preserve original stdout on fd 3 so finalize_run never loses summary output
exec 3>&1

# Force modern KRaft mode and default to non-conflicting disposable subnet/ports
export KAFKA_RUNTIME="kraft"
export PROFILE="${PROFILE:-local-dev}"
export SUBNET="${IT_SUBNET:-172.30.0.0/16}"
export EXTERNAL_KAFKA_1_PORT="${IT_EXTERNAL_KAFKA_1_PORT:-29092}"
export EXTERNAL_KAFKA_2_PORT="${IT_EXTERNAL_KAFKA_2_PORT:-29093}"
export EXTERNAL_KAFKA_3_PORT="${IT_EXTERNAL_KAFKA_3_PORT:-29094}"
export KAFKA_1_JMX_HOST_PORT="${IT_KAFKA_1_JMX_HOST_PORT:-29999}"
export KAFKA_2_JMX_HOST_PORT="${IT_KAFKA_2_JMX_HOST_PORT:-30000}"
export KAFKA_3_JMX_HOST_PORT="${IT_KAFKA_3_JMX_HOST_PORT:-30001}"
export KAFKA_UI_HOST_PORT="${IT_KAFKA_UI_HOST_PORT:-28080}"
export JMX_EXPORTER_HOST_PORT="${IT_JMX_EXPORTER_HOST_PORT:-25556}"

# Collision-resistant test run ID & disposable project namespace
_rand_hex="$(python3 -c 'import secrets; print(secrets.token_hex(4))' 2>/dev/null || printf "%04x%04x" "$RANDOM" "$RANDOM")"
TEST_RUN_ID="${IT_RUN_ID:-$(date -u +%Y%m%d%H%M%S)-$$-${_rand_hex}}"
DISPOSABLE_PROJECT="${IT_PROJECT_NAME:-kiq-pr02-it-${TEST_RUN_ID}}"

case "$DISPOSABLE_PROJECT" in
    kiq-pr02-it-*) ;;
    *)
        kiq_log_err "Refusing non-disposable IT_PROJECT_NAME='${DISPOSABLE_PROJECT}'."
        kiq_log_err "KRaft integration tests require a dedicated 'kiq-pr02-it-*' project namespace."
        exit 2
        ;;
esac
if ! [[ "$DISPOSABLE_PROJECT" =~ ^kiq-pr02-it-[a-z0-9][a-z0-9_-]*$ ]]; then
    kiq_log_err "Invalid disposable KRaft project name '${DISPOSABLE_PROJECT}'"
    exit 2
fi
export COMPOSE_PROJECT_NAME="$DISPOSABLE_PROJECT"

# Clean-shell runtime initialization
if ! kiq_load_runtime_config; then
    kiq_log_err "Failed to initialize KRaft integration runner configuration"
    exit 2
fi
if ! kiq_validate_config; then
    kiq_log_err "KRaft integration runner configuration failed validation"
    exit 2
fi
if ! kiq_detect_compose_cmd; then
    kiq_log_err "Docker Compose v2+ is unavailable for KRaft integration runner"
    exit 2
fi

ALL_TEST_IDS="
KI01 KI02 KI03 KI04 KI05 KI06 KI07 KI08 KI09 KI10
KI11 KI12 KI13 KI14 KI15 KI16 KI17 KI18 KI19 KI20
KN01 KN02 KN03 KN04 KN05
"

MANIFEST_DIR="${IT_MANIFEST_DIR:-${TMPDIR:-/tmp}/kiq-pr02-it-manifests}"
EVIDENCE_BASE="${IT_EVIDENCE_DIR:-${TMPDIR:-/tmp}/kiq-pr02-it-evidence}"
mkdir -p "$MANIFEST_DIR" "$EVIDENCE_BASE"
MANIFEST_FILE="${MANIFEST_DIR}/${COMPOSE_PROJECT_NAME}.json"
LEDGER_FILE="${TMPDIR:-/tmp}/kiq-pr02-ledger-${TEST_RUN_ID}.tsv"
: > "$LEDGER_FILE"

MANIFEST_CREATED_BY_US=false
RESOURCES_MUTATED=false
CLEANUP_COMPLETED=false
CLEANUP_FAILED=false
FINALIZED=false
ABORT_REASON=""
ABORT_SIGNAL=""
CURRENT_TEST_ID="init"
CLUSTER_ID=""
CUR_DAEMON_ID=""
PRE_EXISTING_VOLS=""

set_test_status() {
    local tid="$1"
    local status="$2"
    local detail="$3"
    detail="$(printf "%s" "$detail" | tr '\t\r\n' '   ')"
    if [ -f "$LEDGER_FILE" ]; then
        awk -F'\t' -v t="$tid" '$1 != t' "$LEDGER_FILE" > "${LEDGER_FILE}.tmp"
        mv "${LEDGER_FILE}.tmp" "$LEDGER_FILE"
    fi
    printf "%s\t%s\t%s\n" "$tid" "$status" "$detail" >> "$LEDGER_FILE"
    printf "[%-7s] %s — %s\n" "$status" "$tid" "$detail" >&3
}

test_is_recorded() {
    local tid="$1"
    awk -F'\t' -v t="$tid" '$1 == t {found=1; exit} END {exit found ? 0 : 1}' "$LEDGER_FILE" 2>/dev/null
}

mark_remaining_status() {
    local status="$1"
    local detail="$2"
    local tid
    for tid in $ALL_TEST_IDS; do
        if ! test_is_recorded "$tid"; then
            set_test_status "$tid" "$status" "$detail"
        fi
    done
}

# Verify project has zero pre-existing containers/volumes/networks and write atomic daemon+mode manifest
verify_fresh_disposable_project() {
    if ! CUR_DAEMON_ID="$(kiq_get_docker_daemon_id)"; then
        kiq_log_err "Refusing KRaft integration run: unable to verify Docker daemon identity"
        return 2
    fi

    local existing_c="" existing_v="" existing_n=""
    if ! existing_c="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps -a --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" --format '{{.ID}}' 2>&1)"; then
        kiq_log_err "Failed to inspect existing containers for '${COMPOSE_PROJECT_NAME}'"
        return 2
    fi
    if [ -n "$existing_c" ]; then
        kiq_log_err "Refusing to adopt pre-existing containers for '${COMPOSE_PROJECT_NAME}'"
        return 2
    fi

    if ! existing_v="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls --format '{{.Name}}' 2>&1)"; then
        kiq_log_err "Failed to enumerate Docker volumes"
        return 2
    fi
    if printf "%s\n" "$existing_v" | grep -Eq "^${COMPOSE_PROJECT_NAME}_"; then
        kiq_log_err "Refusing to adopt pre-existing volumes for '${COMPOSE_PROJECT_NAME}'"
        return 2
    fi
    PRE_EXISTING_VOLS="$existing_v"

    if ! existing_n="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" network ls --format '{{.Name}}' 2>&1)"; then
        kiq_log_err "Failed to enumerate Docker networks"
        return 2
    fi
    if printf "%s\n" "$existing_n" | awk -v n="$(kiq_project_network_name)" '$0 == n {found=1; exit} END {exit found ? 0 : 1}'; then
        kiq_log_err "Refusing to adopt pre-existing network '$(kiq_project_network_name)'"
        return 2
    fi

    if ! python3 -c '
import json, os, sys, time
path, run_id, project, repo_root, daemon_id = sys.argv[1:6]
try:
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
except FileExistsError:
    print(f"Concurrent run manifest collision: {path}", file=sys.stderr)
    sys.exit(2)
with os.fdopen(fd, "w") as f:
    json.dump({
        "run_id": run_id,
        "project": project,
        "runtime_mode": "kraft",
        "repo_root": repo_root,
        "docker_daemon_id": daemon_id,
        "owned_by_current_run": True,
        "created_at_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    }, f, indent=2)
    f.write("\n")
' "$MANIFEST_FILE" "$TEST_RUN_ID" "$COMPOSE_PROJECT_NAME" "$KIQ_REPO_ROOT" "$CUR_DAEMON_ID"; then
        return 2
    fi
    MANIFEST_CREATED_BY_US=true
    return 0
}

save_failure_evidence() {
    local ev_dir="${EVIDENCE_BASE}/${COMPOSE_PROJECT_NAME}"
    mkdir -p "$ev_dir"
    cp "$LEDGER_FILE" "${ev_dir}/ledger.tsv" 2>/dev/null || true
    [ -f "$MANIFEST_FILE" ] && cp "$MANIFEST_FILE" "${ev_dir}/manifest.json" 2>/dev/null || true
    [ -n "$ABORT_REASON" ] && printf "%s\n" "$ABORT_REASON" > "${ev_dir}/abort_reason.txt"
    [ -n "$ABORT_SIGNAL" ] && printf "%s\n" "$ABORT_SIGNAL" > "${ev_dir}/signal.txt"
    if [ "$RESOURCES_MUTATED" = "true" ]; then
        kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps -a \
            --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
            > "${ev_dir}/docker_ps.txt" 2>&1 || true
        "${REPO_ROOT}/scripts/health-check.sh" --json > "${ev_dir}/health.json" 2>&1 || true
    fi
    printf "Diagnostic evidence saved to: %s\n" "$ev_dir" >&3
}

perform_owned_cleanup() {
    if [ "$CLEANUP_COMPLETED" = "true" ]; then
        return 0
    fi
    if [ "$RESOURCES_MUTATED" != "true" ]; then
        if [ "$MANIFEST_CREATED_BY_US" = "true" ] && [ -f "$MANIFEST_FILE" ]; then
            rm -f "$MANIFEST_FILE" || true
        fi
        CLEANUP_COMPLETED=true
        return 0
    fi
    if ! kiq_verify_run_manifest "$MANIFEST_FILE" "$TEST_RUN_ID"; then
        kiq_log_err "CLEANUP REFUSED (fail-closed): ownership manifest verification failed for '${COMPOSE_PROJECT_NAME}'"
        CLEANUP_FAILED=true
        return 1
    fi
    if "${REPO_ROOT}/scripts/stop-cluster.sh" purge \
        --confirm-project "$COMPOSE_PROJECT_NAME" \
        --run-manifest "$MANIFEST_FILE" \
        --run-id "$TEST_RUN_ID" >&3 2>&1; then
        CLEANUP_COMPLETED=true
        rm -f "$MANIFEST_FILE" || true
        return 0
    else
        kiq_log_err "CLEANUP FAILURE: guarded purge of '${COMPOSE_PROJECT_NAME}' failed; manifest preserved at ${MANIFEST_FILE}"
        CLEANUP_FAILED=true
        return 1
    fi
}

finalize_run() {
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        return 0
    fi
    local exit_hint="${1:-0}"
    if [ "$FINALIZED" = "true" ]; then
        return 0
    fi
    FINALIZED=true
    trap - EXIT ERR INT TERM
    set +e
    exec 1>&3

    if [ -n "$ABORT_SIGNAL" ]; then
        mark_remaining_status "NOT_RUN" "Aborted by signal ${ABORT_SIGNAL} during ${CURRENT_TEST_ID}"
    elif [ -n "$ABORT_REASON" ]; then
        if ! test_is_recorded "$CURRENT_TEST_ID" && [ "$CURRENT_TEST_ID" != "init" ]; then
            set_test_status "$CURRENT_TEST_ID" "FAIL" "$ABORT_REASON"
        fi
        mark_remaining_status "NOT_RUN" "Not executed due to prior abort: ${ABORT_REASON}"
    else
        mark_remaining_status "NOT_RUN" "Not executed before runner exit"
    fi

    local p_cnt=0 f_cnt=0 b_cnt=0 nr_cnt=0 s_cnt=0
    p_cnt="$(awk -F'\t' '$2=="PASS"{c++} END{print c+0}' "$LEDGER_FILE")"
    f_cnt="$(awk -F'\t' '$2=="FAIL"{c++} END{print c+0}' "$LEDGER_FILE")"
    b_cnt="$(awk -F'\t' '$2=="BLOCKED"{c++} END{print c+0}' "$LEDGER_FILE")"
    nr_cnt="$(awk -F'\t' '$2=="NOT_RUN"{c++} END{print c+0}' "$LEDGER_FILE")"
    s_cnt="$(awk -F'\t' '$2=="SKIPPED"{c++} END{print c+0}' "$LEDGER_FILE")"

    if [ "$f_cnt" -gt 0 ] || [ -n "$ABORT_REASON" ] || [ -n "$ABORT_SIGNAL" ]; then
        save_failure_evidence
    fi

    perform_owned_cleanup || true
    if [ "$CLEANUP_FAILED" = "true" ]; then
        if ! test_is_recorded "KI20" || awk -F'\t' '$1=="KI20" && $2!="PASS"{found=1} END{exit found?0:1}' "$LEDGER_FILE"; then
            set_test_status "KI20" "FAIL" "Guarded disposable KRaft cleanup failed; manifest preserved at ${MANIFEST_FILE}"
        fi
        p_cnt="$(awk -F'\t' '$2=="PASS"{c++} END{print c+0}' "$LEDGER_FILE")"
        f_cnt="$(awk -F'\t' '$2=="FAIL"{c++} END{print c+0}' "$LEDGER_FILE")"
        b_cnt="$(awk -F'\t' '$2=="BLOCKED"{c++} END{print c+0}' "$LEDGER_FILE")"
        nr_cnt="$(awk -F'\t' '$2=="NOT_RUN"{c++} END{print c+0}' "$LEDGER_FILE")"
        s_cnt="$(awk -F'\t' '$2=="SKIPPED"{c++} END{print c+0}' "$LEDGER_FILE")"
    fi

    rm -f "$LEDGER_FILE" "${LEDGER_FILE}.tmp" 2>/dev/null || true

    printf "\n=== KIQ-PR02 KRaft T3/T4 Qualification Summary ===\n"
    printf "PASS=%d FAIL=%d BLOCKED=%d NOT_RUN=%d SKIPPED=%d\n" "$p_cnt" "$f_cnt" "$b_cnt" "$nr_cnt" "$s_cnt"

    if [ -n "$ABORT_SIGNAL" ]; then
        printf "Verdict: ABORTED (%s)\n" "$ABORT_SIGNAL"
        exit "$exit_hint"
    elif [ "$CLEANUP_FAILED" = "true" ] || [ "$f_cnt" -gt 0 ]; then
        printf "Verdict: FAIL (failures or cleanup errors occurred)\n"
        exit 1
    elif [ "$b_cnt" -gt 0 ] || [ "$nr_cnt" -gt 0 ] || [ "$s_cnt" -gt 0 ]; then
        printf "Verdict: QUALIFICATION_PENDING (required KRaft tests remain BLOCKED, NOT_RUN, or SKIPPED)\n"
        exit 3
    else
        printf "Verdict: PASS (all 25 KRaft qualification cases passed)\n"
        exit 0
    fi
}

on_err_trap() {
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        return 0
    fi
    local rc="$1"
    local line="$2"
    if [ -z "$ABORT_REASON" ]; then
        ABORT_REASON="Unexpected shell error (exit=${rc}) at line ${line} during ${CURRENT_TEST_ID}"
    fi
    finalize_run 1
}

on_sig_trap() {
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then
        return 0
    fi
    local sig="$1"
    local code="$2"
    ABORT_SIGNAL="$sig"
    ABORT_REASON="Interrupted by ${sig} during ${CURRENT_TEST_ID}"
    finalize_run "$code"
}

trap 'on_err_trap "$?" "$LINENO"' ERR
trap 'on_sig_trap "INT" 130' INT
trap 'on_sig_trap "TERM" 143' TERM
trap 'finalize_run "$?"' EXIT

printf "=== KIQ-PR02 Real Docker KRaft Runtime Qualification ===\n"
printf "Runtime Mode:    %s\n" "$KAFKA_RUNTIME"
printf "Project:         %s\n" "$COMPOSE_PROJECT_NAME"
printf "Run ID:          %s\n" "$TEST_RUN_ID"
printf "Kafka Image:     confluentinc/cp-kafka:%s\n" "$KIQ_EFFECTIVE_KAFKA_VERSION"
printf "Profile:         %s (broker=%s/%s/%s, controller=%s/%s/%s)\n" \
    "$RESOURCE_PROFILE" "$KAFKA_HEAP_SIZE" "$KAFKA_MEMORY_LIMIT" "$KAFKA_CPU_LIMIT" \
    "$KRAFT_CONTROLLER_HEAP_SIZE" "$KRAFT_CONTROLLER_MEMORY_LIMIT" "$KRAFT_CONTROLLER_CPU_LIMIT"
printf "Timestamp (UTC): %s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf "Host OS/Arch:    %s\n" "$(uname -srm)"
printf "Docker Context:  %s\n" "${DOCKER_CONTEXT:-$(kiq_docker context show 2>/dev/null || echo unknown)}"
kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" version --format 'Docker Client={{.Client.Version}} Server={{.Server.Version}} Arch={{.Server.Arch}}' 2>/dev/null || true
printf "Compose CLI:     %s (%s)\n\n" "$KIQ_COMPOSE_MODE" "$KIQ_COMPOSE_VERSION"

# Verify zero pre-existing resources and lock ownership manifest
if ! verify_fresh_disposable_project; then
    FINALIZED=true
    trap - EXIT ERR INT TERM
    rm -f "$LEDGER_FILE" "${LEDGER_FILE}.tmp" 2>/dev/null || true
    exit 2
fi

# Preflight Gate (core-only matches start-cluster.sh --core-only below, R05)
printf -- "--- Running KRaft Preflight Gate (--core-only) ---\n"
PREFLIGHT_RC=0
if "${REPO_ROOT}/scripts/preflight.sh" --core-only; then
    PREFLIGHT_RC=0
else
    PREFLIGHT_RC=$?
fi

if [ "$PREFLIGHT_RC" -ne 0 ]; then
    mark_remaining_status "BLOCKED" "KRaft preflight gate reported FATAL/BLOCKED precondition (exit=${PREFLIGHT_RC})"
    finalize_run 3
fi

# ==============================================================================
# KI01-KI04: Cold Start, Quorum, Broker Registration, Strict Health
# ==============================================================================
CURRENT_TEST_ID="KI01"
RESOURCES_MUTATED=true
if "${REPO_ROOT}/scripts/start-cluster.sh" --core-only; then
    set_test_status "KI01" "PASS" "Cold start of 3 dedicated controllers & 3 brokers on fresh volumes succeeded"
else
    set_test_status "KI01" "FAIL" "Cold start failed"
    finalize_run 1
fi

CURRENT_TEST_ID="KI02"
HEALTH_JSON=""
HEALTH_RC=0
if HEALTH_JSON="$("${REPO_ROOT}/scripts/health-check.sh" --json 2>/dev/null)"; then
    HEALTH_RC=0
else
    HEALTH_RC=$?
fi

CLUSTER_ID="$(python3 -c 'import json, sys; print((json.loads(sys.argv[1]).get("cluster_id") or "").strip())' "$HEALTH_JSON" 2>/dev/null || true)"

if [ "$HEALTH_RC" -eq 0 ] && python3 -c '
import json, sys
d = json.loads(sys.argv[1])
cq = d["controller_quorum"]
assert cq["current_voter_ids"] == [101, 102, 103]
assert cq["leader_id"] in (101, 102, 103)
assert len(cq["replication"]) >= 3
' "$HEALTH_JSON"; then
    set_test_status "KI02" "PASS" "Real 3-controller KRaft quorum verified (voters=[101,102,103], cluster=${CLUSTER_ID})"
else
    set_test_status "KI02" "FAIL" "KRaft quorum verification failed (rc=${HEALTH_RC})"
fi

CURRENT_TEST_ID="KI03"
if [ "$HEALTH_RC" -eq 0 ] && python3 -c 'import json, sys; assert json.loads(sys.argv[1])["registered_broker_ids"] == [1, 2, 3]' "$HEALTH_JSON"; then
    set_test_status "KI03" "PASS" "All 3 dedicated brokers (IDs 1, 2, 3) registered and consistent"
else
    set_test_status "KI03" "FAIL" "Broker registration failed"
fi

CURRENT_TEST_ID="KI04"
if [ "$HEALTH_RC" -eq 0 ] && printf "%s" "$HEALTH_JSON" | grep -q '"state": "HEALTHY"'; then
    set_test_status "KI04" "PASS" "Strict KRaft health gate returned HEALTHY (exit 0)"
else
    set_test_status "KI04" "FAIL" "Strict health returned exit=${HEALTH_RC}"
fi

# ==============================================================================
# KI05 & KI18: Real Produce/Consume Readiness & Safe Probe Cleanup
# ==============================================================================
CURRENT_TEST_ID="KI05"
PROBE_JSON=""
if PROBE_JSON="$("${REPO_ROOT}/scripts/readiness-probe.sh" --mode internal --expected-cluster-id "$CLUSTER_ID" --json 2>/dev/null)" && \
   printf "%s" "$PROBE_JSON" | grep -q '"status": "PASS"'; then
    set_test_status "KI05" "PASS" "Internal KRaft produce/consume readiness passed with exact payload"
else
    set_test_status "KI05" "FAIL" "Internal KRaft readiness probe failed"
fi

CURRENT_TEST_ID="KI18"
if printf "%s" "$PROBE_JSON" | grep -q '"cleanup_status": "verified_deleted"'; then
    set_test_status "KI18" "PASS" "Temporary probe topic verified deleted with zero residual probe topics"
else
    set_test_status "KI18" "FAIL" "Probe topic cleanup verification failed"
fi

# ==============================================================================
# KI06: Topic Replication (RF=3) & Min ISR=2 Verification
# ==============================================================================
CURRENT_TEST_ID="KI06"
if "${REPO_ROOT}/scripts/create-topics.sh" && "${REPO_ROOT}/scripts/create-topics.sh" --verify-only; then
    set_test_status "KI06" "PASS" "All 5 baseline topics created and verified with RF=3, min.insync.replicas=2"
else
    set_test_status "KI06" "FAIL" "Topic creation or RF/min.isr verification failed"
fi

# ==============================================================================
# KI07: Repeated Startup Preserves Identity & Existing Data (R07)
# ==============================================================================
CURRENT_TEST_ID="KI07"
PERSIST_TOPIC="kiq-kraft-persist-${TEST_RUN_ID}"
PERSIST_MSG="kraft-persist-payload-${TEST_RUN_ID}"
PERSIST_GROUP="kiq-kraft-cg-${TEST_RUN_ID}"

kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 kafka-topics --create \
    --bootstrap-server kafka-1:19092 --topic "$PERSIST_TOPIC" \
    --partitions 3 --replication-factor 3 --config min.insync.replicas=2 >/dev/null
printf "%s\n" "$PERSIST_MSG" | kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
    kafka-console-producer --bootstrap-server kafka-1:19092 --topic "$PERSIST_TOPIC" \
    --producer-property acks=all >/dev/null
# Commit consumer group offset before restarts and record exact numeric offset sum (R07 / KI10)
kiq_compose_timeout 25 exec -T kafka-1 kafka-console-consumer \
    --bootstrap-server kafka-1:19092 --topic "$PERSIST_TOPIC" \
    --group "$PERSIST_GROUP" --from-beginning --max-messages 1 --timeout-ms 15000 >/dev/null 2>&1

# Exact canonical consumer offset mapping parser (R12):
# Replaces aggregate offset summing with an exact sorted JSON mapping of
# (group, topic, partition -> committed offset) so swapped partition offsets with
# identical sums, missing committed partitions, duplicate rows, or malformed rows
# are all rejected deterministically.
# KIQ_R12_OFFSET_PARSER_START
parse_group_committed_offsets() {
    local desc="$1"
    local expected_group="$2"
    local expected_topic="$3"
    python3 -c '
import json, re, sys

raw, exp_group, exp_topic = sys.argv[1:4]
if not raw or not raw.strip():
    print("empty consumer-group describe output", file=sys.stderr)
    sys.exit(1)
if re.search(r"\b(ERROR|Exception|Error:|does not exist)\b", raw):
    print("consumer-group describe returned error output", file=sys.stderr)
    sys.exit(1)

mapping = {}
saw_data_for_topic = False
for line in raw.splitlines():
    stripped = line.strip()
    if not stripped:
        continue
    if stripped.startswith("GROUP ") or stripped.startswith("Consumer group "):
        continue
    parts = stripped.split()
    if len(parts) < 4:
        print(f"malformed consumer-group describe row: {stripped}", file=sys.stderr)
        sys.exit(1)
    grp, topic, part_s, cur_s = parts[0], parts[1], parts[2], parts[3]
    if topic != exp_topic:
        continue
    saw_data_for_topic = True
    if grp != exp_group:
        print(f"unexpected group in row: got {grp}, expected {exp_group}", file=sys.stderr)
        sys.exit(1)
    if not re.fullmatch(r"[0-9]+", part_s):
        print(f"invalid partition id in row: {part_s}", file=sys.stderr)
        sys.exit(1)
    if part_s in mapping:
        print(f"duplicate partition entry for ({grp}, {topic}, {part_s})", file=sys.stderr)
        sys.exit(1)
    if cur_s == "-":
        mapping[part_s] = "-"
    elif re.fullmatch(r"[0-9]+", cur_s):
        mapping[part_s] = int(cur_s)
    else:
        print(f"invalid current-offset value for partition {part_s}: {cur_s}", file=sys.stderr)
        sys.exit(1)

if not saw_data_for_topic or not mapping:
    print(f"no partition rows found for ({exp_group}, {exp_topic})", file=sys.stderr)
    sys.exit(1)

committed_positive = [p for p, v in mapping.items() if isinstance(v, int) and v >= 1]
if not committed_positive:
    print(f"no committed positive offset (>=1) found for ({exp_group}, {exp_topic}): {mapping}", file=sys.stderr)
    sys.exit(1)

sorted_offsets = {k: mapping[k] for k in sorted(mapping, key=lambda x: int(x))}
canonical = {
    "group": exp_group,
    "topic": exp_topic,
    "offsets": sorted_offsets,
}
print(json.dumps(canonical, sort_keys=True, separators=(",", ":")))
' "$desc" "$expected_group" "$expected_topic"
}
# KIQ_R12_OFFSET_PARSER_END

cg_pre_desc="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 kafka-consumer-groups \
    --bootstrap-server kafka-1:19092 --describe --group "$PERSIST_GROUP" 2>&1)"
PRE_DOWN_OFFSETS="$(parse_group_committed_offsets "$cg_pre_desc" "$PERSIST_GROUP" "$PERSIST_TOPIC" 2>/dev/null || echo "")"

if "${REPO_ROOT}/scripts/start-cluster.sh" --core-only; then
    cid_after="$("${REPO_ROOT}/scripts/health-check.sh" --json 2>/dev/null | python3 -c 'import json, sys; print(json.load(sys.stdin).get("cluster_id") or "")' 2>/dev/null || true)"
    got_ki07=""
    if got_ki07="$(kiq_compose_timeout 25 exec -T kafka-1 kafka-console-consumer \
        --bootstrap-server kafka-1:19092 --topic "$PERSIST_TOPIC" \
        --from-beginning --max-messages 1 --timeout-ms 15000 2>/dev/null | head -n 1 | tr -d '\r')" && \
       [ "$cid_after" = "$CLUSTER_ID" ] && [ "$got_ki07" = "$PERSIST_MSG" ]; then
        set_test_status "KI07" "PASS" "Repeated startup preserved exact Cluster ID (${CLUSTER_ID}) and persisted payload"
    else
        set_test_status "KI07" "FAIL" "Repeated startup check failed (cid=${cid_after} expected=${CLUSTER_ID}, payload=${got_ki07})"
    fi
else
    set_test_status "KI07" "FAIL" "Repeated startup failed"
fi

# ==============================================================================
# KI08: Stop/Start Preserves Messages & Cluster ID (R07)
# ==============================================================================
CURRENT_TEST_ID="KI08"
"${REPO_ROOT}/scripts/stop-cluster.sh" stop
"${REPO_ROOT}/scripts/start-cluster.sh" --core-only
cid_stop_start="$("${REPO_ROOT}/scripts/health-check.sh" --json 2>/dev/null | python3 -c 'import json, sys; print(json.load(sys.stdin).get("cluster_id") or "")' 2>/dev/null || true)"
got_msg=""
if [ "$cid_stop_start" = "$CLUSTER_ID" ] && \
   got_msg="$(kiq_compose_timeout 25 exec -T kafka-1 kafka-console-consumer \
       --bootstrap-server kafka-1:19092 --topic "$PERSIST_TOPIC" \
       --from-beginning --max-messages 1 --timeout-ms 15000 2>/dev/null | head -n 1 | tr -d '\r')" && \
   [ "$got_msg" = "$PERSIST_MSG" ]; then
    set_test_status "KI08" "PASS" "Stop/start preserved exact Cluster ID (${CLUSTER_ID}) and persisted Kafka payload"
else
    set_test_status "KI08" "FAIL" "Stop/start check failed (cid=${cid_stop_start}, expected=${CLUSTER_ID}; payload=${got_msg})"
fi

# ==============================================================================
# KI09 & KI10: Down/Up Preserves Controller Metadata, Broker Data, Topic Config & Exact Offsets (R07)
# ==============================================================================
CURRENT_TEST_ID="KI09"
"${REPO_ROOT}/scripts/stop-cluster.sh" down
vol_cnt="$(kiq_list_owned_volumes standard | awk 'NF{c++} END{print c+0}')"
"${REPO_ROOT}/scripts/start-cluster.sh" --core-only
got_msg2=""
cid_down="$( "${REPO_ROOT}/scripts/health-check.sh" --json 2>/dev/null | python3 -c 'import json, sys; print(json.load(sys.stdin).get("cluster_id") or "")' 2>/dev/null || true)"
if [ "$vol_cnt" -eq 6 ] && [ "$cid_down" = "$CLUSTER_ID" ] && \
   got_msg2="$(kiq_compose_timeout 25 exec -T kafka-1 kafka-console-consumer \
       --bootstrap-server kafka-1:19092 --topic "$PERSIST_TOPIC" \
       --from-beginning --max-messages 1 --timeout-ms 15000 2>/dev/null | head -n 1 | tr -d '\r')" && \
   [ "$got_msg2" = "$PERSIST_MSG" ]; then
    set_test_status "KI09" "PASS" "Down/up preserved all 6 volumes, controller metadata, Cluster ID, and broker data"
else
    set_test_status "KI09" "FAIL" "Down/up preservation failed (vols=${vol_cnt}, cid=${cid_down}, msg=${got_msg2})"
fi

CURRENT_TEST_ID="KI10"
cg_desc=""
POST_UP_OFFSETS=""
if "${REPO_ROOT}/scripts/create-topics.sh" --verify-only && \
   cg_desc="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 kafka-consumer-groups \
       --bootstrap-server kafka-1:19092 --describe --group "$PERSIST_GROUP" 2>&1)" && \
   POST_UP_OFFSETS="$(parse_group_committed_offsets "$cg_desc" "$PERSIST_GROUP" "$PERSIST_TOPIC" 2>/dev/null || echo "")" && \
   [ -n "$PRE_DOWN_OFFSETS" ] && [ -n "$POST_UP_OFFSETS" ] && [ "$POST_UP_OFFSETS" = "$PRE_DOWN_OFFSETS" ]; then
    set_test_status "KI10" "PASS" "Topic configs verified and exact committed consumer offset mapping (${POST_UP_OFFSETS}) survived down/up"
else
    set_test_status "KI10" "FAIL" "Topic config or exact committed offset mapping survival failed (pre=${PRE_DOWN_OFFSETS:-unset}, post=${POST_UP_OFFSETS:-unset})"
fi

# ==============================================================================
# KI11 & KI12: Committed & Aborted Transaction Isolation Verification (R06)
# ==============================================================================
CURRENT_TEST_ID="KI11"
TX_TOPIC="kiq-kraft-tx-${TEST_RUN_ID}"
kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 kafka-topics --create \
    --bootstrap-server kafka-1:19092 --topic "$TX_TOPIC" \
    --partitions 3 --replication-factor 3 --config min.insync.replicas=2 >/dev/null

# Verify Java runtime & Kafka client classpath prerequisite in selected image (R06)
TX_PREREQ_OK=true
if ! kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" run --rm \
    --entrypoint sh "confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}" \
    -c 'command -v java >/dev/null 2>&1 && ls /usr/share/java/kafka/kafka-clients-*.jar >/dev/null 2>&1' >/dev/null 2>&1; then
    TX_PREREQ_OK=false
fi

TX_OUT=""
TX_RC=1
TX_JSON_LINE=""
if [ "$TX_PREREQ_OK" = "false" ]; then
    set_test_status "KI11" "FAIL" "Transaction probe prerequisite failed: java or kafka-clients JAR missing in cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}"
    set_test_status "KI12" "FAIL" "Transaction probe prerequisite failed: java or kafka-clients JAR missing in cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}"
else
    if TX_OUT="$(kiq_docker_timeout 90 run --rm \
        --network "$(kiq_project_network_name)" \
        -v "${REPO_ROOT}/tests/fixtures:/fixtures:ro" \
        "confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}" \
        java -cp "/usr/share/java/kafka/*" /fixtures/KraftTxProbe.java \
            "kafka-1:19092,kafka-2:19093,kafka-3:19094" \
            "$TX_TOPIC" "kiq-tx-${TEST_RUN_ID}" \
            "tx-committed-${TEST_RUN_ID}" "tx-aborted-${TEST_RUN_ID}" "tx-sentinel-${TEST_RUN_ID}" 2>&1)"; then
        TX_RC=0
    else
        TX_RC=$?
    fi

    TX_JSON_LINE="$(printf "%s\n" "$TX_OUT" | grep -E '^\{.*aborted_visible_read_committed.*\}$' | tail -n 1 || true)"
    if [ "$TX_RC" -eq 0 ] && [ -n "$TX_JSON_LINE" ] && \
       python3 -c 'import json, sys; d=json.loads(sys.argv[1]); assert d["committed_visible"] is True and d["sentinel_visible"] is True' "$TX_JSON_LINE" 2>/dev/null; then
        set_test_status "KI11" "PASS" "Committed transactional record and post-abort sentinel consumed on partition 0 under read_committed (${TX_JSON_LINE})"
    else
        set_test_status "KI11" "FAIL" "Committed transaction verification failed (rc=${TX_RC})"
    fi

    CURRENT_TEST_ID="KI12"
    if [ "$TX_RC" -eq 0 ] && [ -n "$TX_JSON_LINE" ] && \
       python3 -c 'import json, sys; d=json.loads(sys.argv[1]); assert d["uncommitted_saw_aborted"] is True and d["sentinel_visible"] is True and d["aborted_visible_read_committed"] is False' "$TX_JSON_LINE" 2>/dev/null; then
        set_test_status "KI12" "PASS" "Positive control (read_uncommitted) saw aborted record on partition 0 while read_committed hid it through sentinel barrier (${TX_JSON_LINE})"
    else
        set_test_status "KI12" "FAIL" "Aborted transaction isolation verification failed (rc=${TX_RC})"
    fi
fi

# ==============================================================================
# KI13 & KI14: Broker Outage & Recovery
# ==============================================================================
CURRENT_TEST_ID="KI13"
kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" stop kafka-3
b_out_rc=0
if "${REPO_ROOT}/scripts/health-check.sh" --quiet >/dev/null 2>&1; then b_out_rc=0; else b_out_rc=$?; fi
if [ "$b_out_rc" -eq 1 ]; then
    set_test_status "KI13" "PASS" "One stopped broker (kafka-3) triggered strict health failure (exit 1)"
else
    set_test_status "KI13" "FAIL" "Expected exit 1 during kafka-3 outage, got ${b_out_rc}"
fi

CURRENT_TEST_ID="KI14"
kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" start kafka-3
b_rec=false
for _ in $(seq 1 30); do
    if "${REPO_ROOT}/scripts/health-check.sh" --quiet >/dev/null 2>&1; then b_rec=true; break; fi
    sleep 2
done
if [ "$b_rec" = "true" ]; then
    set_test_status "KI14" "PASS" "Restarting kafka-3 restored full HEALTHY KRaft state"
else
    set_test_status "KI14" "FAIL" "Cluster did not recover to HEALTHY after restarting kafka-3"
fi

# ==============================================================================
# KI15 & KI16: Controller Outage & Recovery
# ==============================================================================
CURRENT_TEST_ID="KI15"
kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" stop kafka-controller-3
c_out_rc=0
if "${REPO_ROOT}/scripts/health-check.sh" --quiet >/dev/null 2>&1; then c_out_rc=0; else c_out_rc=$?; fi
if [ "$c_out_rc" -eq 1 ]; then
    set_test_status "KI15" "PASS" "One stopped controller (kafka-controller-3) triggered strict health failure (exit 1)"
else
    set_test_status "KI15" "FAIL" "Expected exit 1 during kafka-controller-3 outage, got ${c_out_rc}"
fi

CURRENT_TEST_ID="KI16"
kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" start kafka-controller-3
c_rec=false
for _ in $(seq 1 30); do
    if "${REPO_ROOT}/scripts/health-check.sh" --quiet >/dev/null 2>&1; then c_rec=true; break; fi
    sleep 2
done
if [ "$c_rec" = "true" ]; then
    set_test_status "KI16" "PASS" "Restarting kafka-controller-3 restored full 3/3 quorum HEALTHY state"
else
    set_test_status "KI16" "FAIL" "Quorum did not recover to HEALTHY after restarting kafka-controller-3"
fi

# ==============================================================================
# KI17: Actual Container CPU, Memory & Heap Limits Match Active Profile on ALL 6 Nodes (R07)
# ==============================================================================
CURRENT_TEST_ID="KI17"
b_mem_b="$(kiq_size_to_bytes "$KAFKA_MEMORY_LIMIT")"
c_mem_b="$(kiq_size_to_bytes "$KRAFT_CONTROLLER_MEMORY_LIMIT")"
ki17_ok=true
ki17_err=""
for svc in kafka-1 kafka-2 kafka-3 kafka-controller-1 kafka-controller-2 kafka-controller-3; do
    scid="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" ps -q "$svc")"
    if [ -z "$scid" ]; then
        ki17_ok=false; ki17_err="missing container ID for ${svc}"; break
    fi
    if [[ "$svc" == kafka-controller-* ]]; then
        exp_m="$c_mem_b"; exp_c="$KRAFT_CONTROLLER_CPU_LIMIT"; exp_h="$KRAFT_CONTROLLER_HEAP_SIZE"
    else
        exp_m="$b_mem_b"; exp_c="$KAFKA_CPU_LIMIT"; exp_h="$KAFKA_HEAP_SIZE"
    fi
    if ! chk_err="$(python3 -c '
import json, sys
svc, raw, exp_mem, exp_cpu, exp_heap = sys.argv[1], sys.argv[2], int(sys.argv[3]), float(sys.argv[4]), sys.argv[5]
info = json.loads(raw)[0]
hc = info["HostConfig"]
actual_m = hc["Memory"]
assert actual_m == exp_mem, f"{svc} Memory={actual_m} != {exp_mem}"
assert abs(hc["NanoCpus"] - int(round(exp_cpu * 1e9))) <= 1000, f"{svc} NanoCpus mismatch"
assert f"KAFKA_HEAP_OPTS=-Xmx{exp_heap} -Xms{exp_heap}" in info["Config"]["Env"], f"{svc} missing heap {exp_heap}"
' "$svc" "$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" inspect "$scid")" "$exp_m" "$exp_c" "$exp_h" 2>&1)"; then
        ki17_ok=false; ki17_err="$chk_err"; break
    fi
done
if [ "$ki17_ok" = "true" ]; then
    set_test_status "KI17" "PASS" "All 3 brokers and all 3 controllers match active profile (${RESOURCE_PROFILE}) CPU/memory/heap limits"
else
    set_test_status "KI17" "FAIL" "Container resource limit verification failed: ${ki17_err}"
fi

# ==============================================================================
# KI19: Cross-Mode Operations Reach Ownership Guard & Reject Without Mutation (R07)
# ==============================================================================
CURRENT_TEST_ID="KI19"
xm_rc=0
xm_out=""
# Unset KIQ_COMPOSE_FILE explicitly so ZooKeeper mode resolves docker-compose.yml and hits
# kiq_verify_project_identity cross-mode guard (not a Compose-file override error)
if xm_out="$(env -u KIQ_COMPOSE_FILE KAFKA_RUNTIME=zookeeper COMPOSE_PROJECT_NAME="$COMPOSE_PROJECT_NAME" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" stop 2>&1)"; then
    xm_rc=0
else
    xm_rc=$?
fi
running_after_xm="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps \
    --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
    --format '{{.ID}}' | awk 'NF{c++} END{print c+0}')"
if [ "$xm_rc" -ne 0 ] && printf "%s" "$xm_out" | grep -qi "Cross-mode" && \
   [ "$running_after_xm" -ge 6 ] && "${REPO_ROOT}/scripts/health-check.sh" --quiet >/dev/null 2>&1; then
    set_test_status "KI19" "PASS" "Cross-mode ZooKeeper stop rejected by ownership guard with explicit Cross-mode error (all 6 KRaft nodes untouched)"
else
    set_test_status "KI19" "FAIL" "Cross-mode protection failed (rc=${xm_rc}, running=${running_after_xm}, out=$(printf "%s" "$xm_out" | head -n 1))"
fi

# ==============================================================================
# KN01-KN05: Connectivity Qualification
# ==============================================================================
CURRENT_TEST_ID="KN01"
if "${REPO_ROOT}/scripts/readiness-probe.sh" --mode docker-net --expected-cluster-id "$CLUSTER_ID" >/dev/null 2>&1; then
    set_test_status "KN01" "PASS" "Docker-network client verified KRaft internal endpoints & produce/consume"
else
    set_test_status "KN01" "FAIL" "Docker-network client probe failed"
fi

CURRENT_TEST_ID="KN02"
HOST_CLIENT_AVAILABLE=false
if command -v kafka-broker-api-versions >/dev/null 2>&1 || command -v kafka-broker-api-versions.sh >/dev/null 2>&1; then
    HOST_CLIENT_AVAILABLE=true
elif [ "$(uname -s)" = "Linux" ]; then
    HOST_CLIENT_AVAILABLE=true
fi
if [ "$HOST_CLIENT_AVAILABLE" = "false" ]; then
    set_test_status "KN02" "BLOCKED" "No native Kafka CLI tools on $(uname -s) host and Docker --network host unavailable"
else
    if "${REPO_ROOT}/scripts/readiness-probe.sh" --mode host --expected-cluster-id "$CLUSTER_ID" >/dev/null 2>&1; then
        set_test_status "KN02" "PASS" "Host client verified KRaft external endpoints & produce/consume"
    else
        set_test_status "KN02" "FAIL" "Host client executed against KRaft external endpoints and failed"
    fi
fi

CURRENT_TEST_ID="KN03"
set_test_status "KN03" "BLOCKED" "No independent remote client VM available in this execution environment"

# KN04 & KN05: Client pre-check + structured unreachable endpoint & wrong Cluster ID rejections
CURRENT_TEST_ID="KN04"
kn04_pre_rc=0
kn04_pre_out=""
if kn04_pre_out="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" run --rm -i \
    --network "$(kiq_project_network_name)" \
    "confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}" \
    kafka-broker-api-versions --bootstrap-server "kafka-1:19092" 2>&1)"; then
    kn04_pre_rc=0
else
    kn04_pre_rc=$?
fi

if [ "$kn04_pre_rc" -ne 0 ] || ! printf "%s\n" "$kn04_pre_out" | grep -Eq '\(id:[[:space:]]*1[[:space:]]'; then
    set_test_status "KN04" "FAIL" "KN04 prerequisite failed: client container could not complete baseline Kafka query"
else
    kn04_rc=0
    kn04_json=""
    if kn04_json="$("${REPO_ROOT}/scripts/readiness-probe.sh" --mode docker-net \
        --bootstrap-servers "127.0.0.1:$((EXTERNAL_KAFKA_3_PORT + 500))" \
        --expected-cluster-id "$CLUSTER_ID" --json 2>/dev/null)"; then
        kn04_rc=0
    else
        kn04_rc=$?
    fi
    if python3 -c '
import json, re, sys
rc, raw = int(sys.argv[1]), sys.argv[2]
assert rc == 1
obj = json.loads(raw)
assert obj.get("failed_stage") in ("connect", "advertised_endpoint")
reason = obj.get("failure_reason") or ""
assert not re.search(r"(Unable to find image|No such image|Cannot connect to the Docker daemon|command not found|OCI runtime)", reason, re.I)
assert re.search(r"(Connection|not reachable|Timed out|disconnected|could not be established|refused|Broker may not be available)", reason, re.I)
' "$kn04_rc" "$kn04_json" 2>/dev/null; then
        set_test_status "KN04" "PASS" "Client context pre-verified; unreachable endpoint rejected with structured Kafka connectivity error"
    else
        set_test_status "KN04" "FAIL" "Unreachable endpoint negative assertion failed (rc=${kn04_rc})"
    fi
fi

CURRENT_TEST_ID="KN05"
kn05_rc=0
kn05_json=""
if kn05_json="$("${REPO_ROOT}/scripts/readiness-probe.sh" --mode docker-net \
    --expected-cluster-id "wrong-kraft-cid-${TEST_RUN_ID}" --json 2>/dev/null)"; then
    kn05_rc=0
else
    kn05_rc=$?
fi
if python3 -c '
import json, sys
rc, raw = int(sys.argv[1]), sys.argv[2]
assert rc == 1
obj = json.loads(raw)
assert obj.get("failed_stage") == "cluster_id"
assert "Cluster ID mismatch" in (obj.get("failure_reason") or "")
' "$kn05_rc" "$kn05_json" 2>/dev/null; then
    set_test_status "KN05" "PASS" "Wrong Cluster ID rejected at cluster_id stage before topic mutation"
else
    set_test_status "KN05" "FAIL" "Wrong Cluster ID negative assertion failed (rc=${kn05_rc})"
fi

# ==============================================================================
# KI20: Guarded Disposable KRaft Purge + Identity Absence + Unrelated Volume Preservation (R07, R08)
# ==============================================================================
CURRENT_TEST_ID="KI20"
expected_id_file="$(kiq_kraft_identity_file "$CUR_DAEMON_ID" "$COMPOSE_PROJECT_NAME")"
if kiq_verify_run_manifest "$MANIFEST_FILE" "$TEST_RUN_ID" && \
   "${REPO_ROOT}/scripts/stop-cluster.sh" purge \
       --confirm-project "$COMPOSE_PROJECT_NAME" \
       --run-manifest "$MANIFEST_FILE" \
       --run-id "$TEST_RUN_ID" >/dev/null 2>&1; then
    CLEANUP_COMPLETED=true
    rm -f "$MANIFEST_FILE" || true
    rem_vols="$(kiq_list_owned_volumes standard | awk 'NF{c++} END{print c+0}')"
    post_all_vols="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls --format '{{.Name}}' 2>/dev/null || true)"
    unrelated_intact=true
    if [ -n "$PRE_EXISTING_VOLS" ]; then
        while IFS= read -r pv; do
            [ -z "$pv" ] && continue
            if ! printf "%s\n" "$post_all_vols" | awk -v v="$pv" '$0 == v {found=1; exit} END {exit found ? 0 : 1}'; then
                unrelated_intact=false
                break
            fi
        done <<< "$PRE_EXISTING_VOLS"
    fi
    if [ "$rem_vols" -eq 0 ] && [ ! -e "$expected_id_file" ] && [ "$unrelated_intact" = "true" ]; then
        set_test_status "KI20" "PASS" "Guarded KRaft purge removed all 6 disposable volumes and persisted identity record; all unrelated volumes untouched"
    else
        CLEANUP_FAILED=true
        set_test_status "KI20" "FAIL" "KI20 verification failed (rem_vols=${rem_vols}, id_file_exists=$([ -e "$expected_id_file" ] && echo true || echo false), unrelated_intact=${unrelated_intact})"
    fi
else
    CLEANUP_FAILED=true
    set_test_status "KI20" "FAIL" "Guarded disposable KRaft purge failed"
fi

finalize_run 0
