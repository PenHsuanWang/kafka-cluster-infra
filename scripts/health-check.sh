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
# shellcheck source=scripts/lib/security.sh
. "${SCRIPT_DIR}/lib/security.sh"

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
CTRL_ROWS=""
CTRL_REPL_ROWS=""
BROKER_ROWS=""
AUX_ROWS=""
RESOURCE_ROWS=""

CLUSTER_ID=""
QUORUM_CLUSTER_ID=""
QUORUM_LEADER_ID="null"
QUORUM_LEADER_EPOCH="null"
QUORUM_HIGH_WATERMARK="null"
QUORUM_MAX_FOLLOWER_LAG="null"
QUORUM_MAX_FOLLOWER_LAG_TIME_MS="null"
QUORUM_CURRENT_VOTERS=""
QUORUM_STATUS="not_applicable"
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
        python3 - "$OVERALL_STATE" "$exit_code" "${KAFKA_RUNTIME:-zookeeper}" "${COMPOSE_PROJECT_NAME:-}" "${CLUSTER_ID:-}" \
            "${REGISTERED_BROKER_IDS:-}" "$PARTITION_QUERY_STATUS" \
            "$TOPIC_COUNT" "$URP_COUNT" "$OFFLINE_COUNT" "$UNDER_MIN_ISR_COUNT" "$CONSUMER_GROUP_COUNT" \
            "$SERVICE_ROWS" "$ZK_ROWS" "$BROKER_ROWS" "$AUX_ROWS" "$RESOURCE_ROWS" "$REASONS" \
            "$QUORUM_STATUS" "$QUORUM_CLUSTER_ID" "$QUORUM_LEADER_ID" "$QUORUM_LEADER_EPOCH" \
            "$QUORUM_HIGH_WATERMARK" "$QUORUM_MAX_FOLLOWER_LAG" "$QUORUM_MAX_FOLLOWER_LAG_TIME_MS" \
            "$QUORUM_CURRENT_VOTERS" "$CTRL_ROWS" "$CTRL_REPL_ROWS" <<'PYEOF'
import json
import sys

(
    state, exit_code, runtime_mode, project, cluster_id, reg_ids, part_status,
    topic_cnt, urp_cnt, offline_cnt, under_isr_cnt, cg_cnt,
    svc_raw, zk_raw, broker_raw, aux_raw, res_raw, reasons_raw,
    q_status, q_cid, q_leader, q_epoch, q_hwm, q_lag, q_lag_ms, q_voters, ctrl_raw, repl_raw
) = sys.argv[1:29]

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
voter_list = [int(x) for x in q_voters.split() if x.isdigit()]
reasons = parse_rows(reasons_raw, ["severity", "message"])

payload = {
    "runtime_mode": runtime_mode,
    "state": state,
    "exit_code": int(exit_code),
    "project": project,
    "cluster_id": cluster_id or q_cid or None,
    "registered_broker_ids": sorted(set(reg_list)),
    "required_services": parse_rows(svc_raw, ["service", "state", "status", "container_id"]),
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

if runtime_mode == "kraft":
    payload["controller_quorum"] = {
        "status": q_status,
        "cluster_id": q_cid or None,
        "expected_voter_ids": [101, 102, 103],
        "leader_id": parse_int_or_none(q_leader),
        "leader_epoch": parse_int_or_none(q_epoch),
        "high_watermark": parse_int_or_none(q_hwm),
        "max_follower_lag": parse_int_or_none(q_lag),
        "max_follower_lag_time_ms": parse_int_or_none(q_lag_ms),
        "current_voter_ids": sorted(set(voter_list)),
        "controllers": parse_rows(ctrl_raw, ["service", "node_id", "reachable", "cluster_id", "leader_id", "voters", "detail"]),
        "replication": parse_rows(repl_raw, ["node_id", "log_end_offset", "lag", "last_fetch_ts", "last_caught_up_ts", "status"]),
    }
else:
    payload["zookeeper_ensemble"] = parse_rows(zk_raw, ["service", "reachable", "mode", "detail"])

print(json.dumps(payload, indent=2))
PYEOF
    elif [ "$QUIET_MODE" = "true" ]; then
        printf "RUNTIME=%s STATE=%s PROJECT=%s CLUSTER_ID=%s\n" "${KAFKA_RUNTIME:-zookeeper}" "$OVERALL_STATE" "${COMPOSE_PROJECT_NAME:-unknown}" "${CLUSTER_ID:-${QUORUM_CLUSTER_ID:-unknown}}"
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

# Secure mode client configuration (WP03.8, EU26): fail closed if required security
# material is absent — NEVER silently downgrade to anonymous PLAINTEXT!
CTRL_CMD_CONFIG_ARGS=()
BROKER_CMD_CONFIG_ARGS=()
if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
    if ! hc_did="$(kiq_get_docker_daemon_id 2>&1)"; then
        set_severity "UNKNOWN" "Secure health check failed (no PLAINTEXT downgrade): cannot query Docker daemon identity (${hc_did})"
        emit_and_exit
    fi
    KIQ_ENV_SECRETS_DIR="$(kiq_sec_env_secrets_dir "$hc_did" "$COMPOSE_PROJECT_NAME")"
    export KIQ_ENV_SECRETS_DIR
    if ! sec_err="$(kiq_sec_validate_environment_security "$KIQ_ENV_SECRETS_DIR" "$hc_did" "$COMPOSE_PROJECT_NAME" 2>&1)"; then
        set_severity "UNKNOWN" "Secure health check aborted (no PLAINTEXT downgrade): security material validation failed (${sec_err})"
        emit_and_exit
    fi
    CTRL_CMD_CONFIG_ARGS=(--command-config /etc/kafka/secrets/controller-admin.properties)
    BROKER_CMD_CONFIG_ARGS=(--command-config /etc/kafka/secrets/broker-admin.properties)
fi

info_print "${KIQ_BLUE}=== KIQ Cluster Health Qualification (runtime: ${KAFKA_RUNTIME}, project: ${COMPOSE_PROJECT_NAME}) ===${KIQ_NC}"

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
    set_severity "UNHEALTHY" "No required control-plane or Kafka broker services are running for project '${COMPOSE_PROJECT_NAME}'"
fi

# ------------------------------------------------------------------------------
# B. Control Plane Health (KRaft Metadata Quorum OR Legacy ZooKeeper Ensemble)
# ------------------------------------------------------------------------------
if [ "$KAFKA_RUNTIME" = "kraft" ]; then
    info_print "\n${KIQ_YELLOW}B. KRaft Controller Metadata Quorum${KIQ_NC}"

    # Monotonic substatus promotion (R04): healthy < degraded < unhealthy < unknown
    # Once confirmed unhealthy or unknown, later checks never overwrite it to a healthier state.
    QUORUM_STATUS="healthy"
    set_quorum_status() {
        local target="$1"
        case "$QUORUM_STATUS:$target" in
            healthy:degraded|healthy:unhealthy|healthy:unknown)
                QUORUM_STATUS="$target"
                ;;
            degraded:unhealthy|degraded:unknown)
                QUORUM_STATUS="$target"
                ;;
            unhealthy:unknown)
                # Keep confirmed unhealthy when a core quorum failure is already proven
                ;;
        esac
    }

    CTRL_REACHABLE=0
    CTRL_DIAG_ERRORS=0
    ACTIVE_CTRL=""

    for i in 1 2 3; do
        svc="kafka-controller-${i}"
        nid=$((100 + i))
        row="$(lookup_service_row "$svc")"
        st=""
        [ -n "$row" ] && IFS='|' read -r st _ _ <<< "$row"

        if [ "$st" != "running" ]; then
            CTRL_ROWS="${CTRL_ROWS}${svc}"$'\t'"${nid}"$'\t'"false"$'\t'""$'\t'""$'\t'""$'\t'"container not running"$'\n'
            info_print "  ${KIQ_RED}✗ ${svc} (id=${nid}): container not running${KIQ_NC}"
            continue
        fi

        q_out=""
        ctrl_ep="localhost:9093"
        [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ] && ctrl_ep="${svc}:9093"
        if ! q_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$svc" \
            kafka-metadata-quorum --bootstrap-controller "$ctrl_ep" ${CTRL_CMD_CONFIG_ARGS[@]+"${CTRL_CMD_CONFIG_ARGS[@]}"} describe --status 2>&1)"; then
            CTRL_DIAG_ERRORS=$((CTRL_DIAG_ERRORS + 1))
            CTRL_ROWS="${CTRL_ROWS}${svc}"$'\t'"${nid}"$'\t'"false"$'\t'""$'\t'""$'\t'""$'\t'"quorum status query failed"$'\n'
            info_print "  ${KIQ_RED}✗ ${svc} (id=${nid}): kafka-metadata-quorum describe --status failed${KIQ_NC}"
            set_quorum_status "unknown"
            set_severity "UNKNOWN" "${svc} failed kafka-metadata-quorum describe --status"
            continue
        fi

        q_parsed=""
        if ! q_parsed="$(python3 -c '
import json, re, sys
raw = sys.argv[1]
err_re = re.compile(r"\b(ERROR|Exception|Timed out|Disconnect|Error while executing|Broker may not be available)\b")
for line in raw.splitlines():
    if err_re.search(line):
        print(f"error record in quorum status output: {line.strip()}", file=sys.stderr)
        sys.exit(1)
kv = {}
for line in raw.splitlines():
    if ":" in line:
        k, v = line.split(":", 1)
        kv[k.strip()] = v.strip()
cid = kv.get("ClusterId", "")
leader_s = kv.get("LeaderId", "")
epoch_s = kv.get("LeaderEpoch", "null")
hwm_s = kv.get("HighWatermark", "null")
lag_s = kv.get("MaxFollowerLag", "null")
lag_ms_s = kv.get("MaxFollowerLagTimeMs", "null")
voters_s = kv.get("CurrentVoters", "")
if not cid:
    print("missing ClusterId in quorum status output", file=sys.stderr)
    sys.exit(1)
try:
    leader = int(leader_s)
except ValueError:
    print(f"invalid LeaderId={leader_s!r}", file=sys.stderr)
    sys.exit(1)
voters = []
try:
    pv = json.loads(voters_s)
    if isinstance(pv, list):
        for item in pv:
            if isinstance(item, int):
                voters.append(item)
            elif isinstance(item, dict) and "id" in item:
                voters.append(int(item["id"]))
except Exception:
    voters = [int(x) for x in re.findall(r"\b([0-9]+)\b", voters_s)]
if not voters:
    print("missing CurrentVoters in quorum status output", file=sys.stderr)
    sys.exit(1)
print("|".join([cid, str(leader), epoch_s, hwm_s, lag_s, lag_ms_s, " ".join(str(x) for x in sorted(set(voters)))]))
' "$q_out" 2>&1)"; then
            CTRL_DIAG_ERRORS=$((CTRL_DIAG_ERRORS + 1))
            CTRL_ROWS="${CTRL_ROWS}${svc}"$'\t'"${nid}"$'\t'"false"$'\t'""$'\t'""$'\t'""$'\t'"malformed quorum output: ${q_parsed}"$'\n'
            info_print "  ${KIQ_RED}✗ ${svc} (id=${nid}): malformed quorum output (${q_parsed})${KIQ_NC}"
            set_quorum_status "unknown"
            set_severity "UNKNOWN" "${svc} returned malformed/error quorum status: ${q_parsed}"
            continue
        fi

        c_cid=""; c_leader=""; c_epoch=""; c_hwm=""; c_lag=""; c_lag_ms=""; c_voters=""
        IFS='|' read -r c_cid c_leader c_epoch c_hwm c_lag c_lag_ms c_voters <<< "$q_parsed"

        if [ -z "$QUORUM_CLUSTER_ID" ]; then
            QUORUM_CLUSTER_ID="$c_cid"
        elif [ "$QUORUM_CLUSTER_ID" != "$c_cid" ]; then
            set_quorum_status "unhealthy"
            set_severity "UNHEALTHY" "Controller quorum Cluster ID split: ${svc} reported '${c_cid}' vs '${QUORUM_CLUSTER_ID}'"
        fi

        if [ "$QUORUM_LEADER_ID" = "null" ]; then
            QUORUM_LEADER_ID="$c_leader"
            QUORUM_LEADER_EPOCH="$c_epoch"
            QUORUM_HIGH_WATERMARK="$c_hwm"
            QUORUM_MAX_FOLLOWER_LAG="$c_lag"
            QUORUM_MAX_FOLLOWER_LAG_TIME_MS="$c_lag_ms"
            QUORUM_CURRENT_VOTERS="$c_voters"
        else
            if [ "$QUORUM_LEADER_ID" != "$c_leader" ]; then
                set_quorum_status "degraded"
                set_severity "DEGRADED" "Controller quorum leader view inconsistent: ${svc} sees leader=${c_leader} vs ${QUORUM_LEADER_ID}"
            fi
            if [ "$QUORUM_CURRENT_VOTERS" != "$c_voters" ]; then
                set_quorum_status "degraded"
                set_severity "DEGRADED" "Controller quorum voter view inconsistent: ${svc} sees [${c_voters}] vs [${QUORUM_CURRENT_VOTERS}]"
            fi
        fi

        CTRL_REACHABLE=$((CTRL_REACHABLE + 1))
        if [ -z "$ACTIVE_CTRL" ]; then
            ACTIVE_CTRL="$svc"
        fi
        CTRL_ROWS="${CTRL_ROWS}${svc}"$'\t'"${nid}"$'\t'"true"$'\t'"${c_cid}"$'\t'"${c_leader}"$'\t'"${c_voters}"$'\t'"reachable"$'\n'
        info_print "  ${KIQ_GREEN}✓ ${svc} (id=${nid}): reachable (leader=${c_leader}, epoch=${c_epoch}, hwm=${c_hwm}, voters=[${c_voters}])${KIQ_NC}"
    done

    # Strict replication table verification (R04):
    # Requires exact expected controller voters {101, 102, 103}, 1 matching Leader row,
    # 2 Follower rows, no duplicates, no unexpected voter IDs, and strict numeric Lag/LogEndOffset.
    if [ -n "$ACTIVE_CTRL" ]; then
        repl_out=""
        active_ctrl_ep="localhost:9093"
        [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ] && active_ctrl_ep="${ACTIVE_CTRL}:9093"
        if repl_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$ACTIVE_CTRL" \
            kafka-metadata-quorum --bootstrap-controller "$active_ctrl_ep" ${CTRL_CMD_CONFIG_ARGS[@]+"${CTRL_CMD_CONFIG_ARGS[@]}"} describe --replication 2>&1)"; then
            repl_parsed=""
            if repl_parsed="$(python3 -c '
import re, sys
raw, max_lag, exp_leader_s = sys.argv[1], int(sys.argv[2]), sys.argv[3]
err_re = re.compile(r"\b(ERROR|Exception|Timed out|Disconnect|Error while executing|Broker may not be available)\b")
lines = [l.strip() for l in raw.splitlines() if l.strip()]
for l in lines:
    if err_re.search(l):
        print(f"error record in quorum replication output: {l}", file=sys.stderr)
        sys.exit(1)
header_idx = -1
cols = []
for idx, l in enumerate(lines):
    toks = l.split()
    if "NodeId" in toks and "Status" in toks and "Lag" in toks and "LogEndOffset" in toks:
        header_idx = idx
        cols = toks
        break
if header_idx < 0:
    print("missing required NodeId/LogEndOffset/Lag/Status header in quorum replication output", file=sys.stderr)
    sys.exit(1)
idx_map = {name: i for i, name in enumerate(cols)}

expected_voters = {101, 102, 103}
seen_nodes = set()
voter_leaders = []
voter_followers = []
unexpected_voters = []
rows = []
excessive = []

for l in lines[header_idx + 1:]:
    toks = l.split()
    if len(toks) != len(cols):
        print(f"malformed replication row column count ({len(toks)} != {len(cols)}): {l}", file=sys.stderr)
        sys.exit(1)
    nid_s = toks[idx_map["NodeId"]]
    leo_s = toks[idx_map["LogEndOffset"]]
    lag_s = toks[idx_map["Lag"]]
    lf_s = toks[idx_map["LastFetchTimestamp"]] if "LastFetchTimestamp" in idx_map else "-1"
    lc_s = toks[idx_map["LastCaughtUpTimestamp"]] if "LastCaughtUpTimestamp" in idx_map else "-1"
    st = toks[idx_map["Status"]]

    try:
        nid = int(nid_s)
    except ValueError:
        print(f"non-numeric NodeId={nid_s!r} in replication row: {l}", file=sys.stderr)
        sys.exit(1)
    if nid in seen_nodes:
        print(f"duplicate NodeId={nid} in quorum replication output", file=sys.stderr)
        sys.exit(1)
    seen_nodes.add(nid)

    try:
        leo = int(leo_s)
        lag = int(lag_s)
    except ValueError:
        print(f"non-numeric LogEndOffset={leo_s!r} or Lag={lag_s!r} for NodeId={nid}", file=sys.stderr)
        sys.exit(1)
    if lag < 0:
        print(f"negative Lag={lag} for NodeId={nid}", file=sys.stderr)
        sys.exit(1)

    for ts_name, ts_val in (("LastFetchTimestamp", lf_s), ("LastCaughtUpTimestamp", lc_s)):
        try:
            int(ts_val)
        except ValueError:
            print(f"non-numeric {ts_name}={ts_val!r} for NodeId={nid}", file=sys.stderr)
            sys.exit(1)

    if st not in ("Leader", "Follower", "Observer"):
        print(f"unexpected replication Status={st!r} for NodeId={nid}", file=sys.stderr)
        sys.exit(1)

    rows.append("\t".join([str(nid), str(leo), str(lag), lf_s, lc_s, st]))

    if st in ("Leader", "Follower"):
        if nid not in expected_voters:
            unexpected_voters.append(nid)
        elif st == "Leader":
            voter_leaders.append(nid)
        else:
            voter_followers.append(nid)
            if lag > max_lag:
                excessive.append(f"node {nid} lag={lag}>{max_lag}")

if not rows:
    print("no rows parsed in quorum replication output", file=sys.stderr)
    sys.exit(1)

for r in rows:
    print("ROW\t" + r)

if unexpected_voters:
    print("UNEXPECTED_VOTERS\t" + ",".join(str(x) for x in sorted(unexpected_voters)))
if len(voter_leaders) != 1:
    print(f"BAD_LEADER_COUNT\texpected 1 Leader row among voters, found {len(voter_leaders)} ({voter_leaders})")
elif exp_leader_s.isdigit() and voter_leaders[0] != int(exp_leader_s):
    print(f"LEADER_MISMATCH\treplication Leader={voter_leaders[0]} contradicts status LeaderId={exp_leader_s}")
observed_voters = set(voter_leaders) | set(voter_followers)
missing_voters = sorted(expected_voters - observed_voters)
if missing_voters:
    print("MISSING_VOTERS\t" + ",".join(str(x) for x in missing_voters))
if excessive:
    print("LAG_WARN\t" + "; ".join(excessive))
' "$repl_out" "$KRAFT_QUORUM_MAX_LAG" "$QUORUM_LEADER_ID" 2>&1)"; then
                while IFS= read -r rline; do
                    case "$rline" in
                        ROW$'\t'*)
                            CTRL_REPL_ROWS="${CTRL_REPL_ROWS}${rline#ROW$'\t'}"$'\n'
                            ;;
                        UNEXPECTED_VOTERS$'\t'*)
                            set_quorum_status "unhealthy"
                            set_severity "UNHEALTHY" "Unexpected KRaft voter ID(s) in replication table: ${rline#UNEXPECTED_VOTERS$'\t'}"
                            ;;
                        BAD_LEADER_COUNT$'\t'*)
                            set_quorum_status "unhealthy"
                            set_severity "UNHEALTHY" "Invalid KRaft leader status in replication table: ${rline#BAD_LEADER_COUNT$'\t'}"
                            ;;
                        LEADER_MISMATCH$'\t'*)
                            set_quorum_status "unhealthy"
                            set_severity "UNHEALTHY" "KRaft leader contradiction: ${rline#LEADER_MISMATCH$'\t'}"
                            ;;
                        MISSING_VOTERS$'\t'*)
                            set_quorum_status "degraded"
                            set_severity "DEGRADED" "Missing expected KRaft controller row(s) in replication table: ${rline#MISSING_VOTERS$'\t'}"
                            ;;
                        LAG_WARN$'\t'*)
                            set_quorum_status "degraded"
                            set_severity "DEGRADED" "KRaft metadata follower lag exceeded threshold (${rline#LAG_WARN$'\t'})"
                            ;;
                    esac
                done <<< "$repl_parsed"
            else
                set_quorum_status "unknown"
                set_severity "UNKNOWN" "Malformed kafka-metadata-quorum describe --replication output: ${repl_parsed}"
            fi
        else
            set_quorum_status "unknown"
            set_severity "UNKNOWN" "Failed to query kafka-metadata-quorum describe --replication via ${ACTIVE_CTRL}"
        fi
    else
        set_quorum_status "unhealthy"
    fi

    # Evaluate quorum baseline strictly (monotonic; never downgrades confirmed unhealthy/unknown)
    if [ "$CTRL_REACHABLE" -lt 2 ] || [ "$QUORUM_LEADER_ID" = "null" ] || [ "$QUORUM_LEADER_ID" = "-1" ]; then
        if [ "$CTRL_DIAG_ERRORS" -gt 0 ] && [ "$CTRL_REACHABLE" -eq 0 ] && [ "$QUORUM_STATUS" = "unknown" ]; then
            # Preserve UNKNOWN when all running controllers failed diagnostics (never mask diagnostic error)
            :
        else
            set_quorum_status "unhealthy"
            set_severity "UNHEALTHY" "KRaft metadata quorum has no active majority/leader (reachable=${CTRL_REACHABLE}/3, leader=${QUORUM_LEADER_ID})"
        fi
    else
        case "$QUORUM_LEADER_ID" in
            101|102|103) ;;
            *)
                set_quorum_status "unhealthy"
                set_severity "UNHEALTHY" "KRaft quorum elected unexpected leader ID '${QUORUM_LEADER_ID}' (expected one of 101, 102, 103)"
                ;;
        esac
        if [ "$QUORUM_CURRENT_VOTERS" != "101 102 103" ]; then
            set_quorum_status "degraded"
            set_severity "DEGRADED" "KRaft quorum voter mismatch: expected [101 102 103], observed [${QUORUM_CURRENT_VOTERS}]"
        elif [ "$CTRL_REACHABLE" -lt 3 ]; then
            set_quorum_status "degraded"
            set_severity "DEGRADED" "KRaft controller ensemble degraded (${CTRL_REACHABLE}/3 controllers reachable; quorum majority active but strict baseline requires 3/3)"
        fi
        # Check MaxFollowerLag / MaxFollowerLagTimeMs bounded thresholds when numeric
        if [[ "$QUORUM_MAX_FOLLOWER_LAG" =~ ^[0-9]+$ ]] && [ "$QUORUM_MAX_FOLLOWER_LAG" -gt "$KRAFT_QUORUM_MAX_LAG" ]; then
            set_quorum_status "degraded"
            set_severity "DEGRADED" "KRaft MaxFollowerLag=${QUORUM_MAX_FOLLOWER_LAG} exceeds threshold ${KRAFT_QUORUM_MAX_LAG}"
        fi
        if [[ "$QUORUM_MAX_FOLLOWER_LAG_TIME_MS" =~ ^[0-9]+$ ]] && [ "$QUORUM_MAX_FOLLOWER_LAG_TIME_MS" -gt "$KRAFT_QUORUM_MAX_LAG_TIME_MS" ]; then
            set_quorum_status "degraded"
            set_severity "DEGRADED" "KRaft MaxFollowerLagTimeMs=${QUORUM_MAX_FOLLOWER_LAG_TIME_MS} exceeds threshold ${KRAFT_QUORUM_MAX_LAG_TIME_MS}ms"
        fi
    fi

    # Seed CLUSTER_ID from verified quorum so Section C enforces broker/controller identity agreement
    if [ -n "$QUORUM_CLUSTER_ID" ]; then
        CLUSTER_ID="$QUORUM_CLUSTER_ID"
    fi
else
    # Legacy ZooKeeper Ensemble Health (srvr mode verification, not ruok alone)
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
    brk_ep="localhost:${port}"
    [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ] && brk_ep="${svc}:${port}"
    if ! api_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$svc" \
        kafka-broker-api-versions --bootstrap-server "$brk_ep" ${BROKER_CMD_CONFIG_ARGS[@]+"${BROKER_CMD_CONFIG_ARGS[@]}"} 2>&1)"; then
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
        kafka-cluster cluster-id --bootstrap-server "$brk_ep" ${BROKER_CMD_CONFIG_ARGS[@]+"${BROKER_CMD_CONFIG_ARGS[@]}"} 2>&1)"; then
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
        kafka-topics --list --bootstrap-server "$BOOTSTRAP_INTERNAL" ${BROKER_CMD_CONFIG_ARGS[@]+"${BROKER_CMD_CONFIG_ARGS[@]}"} 2>&1)" && ! output_has_kafka_error "$topics_out"; then
        TOPIC_COUNT="$(printf "%s\n" "$topics_out" | awk 'NF{c++} END{print c+0}')"
    else
        part_err=1
        set_severity "UNKNOWN" "Failed to list Kafka topics via ${ACTIVE_BROKER}: $(printf "%s" "$topics_out" | head -n 1)"
    fi

    # 2. Under-replicated partitions
    urp_out=""
    if urp_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$ACTIVE_BROKER" \
        kafka-topics --describe --bootstrap-server "$BOOTSTRAP_INTERNAL" ${BROKER_CMD_CONFIG_ARGS[@]+"${BROKER_CMD_CONFIG_ARGS[@]}"} --under-replicated-partitions 2>&1)" && ! output_has_kafka_error "$urp_out"; then
        URP_COUNT="$(printf "%s\n" "$urp_out" | awk '/Partition:/{c++} END{print c+0}')"
    else
        part_err=1
        set_severity "UNKNOWN" "Failed to query under-replicated partitions via ${ACTIVE_BROKER}"
    fi

    # 3. Unavailable (offline / leaderless) partitions
    offline_out=""
    if offline_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$ACTIVE_BROKER" \
        kafka-topics --describe --bootstrap-server "$BOOTSTRAP_INTERNAL" ${BROKER_CMD_CONFIG_ARGS[@]+"${BROKER_CMD_CONFIG_ARGS[@]}"} --unavailable-partitions 2>&1)" && ! output_has_kafka_error "$offline_out"; then
        OFFLINE_COUNT="$(printf "%s\n" "$offline_out" | awk '/Partition:/{c++} END{print c+0}')"
    else
        part_err=1
        set_severity "UNKNOWN" "Failed to query unavailable/offline partitions via ${ACTIVE_BROKER}"
    fi

    # 4. Under-min-ISR partitions
    under_isr_out=""
    if under_isr_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$ACTIVE_BROKER" \
        kafka-topics --describe --bootstrap-server "$BOOTSTRAP_INTERNAL" ${BROKER_CMD_CONFIG_ARGS[@]+"${BROKER_CMD_CONFIG_ARGS[@]}"} --under-min-isr-partitions 2>&1)" && ! output_has_kafka_error "$under_isr_out"; then
        UNDER_MIN_ISR_COUNT="$(printf "%s\n" "$under_isr_out" | awk '/Partition:/{c++} END{print c+0}')"
    else
        part_err=1
        set_severity "UNKNOWN" "Failed to query under-min-ISR partitions via ${ACTIVE_BROKER}"
    fi

    # 5. Consumer groups (uses CONSUMER_GROUP_LIST, never reserved Bash GROUPS variable)
    CONSUMER_GROUP_LIST=""
    if CONSUMER_GROUP_LIST="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T "$ACTIVE_BROKER" \
        kafka-consumer-groups --list --bootstrap-server "$BOOTSTRAP_INTERNAL" ${BROKER_CMD_CONFIG_ARGS[@]+"${BROKER_CMD_CONFIG_ARGS[@]}"} 2>&1)"; then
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
info_print "\n${KIQ_YELLOW}F. Node Resource & Storage Telemetry${KIQ_NC}"

TELEMETRY_SERVICES="kafka-1 kafka-2 kafka-3"
if [ "$KAFKA_RUNTIME" = "kraft" ]; then
    TELEMETRY_SERVICES="kafka-controller-1 kafka-controller-2 kafka-controller-3 kafka-1 kafka-2 kafka-3"
fi

for svc in $TELEMETRY_SERVICES; do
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
