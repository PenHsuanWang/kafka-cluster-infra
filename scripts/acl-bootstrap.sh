#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Idempotent SCRAM Principal & StandardAuthorizer ACL Bootstrap
# (WP03.5, WP03.6 + FIX01 R06)
#
# Usage:
#   scripts/acl-bootstrap.sh --apply                 Idempotently provision active
#                                                    SCRAM credentials & reconcile
#                                                    exact managed ACL policy
#   scripts/acl-bootstrap.sh --verify                Verify exact managed ACL tuples
#                                                    (missing, revoked, or excessive -> FAIL)
#   scripts/acl-bootstrap.sh --revoke-user <name>    Durably revoke a non-infra principal
#                                                    (SCRAM + ACLs + durable state)
#   scripts/acl-bootstrap.sh --reenroll-user <name> --confirm-reenroll <name>
#                                                    Explicitly re-enable a revoked principal
#
# Guarantees (R06):
#   - Uses native Kafka 4.2 `kafka-configs --add-config-file /dev/stdin` with
#     valid `SCRAM-SHA-512=[iterations=...,password=...]` syntax (keeps password
#     off argv and out of logs; never passes storage-format salt/saltedpassword
#     syntax to kafka-configs).
#   - Persists durable revocation state in `${SECRETS_DIR}/credentials/principal-state.json`
#     so ordinary restarts/bootstraps NEVER re-enable a revoked principal.
#   - Rejects accidental revocation of reserved infrastructure principals.
#   - Verifies exact managed ACL tuples (principal, resource_type, resource_name,
#     pattern_type, operation, host, permission) and reconciles obsolete managed
#     ACLs without removing unrelated administrator-owned ACLs.
#   - Propagates all revocation, ACL removal, and credential provisioning errors.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"
# shellcheck source=scripts/lib/security.sh
. "${SCRIPT_DIR}/lib/security.sh"

ACTION="apply"
TARGET_USER=""
CONFIRM_REENROLL=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --apply) ACTION="apply"; shift ;;
        --verify) ACTION="verify"; shift ;;
        --revoke-user)
            [ "$#" -ge 2 ] || { kiq_log_err "--revoke-user requires a principal name"; exit 2; }
            ACTION="revoke"
            TARGET_USER="$2"
            shift 2
            ;;
        --reenroll-user)
            [ "$#" -ge 2 ] || { kiq_log_err "--reenroll-user requires a principal name"; exit 2; }
            ACTION="reenroll"
            TARGET_USER="$2"
            shift 2
            ;;
        --confirm-reenroll)
            [ "$#" -ge 2 ] || { kiq_log_err "--confirm-reenroll requires the exact principal name"; exit 2; }
            CONFIRM_REENROLL="$2"
            shift 2
            ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/acl-bootstrap.sh [--apply|--verify|--revoke-user <principal>|--reenroll-user <principal> --confirm-reenroll <principal>]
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
STATE_FILE="${SECRETS_DIR}/credentials/principal-state.json"
CREDS_FILE="${SECRETS_DIR}/credentials/principals.secret.json"

# Compute canonical desired ACL tuples & diff against live kafka-acls --list output.
# Tuple format: principal|resource_type|resource_name|pattern_type|operation|host|permission
# resource_type in {CLUSTER, TOPIC, GROUP, TRANSACTIONAL_ID}
# pattern_type in {LITERAL, PREFIXED}
run_acl_tuple_engine() {
    local mode="$1"
    local live_acl_text="$2"
    python3 -c '
import json, os, re, sys

mode, policy_s, state_path, live_text = sys.argv[1:5]
policy = json.loads(policy_s)

revoked = {}
if os.path.exists(state_path):
    try:
        with open(state_path) as f:
            st = json.load(f)
        if not isinstance(st, dict):
            raise ValueError("state root not dict")
        revoked = st.get("revoked_principals") or {}
        if not isinstance(revoked, dict):
            raise ValueError("revoked_principals not dict")
    except Exception as exc:
        print(f"Malformed principal-state.json ({state_path}): {exc}", file=sys.stderr)
        sys.exit(2)

sys_p = policy["system_principals"]
rdy_s = policy["readiness_scope"]
op_u = sys_p["operator"]
mon_u = sys_p["monitor"]
rdy_u = sys_p["readiness"]

all_managed_users = {op_u, mon_u, rdy_u}
for cfg in policy["applications"].values():
    all_managed_users.add(cfg["producer_principal"])
    all_managed_users.add(cfg["consumer_principal"])
all_managed_users.update(revoked.keys())
managed_principals = {f"User:{u}" for u in all_managed_users}
revoked_principals = {f"User:{u}" for u in revoked.keys()}

# Build exact desired ACL tuples for ACTIVE (non-revoked) managed principals
desired = set()
def add_d(user, rtype, rname, ptype, ops):
    if user in revoked:
        return
    for op in ops:
        desired.add((f"User:{user}", rtype, rname, ptype, op, "*", "ALLOW"))

add_d(op_u, "CLUSTER", "kafka-cluster", "LITERAL", ["DESCRIBE"])
add_d(op_u, "TOPIC", "*", "LITERAL", ["CREATE", "DESCRIBE", "DESCRIBE_CONFIGS", "ALTER_CONFIGS"])
add_d(mon_u, "CLUSTER", "kafka-cluster", "LITERAL", ["DESCRIBE"])
add_d(mon_u, "TOPIC", "*", "LITERAL", ["DESCRIBE"])
add_d(mon_u, "GROUP", "*", "LITERAL", ["DESCRIBE"])

add_d(rdy_u, "CLUSTER", "kafka-cluster", "LITERAL", ["IDEMPOTENT_WRITE"])
add_d(rdy_u, "TOPIC", rdy_s["topic_prefix"], "PREFIXED", ["CREATE", "DELETE", "DESCRIBE", "READ", "WRITE"])
add_d(rdy_u, "GROUP", rdy_s["consumer_group_prefix"], "PREFIXED", ["READ", "DESCRIBE"])

for cfg in policy["applications"].values():
    prod_u = cfg["producer_principal"]
    cons_u = cfg["consumer_principal"]
    tp = cfg["topic_prefix"]
    gp = cfg["consumer_group_prefix"]
    txp = cfg["transactional_id_prefix"]
    add_d(prod_u, "CLUSTER", "kafka-cluster", "LITERAL", ["IDEMPOTENT_WRITE"])
    add_d(prod_u, "TOPIC", tp, "PREFIXED", ["WRITE", "DESCRIBE"])
    add_d(prod_u, "TRANSACTIONAL_ID", txp, "PREFIXED", ["WRITE", "DESCRIBE"])
    add_d(cons_u, "TOPIC", tp, "PREFIXED", ["READ", "DESCRIBE"])
    add_d(cons_u, "GROUP", gp, "PREFIXED", ["READ", "DESCRIBE"])

# Parse Kafka 4.2 kafka-acls --list output into canonical tuples
res_re = re.compile(
    r"ResourcePattern\(resourceType=([A-Z_]+),\s*name=([^,]+),\s*patternType=([A-Z_]+)\)"
)
entry_re = re.compile(
    r"\(principal=([^,]+),\s*host=([^,]+),\s*operation=([A-Z_]+),\s*permissionType=([A-Z_]+)\)"
)

live = set()
cur_res = None
for line in live_text.splitlines():
    m_res = res_re.search(line)
    if m_res:
        cur_res = (m_res.group(1).strip(), m_res.group(2).strip(), m_res.group(3).strip())
        continue
    m_ent = entry_re.search(line)
    if m_ent and cur_res is not None:
        p, host, op, perm = [g.strip() for g in m_ent.groups()]
        live.add((p, cur_res[0], cur_res[1], cur_res[2], op, host, perm))

live_managed = {t for t in live if t[0] in managed_principals}
live_unmanaged = {t for t in live if t[0] not in managed_principals}

missing = sorted(desired - live_managed)
excessive = sorted(live_managed - desired)
revoked_active = sorted(t for t in live if t[0] in revoked_principals)

if mode == "verify":
    errors = []
    if missing:
        errors.append(f"Missing {len(missing)} required managed ACL tuple(s): {missing[:5]}")
    if revoked_active:
        errors.append(f"Revoked principal(s) retain {len(revoked_active)} active ACL tuple(s): {revoked_active[:5]}")
    if excessive:
        errors.append(f"Excessive/stale managed ACL tuple(s) detected ({len(excessive)}): {excessive[:5]}")
    if errors:
        for e in errors:
            print(e, file=sys.stderr)
        sys.exit(1)
    print(json.dumps({
        "verified_managed_tuples": len(desired),
        "preserved_unrelated_admin_tuples": len(live_unmanaged),
        "revoked_principals": sorted(revoked.keys()),
    }))
elif mode == "reconcile_plan":
    out = {
        "add": ["|".join(t) for t in missing],
        "remove": ["|".join(t) for t in excessive],
        "desired": ["|".join(t) for t in sorted(desired)],
        "revoked": sorted(revoked.keys()),
    }
    print(json.dumps(out))
elif mode == "user_live_tuples":
    t_user = os.environ.get("_KIQ_ACL_TARGET_USER", "")
    target_p = f"User:{t_user}"
    matches = sorted(t for t in live if t[0] == target_p)
    for t in matches:
        print("|".join(t))
' "$mode" "$POLICY_JSON" "$STATE_FILE" "$live_acl_text"
}

# Map canonical ACL operation/resource tuple to native kafka-acls CLI arguments
apply_single_acl_tuple() {
    local verb="$1"  # --add or --remove
    local tuple="$2"
    local principal rtype rname ptype op host perm
    IFS='|' read -r principal rtype rname ptype op host perm <<< "$tuple"

    local -a res_args=()
    case "$rtype" in
        CLUSTER) res_args=(--cluster) ;;
        TOPIC) res_args=(--topic "$rname") ;;
        GROUP) res_args=(--group "$rname") ;;
        TRANSACTIONAL_ID) res_args=(--transactional-id "$rname") ;;
        *)
            kiq_log_err "Unsupported ACL resourceType '${rtype}' in tuple '${tuple}'"
            return 1
            ;;
    esac

    local -a ptype_args=()
    case "$ptype" in
        LITERAL) ptype_args=(--resource-pattern-type literal) ;;
        PREFIXED) ptype_args=(--resource-pattern-type prefixed) ;;
        *)
            kiq_log_err "Unsupported ACL patternType '${ptype}' in tuple '${tuple}'"
            return 1
            ;;
    esac

    local op_cli=""
    case "$op" in
        READ) op_cli="Read" ;;
        WRITE) op_cli="Write" ;;
        CREATE) op_cli="Create" ;;
        DELETE) op_cli="Delete" ;;
        ALTER) op_cli="Alter" ;;
        DESCRIBE) op_cli="Describe" ;;
        CLUSTER_ACTION) op_cli="ClusterAction" ;;
        DESCRIBE_CONFIGS) op_cli="DescribeConfigs" ;;
        ALTER_CONFIGS) op_cli="AlterConfigs" ;;
        IDEMPOTENT_WRITE) op_cli="IdempotentWrite" ;;
        ALL) op_cli="All" ;;
        *) op_cli="$op" ;;
    esac

    local princ_flag="--allow-principal"
    local host_flag="--allow-host"
    if [ "$perm" = "DENY" ]; then
        princ_flag="--deny-principal"
        host_flag="--deny-host"
    fi

    local -a extra_flags=()
    if [ "$verb" = "--remove" ]; then
        extra_flags=(--force)
    fi

    local cmd_out="" cmd_rc=0
    cmd_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
        kafka-acls --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" \
        "$verb" ${extra_flags[@]+"${extra_flags[@]}"} \
        "$princ_flag" "$principal" "$host_flag" "$host" \
        --operation "$op_cli" "${res_args[@]}" "${ptype_args[@]}" 2>&1)" || cmd_rc=$?
    if [ "$cmd_rc" -ne 0 ]; then
        kiq_log_err "kafka-acls ${verb} failed for tuple '${tuple}': $(printf "%s" "$cmd_out" | kiq_sec_redact_stream)"
        return 1
    fi
    return 0
}

# Persist principal-state.json atomically (0600)
save_principal_state() {
    local op_mode="$1"
    local arg_val="${2:-}"
    python3 -c '
import json, os, sys, time

state_path, daemon_id, proj, op_mode, arg_val = sys.argv[1:6]
st = {
    "schema_version": 1,
    "docker_daemon_id": daemon_id,
    "compose_project": proj,
    "revoked_principals": {},
    "managed_acls": [],
}
if os.path.exists(state_path):
    with open(state_path) as f:
        loaded = json.load(f)
    if isinstance(loaded, dict):
        st.update(loaded)
st.setdefault("revoked_principals", {})
st.setdefault("managed_acls", [])
now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())

if op_mode == "revoke":
    st["revoked_principals"][arg_val] = {"revoked_at_utc": now, "reason": "operator_revoked"}
elif op_mode == "reenroll":
    st["revoked_principals"].pop(arg_val, None)
elif op_mode == "set_managed_acls":
    st["managed_acls"] = json.loads(arg_val)

st["updated_at_utc"] = now
tmp = f"{state_path}.tmp.{os.getpid()}"
fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(st, f, indent=2, sort_keys=True)
    f.write("\n")
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp, state_path)
' "$STATE_FILE" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME" "$op_mode" "$arg_val"
}

# Provision SCRAM-SHA-512 credential for one user using valid Kafka 4.2 syntax
# via stdin (`--add-config-file /dev/stdin`) so raw password never appears on argv.
provision_scram_user() {
    local user="$1"
    local cfg_line=""
    cfg_line="$(python3 -c '
import json, sys
with open(sys.argv[1]) as f:
    rec = json.load(f)["principals"][sys.argv[2]]
iters = rec["iterations"]
pw = rec["password"]
print(f"SCRAM-SHA-512=[iterations={iters},password={pw}]")
' "$CREDS_FILE" "$user")"

    local cmd_out="" cmd_rc=0
    cmd_out="$(printf "%s\n" "$cfg_line" | kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
        kafka-configs --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" \
        --alter --entity-type users --entity-name "$user" \
        --add-config-file /dev/stdin 2>&1)" || cmd_rc=$?
    if [ "$cmd_rc" -ne 0 ]; then
        kiq_log_err "Failed to provision SCRAM-SHA-512 credential for principal '${user}': $(printf "%s" "$cmd_out" | kiq_sec_redact_stream)"
        return 1
    fi
    return 0
}

is_reserved_infra_principal() {
    case "$1" in
        kiq-admin|kiq-broker|kafka-controller-1|kafka-controller-2|kafka-controller-3|kafka-1|kafka-2|kafka-3)
            return 0 ;;
        *)
            return 1 ;;
    esac
}

case "$ACTION" in
    revoke)
        if ! [[ "$TARGET_USER" =~ ^[a-z0-9][a-z0-9._-]{1,48}$ ]]; then
            kiq_log_err "Invalid principal name for revocation: '${TARGET_USER}'"
            exit 2
        fi
        if is_reserved_infra_principal "$TARGET_USER"; then
            kiq_log_err "Refusing to revoke required infrastructure principal '${TARGET_USER}' (fail-closed)"
            exit 2
        fi

        # 1. Remove SCRAM-SHA-512 credential (fail-closed: propagate failure)
        del_out="" del_rc=0
        del_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
            kafka-configs --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" \
            --alter --entity-type users --entity-name "$TARGET_USER" \
            --delete-config SCRAM-SHA-512 2>&1)" || del_rc=$?
        if [ "$del_rc" -ne 0 ]; then
            kiq_log_err "Failed to delete SCRAM-SHA-512 credential for '${TARGET_USER}': $(printf "%s" "$del_out" | kiq_sec_redact_stream)"
            exit 1
        fi

        # 2. List live ACLs and remove EVERY live ACL for this principal (fail-closed: propagate failure!)
        acl_list=""
        if ! acl_list="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
            kafka-acls --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" --list 2>&1)"; then
            kiq_log_err "Failed to list ACLs during revocation of '${TARGET_USER}': $(printf "%s" "$acl_list" | kiq_sec_redact_stream)"
            exit 1
        fi
        user_tuples="$(_KIQ_ACL_TARGET_USER="$TARGET_USER" run_acl_tuple_engine "user_live_tuples" "$acl_list")"
        if [ -n "$user_tuples" ]; then
            while IFS= read -r tup; do
                [ -z "$tup" ] && continue
                apply_single_acl_tuple "--remove" "$tup" || exit 1
            done <<< "$user_tuples"
        fi

        # 3. Record durable revocation in principal-state.json so future --apply / restarts keep user revoked!
        save_principal_state "revoke" "$TARGET_USER"
        kiq_log_ok "Durably revoked SCRAM-SHA-512 credential and ACLs for principal '${TARGET_USER}' (persisted in principal-state.json)"
        exit 0
        ;;

    reenroll)
        if ! [[ "$TARGET_USER" =~ ^[a-z0-9][a-z0-9._-]{1,48}$ ]]; then
            kiq_log_err "Invalid principal name for re-enrollment: '${TARGET_USER}'"
            exit 2
        fi
        if [ "$CONFIRM_REENROLL" != "$TARGET_USER" ]; then
            kiq_log_err "Re-enrollment rejected: explicit '--confirm-reenroll ${TARGET_USER}' confirmation is required"
            exit 2
        fi
        if is_reserved_infra_principal "$TARGET_USER"; then
            kiq_log_err "Infrastructure principal '${TARGET_USER}' is not managed via re-enrollment"
            exit 2
        fi
        # Verify principal exists in policy and is currently revoked
        python3 -c '
import json, os, sys
policy = json.loads(sys.argv[1])
state_path, user = sys.argv[2], sys.argv[3]
valid = {policy["system_principals"]["operator"], policy["system_principals"]["readiness"], policy["system_principals"]["monitor"]}
for cfg in policy["applications"].values():
    valid.add(cfg["producer_principal"])
    valid.add(cfg["consumer_principal"])
if user not in valid:
    print(f"Principal {user!r} is not defined in active principals policy", file=sys.stderr)
    sys.exit(2)
revoked = {}
if os.path.exists(state_path):
    with open(state_path) as f:
        revoked = (json.load(f) or {}).get("revoked_principals") or {}
if user not in revoked:
    print(f"Principal {user!r} is not currently marked revoked", file=sys.stderr)
    sys.exit(1)
' "$POLICY_JSON" "$STATE_FILE" "$TARGET_USER"

        # Rotate credential in principals.secret.json + regenerate client properties cleanly
        python3 -c '
import base64, hashlib, json, os, secrets, sys
creds_path, secrets_dir, user = sys.argv[1:4]
with open(creds_path) as f:
    creds = json.load(f)
pw = secrets.token_urlsafe(24)
salt_bytes = secrets.token_bytes(24)
iterations = 8192
salted = hashlib.pbkdf2_hmac("sha512", pw.encode("utf-8"), salt_bytes, iterations)
creds["principals"][user] = {
    "password": pw,
    "iterations": iterations,
    "salt_b64": base64.b64encode(salt_bytes).decode("ascii"),
    "salted_password_b64": base64.b64encode(salted).decode("ascii"),
}
tmp = f"{creds_path}.tmp.{os.getpid()}"
fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(creds, f, indent=2, sort_keys=True)
    f.write("\n")
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp, creds_path)

spw = creds["store_password"]
def write_secret(path, content):
    fd2 = os.open(path, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
    with os.fdopen(fd2, "w") as f2:
        f2.write(content)
def props(ts):
    return (
        "security.protocol=SASL_SSL\n"
        "sasl.mechanism=SCRAM-SHA-512\n"
        f"sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required username=\"{user}\" password=\"{pw}\";\n"
        "ssl.truststore.type=PKCS12\n"
        f"ssl.truststore.location={ts}\n"
        f"ssl.truststore.password={spw}\n"
        "ssl.endpoint.identification.algorithm=HTTPS\n"
        "ssl.enabled.protocols=TLSv1.3,TLSv1.2\n"
    )
clients_dir = os.path.join(secrets_dir, "clients")
host_ts = os.path.join(clients_dir, "truststore.p12")
write_secret(os.path.join(clients_dir, f"{user}.properties"), props(host_ts))
write_secret(os.path.join(clients_dir, f"{user}.container.properties"), props("/kiq-client-secrets/truststore.p12"))
p_dir = os.path.join(clients_dir, "by-principal", user)
if os.path.isdir(p_dir):
    write_secret(os.path.join(p_dir, f"{user}.properties"), props(os.path.join(p_dir, "truststore.p12")))
    write_secret(os.path.join(p_dir, "client.properties"), props("/kiq-client-secrets/truststore.p12"))
' "$CREDS_FILE" "$SECRETS_DIR" "$TARGET_USER"

        # Provision new SCRAM credential & remove from revoked state, then reconcile ACLs
        provision_scram_user "$TARGET_USER" || exit 1
        save_principal_state "reenroll" "$TARGET_USER"

        acl_list=""
        if ! acl_list="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
            kafka-acls --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" --list 2>&1)"; then
            kiq_log_err "Failed to list ACLs during re-enrollment: $(printf "%s" "$acl_list" | kiq_sec_redact_stream)"
            exit 1
        fi
        plan_json="$(run_acl_tuple_engine "reconcile_plan" "$acl_list")"
        add_list="$(python3 -c 'import json,sys; print("\n".join(json.loads(sys.argv[1])["add"]))' "$plan_json")"
        while IFS= read -r tup; do
            [ -z "$tup" ] && continue
            apply_single_acl_tuple "--add" "$tup" || exit 1
        done <<< "$add_list"
        desired_json="$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["desired"]))' "$plan_json")"
        save_principal_state "set_managed_acls" "$desired_json"
        kiq_log_ok "Explicitly re-enrolled principal '${TARGET_USER}' with rotated SCRAM-SHA-512 credential and policy ACLs"
        exit 0
        ;;

    verify)
        acl_list=""
        if ! acl_list="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
            kafka-acls --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" --list 2>&1)"; then
            kiq_log_err "Failed to list ACLs: $(printf "%s" "$acl_list" | kiq_sec_redact_stream)"
            exit 1
        fi
        verify_summary=""
        if ! verify_summary="$(run_acl_tuple_engine "verify" "$acl_list")"; then
            kiq_log_err "Exact StandardAuthorizer ACL verification FAILED"
            exit 1
        fi
        kiq_log_ok "Verified exact StandardAuthorizer ACL policy (${verify_summary})"
        exit 0
        ;;

    apply)
        kiq_sec_assert_permissions "$CREDS_FILE" "file"

        # 1. List active non-revoked users & revoked users from durable state
        user_lists="$(python3 -c '
import json, os, sys
p = json.loads(sys.argv[1])
state_path = sys.argv[2]
revoked = set()
if os.path.exists(state_path):
    try:
        with open(state_path) as f:
            st = json.load(f)
        revoked = set((st.get("revoked_principals") or {}).keys())
    except Exception as exc:
        print(f"Malformed principal-state.json ({state_path}): {exc}", file=sys.stderr)
        sys.exit(1)
all_users = [p["system_principals"]["operator"], p["system_principals"]["readiness"], p["system_principals"]["monitor"]]
for cfg in p["applications"].values():
    all_users.append(cfg["producer_principal"])
    all_users.append(cfg["consumer_principal"])
active = [u for u in all_users if u not in revoked]
print(json.dumps({"active": active, "revoked": sorted(revoked)}))
' "$POLICY_JSON" "$STATE_FILE")"

        active_users="$(python3 -c 'import json,sys; print("\n".join(json.loads(sys.argv[1])["active"]))' "$user_lists")"
        revoked_users="$(python3 -c 'import json,sys; print("\n".join(json.loads(sys.argv[1])["revoked"]))' "$user_lists")"

        existing_users=""
        if ! existing_users="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
            kafka-configs --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" \
            --describe --entity-type users 2>&1)"; then
            kiq_log_err "Failed to describe existing Kafka SCRAM users: $(printf "%s" "$existing_users" | kiq_sec_redact_stream)"
            exit 1
        fi

        # Provision ONLY missing ACTIVE (non-revoked) users; NEVER overwrite existing or re-enable revoked!
        while IFS= read -r u; do
            [ -z "$u" ] && continue
            if printf "%s\n" "$existing_users" | grep -Eq "SCRAM credential configs for user-principal '${u}'.*SCRAM-SHA-512"; then
                continue
            fi
            provision_scram_user "$u" || exit 1
        done <<< "$active_users"

        # Enforce revocation durability: if a revoked user unexpectedly still has a SCRAM config, delete it!
        while IFS= read -r ru; do
            [ -z "$ru" ] && continue
            if printf "%s\n" "$existing_users" | grep -Eq "SCRAM credential configs for user-principal '${ru}'.*SCRAM-SHA-512"; then
                del_out="" del_rc=0
                del_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
                    kafka-configs --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" \
                    --alter --entity-type users --entity-name "$ru" \
                    --delete-config SCRAM-SHA-512 2>&1)" || del_rc=$?
                if [ "$del_rc" -ne 0 ]; then
                    kiq_log_err "Failed to remove residual SCRAM config for revoked principal '${ru}': $(printf "%s" "$del_out" | kiq_sec_redact_stream)"
                    exit 1
                fi
            fi
        done <<< "$revoked_users"

        # 2. Reconcile exact managed StandardAuthorizer ACLs (add missing, remove obsolete managed, preserve unrelated admin ACLs)
        acl_list=""
        if ! acl_list="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
            kafka-acls --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" --list 2>&1)"; then
            kiq_log_err "Failed to list live ACLs before reconciliation: $(printf "%s" "$acl_list" | kiq_sec_redact_stream)"
            exit 1
        fi

        plan_json="$(run_acl_tuple_engine "reconcile_plan" "$acl_list")"
        add_list="$(python3 -c 'import json,sys; print("\n".join(json.loads(sys.argv[1])["add"]))' "$plan_json")"
        rem_list="$(python3 -c 'import json,sys; print("\n".join(json.loads(sys.argv[1])["remove"]))' "$plan_json")"
        desired_json="$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["desired"]))' "$plan_json")"

        while IFS= read -r tup; do
            [ -z "$tup" ] && continue
            apply_single_acl_tuple "--add" "$tup" || exit 1
        done <<< "$add_list"

        while IFS= read -r tup; do
            [ -z "$tup" ] && continue
            apply_single_acl_tuple "--remove" "$tup" || exit 1
        done <<< "$rem_list"

        save_principal_state "set_managed_acls" "$desired_json"
        kiq_log_ok "Idempotently provisioned SCRAM-SHA-512 principals and reconciled exact StandardAuthorizer ACLs (project=${COMPOSE_PROJECT_NAME})"
        ;;
esac
