#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Secure Environment Bootstrap & Certificate Lifecycle CLI (WP03.3)
#
# Usage:
#   scripts/security-bootstrap.sh --init           Generate/reuse env CA, node certs,
#                                                  PKCS12 stores & protected secrets
#   scripts/security-bootstrap.sh --validate       Validate existing TLS & secret hygiene
#   scripts/security-bootstrap.sh --import-dir DIR Import externally supplied CA/certs
#   scripts/security-bootstrap.sh --replace-certs  Replace node certs (preserves CA)
#
# Never prints private keys, passwords, or JAAS secrets.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"
# shellcheck source=scripts/lib/security.sh
. "${SCRIPT_DIR}/lib/security.sh"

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

case "$MODE" in
    init)
        kiq_sec_generate_environment_material "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME" "false" "$POLICY_JSON"
        kiq_sec_validate_environment_security "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME"
        kiq_log_ok "Security material ready and verified (project=${COMPOSE_PROJECT_NAME}, env=${ENVIRONMENT:-custom}; secrets redacted)"
        ;;
    replace)
        kiq_sec_generate_environment_material "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME" "true" "$POLICY_JSON"
        kiq_sec_validate_environment_security "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME"
        kiq_log_ok "Node TLS certificates replaced and verified (CA preserved; project=${COMPOSE_PROJECT_NAME})"
        ;;
    validate)
        kiq_sec_validate_environment_security "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME"
        kiq_log_ok "Security material validation PASSED (project=${COMPOSE_PROJECT_NAME}, env=${ENVIRONMENT:-custom})"
        ;;
    import)
        if [ ! -d "$IMPORT_DIR" ]; then
            kiq_log_err "Import directory not found: ${IMPORT_DIR}"
            exit 1
        fi
        kiq_sec_assert_safe_path "$IMPORT_DIR" || exit 1
        if [ ! -f "${IMPORT_DIR}/ca.crt" ] || [ ! -f "${IMPORT_DIR}/ca.key" ]; then
            kiq_log_err "Import directory '${IMPORT_DIR}' must contain ca.crt and ca.key"
            exit 1
        fi
        umask 077
        mkdir -p -m 0700 "${SECRETS_DIR}/ca"
        cp "${IMPORT_DIR}/ca.crt" "${SECRETS_DIR}/ca/ca.crt"
        cp "${IMPORT_DIR}/ca.key" "${SECRETS_DIR}/ca/ca.key"
        chmod 600 "${SECRETS_DIR}/ca/ca.crt" "${SECRETS_DIR}/ca/ca.key"
        kiq_sec_generate_environment_material "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME" "true" "$POLICY_JSON"
        kiq_sec_validate_environment_security "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME"
        kiq_log_ok "Externally supplied CA imported and node security material verified (project=${COMPOSE_PROJECT_NAME})"
        ;;
esac
