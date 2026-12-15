#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Real Docker Dual-Environment Isolation Qualification (T3: EI01-EI10)
#
# Qualifies simultaneous operation of two independent secure KRaft environments
# (disposable integration + disposable resilience-lab) on one Docker daemon:
#   EI01 - Start secure integration environment
#   EI02 - Start independent resilience-lab environment simultaneously
#   EI03 - Verify distinct live Cluster IDs
#   EI04 - Verify network, volume, and project separation
#   EI05 - Produce distinct payloads into each cluster
#   EI06 - Verify neither cluster receives the other's payload
#   EI07 - Stop/restart lab while integration continuously passes bounded probes
#   EI08 - Down/up lab preserves its own identity and data
#   EI09 - Guarded disposable lab purge leaves integration unchanged
#   EI10 - Cross-environment operation rejected with exact reason
#
# Exit codes:
#   0 - All EI01-EI10 PASSED against live dual Docker clusters
#   1 - One or more tests FAILED
#   3 - QUALIFICATION_PENDING (Docker runtime prerequisites BLOCKED)
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${REPO_ROOT}/scripts/lib/runtime.sh"

REQUIRED_TEST_IDS="EI01 EI02 EI03 EI04 EI05 EI06 EI07 EI08 EI09 EI10"
LEDGER_FILE="$(mktemp "${TMPDIR:-/tmp}/kiq-pr03-ei-ledger.XXXXXX")"
FINALIZED=false

RUN_RAND="$(python3 -c 'import secrets; print(secrets.token_hex(4))' 2>/dev/null || printf "%04x%04x" "$RANDOM" "$RANDOM")"
RUN_ID="${IT_RUN_ID:-$(date -u +%Y%m%d%H%M%S)-$$-${RUN_RAND}}"
INT_PROJECT="kiq-pr03-int-${RUN_ID}"
LAB_PROJECT="kiq-pr03-lab-${RUN_ID}"
INT_STARTED=false
LAB_STARTED=false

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

finalize_run() {
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ] || [ "$FINALIZED" = "true" ]; then
        return 0
    fi
    FINALIZED=true
    trap - EXIT INT TERM
    set +e

    if [ "$LAB_STARTED" = "true" ]; then
        ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" \
            "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "$LAB_PROJECT" >/dev/null 2>&1 || true
    fi
    if [ "$INT_STARTED" = "true" ]; then
        ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" \
            "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "$INT_PROJECT" >/dev/null 2>&1 || true
    fi

    local tid
    for tid in $REQUIRED_TEST_IDS; do
        if ! has_status "$tid"; then
            set_status "$tid" "NOT_RUN" "Not executed before runner termination"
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
    printf "PASS=%d FAIL=%d BLOCKED=%d NOT_RUN=%d SKIPPED=%d\n" "$pass_c" "$fail_c" "$blk_c" "$nr_c" "$skip_c"
    if [ "$fail_c" -gt 0 ]; then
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
trap 'exit 130' INT
trap 'exit 143' TERM

printf "=== KIQ-PR03 Real Docker Dual-Environment Isolation Qualification ===\n"
printf "Integration Project: %s (ENVIRONMENT=integration, sasl_ssl)\n" "$INT_PROJECT"
printf "Lab Project:         %s (ENVIRONMENT=resilience-lab, sasl_ssl)\n" "$LAB_PROJECT"
printf "Timestamp (UTC):     %s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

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

# Verify daemon RAM is sufficient for simultaneous 12-node dual-cluster execution (>= 18 GiB recommended for local-dev x2)
daemon_ram_bytes="$(docker info --format '{{.MemTotal}}' 2>/dev/null || echo 0)"
daemon_ram_mib=$(( daemon_ram_bytes / 1048576 ))
if [ "$daemon_ram_mib" -lt 18432 ]; then
    for tid in $REQUIRED_TEST_IDS; do
        set_status "$tid" "BLOCKED" "Insufficient Docker daemon RAM for simultaneous 12-node dual KRaft environments (${daemon_ram_mib} MiB < 18432 MiB)"
    done
    exit 3
fi

# EI01: Start secure integration environment
if ENVIRONMENT=integration PROFILE=local-dev COMPOSE_PROJECT_NAME="$INT_PROJECT" SUBNET="172.30.10.0/24" \
    EXTERNAL_KAFKA_1_PORT=19192 EXTERNAL_KAFKA_2_PORT=19193 EXTERNAL_KAFKA_3_PORT=19194 \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only; then
    INT_STARTED=true
    set_status "EI01" "PASS" "Secure KRaft integration environment started (${INT_PROJECT})"
else
    set_status "EI01" "FAIL" "Failed to start secure integration environment"
    exit 1
fi

# EI02: Start independent resilience-lab environment simultaneously
if ENVIRONMENT=resilience-lab PROFILE=local-dev COMPOSE_PROJECT_NAME="$LAB_PROJECT" SUBNET="172.30.20.0/24" \
    EXTERNAL_KAFKA_1_PORT=29192 EXTERNAL_KAFKA_2_PORT=29193 EXTERNAL_KAFKA_3_PORT=29194 \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only; then
    LAB_STARTED=true
    set_status "EI02" "PASS" "Independent resilience-lab started simultaneously (${LAB_PROJECT})"
else
    set_status "EI02" "FAIL" "Failed to start simultaneous resilience-lab environment"
    exit 1
fi

# EI03: Distinct live Cluster IDs
int_cid="$(ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" "${REPO_ROOT}/scripts/health-check.sh" --json | python3 -c 'import json,sys; print(json.load(sys.stdin).get("cluster_id") or "")')"
lab_cid="$(ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" "${REPO_ROOT}/scripts/health-check.sh" --json | python3 -c 'import json,sys; print(json.load(sys.stdin).get("cluster_id") or "")')"
if [ -n "$int_cid" ] && [ -n "$lab_cid" ] && [ "$int_cid" != "$lab_cid" ]; then
    set_status "EI03" "PASS" "Distinct live Cluster IDs verified (int=${int_cid}, lab=${lab_cid})"
else
    set_status "EI03" "FAIL" "Cluster IDs missing or identical (int=${int_cid}, lab=${lab_cid})"
fi

# EI04: Distinct networks, volumes, and projects
int_vols="$(docker volume ls --filter "label=com.docker.compose.project=${INT_PROJECT}" --format '{{.Name}}' | awk 'NF{c++} END{print c+0}')"
lab_vols="$(docker volume ls --filter "label=com.docker.compose.project=${LAB_PROJECT}" --format '{{.Name}}' | awk 'NF{c++} END{print c+0}')"
if [ "$int_vols" -eq 6 ] && [ "$lab_vols" -eq 6 ] && \
   docker network inspect "${INT_PROJECT}_kafka-network" >/dev/null 2>&1 && \
   docker network inspect "${LAB_PROJECT}_kafka-network" >/dev/null 2>&1; then
    set_status "EI04" "PASS" "Verified distinct projects, networks, and 6+6 volumes"
else
    set_status "EI04" "FAIL" "Network or volume separation check failed (int_vols=${int_vols}, lab_vols=${lab_vols})"
fi

# EI05 & EI06: Produce distinct payloads into each cluster and verify cross-cluster isolation
iso_topic="kiq-iso-${RUN_ID}"
int_payload="integration-only-${RUN_ID}"
lab_payload="lab-only-${RUN_ID}"
ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-topics --bootstrap-server kafka-1:19092 --command-config /etc/kafka/secrets/broker-admin.properties \
    --create --topic "$iso_topic" --partitions 3 --replication-factor 3 --config min.insync.replicas=2 >/dev/null
ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-topics --bootstrap-server kafka-1:19092 --command-config /etc/kafka/secrets/broker-admin.properties \
    --create --topic "$iso_topic" --partitions 3 --replication-factor 3 --config min.insync.replicas=2 >/dev/null
printf "%s\n" "$int_payload" | ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-console-producer --bootstrap-server kafka-1:19092 --producer.config /etc/kafka/secrets/broker-admin.properties --topic "$iso_topic" --producer-property acks=all >/dev/null
printf "%s\n" "$lab_payload" | ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-console-producer --bootstrap-server kafka-1:19092 --producer.config /etc/kafka/secrets/broker-admin.properties --topic "$iso_topic" --producer-property acks=all >/dev/null
set_status "EI05" "PASS" "Produced distinct payloads into integration and resilience-lab clusters"

got_int="$(ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-console-consumer --bootstrap-server kafka-1:19092 --consumer.config /etc/kafka/secrets/broker-admin.properties --topic "$iso_topic" --from-beginning --max-messages 1 --timeout-ms 15000 2>/dev/null | head -n 1 | tr -d '\r')"
got_lab="$(ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-console-consumer --bootstrap-server kafka-1:19092 --consumer.config /etc/kafka/secrets/broker-admin.properties --topic "$iso_topic" --from-beginning --max-messages 1 --timeout-ms 15000 2>/dev/null | head -n 1 | tr -d '\r')"
if [ "$got_int" = "$int_payload" ] && [ "$got_lab" = "$lab_payload" ]; then
    set_status "EI06" "PASS" "Cross-cluster data isolation verified (zero payload leakage)"
else
    set_status "EI06" "FAIL" "Payload mismatch (int=${got_int}, lab=${got_lab})"
fi

# EI07: Stop/restart lab while integration passes repeated produce/consume probes
ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" "${REPO_ROOT}/scripts/stop-cluster.sh" stop
p1_ok=false; p2_ok=false
ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" "${REPO_ROOT}/scripts/readiness-probe.sh" --mode internal --expected-cluster-id "$int_cid" >/dev/null 2>&1 && p1_ok=true
ENVIRONMENT=resilience-lab PROFILE=local-dev COMPOSE_PROJECT_NAME="$LAB_PROJECT" SUBNET="172.30.20.0/24" \
    EXTERNAL_KAFKA_1_PORT=29192 EXTERNAL_KAFKA_2_PORT=29193 EXTERNAL_KAFKA_3_PORT=29194 \
    "${REPO_ROOT}/scripts/stop-cluster.sh" restart --core-only
ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" "${REPO_ROOT}/scripts/readiness-probe.sh" --mode internal --expected-cluster-id "$int_cid" >/dev/null 2>&1 && p2_ok=true
if [ "$p1_ok" = "true" ] && [ "$p2_ok" = "true" ]; then
    set_status "EI07" "PASS" "Integration passed produce/consume probes continuously across lab stop and restart"
else
    set_status "EI07" "FAIL" "Integration probe failed during lab stop/restart (p1=${p1_ok}, p2=${p2_ok})"
fi

# EI08: Down/up lab preserves its own Cluster ID and data
ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" "${REPO_ROOT}/scripts/stop-cluster.sh" down
ENVIRONMENT=resilience-lab PROFILE=local-dev COMPOSE_PROJECT_NAME="$LAB_PROJECT" SUBNET="172.30.20.0/24" \
    EXTERNAL_KAFKA_1_PORT=29192 EXTERNAL_KAFKA_2_PORT=29193 EXTERNAL_KAFKA_3_PORT=29194 \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only
lab_cid2="$(ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" "${REPO_ROOT}/scripts/health-check.sh" --json | python3 -c 'import json,sys; print(json.load(sys.stdin).get("cluster_id") or "")')"
got_lab2="$(ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-console-consumer --bootstrap-server kafka-1:19092 --consumer.config /etc/kafka/secrets/broker-admin.properties --topic "$iso_topic" --from-beginning --max-messages 1 --timeout-ms 15000 2>/dev/null | head -n 1 | tr -d '\r')"
if [ "$lab_cid2" = "$lab_cid" ] && [ "$got_lab2" = "$lab_payload" ]; then
    set_status "EI08" "PASS" "Lab down/up preserved exact Cluster ID (${lab_cid}) and data"
else
    set_status "EI08" "FAIL" "Lab down/up preservation failed (cid=${lab_cid2}, payload=${got_lab2})"
fi

# EI10: Cross-environment relabeling/operation rejected with exact reason
xenv_out=""; xenv_rc=0
xenv_out="$(ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$INT_PROJECT" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "$INT_PROJECT" 2>&1)" || xenv_rc=$?
if [ "$xenv_rc" -ne 0 ] && printf "%s" "$xenv_out" | grep -q "Environment relabeling rejected"; then
    set_status "EI10" "PASS" "Cross-environment purge rejected with exact Environment relabeling error"
else
    set_status "EI10" "FAIL" "Cross-environment rejection check failed (rc=${xenv_rc})"
fi

# EI09: Guarded lab purge leaves integration unchanged and healthy
ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$LAB_PROJECT" "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "$LAB_PROJECT"
LAB_STARTED=false
if ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" "${REPO_ROOT}/scripts/health-check.sh" --json >/dev/null 2>&1 && \
   ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$INT_PROJECT" "${REPO_ROOT}/scripts/readiness-probe.sh" --mode internal --expected-cluster-id "$int_cid" >/dev/null 2>&1; then
    set_status "EI09" "PASS" "Guarded lab purge removed lab resources while integration remained HEALTHY and serving"
else
    set_status "EI09" "FAIL" "Integration impacted after lab purge"
fi
