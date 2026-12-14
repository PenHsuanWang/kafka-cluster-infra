#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR01 Strict Cluster Health Qualification
#
# Health States & Deterministic Exit Codes:
#   HEALTHY   (exit 0) - All strict baseline checks passed (3 ZK quorum, 3 brokers,
#                        consistent cluster ID, 0 URP, 0 offline, 0 under-min-ISR)
#   DEGRADED  (exit 1) - Strict baseline violated (e.g. 1 broker down, <3 ZK nodes,
#                        or under-replicated partitions) even if traffic is served
#   UNHEALTHY (exit 1) - Core data-plane or quorum failure (no ZK quorum, no brokers,
#                        offline/under-min-ISR partitions, or cluster ID split)
#   UNKNOWN   (exit 2) - Configuration error, Docker unreachable, or diagnostic query
#                        execution failure (fail-closed: never converts errors to 0)
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"

OUTPUT_JSON=false
QUIET_MODE=false

for arg in "$@"; do
    case "$arg" in
        --json) OUTPUT_JSON=true ;;
        --quiet) QUIET_MODE=true ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/health-check.sh [--json] [--quiet]

Exit codes:
  0  HEALTHY   - All strict baseline checks passed
  1  DEGRADED / UNHEALTHY - Required cluster baseline failed
  2  UNKNOWN   - Configuration or diagnostic execution failure
EOF
            exit 0
            ;;
        *)
            kiq_log_err "Unknown argument: ${arg}"
            exit 2
            ;;
    esac
done

# State tracking
OVERALL_STATE="HEALTHY"
REASONS=""

# Promote overall state in strict severity order: HEALTHY < DEGRADED < UNHEALTHY < UNKNOWN
# Note: UNHEALTHY takes precedence over DEGRADED; UNKNOWN is used when diagnostic evidence is invalid.
set_severity() {
    local target="$1"
    local reason="$2"
    reason="$(printf "%s" "$reason" | tr '\t\r\n' '   ')"
    if [ -n "$reason" ]; then
        REASONS="${REASONS}${target}"$'\t'"${reason}"$'\n'
    fi
    case "$OVERALL_STATE:$target" in
        HEALTHY:DEGRADED|HEALTHY:UNHEALTHY|HEALTHY:UNKNOWN)
            OVERALL_STATE="$target"
            ;;
        DEGRADED:UNHEALTHY|DEGRADED:UNKNOWN)
            OVERALL_STATE="$target"
            ;;
        UNHEALTHY:UNKNOWN)
            # Keep UNHEALTHY if a concrete core failure was already confirmed
            ;;
    esac
}

# Accumulators for JSON serialization (tab-delimited lines)
SERVICE_ROWS=""
ZK_ROWS=""
BROKER_ROWS=""
AUX_ROWS=""
RESOURCE_ROWS=""

CLUSTER_ID=""
REGISTERED_BROKER_IDS=""
TOPIC_COUNT="null"
URP_COUNT="null"
OFFLINE_COUNT="null"
UNDER_MIN_ISR_COUNT="null"
CONSUMER_GROUP_COUNT="null"
PARTITION_QUERY_STATUS="not_run"

emit_and_exit() {
    local exit_code=0
    case "$OVERALL_STATE" in
        HEALTHY)   exit_code=0 ;;
        DEGRADED)  exit_code=1 ;;
        UNHEALTHY) exit_code=1 ;;
        UNKNOWN)   exit_code=2 ;;
        *)         exit_code=2 ;;
    esac

    if [ "$OUTPUT_JSON" = "true" ]; then
        python3 - "$OVERALL_STATE" "$exit_code" "${COMPOSE_PROJECT_NAME:-}" "${CLUSTER_ID:-}" \
            "${REGISTERED_BROKER_IDS:-}" "$PARTITION_QUERY_STATUS" \
            "$TOPIC_COUNT" "$URP_COUNT" "$OFFLINE_COUNT" "$UNDER_MIN_ISR_COUNT" "$CONSUMER_GROUP_COUNT" \
            "$SERVICE_ROWS" "$ZK_ROWS" "$BROKER_ROWS" "$AUX_ROWS" "$RESOURCE_ROWS" "$REASONS" <<'PYEOF'
import json
import sys

(
    state, exit_code, project, cluster_id, reg_ids, part_status,
    topic_cnt, urp_cnt, offline_cnt, under_isr_cnt, cg_cnt,
    svc_raw, zk_raw, broker_raw, aux_raw, res_raw, reasons_raw
) = sys.argv[1:18]

def parse_int_or_none(v):
    if v in ("", "null", "None"):
        return None
    try:
        return int(v)
    except ValueError:
        return None

def parse_rows(raw, keys):
    out = []
    for line in raw.splitlines():
        if not line.strip():
            continue
        parts = line.split("\t")
        row = {}
        for idx, k in enumerate(keys):
            row[k] = parts[idx] if idx < len(parts) else ""
        out.append(row)
    return out

reg_list = [int(x) for x in reg_ids.split() if x.isdigit()]
reasons = parse_rows(reasons_raw, ["severity", "message"])

payload = {
    "state": state,
    "exit_code": int(exit_code),
    "project": project,
    "cluster_id": cluster_id or None,
    "registered_broker_ids": sorted(set(reg_list)),
    "required_services": parse_rows(svc_raw, ["service", "state", "status", "container_id"]),
    "zookeeper_ensemble": parse_rows(zk_raw, ["service", "reachable", "mode", "detail"]),
    "kafka_brokers": parse_rows(broker_raw, ["service", "broker_id", "reachable", "cluster_id", "visible_brokers", "detail"]),
    "partitions": {
        "query_status": part_status,
        "topic_count": parse_int_or_none(topic_cnt),
        "under_replicated": parse_int_or_none(urp_cnt),
        "offline": parse_int_or_none(offline_cnt),
        "under_min_isr": parse_int_or_none(under_isr_cnt),
        "consumer_group_count": parse_int_or_none(cg_cnt),
    },
    "auxiliary_services": parse_rows(aux_raw, ["service", "state", "status"]),
    "resources": parse_rows(res_raw, ["service", "cpu_perc", "mem_usage", "disk_usage", "disk_avail"]),
    "findings": reasons,
}
print(json.dumps(payload, indent=2))
PYEOF
    elif [ "$QUIET_MODE" = "true" ]; then
        printf "STATE=%s PROJECT=%s CLUSTER_ID=%s\n" "$OVERALL_STATE" "${COMPOSE_PROJECT_NAME:-unknown}" "${CLUSTER_ID:-unknown}"
    else
        printf "\n"
        case "$OVERALL_STATE" in
            HEALTHY)   printf "%b=== Overall Health: HEALTHY (exit 0) ===%b\n" "$KIQ_GREEN" "$KIQ_NC" ;;
            DEGRADED)  printf "%b=== Overall Health: DEGRADED (exit 1) ===%b\n" "$KIQ_YELLOW" "$KIQ_NC" ;;
            UNHEALTHY) printf "%b=== Overall Health: UNHEALTHY (exit 1) ===%b\n" "$KIQ_RED" "$KIQ_NC" ;;
            UNKNOWN)   printf "%b=== Overall Health: UNKNOWN (exit 2) ===%b\n" "$KIQ_RED" "$KIQ_NC" ;;
        esac
        if [ -n "$REASONS" ]; then
            printf "Findings:\n"
            while IFS=$'\t' read -r sev msg; do
                [ -z "$sev" ] && continue
                printf "  - [%s] %s\n" "$sev" "$msg"
            done <<< "$REASONS"
        fi
    fi

    exit "$exit_code"
}

info_print() {
    if [ "$OUTPUT_JSON" = "false" ] && [ "$QUIET_MODE" = "false" ]; then
        printf "%b\n" "$*"
    fi
}

# 0. Resolve runtime config, Compose CLI, and verify project identity
if ! cfg_err="$(kiq_load_runtime_config 2>&1)"; then
    set_severity "UNKNOWN" "Failed to load runtime config: ${cfg_err}"
    emit_and_exit
fi
kiq_load_runtime_config >/dev/null 2>&1

if ! val_err="$(kiq_validate_config 2>&1)"; then
    set_severity "UNKNOWN" "Invalid runtime configuration: ${val_err}"
    emit_and_exit
fi

if ! cli_err="$(kiq_detect_compose_cmd 2>&1)"; then
    set_severity "UNKNOWN" "Docker Compose CLI unavailable: ${cli_err}"
    emit_and_exit
fi
kiq_detect_compose_cmd >/dev/null 2>&1

if ! id_err="$(kiq_verify_project_identity 2>&1)"; then
    set_severity "UNKNOWN" "Project identity verification failed: ${id_err}"
    emit_and_exit
fi

info_print "${KIQ_BLUE}=== KIQ-PR01 Cluster Health Qualification (project: ${COMPOSE_PROJECT_NAME}) ===${KIQ_NC}"

# ------------------------------------------------------------------------------
# A. Docker Service State (structured query, not human-readable table parsing)
# ------------------------------------------------------------------------------
info_print "\n${KIQ_YELLOW}A. Docker Service State${KIQ_NC}"

PS_RAW=""
if ! PS_RAW="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" \
    ps -a \
        --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
        --format '{{.Label "com.docker.compose.service"}}|{{.State}}|{{.Status}}|{{.ID}}' 2>&1)"; then
    set_severity "UNKNOWN" "Failed to query Docker service states: ${PS_RAW}"
    emit_and_exit
fi

lookup_service_row() {
    local svc="$1"
    printf "%s\n" "$PS_RAW" | awk -F'|' -v s="$svc" '$1 == s {print $2 "|" $3 "|" $4; exit}'
}

REQ_RUNNING_COUNT=0
for svc in $KIQ_REQUIRED_SERVICES; do
    row="$(lookup_service_row "$svc")"
    if [ -z "$row" ]; then
        SERVICE_ROWS="${SERVICE_ROWS}${svc}"$'\t'"missing"$'\t'"not created"$'\t'""$'\n'
        info_print "  ${KIQ_RED}✗ ${svc}: missing${KIQ_NC}"
        set_severity "DEGRADED" "Required service '${svc}' is missing"
    else
        IFS='|' read -r st status cid <<< "$row"
        SERVICE_ROWS="${SERVICE_ROWS}${svc}"$'\t'"${st}"$'\t'"${status}"$'\t'"${cid}"$'\n'
        if [ "$st" = "running" ]; then
            REQ_RUNNING_COUNT=$((REQ_RUNNING_COUNT + 1))
            if [[ "$status" == *"(unhealthy)"* ]]; then
                info_print "  ${KIQ_YELLOW}⚠ ${svc}: ${st} (${status})${KIQ_NC}"
                set_severity "DEGRADED" "Required service '${svc}' reports Docker healthcheck unhealthy (${status})"
            else
                info_print "  ${KIQ_GREEN}✓ ${svc}: ${st} (${status})${KIQ_NC}"
            fi
        else
            info_print "  ${KIQ_RED}✗ ${svc}: ${st} (${status})${KIQ_NC}"
            set_severity "DEGRADED" "Required service '${svc}' is not running (state=${st})"
        fi
    fi
done

if [ "$REQ_RUNNING_COUNT" -eq 0 ]; then
    set_severity "UNHEALTHY" "No required ZooKeeper or Kafka services are running for project '${COMPOSE_PROJECT_NAME}'"
fi

# ------------------------------------------------------------------------------
# B. ZooKeeper Ensemble Health (srvr mode verification, not ruok alone)
# ------------------------------------------------------------------------------
info_print "\n${KIQ_YELLOW}B. ZooKeeper Ensemble${KIQ_NC}"

ZK_REACHABLE=0
ZK_LEADERS=0
ZK_FOLLOWERS=0

for i in 1 2 3; do
    svc="zookeeper-${i}"
    row="$(lookup_service_row "$svc")"
    st=""
    [ -n "$row" ] && IFS='|' read -r st _ _ <<< "$row"

    if [ "$st" != "running" ]; then
        ZK_ROWS="${ZK_ROWS}${svc}"$'\t'"false"$'\t'"unavailable"$'\t'"container not running"$'\n'
        info_print "  ${KIQ_RED}✗ ${svc}: container not running${KIQ_NC}"
        continue
    fi

    srvr_out=""
    if srvr_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$svc" sh -c "echo srvr | nc localhost 2181" 2>&1)"; then
        zk_mode="$(printf "%s\n" "$srvr_out" | awk -F': ' '/^Mode:/ {gsub(/\r/, "", $2); print $2; exit}')"
        if [ "$zk_mode" = "leader" ]; then
            ZK_REACHABLE=$((ZK_REACHABLE + 1))
            ZK_LEADERS=$((ZK_LEADERS + 1))
            ZK_ROWS="${ZK_ROWS}${svc}"$'\t'"true"$'\t'"leader"$'\t'"ensemble leader"$'\n'
            info_print "  ${KIQ_GREEN}✓ ${svc}: leader${KIQ_NC}"
        elif [ "$zk_mode" = "follower" ]; then
            ZK_REACHABLE=$((ZK_REACHABLE + 1))
            ZK_FOLLOWERS=$((ZK_FOLLOWERS + 1))
            ZK_ROWS="${ZK_ROWS}${svc}"$'\t'"true"$'\t'"follower"$'\t'"ensemble follower"$'\n'
            info_print "  ${KIQ_GREEN}✓ ${svc}: follower${KIQ_NC}"
        else
            ZK_ROWS="${ZK_ROWS}${svc}"$'\t'"false"$'\t'"${zk_mode:-invalid}"$'\t'"unexpected srvr mode"$'\n'
            info_print "  ${KIQ_RED}✗ ${svc}: unexpected mode '${zk_mode:-none}'${KIQ_NC}"
            set_severity "DEGRADED" "${svc} reported unexpected ZooKeeper mode '${zk_mode:-none}'"
        fi
    else
        ZK_ROWS="${ZK_ROWS}${svc}"$'\t'"false"$'\t'"unreachable"$'\t'"srvr query failed"$'\n'
        info_print "  ${KIQ_RED}✗ ${svc}: srvr query failed${KIQ_NC}"
    fi
done

ZK_VOTING=$((ZK_LEADERS + ZK_FOLLOWERS))
if [ "$ZK_LEADERS" -ne 1 ] || [ "$ZK_VOTING" -lt 2 ]; then
    set_severity "UNHEALTHY" "ZooKeeper quorum unhealthy (leaders=${ZK_LEADERS}, followers=${ZK_FOLLOWERS}, reachable=${ZK_REACHABLE}/3)"
elif [ "$ZK_REACHABLE" -lt 3 ]; then
    set_severity "DEGRADED" "ZooKeeper ensemble degraded (${ZK_REACHABLE}/3 voting nodes reachable; strict baseline requires 3/3)"
fi

# ------------------------------------------------------------------------------
# C. Kafka Broker Registration & Cluster Identity (7.5.0 native tools)
# ------------------------------------------------------------------------------
info_print "\n${KIQ_YELLOW}C. Kafka Broker Registration & Cluster Identity${KIQ_NC}"

BROKERS_REACHABLE=0
ACTIVE_BROKER=""
ACTIVE_PORT=""
CLUSTER_ID_CONFLICT=false
REFERENCE_VISIBLE_IDS=""

for i in 1 2 3; do
    svc="kafka-${i}"
    port=$((19091 + i))
    row="$(lookup_service_row "$svc")"
    st=""
    [ -n "$row" ] && IFS='|' read -r st _ _ <<< "$row"

    if [ "$st" != "running" ]; then
        BROKER_ROWS="${BROKER_ROWS}${svc}"$'\t'"${i}"$'\t'"false"$'\t'""$'\t'""$'\t'"container not running"$'\n'
        info_print "  ${KIQ_RED}✗ ${svc} (id=${i}): container not running${KIQ_NC}"
        continue
    fi

    api_out=""
    if ! api_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$svc" \
        kafka-broker-api-versions --bootstrap-server "localhost:${port}" 2>&1)"; then
        BROKER_ROWS="${BROKER_ROWS}${svc}"$'\t'"${i}"$'\t'"false"$'\t'""$'\t'""$'\t'"api-versions query failed"$'\n'
        info_print "  ${KIQ_RED}✗ ${svc} (id=${i}): kafka-broker-api-versions failed${KIQ_NC}"
        continue
    fi

    # Strictly parse broker metadata & reject error records / malformed output (R09)
    parsed_res=""
    if ! parsed_res="$(python3 -c '
import re, sys
expected_self = int(sys.argv[1])
text = sys.argv[2]
error_re = re.compile(r"\b(ERROR|Exception|Timed out|Disconnect|WARN\s+\[AdminClient|Error while executing)\b")
broker_re = re.compile(r"^\s*([^\s]+:[0-9]+)\s+\(id:\s*([0-9]+)\s+rack:\s*([^)]*)\)\s*->\s*\(")
ids = set()
for line in text.splitlines():
    if error_re.search(line):
        print(f"error record in api-versions output: {line.strip()}", file=sys.stderr)
        sys.exit(1)
    m = broker_re.match(line)
    if m:
        ids.add(int(m.group(2)))
if not ids:
    print("no valid broker api-versions entries parsed", file=sys.stderr)
    sys.exit(1)
if expected_self not in ids:
    print(f"broker {expected_self} missing from its own metadata response (saw {sorted(ids)})", file=sys.stderr)
    sys.exit(1)
print(" ".join(str(x) for x in sorted(ids)))
' "$i" "$api_out" 2>&1)"; then
        BROKER_ROWS="${BROKER_ROWS}${svc}"$'\t'"${i}"$'\t'"false"$'\t'""$'\t'""$'\t'"malformed metadata: ${parsed_res}"$'\n'
        info_print "  ${KIQ_RED}✗ ${svc} (id=${i}): invalid metadata (${parsed_res})${KIQ_NC}"
        set_severity "UNKNOWN" "${svc} returned malformed/error api-versions metadata: ${parsed_res}"
        continue
    fi
    visible_ids="$parsed_res"

    # Cross-broker metadata consistency check (R09)
    if [ -z "$REFERENCE_VISIBLE_IDS" ]; then
        REFERENCE_VISIBLE_IDS="$visible_ids"
    elif [ "$REFERENCE_VISIBLE_IDS" != "$visible_ids" ]; then
        set_severity "DEGRADED" "Inconsistent broker metadata view across brokers: ${svc} sees [${visible_ids}] vs reference [${REFERENCE_VISIBLE_IDS}]"
    fi

    # Query cluster ID via native Kafka 7.5.0 kafka-cluster command
    cid_out=""
    broker_cid=""
    if cid_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$svc" \
        kafka-cluster cluster-id --bootstrap-server "localhost:${port}" 2>&1)"; then
        if printf "%s\n" "$cid_out" | grep -Eq '\b(ERROR|Exception|Timed out|Error while executing)\b'; then
            broker_cid=""
        else
            broker_cid="$(printf "%s\n" "$cid_out" | awk -F'Cluster ID: ' '/^Cluster ID:/ {gsub(/\r/, "", $2); print $2; exit}')"
        fi
    fi

    if [ -z "$broker_cid" ]; then
        set_severity "UNKNOWN" "Failed to retrieve valid Cluster ID from ${svc}"
    elif [ -z "$CLUSTER_ID" ]; then
        CLUSTER_ID="$broker_cid"
    elif [ "$CLUSTER_ID" != "$broker_cid" ]; then
        CLUSTER_ID_CONFLICT=true
        set_severity "UNHEALTHY" "Cluster ID mismatch: ${svc} reported '${broker_cid}' vs '${CLUSTER_ID}'"
    fi

    BROKERS_REACHABLE=$((BROKERS_REACHABLE + 1))
    if [ -z "$ACTIVE_BROKER" ]; then
        ACTIVE_BROKER="$svc"
        ACTIVE_PORT="$port"
    fi
    REGISTERED_BROKER_IDS="${REGISTERED_BROKER_IDS} ${visible_ids}"
    BROKER_ROWS="${BROKER_ROWS}${svc}"$'\t'"${i}"$'\t'"true"$'\t'"${broker_cid}"$'\t'"${visible_ids}"$'\t'"reachable"$'\n'
    info_print "  ${KIQ_GREEN}✓ ${svc} (id=${i}): reachable (cluster=${broker_cid:-unknown}, visible_brokers=[${visible_ids}])${KIQ_NC}"
done

if [ "$BROKERS_REACHABLE" -eq 0 ]; then
    set_severity "UNHEALTHY" "No Kafka brokers are reachable (0/3)"
elif [ "$BROKERS_REACHABLE" -lt 3 ]; then
    set_severity "DEGRADED" "Only ${BROKERS_REACHABLE}/3 Kafka brokers are reachable (strict baseline requires all 3)"
fi

# Verify all expected broker IDs 1, 2, 3 are registered
for expected_id in 1 2 3; do
    case " ${REGISTERED_BROKER_IDS} " in
        *" ${expected_id} "*) ;;
        *)
            if [ "$BROKERS_REACHABLE" -gt 0 ]; then
                set_severity "DEGRADED" "Expected broker ID ${expected_id} is not registered in cluster metadata"
            fi
            ;;
    esac
done

# ------------------------------------------------------------------------------
# D. Partition & Metadata Health (fail-closed: never turn command errors into 0)
# ------------------------------------------------------------------------------
info_print "\n${KIQ_YELLOW}D. Partition & Metadata Health${KIQ_NC}"

if [ -z "$ACTIVE_BROKER" ]; then
    PARTITION_QUERY_STATUS="skipped_no_broker"
    info_print "  ${KIQ_RED}✗ Skipped partition queries: no reachable broker${KIQ_NC}"
else
    BOOTSTRAP_INTERNAL="${ACTIVE_BROKER}:${ACTIVE_PORT}"
    part_err=0

    # Helper to detect error records hidden inside rc=0 Kafka CLI output (R09)
    output_has_kafka_error() {
        printf "%s\n" "$1" | grep -Eq '\b(ERROR|Exception|Error while executing|Timed out waiting|Broker may not be available)\b'
    }

    # 1. Topic list
    topics_out=""
    if topics_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$ACTIVE_BROKER" \
        kafka-topics --list --bootstrap-server "$BOOTSTRAP_INTERNAL" 2>&1)" && ! output_has_kafka_error "$topics_out"; then
        TOPIC_COUNT="$(printf "%s\n" "$topics_out" | awk 'NF{c++} END{print c+0}')"
    else
        part_err=1
        set_severity "UNKNOWN" "Failed to list Kafka topics via ${ACTIVE_BROKER}: $(printf "%s" "$topics_out" | head -n 1)"
    fi

    # 2. Under-replicated partitions
    urp_out=""
    if urp_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$ACTIVE_BROKER" \
        kafka-topics --describe --bootstrap-server "$BOOTSTRAP_INTERNAL" --under-replicated-partitions 2>&1)" && ! output_has_kafka_error "$urp_out"; then
        URP_COUNT="$(printf "%s\n" "$urp_out" | awk '/Partition:/{c++} END{print c+0}')"
    else
        part_err=1
        set_severity "UNKNOWN" "Failed to query under-replicated partitions via ${ACTIVE_BROKER}"
    fi

    # 3. Unavailable (offline / leaderless) partitions
    offline_out=""
    if offline_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$ACTIVE_BROKER" \
        kafka-topics --describe --bootstrap-server "$BOOTSTRAP_INTERNAL" --unavailable-partitions 2>&1)" && ! output_has_kafka_error "$offline_out"; then
        OFFLINE_COUNT="$(printf "%s\n" "$offline_out" | awk '/Partition:/{c++} END{print c+0}')"
    else
        part_err=1
        set_severity "UNKNOWN" "Failed to query unavailable/offline partitions via ${ACTIVE_BROKER}"
    fi

    # 4. Under-min-ISR partitions
    under_isr_out=""
    if under_isr_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$ACTIVE_BROKER" \
        kafka-topics --describe --bootstrap-server "$BOOTSTRAP_INTERNAL" --under-min-isr-partitions 2>&1)" && ! output_has_kafka_error "$under_isr_out"; then
        UNDER_MIN_ISR_COUNT="$(printf "%s\n" "$under_isr_out" | awk '/Partition:/{c++} END{print c+0}')"
    else
        part_err=1
        set_severity "UNKNOWN" "Failed to query under-min-ISR partitions via ${ACTIVE_BROKER}"
    fi

    # 5. Consumer groups (uses CONSUMER_GROUP_LIST, never reserved Bash GROUPS variable)
    CONSUMER_GROUP_LIST=""
    if CONSUMER_GROUP_LIST="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$ACTIVE_BROKER" \
        kafka-consumer-groups --list --bootstrap-server "$BOOTSTRAP_INTERNAL" 2>&1)"; then
        CONSUMER_GROUP_COUNT="$(printf "%s\n" "$CONSUMER_GROUP_LIST" | awk 'NF{c++} END{print c+0}')"
    else
        CONSUMER_GROUP_COUNT="null"
        info_print "  ${KIQ_YELLOW}⚠ Consumer group listing unavailable (non-fatal telemetry)${KIQ_NC}"
    fi

    if [ "$part_err" -eq 0 ]; then
        PARTITION_QUERY_STATUS="ok"
        info_print "  Topics: ${TOPIC_COUNT}, Consumer Groups: ${CONSUMER_GROUP_COUNT}"
        if [ "$OFFLINE_COUNT" -gt 0 ]; then
            info_print "  ${KIQ_RED}✗ Offline/leaderless partitions: ${OFFLINE_COUNT}${KIQ_NC}"
            set_severity "UNHEALTHY" "Detected ${OFFLINE_COUNT} offline/leaderless partition(s)"
        else
            info_print "  ${KIQ_GREEN}✓ Offline/leaderless partitions: 0${KIQ_NC}"
        fi

        if [ "$UNDER_MIN_ISR_COUNT" -gt 0 ]; then
            info_print "  ${KIQ_RED}✗ Under-min-ISR partitions: ${UNDER_MIN_ISR_COUNT}${KIQ_NC}"
            set_severity "UNHEALTHY" "Detected ${UNDER_MIN_ISR_COUNT} under-min-ISR partition(s)"
        else
            info_print "  ${KIQ_GREEN}✓ Under-min-ISR partitions: 0${KIQ_NC}"
        fi

        if [ "$URP_COUNT" -gt 0 ]; then
            info_print "  ${KIQ_RED}✗ Under-replicated partitions: ${URP_COUNT}${KIQ_NC}"
            set_severity "DEGRADED" "Detected ${URP_COUNT} under-replicated partition(s)"
        else
            info_print "  ${KIQ_GREEN}✓ Under-replicated partitions: 0${KIQ_NC}"
        fi
    else
        PARTITION_QUERY_STATUS="error"
        info_print "  ${KIQ_RED}✗ Partition metadata query failed (fail-closed)${KIQ_NC}"
    fi
fi

# ------------------------------------------------------------------------------
# E. Auxiliary Services (reported separately from core data-plane health)
# ------------------------------------------------------------------------------
info_print "\n${KIQ_YELLOW}E. Auxiliary Services (Optional Observability)${KIQ_NC}"

for aux in $KIQ_AUX_SERVICES; do
    row="$(lookup_service_row "$aux")"
    if [ -z "$row" ]; then
        AUX_ROWS="${AUX_ROWS}${aux}"$'\t'"not_deployed"$'\t'"container not created"$'\n'
        info_print "  ${KIQ_YELLOW}- ${aux}: not_deployed${KIQ_NC}"
    else
        IFS='|' read -r st status _ <<< "$row"
        AUX_ROWS="${AUX_ROWS}${aux}"$'\t'"${st}"$'\t'"${status}"$'\n'
        if [ "$st" = "running" ] && [[ "$status" != *"(unhealthy)"* ]]; then
            info_print "  ${KIQ_GREEN}✓ ${aux}: ${st} (${status})${KIQ_NC}"
        else
            info_print "  ${KIQ_YELLOW}⚠ ${aux}: ${st} (${status}) [not healthy]${KIQ_NC}"
        fi
    fi
done

# ------------------------------------------------------------------------------
# F. Resource & Storage Telemetry (non-blocking)
# ------------------------------------------------------------------------------
info_print "\n${KIQ_YELLOW}F. Broker Resource & Storage Telemetry${KIQ_NC}"

for i in 1 2 3; do
    svc="kafka-${i}"
    row="$(lookup_service_row "$svc")"
    st="" cid=""
    [ -n "$row" ] && IFS='|' read -r st _ cid <<< "$row"

    if [ "$st" != "running" ] || [ -z "$cid" ]; then
        RESOURCE_ROWS="${RESOURCE_ROWS}${svc}"$'\t'"unavailable"$'\t'"unavailable"$'\t'"unavailable"$'\t'"unavailable"$'\n'
        continue
    fi

    cpu_p="unavailable" mem_u="unavailable" disk_u="unavailable" disk_a="unavailable"
    if stats_line="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" stats --no-stream --format '{{.CPUPerc}}|{{.MemUsage}}' "$cid" 2>/dev/null)"; then
        IFS='|' read -r cpu_p mem_u <<< "$stats_line"
    fi
    if df_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$svc" df -Ph /var/lib/kafka/data 2>/dev/null | awk 'NR==2 {print $5 "|" $4}')"; then
        IFS='|' read -r disk_u disk_a <<< "$df_out"
    fi

    RESOURCE_ROWS="${RESOURCE_ROWS}${svc}"$'\t'"${cpu_p}"$'\t'"${mem_u}"$'\t'"${disk_u}"$'\t'"${disk_a}"$'\n'
    info_print "  ${svc}: CPU=${cpu_p}, Mem=${mem_u}, DataDiskUse=${disk_u} (Avail=${disk_a})"
done

emit_and_exit
