#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Real Docker Dual-Environment Isolation Qualification
# (T3: EI01-EI10 + FIX01 R05, R08)
#
# Qualifies simultaneous operation of two independent secure KRaft environments
# (disposable integration + disposable resilience-lab) on one Docker daemon:
#   EI01 - Start secure integration environment
#   EI02 - Start independent resilience-lab environment simultaneously
#   EI03 - Verify distinct live Cluster IDs
#   EI04 - Verify network, volume, and project separation
#   EI05 - Produce controlled multi-record payload ranges into each cluster
#   EI06 - Verify complete payload ranges, zero cross-cluster leakage, AND
#          cross-environment CA/credential rejection
#   EI07 - Execute bounded repeated integration probes CONCURRENTLY during
#          lab stop and restart (plus before and after)
#   EI08 - Down/up lab preserves its own identity and data
#   EI09 - Guarded disposable lab purge removes ONLY lab resources while
#          preserving exact integration containers, volumes, network, manifest,
#          and secrets
#   EI10 - Cross-environment relabeling/purge operation rejected with exact reason
#
# Disposable Ownership & Safety Guarantees (R05):
#   - Generates collision-resistant disposable project identities (never adopts
#     pre-existing containers, networks, volumes, manifests, identities, or
#     secrets — even when IT_RUN_ID is supplied).
#   - Creates daemon-bound and project-bound run ownership manifests BEFORE any
#     mutation and passes --run-manifest / --run-id to guarded purge.
#   - Tracks partial startup attempts BEFORE start-cluster.sh is invoked so
#     failures before STARTED=true still capture diagnostics and clean up.
#   - Propagates cleanup failures (never suppresses with || true) and preserves
#     residual-resource & manifest evidence on cleanup failure.
#   - Binds ALL direct Docker commands to the verified daemon/context via
#     kiq_docker_timeout.
#
# Exit codes:
#   0 - All EI01-EI10 PASSED against live dual Docker clusters and cleanup succeeded
#   1 - One or more tests FAILED, unexpected error, or cleanup failure
#   2 - Disposable project ownership/collision precondition violated (zero mutations)
#   3 - QUALIFICATION_PENDING (Docker runtime prerequisites BLOCKED)
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${REPO_ROOT}/scripts/lib/runtime.sh"
# shellcheck source=scripts/lib/kraft-storage.sh
. "${REPO_ROOT}/scripts/lib/kraft-storage.sh"
# shellcheck source=scripts/lib/environment.sh
. "${REPO_ROOT}/scripts/lib/environment.sh"
# shellcheck source=scripts/lib/security.sh
. "${REPO_ROOT}/scripts/lib/security.sh"

REQUIRED_TEST_IDS="EI01 EI02 EI03 EI04 EI05 EI06 EI07 EI08 EI09 EI10"
LEDGER_FILE="$(mktemp "${TMPDIR:-/tmp}/kiq-pr03-ei-ledger.XXXXXX")"
FINALIZED=false
SIGNAL_CAUGHT=""
RUNNER_ERROR_RC=0
CLEANUP_FAILED=false
CLIENT_TIMEOUT=45

# Initialize runtime context & verified Docker daemon once (R05)
KAFKA_RUNTIME=kraft ENVIRONMENT=integration kiq_load_runtime_config
kiq_validate_config
kiq_detect_compose_cmd || true

RUN_RAND="$(python3 -c 'import secrets; print(secrets.token_hex(4))' 2>/dev/null || printf "%04x%04x" "$RANDOM" "$RANDOM")"
RUN_ID="${IT_RUN_ID:-$(date -u +%Y%m%d%H%M%S)-$$-${RUN_RAND}}"
if ! [[ "$RUN_ID" =~ ^[a-zA-Z0-9._-]{6,64}$ ]]; then
    kiq_log_err "Invalid IT_RUN_ID format: '${RUN_ID}'"
    rm -f "$LEDGER_FILE"
    exit 2
fi
INT_PROJECT="kiq-pr03-int-${RUN_ID}"
LAB_PROJECT="kiq-pr03-lab-${RUN_ID}"

INT_ATTEMPTED=false
LAB_ATTEMPTED=false
INT_PURGED=false
LAB_PURGED=false
INT_MANIFEST_CREATED=false
LAB_MANIFEST_CREATED=false
DAEMON_ID=""
INT_RUN_MANIFEST=""
LAB_RUN_MANIFEST=""
MANIFEST_DIR="${KIQ_STATE_DIR:-${HOME}/.kiq}/runs"

set_status() {
    local tid="$1" status="$2" detail="$3"
    detail="$(printf "%s" "$detail" | tr '\t\r\n' '   ')"
    if [ -f "$LEDGER_FILE" ]; then
        awk -F'\t' -v id="$tid" '$1 != id' "$LEDGER_FILE" > "${LEDGER_FILE}.tmp" && mv "${LEDGER_FILE}.tmp" "$LEDGER_FILE"
    fi
    printf "%s\t%s\t%s\n" "$tid" "$status" "$detail" >> "$LEDGER_FILE"
    printf "[%-7s] %s — %s\n" "$status" "$tid" "$detail"
}

has_status() {
    [ -f "$LEDGER_FILE" ] && awk -F'\t' -v id="$1" '$1 == id {found=1; exit} END {exit found ? 0 : 1}' "$LEDGER_FILE"
}

check_disposable_project_clean() {
    local proj="$1"
    local did="$2"
    local run_manifest="$3"

    # 1. Existing run manifest collision
    if [ -e "$run_manifest" ] || [ -L "$run_manifest" ]; then
        kiq_log_err "Disposable run ownership collision: run manifest already exists (${run_manifest})"
        return 1
    fi
    # 2. Existing containers
    local existing_c=""
    if ! existing_c="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps -a \
        --filter "label=com.docker.compose.project=${proj}" --format '{{.ID}}' 2>&1)"; then
        kiq_log_err "Failed to inspect existing containers for '${proj}': ${existing_c}"
        return 1
    fi
    if [ -n "$existing_c" ]; then
        kiq_log_err "Pre-existing containers detected for disposable project '${proj}'; refusing adoption"
        return 1
    fi
    # 3. Existing volumes
    local existing_v=""
    if ! existing_v="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls \
        --filter "label=com.docker.compose.project=${proj}" --format '{{.Name}}' 2>&1)"; then
        kiq_log_err "Failed to inspect existing volumes for '${proj}': ${existing_v}"
        return 1
    fi
    if [ -n "$existing_v" ]; then
        kiq_log_err "Pre-existing volumes detected for disposable project '${proj}'; refusing adoption"
        return 1
    fi
    # 4. Existing network
    local existing_n=""
    if ! existing_n="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" network ls \
        --filter "name=^${proj}_kafka-network$" --format '{{.Name}}' 2>&1)"; then
        kiq_log_err "Failed to inspect existing network for '${proj}': ${existing_n}"
        return 1
    fi
    if printf "%s\n" "$existing_n" | grep -qx "${proj}_kafka-network"; then
        kiq_log_err "Pre-existing network detected for disposable project '${proj}'; refusing adoption"
        return 1
    fi
    # 5. Existing environment manifest, KRaft identity record, or secrets dir
    local env_m kraft_i sec_d
    env_m="$(kiq_env_manifest_file "$did" "$proj")"
    kraft_i="$(kiq_kraft_identity_file "$did" "$proj")"
    sec_d="$(kiq_sec_env_secrets_dir "$did" "$proj")"
    if [ -e "$env_m" ] || [ -L "$env_m" ] || [ -e "$kraft_i" ] || [ -L "$kraft_i" ] || [ -e "$sec_d" ] || [ -L "$sec_d" ]; then
        kiq_log_err "Pre-existing state detected for disposable project '${proj}' (manifest/identity/secrets); refusing adoption"
        return 1
    fi
    return 0
}

write_disposable_run_manifest() {
    local manifest_path="$1"
    local proj="$2"
    local did="$3"
    kiq_write_run_manifest "$manifest_path" "$RUN_ID" "$proj" "$did" "kraft"
}

capture_diagnostics() {
    local proj="$1"
    printf "\n--- Diagnostics for disposable project '%s' ---\n" "$proj" >&2
    kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps -a \
        --filter "label=com.docker.compose.project=${proj}" \
        --format '  {{.Names}} state={{.State}} status={{.Status}}' 2>&1 | kiq_sec_redact_stream >&2 || true
}

cleanup_disposable_project() {
    local env_name="$1"
    local proj="$2"
    local manifest_path="$3"
    local manifest_owned="$4"
    local subnet_val="$5"
    local p1="$6" p2="$7" p3="$8"

    if [ "$manifest_owned" != "true" ] || [ -z "$manifest_path" ] || [ ! -f "$manifest_path" ]; then
        kiq_log_err "CLEANUP FAILURE: refusing to purge '${proj}' without verified current-run-owned manifest"
        CLEANUP_FAILED=true
        return 1
    fi
    local p_out="" p_rc=0
    p_out="$(ENVIRONMENT="$env_name" COMPOSE_PROJECT_NAME="$proj" SUBNET="$subnet_val" \
        EXTERNAL_KAFKA_1_PORT="$p1" EXTERNAL_KAFKA_2_PORT="$p2" EXTERNAL_KAFKA_3_PORT="$p3" \
        "${REPO_ROOT}/scripts/stop-cluster.sh" purge \
        --confirm-project "$proj" \
        --run-manifest "$manifest_path" \
        --run-id "$RUN_ID" 2>&1)" || p_rc=$?
    if [ "$p_rc" -ne 0 ]; then
        kiq_log_err "CLEANUP FAILURE for disposable project '${proj}' (exit=${p_rc}; manifest '${manifest_path}' preserved):"
        printf "%s\n" "$p_out" | kiq_sec_redact_stream >&2
        CLEANUP_FAILED=true
        return 1
    fi
    if ! kiq_remove_owned_run_manifest "$manifest_path" "$RUN_ID" "$proj" "kraft"; then
        kiq_log_err "CLEANUP FAILURE: purge succeeded for '${proj}', but owned manifest removal failed (${manifest_path})"
        CLEANUP_FAILED=true
        return 1
    fi
    return 0
}

finalize_run() {
    local exit_code=$?
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ] || [ "$FINALIZED" = "true" ]; then
        return 0
    fi
    FINALIZED=true
    trap - EXIT INT TERM
    set +e

    if [ "$exit_code" -ne 0 ] && [ "$RUNNER_ERROR_RC" -eq 0 ]; then
        RUNNER_ERROR_RC="$exit_code"
    fi

    if [ "$exit_code" -ne 0 ] && [ "$exit_code" -ne 3 ]; then
        [ "$LAB_ATTEMPTED" = "true" ] && [ "$LAB_PURGED" != "true" ] && capture_diagnostics "$LAB_PROJECT"
        [ "$INT_ATTEMPTED" = "true" ] && [ "$INT_PURGED" != "true" ] && capture_diagnostics "$INT_PROJECT"
    fi

    if [ "$LAB_ATTEMPTED" = "true" ] && [ "$LAB_PURGED" != "true" ]; then
        if cleanup_disposable_project "resilience-lab" "$LAB_PROJECT" "$LAB_RUN_MANIFEST" "$LAB_MANIFEST_CREATED" \
            "172.30.20.0/24" 29192 29193 29194; then
            LAB_PURGED=true
            LAB_MANIFEST_CREATED=false
        fi
    elif [ "$LAB_MANIFEST_CREATED" = "true" ] && [ "$CLEANUP_FAILED" != "true" ]; then
        if ! kiq_remove_owned_run_manifest "$LAB_RUN_MANIFEST" "$RUN_ID" "$LAB_PROJECT" "kraft"; then
            CLEANUP_FAILED=true
        else
            LAB_MANIFEST_CREATED=false
        fi
    fi

    if [ "$INT_ATTEMPTED" = "true" ] && [ "$INT_PURGED" != "true" ]; then
        if cleanup_disposable_project "integration" "$INT_PROJECT" "$INT_RUN_MANIFEST" "$INT_MANIFEST_CREATED" \
            "172.30.10.0/24" 19192 19193 19194; then
            INT_PURGED=true
            INT_MANIFEST_CREATED=false
        fi
    elif [ "$INT_MANIFEST_CREATED" = "true" ] && [ "$CLEANUP_FAILED" != "true" ]; then
        if ! kiq_remove_owned_run_manifest "$INT_RUN_MANIFEST" "$RUN_ID" "$INT_PROJECT" "kraft"; then
            CLEANUP_FAILED=true
        else
            INT_MANIFEST_CREATED=false
        fi
    fi

    local tid
    for tid in $REQUIRED_TEST_IDS; do
        if ! has_status "$tid"; then
            if [ -n "$SIGNAL_CAUGHT" ]; then
                set_status "$tid" "NOT_RUN" "Not executed due to signal ${SIGNAL_CAUGHT}"
            else
                set_status "$tid" "NOT_RUN" "Not executed before runner termination (rc=${exit_code})"
            fi
        fi
    done

    local pass_c fail_c blk_c nr_c skip_c
    pass_c="$(awk -F'\t' '$2=="PASS"{c++} END{print c+0}' "$LEDGER_FILE")"
    fail_c="$(awk -F'\t' '$2=="FAIL"{c++} END{print c+0}' "$LEDGER_FILE")"
    blk_c="$(awk -F'\t' '$2=="BLOCKED"{c++} END{print c+0}' "$LEDGER_FILE")"
    nr_c="$(awk -F'\t' '$2=="NOT_RUN"{c++} END{print c+0}' "$LEDGER_FILE")"
    skip_c="$(awk -F'\t' '$2=="SKIPPED"{c++} END{print c+0}' "$LEDGER_FILE")"
    rm -f "$LEDGER_FILE" "${LEDGER_FILE}.tmp"

    printf "\n=== KIQ-PR03 Dual-Environment Isolation Summary (T3: EI01-EI10) ===\n"
    printf "PASS=%d FAIL=%d BLOCKED=%d NOT_RUN=%d SKIPPED=%d CLEANUP_FAILED=%s\n" \
        "$pass_c" "$fail_c" "$blk_c" "$nr_c" "$skip_c" "$CLEANUP_FAILED"

    if [ "$CLEANUP_FAILED" = "true" ]; then
        printf "Verdict: FAIL (CLEANUP FAILURE — residual resources/manifests preserved for inspection)\n"
        exit 1
    elif [ -n "$SIGNAL_CAUGHT" ]; then
        printf "Verdict: FAIL (interrupted by %s)\n" "$SIGNAL_CAUGHT"
        exit "$exit_code"
    elif [ "$exit_code" -eq 2 ] && [ "$pass_c" -eq 0 ] && [ "$blk_c" -eq 0 ]; then
        printf "Verdict: PRECONDITION_REJECTED (exit=2)\n"
        exit 2
    elif [ "$fail_c" -gt 0 ]; then
        printf "Verdict: FAIL\n"
        exit 1
    elif [ "$blk_c" -gt 0 ] || [ "$nr_c" -gt 0 ] || [ "$skip_c" -gt 0 ]; then
        printf "Verdict: QUALIFICATION_PENDING (required dual-environment tests remain BLOCKED/NOT_RUN)\n"
        exit 3
    else
        printf "Verdict: PASS\n"
        exit 0
    fi
}
trap finalize_run EXIT
trap 'SIGNAL_CAUGHT=INT; exit 130' INT
trap 'SIGNAL_CAUGHT=TERM; exit 143' TERM

printf "=== KIQ-PR03 Real Docker Dual-Environment Isolation Qualification ===\n"
printf "Integration Project: %s (ENVIRONMENT=integration, sasl_ssl)\n" "$INT_PROJECT"
printf "Lab Project:         %s (ENVIRONMENT=resilience-lab, sasl_ssl)\n" "$LAB_PROJECT"
printf "Run ID:              %s\n" "$RUN_ID"
printf "Timestamp (UTC):     %s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

if ! DAEMON_ID="$(kiq_get_docker_daemon_id 2>/dev/null)" || [ -z "$DAEMON_ID" ]; then
    for tid in $REQUIRED_TEST_IDS; do
        set_status "$tid" "BLOCKED" "Docker daemon unreachable or daemon identity unverifiable"
    done
    exit 3
fi

INT_RUN_MANIFEST="${MANIFEST_DIR}/${INT_PROJECT}.run-manifest.json"
LAB_RUN_MANIFEST="${MANIFEST_DIR}/${LAB_PROJECT}.run-manifest.json"

# R05: Reject ANY pre-existing containers, networks, volumes, manifests, identities, or secrets
if ! check_disposable_project_clean "$INT_PROJECT" "$DAEMON_ID" "$INT_RUN_MANIFEST" || \
   ! check_disposable_project_clean "$LAB_PROJECT" "$DAEMON_ID" "$LAB_RUN_MANIFEST"; then
    exit 2
fi

# Dual-environment preflight gate (both environments must satisfy daemon/storage/port/RAM prerequisites)
pre_rc=0
ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" SUBNET="172.30.10.0/24" \
    EXTERNAL_KAFKA_1_PORT=19192 EXTERNAL_KAFKA_2_PORT=19193 EXTERNAL_KAFKA_3_PORT=19194 \
    "${REPO_ROOT}/scripts/preflight.sh" --core-only || pre_rc=$?
if [ "$pre_rc" -ne 0 ]; then
    for tid in $REQUIRED_TEST_IDS; do
        set_status "$tid" "BLOCKED" "Dual-environment preflight gate blocked (exit=${pre_rc})"
    done
    exit 3
fi

# Verify daemon RAM is sufficient for simultaneous 12-node dual-cluster execution (>= 18 GiB)
daemon_ram_bytes="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" info --format '{{.MemTotal}}' 2>/dev/null || echo 0)"
daemon_ram_mib=$(( daemon_ram_bytes / 1048576 ))
if [ "$daemon_ram_mib" -lt 18432 ]; then
    for tid in $REQUIRED_TEST_IDS; do
        set_status "$tid" "BLOCKED" "Insufficient Docker daemon RAM for simultaneous 12-node dual KRaft environments (${daemon_ram_mib} MiB < 18432 MiB)"
    done
    exit 3
fi

# R05, R10, R11: Exclusively create & verify daemon+project-bound run manifests BEFORE any mutation.
# Ownership flags are set ONLY after successful exclusive creation so pre-existing/foreign manifests
# can NEVER be deleted by finalization.
if ! write_disposable_run_manifest "$INT_RUN_MANIFEST" "$INT_PROJECT" "$DAEMON_ID"; then
    exit 2
fi
INT_MANIFEST_CREATED=true
if ! write_disposable_run_manifest "$LAB_RUN_MANIFEST" "$LAB_PROJECT" "$DAEMON_ID"; then
    exit 2
fi
LAB_MANIFEST_CREATED=true

# EI01: Start secure integration environment (mark attempted BEFORE invoking start-cluster.sh!)
INT_ATTEMPTED=true
if ENVIRONMENT=integration PROFILE=local-dev COMPOSE_PROJECT_NAME="$INT_PROJECT" SUBNET="172.30.10.0/24" \
    EXTERNAL_KAFKA_1_PORT=19192 EXTERNAL_KAFKA_2_PORT=19193 EXTERNAL_KAFKA_3_PORT=19194 \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only; then
    set_status "EI01" "PASS" "Secure KRaft integration environment started (${INT_PROJECT})"
else
    set_status "EI01" "FAIL" "Failed to start secure integration environment"
    exit 1
fi

# EI02: Start independent resilience-lab environment simultaneously
LAB_ATTEMPTED=true
if ENVIRONMENT=resilience-lab PROFILE=local-dev COMPOSE_PROJECT_NAME="$LAB_PROJECT" SUBNET="172.30.20.0/24" \
    EXTERNAL_KAFKA_1_PORT=29192 EXTERNAL_KAFKA_2_PORT=29193 EXTERNAL_KAFKA_3_PORT=29194 \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only; then
    set_status "EI02" "PASS" "Independent resilience-lab started simultaneously (${LAB_PROJECT})"
else
    set_status "EI02" "FAIL" "Failed to start simultaneous resilience-lab environment"
    exit 1
fi

# EI03: Distinct live Cluster IDs
int_cid="$(kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" SUBNET="172.30.10.0/24" \
    EXTERNAL_KAFKA_1_PORT=19192 EXTERNAL_KAFKA_2_PORT=19193 EXTERNAL_KAFKA_3_PORT=19194 \
    "${REPO_ROOT}/scripts/health-check.sh" --json | python3 -c 'import json,sys; print(json.load(sys.stdin).get("cluster_id") or "")')"
lab_cid="$(kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" SUBNET="172.30.20.0/24" \
    EXTERNAL_KAFKA_1_PORT=29192 EXTERNAL_KAFKA_2_PORT=29193 EXTERNAL_KAFKA_3_PORT=29194 \
    "${REPO_ROOT}/scripts/health-check.sh" --json | python3 -c 'import json,sys; print(json.load(sys.stdin).get("cluster_id") or "")')"
if [ -n "$int_cid" ] && [ -n "$lab_cid" ] && [ "$int_cid" != "$lab_cid" ]; then
    set_status "EI03" "PASS" "Distinct live Cluster IDs verified (int=${int_cid}, lab=${lab_cid})"
else
    set_status "EI03" "FAIL" "Cluster IDs missing or identical (int=${int_cid}, lab=${lab_cid})"
fi

# EI04: Distinct networks, volumes, and projects (using context-bound kiq_docker_timeout)
int_vols="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls --filter "label=com.docker.compose.project=${INT_PROJECT}" --format '{{.Name}}' | awk 'NF{c++} END{print c+0}')"
lab_vols="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls --filter "label=com.docker.compose.project=${LAB_PROJECT}" --format '{{.Name}}' | awk 'NF{c++} END{print c+0}')"
if [ "$int_vols" -eq 6 ] && [ "$lab_vols" -eq 6 ] && \
   kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" network inspect "${INT_PROJECT}_kafka-network" >/dev/null 2>&1 && \
   kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" network inspect "${LAB_PROJECT}_kafka-network" >/dev/null 2>&1; then
    set_status "EI04" "PASS" "Verified distinct projects, networks, and 6+6 volumes"
else
    set_status "EI04" "FAIL" "Network or volume separation check failed (int_vols=${int_vols}, lab_vols=${lab_vols})"
fi

# EI05 & EI06 (R08): Controlled multi-record payload ranges + zero cross-cluster leakage + cross-env CA/cred rejection
iso_topic="kiq-iso-${RUN_ID}"
kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" SUBNET="172.30.10.0/24" \
    EXTERNAL_KAFKA_1_PORT=19192 EXTERNAL_KAFKA_2_PORT=19193 EXTERNAL_KAFKA_3_PORT=19194 \
    "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-topics --bootstrap-server kafka-1:19092 --command-config /etc/kafka/secrets/broker-admin.properties \
    --create --topic "$iso_topic" --partitions 3 --replication-factor 3 --config min.insync.replicas=2 >/dev/null
kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" SUBNET="172.30.20.0/24" \
    EXTERNAL_KAFKA_1_PORT=29192 EXTERNAL_KAFKA_2_PORT=29193 EXTERNAL_KAFKA_3_PORT=29194 \
    "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-topics --bootstrap-server kafka-1:19092 --command-config /etc/kafka/secrets/broker-admin.properties \
    --create --topic "$iso_topic" --partitions 3 --replication-factor 3 --config min.insync.replicas=2 >/dev/null

printf "int-seq-1-%s\nint-seq-2-%s\nint-seq-3-%s\n" "$RUN_ID" "$RUN_ID" "$RUN_ID" | \
    kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" SUBNET="172.30.10.0/24" \
    EXTERNAL_KAFKA_1_PORT=19192 EXTERNAL_KAFKA_2_PORT=19193 EXTERNAL_KAFKA_3_PORT=19194 \
    "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-console-producer --bootstrap-server kafka-1:19092 --producer.config /etc/kafka/secrets/broker-admin.properties --topic "$iso_topic" --producer-property acks=all >/dev/null
printf "lab-seq-1-%s\nlab-seq-2-%s\nlab-seq-3-%s\n" "$RUN_ID" "$RUN_ID" "$RUN_ID" | \
    kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" SUBNET="172.30.20.0/24" \
    EXTERNAL_KAFKA_1_PORT=29192 EXTERNAL_KAFKA_2_PORT=29193 EXTERNAL_KAFKA_3_PORT=29194 \
    "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-console-producer --bootstrap-server kafka-1:19092 --producer.config /etc/kafka/secrets/broker-admin.properties --topic "$iso_topic" --producer-property acks=all >/dev/null
set_status "EI05" "PASS" "Produced controlled 3-record payload ranges into integration and resilience-lab"

got_int="$(kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" SUBNET="172.30.10.0/24" \
    EXTERNAL_KAFKA_1_PORT=19192 EXTERNAL_KAFKA_2_PORT=19193 EXTERNAL_KAFKA_3_PORT=19194 \
    "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-console-consumer --bootstrap-server kafka-1:19092 --consumer.config /etc/kafka/secrets/broker-admin.properties \
    --topic "$iso_topic" --from-beginning --max-messages 3 --timeout-ms 15000 2>/dev/null | tr -d '\r' | sort)"
got_lab="$(kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" SUBNET="172.30.20.0/24" \
    EXTERNAL_KAFKA_1_PORT=29192 EXTERNAL_KAFKA_2_PORT=29193 EXTERNAL_KAFKA_3_PORT=29194 \
    "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-console-consumer --bootstrap-server kafka-1:19092 --consumer.config /etc/kafka/secrets/broker-admin.properties \
    --topic "$iso_topic" --from-beginning --max-messages 3 --timeout-ms 15000 2>/dev/null | tr -d '\r' | sort)"

exp_int="$(printf "int-seq-1-%s\nint-seq-2-%s\nint-seq-3-%s\n" "$RUN_ID" "$RUN_ID" "$RUN_ID" | sort)"
exp_lab="$(printf "lab-seq-1-%s\nlab-seq-2-%s\nlab-seq-3-%s\n" "$RUN_ID" "$RUN_ID" "$RUN_ID" | sort)"

# Cross-environment CA & credential rejection: mount integration client secrets onto lab network
int_sec_dir="$(kiq_sec_env_secrets_dir "$DAEMON_ID" "$INT_PROJECT")"
lab_sec_dir="$(kiq_sec_env_secrets_dir "$DAEMON_ID" "$LAB_PROJECT")"
xca_out="" xca_rc=0
xca_out="$(kiq_docker_timeout "$CLIENT_TIMEOUT" run --rm --network "${LAB_PROJECT}_kafka-network" \
    -v "${int_sec_dir}/clients/by-principal/kiq-admin:/kiq-client-secrets:ro" \
    "confluentinc/cp-kafka:8.2.5" kafka-broker-api-versions \
    --bootstrap-server kafka-1:19092 --command-config /kiq-client-secrets/client.properties 2>&1)" || xca_rc=$?

if [ "$got_int" = "$exp_int" ] && [ "$got_lab" = "$exp_lab" ] && \
   ! printf "%s" "$got_int" | grep -q "lab-seq-" && ! printf "%s" "$got_lab" | grep -q "int-seq-" && \
   [ "$xca_rc" -ne 0 ] && printf "%s" "$xca_out" | grep -Eqi "PKIX|SSLHandshakeException|certificate|unable to find valid certification path"; then
    set_status "EI06" "PASS" "Complete payload ranges verified, zero cross-cluster leakage, and cross-environment CA/credentials rejected"
else
    set_status "EI06" "FAIL" "Isolation or cross-env CA rejection failed (xca_rc=${xca_rc})"
fi

# EI07 (R08): Bounded repeated integration probes CONCURRENTLY during lab stop and restart
probe_log="$(mktemp "${TMPDIR:-/tmp}/kiq-ei07-probes.XXXXXX")"
probe_stop_flag="$(mktemp "${TMPDIR:-/tmp}/kiq-ei07-stop.XXXXXX")"
rm -f "$probe_stop_flag"

(
    while [ ! -f "$probe_stop_flag" ]; do
        if kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" \
            SUBNET="172.30.10.0/24" EXTERNAL_KAFKA_1_PORT=19192 EXTERNAL_KAFKA_2_PORT=19193 EXTERNAL_KAFKA_3_PORT=19194 \
            "${REPO_ROOT}/scripts/readiness-probe.sh" --mode internal --expected-cluster-id "$int_cid" >/dev/null 2>&1; then
            printf "PASS\n" >> "$probe_log"
        else
            printf "FAIL\n" >> "$probe_log"
        fi
        sleep 2
    done
) &
probe_pid=$!

ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" SUBNET="172.30.20.0/24" \
    EXTERNAL_KAFKA_1_PORT=29192 EXTERNAL_KAFKA_2_PORT=29193 EXTERNAL_KAFKA_3_PORT=29194 \
    "${REPO_ROOT}/scripts/stop-cluster.sh" stop
ENVIRONMENT=resilience-lab PROFILE=local-dev COMPOSE_PROJECT_NAME="$LAB_PROJECT" SUBNET="172.30.20.0/24" \
    EXTERNAL_KAFKA_1_PORT=29192 EXTERNAL_KAFKA_2_PORT=29193 EXTERNAL_KAFKA_3_PORT=29194 \
    "${REPO_ROOT}/scripts/stop-cluster.sh" restart --core-only

touch "$probe_stop_flag"
wait "$probe_pid" || true
# Also execute one post-restart probe
if kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" \
    SUBNET="172.30.10.0/24" EXTERNAL_KAFKA_1_PORT=19192 EXTERNAL_KAFKA_2_PORT=19193 EXTERNAL_KAFKA_3_PORT=19194 \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode internal --expected-cluster-id "$int_cid" >/dev/null 2>&1; then
    printf "PASS\n" >> "$probe_log"
else
    printf "FAIL\n" >> "$probe_log"
fi

ei07_passes="$(grep -c '^PASS$' "$probe_log" || true)"
ei07_fails="$(grep -c '^FAIL$' "$probe_log" || true)"
rm -f "$probe_log" "$probe_stop_flag"
if [ "$ei07_passes" -ge 2 ] && [ "$ei07_fails" -eq 0 ]; then
    set_status "EI07" "PASS" "Continuous bounded integration probes passed during lab stop and restart (passes=${ei07_passes}, fails=0)"
else
    set_status "EI07" "FAIL" "Continuous integration probes failed during lab lifecycle (passes=${ei07_passes}, fails=${ei07_fails})"
fi

# EI08: Down/up lab preserves its own Cluster ID and full payload range
ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" SUBNET="172.30.20.0/24" \
    EXTERNAL_KAFKA_1_PORT=29192 EXTERNAL_KAFKA_2_PORT=29193 EXTERNAL_KAFKA_3_PORT=29194 \
    "${REPO_ROOT}/scripts/stop-cluster.sh" down
ENVIRONMENT=resilience-lab PROFILE=local-dev COMPOSE_PROJECT_NAME="$LAB_PROJECT" SUBNET="172.30.20.0/24" \
    EXTERNAL_KAFKA_1_PORT=29192 EXTERNAL_KAFKA_2_PORT=29193 EXTERNAL_KAFKA_3_PORT=29194 \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only
lab_cid2="$(kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" SUBNET="172.30.20.0/24" \
    EXTERNAL_KAFKA_1_PORT=29192 EXTERNAL_KAFKA_2_PORT=29193 EXTERNAL_KAFKA_3_PORT=29194 \
    "${REPO_ROOT}/scripts/health-check.sh" --json | python3 -c 'import json,sys; print(json.load(sys.stdin).get("cluster_id") or "")')"
got_lab2="$(kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" SUBNET="172.30.20.0/24" \
    EXTERNAL_KAFKA_1_PORT=29192 EXTERNAL_KAFKA_2_PORT=29193 EXTERNAL_KAFKA_3_PORT=29194 \
    "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-console-consumer --bootstrap-server kafka-1:19092 --consumer.config /etc/kafka/secrets/broker-admin.properties \
    --topic "$iso_topic" --from-beginning --max-messages 3 --timeout-ms 15000 2>/dev/null | tr -d '\r' | sort)"
if [ "$lab_cid2" = "$lab_cid" ] && [ "$got_lab2" = "$exp_lab" ]; then
    set_status "EI08" "PASS" "Lab down/up preserved exact Cluster ID (${lab_cid}) and all 3 payloads"
else
    set_status "EI08" "FAIL" "Lab down/up preservation failed (cid=${lab_cid2})"
fi

# EI10: Cross-environment relabeling/operation rejected with exact reason
xenv_out="" xenv_rc=0
xenv_out="$(ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$INT_PROJECT" SUBNET="172.30.10.0/24" \
    EXTERNAL_KAFKA_1_PORT=19192 EXTERNAL_KAFKA_2_PORT=19193 EXTERNAL_KAFKA_3_PORT=19194 \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "$INT_PROJECT" 2>&1)" || xenv_rc=$?
if [ "$xenv_rc" -ne 0 ] && printf "%s" "$xenv_out" | grep -q "Environment relabeling rejected"; then
    set_status "EI10" "PASS" "Cross-environment purge rejected with exact Environment relabeling error"
else
    set_status "EI10" "FAIL" "Cross-environment rejection check failed (rc=${xenv_rc})"
fi

# EI09 (R08): Guarded lab purge removes ONLY lab resources while preserving exact sibling integration inventory
cleanup_disposable_project "resilience-lab" "$LAB_PROJECT" "$LAB_RUN_MANIFEST" "$LAB_MANIFEST_CREATED" "172.30.20.0/24" 29192 29193 29194
LAB_PURGED=true
LAB_MANIFEST_CREATED=false
rem_lab_c="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps -a --filter "label=com.docker.compose.project=${LAB_PROJECT}" --format '{{.ID}}' | awk 'NF{c++} END{print c+0}')"
rem_lab_v="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls --filter "label=com.docker.compose.project=${LAB_PROJECT}" --format '{{.Name}}' | awk 'NF{c++} END{print c+0}')"
rem_int_c="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps --filter "label=com.docker.compose.project=${INT_PROJECT}" --format '{{.ID}}' | awk 'NF{c++} END{print c+0}')"
rem_int_v="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls --filter "label=com.docker.compose.project=${INT_PROJECT}" --format '{{.Name}}' | awk 'NF{c++} END{print c+0}')"
lab_m_file="$(kiq_env_manifest_file "$DAEMON_ID" "$LAB_PROJECT")"
int_m_file="$(kiq_env_manifest_file "$DAEMON_ID" "$INT_PROJECT")"

if [ "$rem_lab_c" -eq 0 ] && [ "$rem_lab_v" -eq 0 ] && \
   [ ! -e "$lab_m_file" ] && [ ! -e "$lab_sec_dir" ] && \
   [ "$rem_int_c" -eq 6 ] && [ "$rem_int_v" -eq 6 ] && \
   [ -f "$int_m_file" ] && [ -d "$int_sec_dir" ] && \
   kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" network inspect "${INT_PROJECT}_kafka-network" >/dev/null 2>&1 && \
   ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" SUBNET="172.30.10.0/24" \
       EXTERNAL_KAFKA_1_PORT=19192 EXTERNAL_KAFKA_2_PORT=19193 EXTERNAL_KAFKA_3_PORT=19194 \
       "${REPO_ROOT}/scripts/health-check.sh" --json >/dev/null 2>&1 && \
   ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" SUBNET="172.30.10.0/24" \
       EXTERNAL_KAFKA_1_PORT=19192 EXTERNAL_KAFKA_2_PORT=19193 EXTERNAL_KAFKA_3_PORT=19194 \
       "${REPO_ROOT}/scripts/readiness-probe.sh" --mode internal --expected-cluster-id "$int_cid" >/dev/null 2>&1; then
    set_status "EI09" "PASS" "Lab purge removed 100% of lab resources while preserving all 6 integration containers/volumes, network, manifest, and secrets"
else
    set_status "EI09" "FAIL" "Lab purge or sibling integration preservation check failed (lab_c=${rem_lab_c}, lab_v=${rem_lab_v}, int_c=${rem_int_c}, int_v=${rem_int_v})"
fi
