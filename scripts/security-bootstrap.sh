#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Secure Environment Bootstrap & Certificate Lifecycle CLI
# (WP03.3 + FIX01 R04, R07)
#
# Usage:
#   scripts/security-bootstrap.sh --init           Generate/reuse env CA, node certs,
#                                                  PKCS12 stores & protected secrets
#   scripts/security-bootstrap.sh --validate       Validate existing TLS & secret hygiene
#   scripts/security-bootstrap.sh --import-dir DIR Stage, validate & import externally
#                                                  supplied CA (offline maintenance)
#   scripts/security-bootstrap.sh --replace-certs  Stage, validate & replace node certs
#                                                  preserving existing CA (offline)
#
# Safety guarantees (R04):
#   - Acquires shared daemon+project lifecycle lock for all mutating modes
#     (init, replace, import) so security mutations cannot race with start/stop/purge.
#   - Verifies project ownership and existing environment manifest before mutation.
#   - Never silently regenerates a missing CA for an initialized environment.
#   - Requires offline maintenance (no running project containers) for --replace-certs
#     and --import-dir; zero-downtime live rotation is not claimed in PR03.
#   - Never prints private keys, passwords, or JAAS secrets.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"
# shellcheck source=scripts/lib/kraft-storage.sh
. "${SCRIPT_DIR}/lib/kraft-storage.sh"
# shellcheck source=scripts/lib/environment.sh
. "${SCRIPT_DIR}/lib/environment.sh"
# shellcheck source=scripts/lib/security.sh
. "${SCRIPT_DIR}/lib/security.sh"

_SEC_LOCK_RELEASED=false
on_sec_exit() {
    local rc=$?
    if [ "${_SEC_LOCK_RELEASED:-false}" = "true" ]; then
        return 0
    fi
    _SEC_LOCK_RELEASED=true
    if ! kiq_kraft_release_lifecycle_lock; then
        if [ "$rc" -eq 0 ]; then
            exit 1
        fi
    fi
}
trap 'on_sec_exit' EXIT

MODE="init"
IMPORT_DIR=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --init) MODE="init"; shift ;;
        --validate) MODE="validate"; shift ;;
        --replace-certs) MODE="replace"; shift ;;
        --import-dir)
            [ "$#" -ge 2 ] || { kiq_log_err "--import-dir requires a directory path"; exit 2; }
            MODE="import"
            IMPORT_DIR="$2"
            shift 2
            ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/security-bootstrap.sh [--init|--validate|--replace-certs|--import-dir <dir>]

Offline maintenance procedure for --replace-certs and --import-dir:
  1. Stop the cluster cleanly:  ENVIRONMENT=<env> make stop
  2. Replace or import certs:   ENVIRONMENT=<env> ./scripts/security-bootstrap.sh --replace-certs
  3. Restart the cluster:       ENVIRONMENT=<env> make start
EOF
            exit 0
            ;;
        *)
            kiq_log_err "Unknown argument: $1"
            exit 2
            ;;
    esac
done

kiq_load_runtime_config
kiq_validate_config

if [ "${KAFKA_RUNTIME}" != "kraft" ] || [ "${KAFKA_SECURITY_MODE}" != "sasl_ssl" ]; then
    kiq_log_err "security-bootstrap.sh requires KAFKA_RUNTIME=kraft and KAFKA_SECURITY_MODE=sasl_ssl (resolved: runtime=${KAFKA_RUNTIME}, security=${KAFKA_SECURITY_MODE})"
    exit 2
fi

DAEMON_ID="$(kiq_get_docker_daemon_id)"
SECRETS_DIR="$(kiq_sec_env_secrets_dir "$DAEMON_ID" "$COMPOSE_PROJECT_NAME")"
POLICY_PATH="${KIQ_PRINCIPALS_POLICY_FILE}"
if [ ! -f "$POLICY_PATH" ] && [ -f "${KIQ_REPO_ROOT}/${POLICY_PATH}" ]; then
    POLICY_PATH="${KIQ_REPO_ROOT}/${POLICY_PATH}"
fi
POLICY_JSON="$(kiq_sec_parse_principals_policy "$POLICY_PATH")"

require_offline_cluster_for_replacement() {
    local running_ids=""
    if ! running_ids="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps \
        --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
        --format '{{.ID}}' 2>&1)"; then
        kiq_log_err "Security material replacement aborted (fail-closed): failed to query running containers: ${running_ids}"
        return 1
    fi
    if [ -n "$running_ids" ]; then
        kiq_log_err "Security material replacement requires offline maintenance: running containers detected for project '${COMPOSE_PROJECT_NAME}'."
        kiq_log_err "Stop the cluster first ('ENVIRONMENT=${ENVIRONMENT:-custom} make stop'), re-run security-bootstrap.sh, then restart ('make start')."
        return 1
    fi
    return 0
}

case "$MODE" in
    validate)
        kiq_sec_validate_environment_security "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME"
        kiq_log_ok "Security material validation PASSED (project=${COMPOSE_PROJECT_NAME}, env=${ENVIRONMENT:-custom})"
        ;;
    init)
        _KIQ_KRAFT_LOCK_HELD_BY_LIFECYCLE_SCRIPT="true"
        kiq_kraft_acquire_lifecycle_lock "$DAEMON_ID" "$COMPOSE_PROJECT_NAME" "security-init"
        kiq_verify_project_identity standard
        kiq_env_enforce_existing_manifest_if_present "$DAEMON_ID"
        kiq_sec_generate_environment_material "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME" "false" "$POLICY_JSON"
        kiq_sec_validate_environment_security "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME"
        kiq_log_ok "Security material ready and verified (project=${COMPOSE_PROJECT_NAME}, env=${ENVIRONMENT:-custom}; secrets redacted)"
        ;;
    replace)
        _KIQ_KRAFT_LOCK_HELD_BY_LIFECYCLE_SCRIPT="true"
        kiq_kraft_acquire_lifecycle_lock "$DAEMON_ID" "$COMPOSE_PROJECT_NAME" "security-replace"
        kiq_verify_project_identity standard
        kiq_env_enforce_existing_manifest_if_present "$DAEMON_ID"
        require_offline_cluster_for_replacement
        kiq_sec_generate_environment_material "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME" "true" "$POLICY_JSON"
        kiq_sec_validate_environment_security "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME"
        kiq_log_ok "Node TLS certificates replaced and verified (CA preserved; project=${COMPOSE_PROJECT_NAME})"
        ;;
    import)
        _KIQ_KRAFT_LOCK_HELD_BY_LIFECYCLE_SCRIPT="true"
        kiq_kraft_acquire_lifecycle_lock "$DAEMON_ID" "$COMPOSE_PROJECT_NAME" "security-import"
        kiq_verify_project_identity standard
        kiq_env_enforce_existing_manifest_if_present "$DAEMON_ID"
        require_offline_cluster_for_replacement
        kiq_sec_import_ca_material "$IMPORT_DIR" "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME" "$POLICY_JSON"
        kiq_sec_validate_environment_security "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME"
        kiq_log_ok "Externally supplied CA imported and node security material verified (project=${COMPOSE_PROJECT_NAME})"
        ;;
esac
