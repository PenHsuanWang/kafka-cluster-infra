#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Fail-Closed Environment Lab Admission Guard (WP03.9 + FIX01 R01)
#
# Policy & live identity verification gate for future PR07 fault-injection
# scenarios. This is an admission boundary, NOT a fault-injection engine.
#
# Default decision: DENY (exit 1).
#
# Grants ALLOW (exit 0) ONLY when ALL conditions are verified:
#   1. Valid configuration with ENVIRONMENT=resilience-lab, KAFKA_RUNTIME=kraft,
#      and ENVIRONMENT_FAULT_POLICY=allow_authorized.
#   2. Persisted environment manifest exists, is readable & non-symlinked, and
#      matches actual Docker daemon ID, Compose project, repository checkout,
#      runtime mode, security mode, environment_name=resilience-lab,
#      fault_policy=allow_authorized, and state=initialized.
#   3. Project & runtime ownership verified via kiq_verify_project_identity.
#   4. Independent bounded live Kafka protocol query against the intended
#      project and authenticated controller/broker endpoint returns a valid
#      22-char Cluster ID matching the persisted environment manifest (and any
#      caller-supplied --expected-cluster-id assertion). Caller arguments can
#      NEVER bypass or replace the live Cluster ID query (R01).
#   5. Requested operation category is in the allowlisted lab categories.
#   6. Explicit operator authorization matches "<COMPOSE_PROJECT_NAME>:<LIVE_CID>"
#      (never trusts project name alone or environment variables like LAB=true).
#
# Revalidation Contract:
#   An ALLOW decision is strictly point-in-time and is NOT a reusable token for
#   indefinite future execution. Future fault scenarios MUST re-run admission
#   immediately before mutating a target cluster.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"
# shellcheck source=scripts/lib/environment.sh
. "${SCRIPT_DIR}/lib/environment.sh"

OPERATION=""
AUTH_TOKEN=""
EXPECTED_CLUSTER_ID=""
JSON_OUTPUT=false

while [ "$#" -gt 0 ]; do
    case "$1" in
        --operation)
            [ "$#" -ge 2 ] || { kiq_log_err "--operation requires a category"; exit 2; }
            OPERATION="$2"
            shift 2
            ;;
        --authorize-lab)
            [ "$#" -ge 2 ] || { kiq_log_err "--authorize-lab requires '<project>:<cluster_id>'"; exit 2; }
            AUTH_TOKEN="$2"
            shift 2
            ;;
        --expected-cluster-id|--observed-cluster-id)
            # R01: Treated strictly as an expected assertion to verify against the
            # independent live Kafka query — NEVER bypasses live verification.
            [ "$#" -ge 2 ] || { kiq_log_err "$1 requires a Cluster ID"; exit 2; }
            EXPECTED_CLUSTER_ID="$2"
            shift 2
            ;;
        --json)
            JSON_OUTPUT=true
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/environment-admission.sh --operation <category> [--authorize-lab <project:cluster_id>] [--expected-cluster-id <cid>] [--json]

Allowed operation categories:
  broker_stop | controller_stop | broker_restart | controller_restart | network_fault | disk_pressure | qualification_probe

Notes:
  - Always performs an independent bounded live Kafka Cluster ID query against the
    intended project and authenticated endpoint (--expected-cluster-id is an extra
    assertion, never a bypass).
  - An ALLOW decision is point-in-time only; callers must revalidate before each fault.
EOF
            exit 0
            ;;
        *)
            kiq_log_err "Unknown argument: $1"
            exit 2
            ;;
    esac
done

DENY_REASONS=""
add_deny() {
    DENY_REASONS="${DENY_REASONS}$1"$'\n'
}

emit_decision() {
    local decision="$1"
    local daemon_id="${2:-unknown}"
    local live_cid="${3:-}"
    local manifest_cid="${4:-}"
    local env_id="${5:-}"
    if [ "$JSON_OUTPUT" = "true" ]; then
        python3 -c '
import json, sys, time
dec, env_name, proj, rt, sec, fp, did, lcid, mcid, exp_cid, env_id, op, reasons_raw = sys.argv[1:14]
reasons = [r for r in reasons_raw.splitlines() if r.strip()]
print(json.dumps({
    "decision": dec,
    "ephemeral_decision": True,
    "revalidation_required": True,
    "evaluated_at_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "environment_id": env_id,
    "environment_name": env_name,
    "compose_project": proj,
    "runtime_mode": rt,
    "security_mode": sec,
    "fault_policy": fp,
    "docker_daemon_id": did,
    "cluster_id": lcid,
    "live_cluster_id": lcid,
    "manifest_cluster_id": mcid,
    "expected_cluster_id": exp_cid,
    "operation": op,
    "reasons": reasons,
}, indent=2, sort_keys=True))
' "$decision" "${ENVIRONMENT:-default}" "${COMPOSE_PROJECT_NAME:-}" "${KAFKA_RUNTIME:-}" \
  "${KAFKA_SECURITY_MODE:-}" "${ENVIRONMENT_FAULT_POLICY:-deny}" "$daemon_id" \
  "$live_cid" "$manifest_cid" "$EXPECTED_CLUSTER_ID" "$env_id" "$OPERATION" "$DENY_REASONS"
    else
        printf "Admission Decision: %s (environment=%s, project=%s, operation=%s, live_cluster_id=%s)\n" \
            "$decision" "${ENVIRONMENT:-default}" "${COMPOSE_PROJECT_NAME:-}" "${OPERATION:-unset}" "${live_cid:-unverified}"
        if [ -n "$DENY_REASONS" ]; then
            printf "Reasons:\n"
            while IFS= read -r r; do
                [ -z "$r" ] && continue
                printf "  - %s\n" "$r"
            done <<< "$DENY_REASONS"
        fi
    fi
    if [ "$decision" = "ALLOW" ]; then
        exit 0
    fi
    exit 1
}

# Bounded live Kafka Cluster ID query directly against the target project's
# authenticated KRaft controller quorum endpoint (R01).
query_live_cluster_id() {
    local ctrl_ep="localhost:9093"
    local -a ctrl_sec_args=()
    if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
        ctrl_ep="kafka-controller-1:9093"
        ctrl_sec_args=(--command-config /etc/kafka/secrets/controller-admin.properties)
    fi

    local raw_out="" q_rc=0
    raw_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-controller-1 \
        kafka-metadata-quorum --bootstrap-controller "$ctrl_ep" \
        ${ctrl_sec_args[@]+"${ctrl_sec_args[@]}"} describe --status 2>&1)" || q_rc=$?
    if [ "$q_rc" -ne 0 ] || [ -z "$raw_out" ]; then
        return 1
    fi

    python3 -c '
import re, sys
raw = sys.argv[1]
if re.search(r"\b(ERROR|Exception|Timed out|Disconnect|Error while executing|Authorization)\b", raw):
    sys.exit(1)
cid = ""
for line in raw.splitlines():
    if ":" in line:
        k, v = line.split(":", 1)
        if k.strip() == "ClusterId":
            cid = v.strip()
            break
if not cid or not re.match(r"^[A-Za-z0-9_-]{22}$", cid) or cid == "MkU3OEVBNTcwNTJENDM2Qk":
    sys.exit(2)
print(cid)
' "$raw_out"
}

if ! kiq_load_runtime_config 2>/dev/null || ! kiq_validate_config 2>/dev/null; then
    add_deny "invalid_runtime_configuration"
    emit_decision "DENY" "unknown" "" "" ""
fi

case "$OPERATION" in
    broker_stop|controller_stop|broker_restart|controller_restart|network_fault|disk_pressure|qualification_probe)
        ;;
    "")
        add_deny "missing_operation_category"
        ;;
    *)
        add_deny "unsupported_operation_category:${OPERATION}"
        ;;
esac

if [ "${ENVIRONMENT:-}" != "resilience-lab" ]; then
    add_deny "environment_not_resilience_lab:${ENVIRONMENT:-default}"
fi
if [ "${ENVIRONMENT_FAULT_POLICY:-deny}" != "allow_authorized" ]; then
    add_deny "fault_policy_denies_operation:${ENVIRONMENT_FAULT_POLICY:-deny}"
fi
if [ "${KAFKA_RUNTIME:-}" != "kraft" ]; then
    add_deny "runtime_mode_not_kraft:${KAFKA_RUNTIME:-}"
fi

if ! kiq_detect_compose_cmd >/dev/null 2>&1; then
    add_deny "compose_cli_unavailable"
fi

DAEMON_ID=""
if ! DAEMON_ID="$(kiq_get_docker_daemon_id 2>/dev/null)"; then
    add_deny "docker_daemon_identity_unverifiable"
    emit_decision "DENY" "unknown" "" "" ""
fi

MANIFEST_FILE="$(kiq_env_manifest_file "$DAEMON_ID" "$COMPOSE_PROJECT_NAME")"
MANIFEST_CID=""
MANIFEST_ENV_ID=""
if [ ! -f "$MANIFEST_FILE" ] || [ -L "$MANIFEST_FILE" ]; then
    add_deny "missing_or_invalid_environment_manifest"
else
    if ! kiq_env_validate_manifest "$MANIFEST_FILE" "$DAEMON_ID" "$EXPECTED_CLUSTER_ID" >/dev/null 2>&1; then
        add_deny "environment_manifest_validation_failed"
    else
        m_fields="$(python3 -c '
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
print("|".join([
    str(d.get("environment_id") or ""),
    str(d.get("environment_name") or ""),
    str(d.get("fault_policy") or ""),
    str(d.get("state") or ""),
    str(d.get("cluster_id") or ""),
]))
' "$MANIFEST_FILE" 2>/dev/null || echo "")"
        IFS='|' read -r MANIFEST_ENV_ID m_env m_fp m_state MANIFEST_CID <<< "$m_fields"
        if [ "$m_env" != "resilience-lab" ]; then
            add_deny "manifest_environment_not_resilience_lab:${m_env}"
        fi
        if [ "$m_fp" != "allow_authorized" ]; then
            add_deny "manifest_fault_policy_deny:${m_fp}"
        fi
        if [ "$m_state" != "initialized" ]; then
            add_deny "manifest_not_initialized:${m_state}"
        fi
        if [ -z "$MANIFEST_CID" ] || ! [[ "$MANIFEST_CID" =~ ^[A-Za-z0-9_-]{22}$ ]]; then
            add_deny "manifest_missing_verified_cluster_id"
        fi
    fi
fi

# Verify project ownership against actual Docker daemon
if ! kiq_verify_project_identity standard >/dev/null 2>&1; then
    add_deny "project_ownership_verification_failed"
fi

# R01: ALWAYS perform an independent bounded live Kafka Cluster ID query when
# basic policy/ownership checks have not already failed (caller args NEVER bypass).
LIVE_CID=""
if [ -z "$DENY_REASONS" ]; then
    live_rc=0
    LIVE_CID="$(query_live_cluster_id)" || live_rc=$?
    if [ "$live_rc" -eq 2 ]; then
        LIVE_CID=""
        add_deny "live_cluster_id_invalid_or_empty"
    elif [ "$live_rc" -ne 0 ] || [ -z "$LIVE_CID" ]; then
        LIVE_CID=""
        add_deny "live_cluster_query_failed"
    fi
fi

if [ -n "$LIVE_CID" ]; then
    if [ -n "$MANIFEST_CID" ] && [ "$LIVE_CID" != "$MANIFEST_CID" ]; then
        add_deny "cluster_id_mismatch:live=${LIVE_CID}:manifest=${MANIFEST_CID}"
    fi
    if [ -n "$EXPECTED_CLUSTER_ID" ] && [ "$LIVE_CID" != "$EXPECTED_CLUSTER_ID" ]; then
        add_deny "expected_cluster_id_mismatch:live=${LIVE_CID}:expected=${EXPECTED_CLUSTER_ID}"
    fi
elif [ -z "$DENY_REASONS" ]; then
    add_deny "live_cluster_id_unverified"
fi

# Explicit operator authorization must bind exact <project>:<live_cluster_id>
if [ -z "$AUTH_TOKEN" ]; then
    add_deny "missing_explicit_operator_authorization"
elif [ -z "$MANIFEST_CID" ] || [ -z "$LIVE_CID" ] || \
     [ "$AUTH_TOKEN" != "${COMPOSE_PROJECT_NAME}:${MANIFEST_CID}" ] || \
     [ "$AUTH_TOKEN" != "${COMPOSE_PROJECT_NAME}:${LIVE_CID}" ]; then
    add_deny "operator_authorization_mismatch"
fi

if [ -n "$DENY_REASONS" ]; then
    emit_decision "DENY" "$DAEMON_ID" "$LIVE_CID" "$MANIFEST_CID" "$MANIFEST_ENV_ID"
fi
emit_decision "ALLOW" "$DAEMON_ID" "$LIVE_CID" "$MANIFEST_CID" "$MANIFEST_ENV_ID"
