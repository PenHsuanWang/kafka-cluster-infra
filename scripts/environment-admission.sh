#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Fail-Closed Environment Lab Admission Guard (WP03.9)
#
# Policy & identity verification gate for future PR07 fault-injection scenarios.
# This is an admission boundary, NOT a fault-injection engine.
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
#   4. Verified Kafka Cluster ID matches persisted environment manifest.
#   5. Requested operation category is in the allowlisted lab categories.
#   6. Explicit operator authorization matches "<COMPOSE_PROJECT_NAME>:<CLUSTER_ID>"
#      (never trusts project name alone or environment variables like LAB=true).
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"
# shellcheck source=scripts/lib/environment.sh
. "${SCRIPT_DIR}/lib/environment.sh"

OPERATION=""
AUTH_TOKEN=""
OBSERVED_CLUSTER_ID=""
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
        --observed-cluster-id)
            [ "$#" -ge 2 ] || { kiq_log_err "--observed-cluster-id requires a Cluster ID"; exit 2; }
            OBSERVED_CLUSTER_ID="$2"
            shift 2
            ;;
        --json)
            JSON_OUTPUT=true
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/environment-admission.sh --operation <category> [--authorize-lab <project:cluster_id>] [--observed-cluster-id <cid>] [--json]

Allowed operation categories:
  broker_stop | controller_stop | broker_restart | controller_restart | network_fault | disk_pressure | qualification_probe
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
    local cluster_id="${3:-}"
    local env_id="${4:-}"
    if [ "$JSON_OUTPUT" = "true" ]; then
        python3 -c '
import json, sys
dec, env_name, proj, rt, sec, fp, did, cid, env_id, op, reasons_raw = sys.argv[1:12]
reasons = [r for r in reasons_raw.splitlines() if r.strip()]
print(json.dumps({
    "decision": dec,
    "environment_id": env_id,
    "environment_name": env_name,
    "compose_project": proj,
    "runtime_mode": rt,
    "security_mode": sec,
    "fault_policy": fp,
    "docker_daemon_id": did,
    "cluster_id": cid,
    "operation": op,
    "reasons": reasons,
}, indent=2, sort_keys=True))
' "$decision" "${ENVIRONMENT:-default}" "${COMPOSE_PROJECT_NAME:-}" "${KAFKA_RUNTIME:-}" \
  "${KAFKA_SECURITY_MODE:-}" "${ENVIRONMENT_FAULT_POLICY:-deny}" "$daemon_id" "$cluster_id" "$env_id" "$OPERATION" "$DENY_REASONS"
    else
        printf "Admission Decision: %s (environment=%s, project=%s, operation=%s)\n" \
            "$decision" "${ENVIRONMENT:-default}" "${COMPOSE_PROJECT_NAME:-}" "${OPERATION:-unset}"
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

if ! kiq_load_runtime_config 2>/dev/null || ! kiq_validate_config 2>/dev/null; then
    add_deny "invalid_runtime_configuration"
    emit_decision "DENY" "unknown" "" ""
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

DAEMON_ID=""
if ! DAEMON_ID="$(kiq_get_docker_daemon_id 2>/dev/null)"; then
    add_deny "docker_daemon_identity_unverifiable"
    emit_decision "DENY" "unknown" "" ""
fi

MANIFEST_FILE="$(kiq_env_manifest_file "$DAEMON_ID" "$COMPOSE_PROJECT_NAME")"
MANIFEST_CID=""
MANIFEST_ENV_ID=""
if [ ! -f "$MANIFEST_FILE" ] || [ -L "$MANIFEST_FILE" ]; then
    add_deny "missing_or_invalid_environment_manifest"
else
    if ! kiq_env_validate_manifest "$MANIFEST_FILE" "$DAEMON_ID" "$OBSERVED_CLUSTER_ID" >/dev/null 2>&1; then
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
        if [ -z "$MANIFEST_CID" ]; then
            add_deny "manifest_missing_verified_cluster_id"
        fi
    fi
fi

# Verify project ownership against actual Docker daemon
if ! kiq_verify_project_identity standard >/dev/null 2>&1; then
    add_deny "project_ownership_verification_failed"
fi

# Verify observed Kafka Cluster ID matches manifest (query live health if not explicitly supplied)
EFFECTIVE_CID="$OBSERVED_CLUSTER_ID"
if [ -z "$EFFECTIVE_CID" ] && [ -z "$DENY_REASONS" ]; then
    h_json=""
    if h_json="$("${SCRIPT_DIR}/health-check.sh" --json 2>/dev/null)"; then
        EFFECTIVE_CID="$(python3 -c 'import json, sys; print((json.loads(sys.argv[1]).get("cluster_id") or "").strip())' "$h_json" 2>/dev/null || true)"
    fi
fi
if [ -z "$EFFECTIVE_CID" ]; then
    add_deny "live_cluster_id_unverified"
elif [ -n "$MANIFEST_CID" ] && [ "$EFFECTIVE_CID" != "$MANIFEST_CID" ]; then
    add_deny "cluster_id_mismatch:observed=${EFFECTIVE_CID}:manifest=${MANIFEST_CID}"
fi

# Explicit operator authorization must bind exact <project>:<cluster_id>
EXPECTED_AUTH="${COMPOSE_PROJECT_NAME}:${MANIFEST_CID}"
if [ -z "$AUTH_TOKEN" ]; then
    add_deny "missing_explicit_operator_authorization"
elif [ -z "$MANIFEST_CID" ] || [ "$AUTH_TOKEN" != "$EXPECTED_AUTH" ]; then
    add_deny "operator_authorization_mismatch"
fi

if [ -n "$DENY_REASONS" ]; then
    emit_decision "DENY" "$DAEMON_ID" "$EFFECTIVE_CID" "$MANIFEST_ENV_ID"
fi
emit_decision "ALLOW" "$DAEMON_ID" "$EFFECTIVE_CID" "$MANIFEST_ENV_ID"
