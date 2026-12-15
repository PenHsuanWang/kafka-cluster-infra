#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Idempotent SCRAM Principal & StandardAuthorizer ACL Bootstrap
# (WP03.5, WP03.6)
#
# Usage:
#   scripts/acl-bootstrap.sh --apply                 Idempotently provision missing SCRAM
#                                                    credentials and least-privilege ACLs
#   scripts/acl-bootstrap.sh --verify                Verify expected ACLs exist
#   scripts/acl-bootstrap.sh --revoke-user <name>    Explicitly revoke one principal
#
# Guarantees:
#   - Uses native `kafka-configs` & `kafka-acls` with protected admin client config
#     (NEVER falls back to PLAINTEXT).
#   - NEVER silently overwrites an existing user's SCRAM credential on repeated runs.
#   - NEVER grants super-user privileges to application principals.
#   - NEVER prints passwords or SCRAM verifiers to stdout/stderr.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"
# shellcheck source=scripts/lib/security.sh
. "${SCRIPT_DIR}/lib/security.sh"

ACTION="apply"
REVOKE_USER=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --apply) ACTION="apply"; shift ;;
        --verify) ACTION="verify"; shift ;;
        --revoke-user)
            [ "$#" -ge 2 ] || { kiq_log_err "--revoke-user requires a principal name"; exit 2; }
            ACTION="revoke"
            REVOKE_USER="$2"
            shift 2
            ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/acl-bootstrap.sh [--apply|--verify|--revoke-user <principal>]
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
kiq_detect_compose_cmd

if [ "${KAFKA_RUNTIME}" != "kraft" ] || [ "${KAFKA_SECURITY_MODE}" != "sasl_ssl" ]; then
    kiq_log_err "acl-bootstrap.sh requires KAFKA_RUNTIME=kraft and KAFKA_SECURITY_MODE=sasl_ssl"
    exit 2
fi

DAEMON_ID="$(kiq_get_docker_daemon_id)"
SECRETS_DIR="$(kiq_sec_env_secrets_dir "$DAEMON_ID" "$COMPOSE_PROJECT_NAME")"
KIQ_ENV_SECRETS_DIR="$SECRETS_DIR"
export KIQ_ENV_SECRETS_DIR

kiq_sec_validate_environment_security "$SECRETS_DIR" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME"
kiq_verify_project_identity standard

POLICY_PATH="${KIQ_PRINCIPALS_POLICY_FILE}"
if [ ! -f "$POLICY_PATH" ] && [ -f "${KIQ_REPO_ROOT}/${POLICY_PATH}" ]; then
    POLICY_PATH="${KIQ_REPO_ROOT}/${POLICY_PATH}"
fi
POLICY_JSON="$(kiq_sec_parse_principals_policy "$POLICY_PATH")"
ADMIN_CFG="/etc/kafka/secrets/broker-admin.properties"
BOOTSTRAP="kafka-1:19092"

add_acl() {
    if ! kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
        kafka-acls --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" \
        --add "$@" >/dev/null 2>&1; then
        kiq_log_err "Failed to apply ACL: $*"
        return 1
    fi
}

case "$ACTION" in
    revoke)
        if ! [[ "$REVOKE_USER" =~ ^[a-z0-9][a-z0-9._-]{1,48}$ ]]; then
            kiq_log_err "Invalid principal name for revocation: '${REVOKE_USER}'"
            exit 2
        fi
        kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
            kafka-configs --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" \
            --alter --entity-type users --entity-name "$REVOKE_USER" \
            --delete-config SCRAM-SHA-512 >/dev/null
        kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
            kafka-acls --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" \
            --remove --force --allow-principal "User:${REVOKE_USER}" --topic '*' --resource-pattern-type any >/dev/null 2>&1 || true
        kiq_log_ok "Revoked SCRAM-SHA-512 credential for principal '${REVOKE_USER}'"
        exit 0
        ;;

    verify)
        acl_list=""
        if ! acl_list="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
            kafka-acls --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" --list 2>&1)"; then
            kiq_log_err "Failed to list ACLs: $(printf "%s" "$acl_list" | kiq_sec_redact_stream)"
            exit 1
        fi
        # Verify readiness & application principals appear in active ACL list
        python3 -c '
import json, sys
acl_out, policy = sys.argv[1], json.loads(sys.argv[2])
required = [policy["system_principals"]["readiness"]]
for cfg in policy["applications"].values():
    required.append(cfg["producer_principal"])
    required.append(cfg["consumer_principal"])
missing = [u for u in required if f"User:{u}" not in acl_out]
if missing:
    print(f"Missing ACL entries for principals: {missing}", file=sys.stderr)
    sys.exit(1)
' "$acl_list" "$POLICY_JSON"
        kiq_log_ok "Verified StandardAuthorizer ACL entries for readiness and application principals"
        exit 0
        ;;

    apply)
        # 1. Idempotently provision missing SCRAM-SHA-512 users (NEVER overwrite existing users!)
        creds_file="${SECRETS_DIR}/credentials/principals.secret.json"
        kiq_sec_assert_permissions "$creds_file" "file"

        user_list="$(python3 -c '
import json, sys
p = json.loads(sys.argv[1])
users = [p["system_principals"]["operator"], p["system_principals"]["readiness"], p["system_principals"]["monitor"]]
for cfg in p["applications"].values():
    users.append(cfg["producer_principal"])
    users.append(cfg["consumer_principal"])
print("\n".join(users))
' "$POLICY_JSON")"

        existing_users=""
        if ! existing_users="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
            kafka-configs --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" \
            --describe --entity-type users 2>&1)"; then
            kiq_log_err "Failed to describe existing Kafka SCRAM users"
            exit 1
        fi

        while IFS= read -r u; do
            [ -z "$u" ] && continue
            if printf "%s\n" "$existing_users" | grep -Eq "SCRAM credential configs for user-principal '${u}'.*SCRAM-SHA-512"; then
                continue
            fi
            # Provision using pre-salted SCRAM-SHA-512 verifier (never passes raw password in args)
            salted_spec="$(python3 -c '
import json, sys
with open(sys.argv[1]) as f:
    rec = json.load(f)["principals"][sys.argv[2]]
iters = rec["iterations"]
salt_b64 = rec["salt_b64"]
salted_b64 = rec["salted_password_b64"]
print(f"SCRAM-SHA-512=[iterations={iters},salt={salt_b64},saltedpassword={salted_b64}]")
' "$creds_file" "$u")"
            if ! kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
                kafka-configs --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" \
                --alter --entity-type users --entity-name "$u" \
                --add-config "$salted_spec" >/dev/null 2>&1; then
                kiq_log_err "Failed to provision SCRAM-SHA-512 credential for principal '${u}'"
                exit 1
            fi
        done <<< "$user_list"

        # 2. Provision least-privilege StandardAuthorizer ACLs (idempotent)
        op_u="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["system_principals"]["operator"])' "$POLICY_JSON")"
        mon_u="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["system_principals"]["monitor"])' "$POLICY_JSON")"
        rdy_u="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["system_principals"]["readiness"])' "$POLICY_JSON")"
        rdy_tp="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["readiness_scope"]["topic_prefix"])' "$POLICY_JSON")"
        rdy_gp="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["readiness_scope"]["consumer_group_prefix"])' "$POLICY_JSON")"

        # Operator & read-only monitor
        add_acl --allow-principal "User:${op_u}" --operation Describe --cluster
        add_acl --allow-principal "User:${op_u}" --operation Create --operation Describe --operation DescribeConfigs --operation AlterConfigs --topic '*'
        add_acl --allow-principal "User:${mon_u}" --operation Describe --cluster
        add_acl --allow-principal "User:${mon_u}" --operation Describe --topic '*'
        add_acl --allow-principal "User:${mon_u}" --operation Describe --group '*'

        # Scoped readiness principal (strictly kiq-readiness-probe-* namespace)
        add_acl --allow-principal "User:${rdy_u}" --operation IdempotentWrite --cluster
        add_acl --allow-principal "User:${rdy_u}" --operation Create --operation Delete --operation Describe --operation Read --operation Write \
            --topic "$rdy_tp" --resource-pattern-type prefixed
        add_acl --allow-principal "User:${rdy_u}" --operation Read --operation Describe \
            --group "$rdy_gp" --resource-pattern-type prefixed

        # Scoped application producer & consumer principals
        app_rows="$(python3 -c '
import json, sys
apps = json.loads(sys.argv[1])["applications"]
for name, c in sorted(apps.items()):
    print("|".join([name, c["producer_principal"], c["consumer_principal"], c["topic_prefix"], c["consumer_group_prefix"], c["transactional_id_prefix"]]))
' "$POLICY_JSON")"

        while IFS='|' read -r _app prod_u cons_u tp gp txp; do
            [ -z "$prod_u" ] && continue
            # Producer: Write/Describe on assigned topic prefix + IdempotentWrite + scoped TransactionalId (NO Delete/AlterConfigs!)
            add_acl --allow-principal "User:${prod_u}" --operation IdempotentWrite --cluster
            add_acl --allow-principal "User:${prod_u}" --operation Write --operation Describe \
                --topic "$tp" --resource-pattern-type prefixed
            add_acl --allow-principal "User:${prod_u}" --operation Write --operation Describe \
                --transactional-id "$txp" --resource-pattern-type prefixed
            # Consumer: Read/Describe on assigned topic prefix & assigned consumer-group prefix (NO Write/Delete!)
            add_acl --allow-principal "User:${cons_u}" --operation Read --operation Describe \
                --topic "$tp" --resource-pattern-type prefixed
            add_acl --allow-principal "User:${cons_u}" --operation Read --operation Describe \
                --group "$gp" --resource-pattern-type prefixed
        done <<< "$app_rows"

        kiq_log_ok "Idempotently provisioned SCRAM-SHA-512 principals and least-privilege StandardAuthorizer ACLs (project=${COMPOSE_PROJECT_NAME})"
        ;;
esac
