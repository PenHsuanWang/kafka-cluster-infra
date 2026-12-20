#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Idempotent SCRAM Principal & StandardAuthorizer ACL Bootstrap
# (WP03.5, WP03.6 + FIX01 R06 + FIX02 R12, R14)
#
# Usage:
#   scripts/acl-bootstrap.sh --apply                 Idempotently provision active
#                                                    SCRAM credentials, reconcile
#                                                    managed ACL history, and
#                                                    verify final live Kafka state
#   scripts/acl-bootstrap.sh --verify                Verify exact managed ACL tuples
#                                                    & revoked credential absence
#   scripts/acl-bootstrap.sh --revoke-user <name>    Durably revoke a non-infra
#                                                    principal (REVOCATION_PENDING
#                                                    -> delete SCRAM & ACLs ->
#                                                    verify -> REVOKED)
#   scripts/acl-bootstrap.sh --reenroll-user <name> --confirm-reenroll <name>
#                                                    Explicitly re-enroll a revoked
#                                                    or pending principal
#                                                    (REENROLLMENT_PENDING ->
#                                                    rotate/apply -> verify -> ACTIVE)
#
# Guarantees (R06, R12, R14):
#   - Acquires shared daemon+project lifecycle lock for all mutating operations
#     (supports verified nested invocation from start-cluster.sh without deadlock)
#     and validates environment manifest & principal-state ownership BEFORE mutation.
#   - Persists REVOCATION_PENDING / REENROLLMENT_PENDING BEFORE mutating Kafka so
#     interrupted revocations cannot be silently reversed and interrupted
#     re-enrollments cannot be silently activated by ordinary --apply/restarts.
#   - Uses native Kafka 4.2 `kafka-configs --add-config-file /dev/stdin` with
#     valid `SCRAM-SHA-512=[iterations=...,password=...]` syntax (off argv).
#   - Tracks managed principal & ACL history to reconcile removed applications,
#     renamed principals, and narrowed namespaces without touching unrelated
#     administrator-owned ACLs.
#   - Fails closed on malformed or unrecognized `kafka-acls --list` output.
#   - Re-queries actual Kafka SCRAM & ACL state after mutations and persists
#     verified state ONLY after post-apply verification succeeds.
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

_ACL_LOCK_RELEASED=false
on_acl_exit() {
    local rc=$?
    if [ "${_ACL_LOCK_RELEASED:-false}" = "true" ]; then
        return 0
    fi
    _ACL_LOCK_RELEASED=true
    if ! kiq_kraft_release_lifecycle_lock; then
        if [ "$rc" -eq 0 ]; then
            exit 1
        fi
    fi
}
trap 'on_acl_exit' EXIT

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

# R12: Serialize all mutating ACL/credential operations under shared daemon+project lock
# (supports verified nested re-entrancy when invoked from start-cluster.sh).
if [ "$ACTION" != "verify" ]; then
    _KIQ_KRAFT_LOCK_HELD_BY_LIFECYCLE_SCRIPT="true"
    kiq_kraft_acquire_lifecycle_lock "$DAEMON_ID" "$COMPOSE_PROJECT_NAME" "acl-${ACTION}"
fi

# R12: Validate environment ownership, project identity, and security material BEFORE mutation
kiq_env_enforce_existing_manifest_if_present "$DAEMON_ID"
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

# R12: Validate principal-state.json schema, permissions, and daemon/project ownership fail-closed
validate_principal_state_file() {
    if [ ! -e "$STATE_FILE" ] && [ ! -L "$STATE_FILE" ]; then
        return 0
    fi
    kiq_sec_assert_safe_path "$STATE_FILE" "$SECRETS_DIR" || return 1
    kiq_sec_assert_permissions "$STATE_FILE" "file" || return 1
    python3 -c '
import json, sys
path, exp_daemon, exp_proj = sys.argv[1:4]
try:
    with open(path) as f:
        st = json.load(f)
except Exception as exc:
    print(f"Malformed principal-state.json ({path}): {exc}", file=sys.stderr)
    sys.exit(1)
if not isinstance(st, dict) or st.get("schema_version") not in (1, 2):
    print(f"Unsupported or malformed principal-state.json schema ({path})", file=sys.stderr)
    sys.exit(1)
did = st.get("docker_daemon_id")
proj = st.get("compose_project")
if did != exp_daemon or proj != exp_proj:
    print(f"Foreign principal-state.json ownership rejected: bound to ({did}, {proj}), current ({exp_daemon}, {exp_proj})", file=sys.stderr)
    sys.exit(1)
valid_states = {"ACTIVE", "REVOCATION_PENDING", "REVOKED", "REENROLLMENT_PENDING"}
p_map = st.get("principals")
if p_map is not None:
    if not isinstance(p_map, dict):
        print(f"Invalid principals map in principal-state.json ({path})", file=sys.stderr)
        sys.exit(1)
    for u, rec in p_map.items():
        if not isinstance(rec, dict) or rec.get("status") not in valid_states:
            print(f"Invalid principal state for {u!r} in principal-state.json ({path})", file=sys.stderr)
            sys.exit(1)
rev = st.get("revoked_principals")
if rev is not None and not isinstance(rev, dict):
    print(f"Invalid revoked_principals in principal-state.json ({path})", file=sys.stderr)
    sys.exit(1)
hist = st.get("managed_principals_history")
if hist is not None and (not isinstance(hist, list) or not all(isinstance(x, str) and x for x in hist)):
    print(f"Invalid managed_principals_history in principal-state.json ({path})", file=sys.stderr)
    sys.exit(1)
macls = st.get("managed_acls")
if macls is not None and (not isinstance(macls, list) or not all(isinstance(x, str) for x in macls)):
    print(f"Invalid managed_acls in principal-state.json ({path})", file=sys.stderr)
    sys.exit(1)
' "$STATE_FILE" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME"
}

validate_principal_state_file

# Strict canonical ACL & managed-history engine (R12, R14).
# Fails closed on ANY unrecognized or malformed kafka-acls --list line!
run_acl_tuple_engine() {
    local mode="$1"
    local live_acl_text="$2"
    local live_users_text="${3:-}"
    python3 -c '
import json, os, re, sys

mode, policy_s, state_path, live_text, live_users_text = sys.argv[1:6]
policy = json.loads(policy_s)

# Load normalized v1/v2 principal state
principals_state = {}
history_users = set()
prev_managed_acls = []
if os.path.exists(state_path):
    with open(state_path) as f:
        st = json.load(f)
    for u, rec in (st.get("revoked_principals") or {}).items():
        principals_state[u] = {"status": "REVOKED"}
    for u, rec in (st.get("principals") or {}).items():
        principals_state[u] = dict(rec)
    for u in (st.get("managed_principals_history") or []):
        history_users.add(u)
    prev_managed_acls = list(st.get("managed_acls") or [])
    for tup in prev_managed_acls:
        parts = tup.split("|")
        if parts and parts[0].startswith("User:"):
            history_users.add(parts[0][5:])

sys_p = policy["system_principals"]
rdy_s = policy["readiness_scope"]
op_u = sys_p["operator"]
mon_u = sys_p["monitor"]
rdy_u = sys_p["readiness"]

current_policy_users = {op_u, mon_u, rdy_u}
for cfg in policy["applications"].values():
    current_policy_users.add(cfg["producer_principal"])
    current_policy_users.add(cfg["consumer_principal"])

all_managed_users = set(current_policy_users) | history_users | set(principals_state.keys())
obsolete_removed_users = sorted(u for u in (history_users | set(principals_state.keys())) if u not in current_policy_users)

revoked_or_pending_users = set(obsolete_removed_users)
reenroll_pending_users = set()
for u, rec in principals_state.items():
    st_val = rec.get("status")
    if st_val in ("REVOCATION_PENDING", "REVOKED"):
        revoked_or_pending_users.add(u)
    elif st_val == "REENROLLMENT_PENDING":
        reenroll_pending_users.add(u)

active_users = sorted(u for u in current_policy_users if u not in revoked_or_pending_users and u not in reenroll_pending_users)
blocked_users = sorted(revoked_or_pending_users | reenroll_pending_users)
managed_principals = {f"User:{u}" for u in all_managed_users}
blocked_principals = {f"User:{u}" for u in blocked_users}

# Build exact desired ACL tuples for ACTIVE managed principals only
desired = set()
def add_d(user, rtype, rname, ptype, ops):
    if user not in active_users:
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

# R14: Strict parser for Kafka 4.2 kafka-acls --list output — NEVER ignore malformed lines!
res_re = re.compile(
    r"^Current ACLs for resource `ResourcePattern\(resourceType=([A-Z_]+),\s*name=([^,]+),\s*patternType=([A-Z_]+)\)`:$"
)
entry_re = re.compile(
    r"^\(principal=([^,]+),\s*host=([^,]+),\s*operation=([A-Z_]+),\s*permissionType=([A-Z_]+)\)$"
)
benign_empty_re = re.compile(r"^(No ACLs found.*|Listing ACLs.*)$")

live = set()
cur_res = None
for idx, raw_line in enumerate(live_text.splitlines(), 1):
    s = raw_line.strip()
    if not s:
        continue
    m_res = res_re.match(s)
    if m_res:
        cur_res = (m_res.group(1).strip(), m_res.group(2).strip(), m_res.group(3).strip())
        continue
    m_ent = entry_re.match(s)
    if m_ent:
        if cur_res is None:
            print(f"Malformed kafka-acls output at line {idx}: ACL entry without resource header: {s}", file=sys.stderr)
            sys.exit(1)
        p, host, op, perm = [g.strip() for g in m_ent.groups()]
        live.add((p, cur_res[0], cur_res[1], cur_res[2], op, host, perm))
        continue
    if benign_empty_re.match(s):
        continue
    print(f"Unrecognized or malformed kafka-acls output at line {idx}: {s}", file=sys.stderr)
    sys.exit(1)

# Parse live SCRAM users if provided
live_scram_users = set()
if live_users_text:
    for line in live_users_text.splitlines():
        m_u = re.search(r"SCRAM credential configs for user-principal \x27([^\x27]+)\x27.*SCRAM-SHA-512", line)
        if m_u:
            live_scram_users.add(m_u.group(1))

live_managed = {t for t in live if t[0] in managed_principals}
live_unmanaged = {t for t in live if t[0] not in managed_principals}

missing = sorted(desired - live_managed)
excessive = sorted(live_managed - desired)
blocked_active = sorted(t for t in live if t[0] in blocked_principals)

if mode == "verify":
    errors = []
    if reenroll_pending_users:
        errors.append(f"Principal(s) stuck in REENROLLMENT_PENDING: {sorted(reenroll_pending_users)}")
    if missing:
        errors.append(f"Missing {len(missing)} required managed ACL tuple(s): {missing[:5]}")
    if blocked_active:
        errors.append(f"Revoked/obsolete principal(s) retain {len(blocked_active)} active ACL tuple(s): {blocked_active[:5]}")
    if excessive:
        errors.append(f"Excessive/stale managed ACL tuple(s) detected ({len(excessive)}): {excessive[:5]}")
    if live_users_text is not None and live_users_text != "__SKIP_USERS__":
        missing_scram = sorted(u for u in active_users if u not in live_scram_users)
        lingering_scram = sorted(u for u in blocked_users if u in live_scram_users)
        if missing_scram:
            errors.append(f"Active managed principal(s) missing SCRAM-SHA-512 credential: {missing_scram}")
        if lingering_scram:
            errors.append(f"Revoked/pending/obsolete principal(s) still retain active SCRAM-SHA-512 credential: {lingering_scram}")
    if errors:
        for e in errors:
            print(e, file=sys.stderr)
        sys.exit(1)
    print(json.dumps({
        "verified_managed_tuples": len(desired),
        "preserved_unrelated_admin_tuples": len(live_unmanaged),
        "active_principals": active_users,
        "revoked_or_obsolete_principals": sorted(revoked_or_pending_users),
    }))
elif mode == "reconcile_plan":
    out = {
        "add": ["|".join(t) for t in missing],
        "remove": ["|".join(t) for t in excessive],
        "desired": ["|".join(t) for t in sorted(desired)],
        "active": active_users,
        "revoked_or_pending": sorted(revoked_or_pending_users),
        "reenroll_pending": sorted(reenroll_pending_users),
        "obsolete_removed": obsolete_removed_users,
        "all_managed_history": sorted(all_managed_users),
    }
    print(json.dumps(out))
elif mode == "user_live_tuples":
    t_user = os.environ.get("_KIQ_ACL_TARGET_USER", "")
    target_p = f"User:{t_user}"
    for t in sorted(x for x in live if x[0] == target_p):
        print("|".join(t))
elif mode == "user_desired_tuples":
    t_user = os.environ.get("_KIQ_ACL_TARGET_USER", "")
    target_p = f"User:{t_user}"
    # Compute desired tuples for this specific user assuming it is active
    u_desired = set()
    def add_u(user, rtype, rname, ptype, ops):
        if user != t_user: return
        for op in ops:
            u_desired.add((f"User:{user}", rtype, rname, ptype, op, "*", "ALLOW"))
    add_u(op_u, "CLUSTER", "kafka-cluster", "LITERAL", ["DESCRIBE"])
    add_u(op_u, "TOPIC", "*", "LITERAL", ["CREATE", "DESCRIBE", "DESCRIBE_CONFIGS", "ALTER_CONFIGS"])
    add_u(mon_u, "CLUSTER", "kafka-cluster", "LITERAL", ["DESCRIBE"])
    add_u(mon_u, "TOPIC", "*", "LITERAL", ["DESCRIBE"])
    add_u(mon_u, "GROUP", "*", "LITERAL", ["DESCRIBE"])
    add_u(rdy_u, "CLUSTER", "kafka-cluster", "LITERAL", ["IDEMPOTENT_WRITE"])
    add_u(rdy_u, "TOPIC", rdy_s["topic_prefix"], "PREFIXED", ["CREATE", "DELETE", "DESCRIBE", "READ", "WRITE"])
    add_u(rdy_u, "GROUP", rdy_s["consumer_group_prefix"], "PREFIXED", ["READ", "DESCRIBE"])
    for cfg in policy["applications"].values():
        add_u(cfg["producer_principal"], "CLUSTER", "kafka-cluster", "LITERAL", ["IDEMPOTENT_WRITE"])
        add_u(cfg["producer_principal"], "TOPIC", cfg["topic_prefix"], "PREFIXED", ["WRITE", "DESCRIBE"])
        add_u(cfg["producer_principal"], "TRANSACTIONAL_ID", cfg["transactional_id_prefix"], "PREFIXED", ["WRITE", "DESCRIBE"])
        add_u(cfg["consumer_principal"], "TOPIC", cfg["topic_prefix"], "PREFIXED", ["READ", "DESCRIBE"])
        add_u(cfg["consumer_principal"], "GROUP", cfg["consumer_group_prefix"], "PREFIXED", ["READ", "DESCRIBE"])
    for t in sorted(u_desired):
        print("|".join(t))
' "$mode" "$POLICY_JSON" "$STATE_FILE" "$live_acl_text" "$live_users_text"
}

apply_single_acl_tuple() {
    local verb="$1"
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

# Atomically persist schema v2 principal-state.json (0600, O_CREAT|O_EXCL + fsync + replace)
save_principal_state() {
    local op_mode="$1"
    local arg1="${2:-}"
    local arg2="${3:-}"
    local arg3="${4:-}"
    python3 -c '
import json, os, sys, time

state_path, daemon_id, proj, op_mode, arg1, arg2, arg3 = sys.argv[1:8]
st = {
    "schema_version": 2,
    "docker_daemon_id": daemon_id,
    "compose_project": proj,
    "principals": {},
    "revoked_principals": {},
    "managed_principals_history": [],
    "managed_acls": [],
}
if os.path.exists(state_path):
    with open(state_path) as f:
        loaded = json.load(f)
    if isinstance(loaded, dict):
        st.update(loaded)
st["schema_version"] = 2
st["docker_daemon_id"] = daemon_id
st["compose_project"] = proj
st.setdefault("principals", {})
st.setdefault("revoked_principals", {})
st.setdefault("managed_principals_history", [])
st.setdefault("managed_acls", [])
# Upgrade any v1 revoked_principals into principals map
for ru, rrec in list(st["revoked_principals"].items()):
    if ru not in st["principals"]:
        st["principals"][ru] = {"status": "REVOKED", "reason": rrec.get("reason", "operator_revoked")}

now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())

def add_history(u):
    if u and u not in st["managed_principals_history"]:
        st["managed_principals_history"].append(u)
        st["managed_principals_history"].sort()

if op_mode == "set_status":
    user, new_status, reason = arg1, arg2, arg3 or "operator_action"
    add_history(user)
    st["principals"][user] = {"status": new_status, "reason": reason, "updated_at_utc": now}
    if new_status in ("REVOCATION_PENDING", "REVOKED"):
        st["revoked_principals"][user] = {"status": new_status, "reason": reason, "updated_at_utc": now}
    elif new_status == "ACTIVE":
        st["revoked_principals"].pop(user, None)
elif op_mode == "commit_verified_apply":
    active_list = json.loads(arg1)
    revoked_list = json.loads(arg2)
    desired_acls = json.loads(arg3)
    for u in active_list:
        add_history(u)
        st["principals"][u] = {"status": "ACTIVE", "updated_at_utc": now}
        st["revoked_principals"].pop(u, None)
    for u in revoked_list:
        add_history(u)
        prev_reason = (st["principals"].get(u) or {}).get("reason", "revoked_or_removed")
        st["principals"][u] = {"status": "REVOKED", "reason": prev_reason, "updated_at_utc": now}
        st["revoked_principals"][u] = {"status": "REVOKED", "reason": prev_reason, "updated_at_utc": now}
    st["managed_acls"] = desired_acls

st["updated_at_utc"] = now
tmp = f"{state_path}.tmp.{os.getpid()}"
try:
    fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(st, f, indent=2, sort_keys=True)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, state_path)
except OSError as exc:
    try:
        if os.path.exists(tmp):
            os.unlink(tmp)
    except OSError:
        pass
    print(f"Failed to persist principal-state.json ({state_path}): {exc}", file=sys.stderr)
    sys.exit(1)
' "$STATE_FILE" "$DAEMON_ID" "$COMPOSE_PROJECT_NAME" "$op_mode" "$arg1" "$arg2" "$arg3"
}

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

delete_scram_user() {
    local user="$1"
    local del_out="" del_rc=0
    del_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
        kafka-configs --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" \
        --alter --entity-type users --entity-name "$user" \
        --delete-config SCRAM-SHA-512 2>&1)" || del_rc=$?
    if [ "$del_rc" -ne 0 ]; then
        kiq_log_err "Failed to delete SCRAM-SHA-512 credential for '${user}': $(printf "%s" "$del_out" | kiq_sec_redact_stream)"
        return 1
    fi
    return 0
}

query_live_users() {
    local out=""
    if ! out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
        kafka-configs --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" \
        --describe --entity-type users 2>&1)"; then
        kiq_log_err "Failed to describe live Kafka SCRAM users: $(printf "%s" "$out" | kiq_sec_redact_stream)"
        return 1
    fi
    printf "%s\n" "$out"
}

query_live_acls() {
    local out=""
    if ! out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
        kafka-acls --bootstrap-server "$BOOTSTRAP" --command-config "$ADMIN_CFG" --list 2>&1)"; then
        kiq_log_err "Failed to list live Kafka ACLs: $(printf "%s" "$out" | kiq_sec_redact_stream)"
        return 1
    fi
    printf "%s\n" "$out"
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

        # R12 Step 1: Persist REVOCATION_PENDING BEFORE mutating Kafka credentials/ACLs!
        save_principal_state "set_status" "$TARGET_USER" "REVOCATION_PENDING" "operator_revoked" || exit 1

        # R12 Step 2: Delete SCRAM-SHA-512 credential (if failure occurs, REVOCATION_PENDING stays on disk)
        delete_scram_user "$TARGET_USER" || exit 1

        # R12 Step 3: Remove EVERY live ACL for this principal (fail-closed)
        acl_list="$(query_live_acls)" || exit 1
        user_tuples="$(_KIQ_ACL_TARGET_USER="$TARGET_USER" run_acl_tuple_engine "user_live_tuples" "$acl_list" "__SKIP_USERS__")" || exit 1
        if [ -n "$user_tuples" ]; then
            while IFS= read -r tup; do
                [ -z "$tup" ] && continue
                apply_single_acl_tuple "--remove" "$tup" || exit 1
            done <<< "$user_tuples"
        fi

        # R12/R14 Step 4: Re-query actual Kafka state and verify SCRAM + ACLs are absent BEFORE finalizing REVOKED
        post_users="$(query_live_users)" || exit 1
        if printf "%s\n" "$post_users" | grep -Eq "SCRAM credential configs for user-principal '${TARGET_USER}'.*SCRAM-SHA-512"; then
            kiq_log_err "Post-revocation verification FAILED: SCRAM-SHA-512 credential still active for '${TARGET_USER}' (state remains REVOCATION_PENDING)"
            exit 1
        fi
        post_acls="$(query_live_acls)" || exit 1
        rem_tuples="$(_KIQ_ACL_TARGET_USER="$TARGET_USER" run_acl_tuple_engine "user_live_tuples" "$post_acls" "__SKIP_USERS__")" || exit 1
        if [ -n "$rem_tuples" ]; then
            kiq_log_err "Post-revocation verification FAILED: residual ACL(s) still active for '${TARGET_USER}' (state remains REVOCATION_PENDING)"
            exit 1
        fi

        # R12 Step 5: Finalize REVOKED only after verified Kafka state
        save_principal_state "set_status" "$TARGET_USER" "REVOKED" "operator_revoked" || exit 1
        kiq_log_ok "Durably revoked & verified absence of SCRAM credential and ACLs for principal '${TARGET_USER}'"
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
        # Verify principal exists in policy and is in REVOKED / REVOCATION_PENDING / REENROLLMENT_PENDING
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
cur_status = "ACTIVE"
if os.path.exists(state_path):
    with open(state_path) as f:
        st = json.load(f) or {}
    if user in (st.get("principals") or {}):
        cur_status = st["principals"][user].get("status", "ACTIVE")
    elif user in (st.get("revoked_principals") or {}):
        cur_status = "REVOKED"
if cur_status not in ("REVOKED", "REVOCATION_PENDING", "REENROLLMENT_PENDING"):
    print(f"Principal {user!r} is not revoked or pending re-enrollment (status={cur_status})", file=sys.stderr)
    sys.exit(1)
' "$POLICY_JSON" "$STATE_FILE" "$TARGET_USER"

        # R12 Step 1: Persist REENROLLMENT_PENDING BEFORE mutating credentials or Kafka!
        save_principal_state "set_status" "$TARGET_USER" "REENROLLMENT_PENDING" "operator_reenroll" || exit 1

        # R12 Step 2: Rotate credential & client properties cleanly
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

        # R12 Step 3: Provision new SCRAM credential & required policy ACLs
        provision_scram_user "$TARGET_USER" || exit 1
        desired_user_tuples="$(_KIQ_ACL_TARGET_USER="$TARGET_USER" run_acl_tuple_engine "user_desired_tuples" "" "__SKIP_USERS__")" || exit 1
        while IFS= read -r tup; do
            [ -z "$tup" ] && continue
            apply_single_acl_tuple "--add" "$tup" || exit 1
        done <<< "$desired_user_tuples"

        # R12/R14 Step 4: Re-query actual Kafka state BEFORE finalizing ACTIVE!
        post_users="$(query_live_users)" || exit 1
        if ! printf "%s\n" "$post_users" | grep -Eq "SCRAM credential configs for user-principal '${TARGET_USER}'.*SCRAM-SHA-512"; then
            kiq_log_err "Post-reenrollment verification FAILED: SCRAM-SHA-512 credential absent for '${TARGET_USER}' (remains REENROLLMENT_PENDING)"
            exit 1
        fi
        post_acls="$(query_live_acls)" || exit 1
        actual_user_tuples="$(_KIQ_ACL_TARGET_USER="$TARGET_USER" run_acl_tuple_engine "user_live_tuples" "$post_acls" "__SKIP_USERS__")" || exit 1
        if [ "$actual_user_tuples" != "$desired_user_tuples" ]; then
            kiq_log_err "Post-reenrollment verification FAILED: live ACLs for '${TARGET_USER}' do not match policy (remains REENROLLMENT_PENDING)"
            exit 1
        fi

        # R12 Step 5: Finalize ACTIVE only after verification succeeds
        save_principal_state "set_status" "$TARGET_USER" "ACTIVE" "operator_reenroll" || exit 1
        kiq_log_ok "Explicitly re-enrolled and verified principal '${TARGET_USER}' (status=ACTIVE)"
        exit 0
        ;;

    verify)
        acl_list="$(query_live_acls)" || exit 1
        live_users="$(query_live_users)" || exit 1
        verify_summary=""
        if ! verify_summary="$(run_acl_tuple_engine "verify" "$acl_list" "$live_users")"; then
            kiq_log_err "Exact StandardAuthorizer ACL & credential verification FAILED"
            exit 1
        fi
        kiq_log_ok "Verified exact StandardAuthorizer ACL & SCRAM policy (${verify_summary})"
        exit 0
        ;;

    apply)
        kiq_sec_assert_permissions "$CREDS_FILE" "file"

        # 1. Inspect current live ACLs & SCRAM users and compute reconciliation plan
        acl_list="$(query_live_acls)" || exit 1
        plan_json="$(run_acl_tuple_engine "reconcile_plan" "$acl_list" "__SKIP_USERS__")" || exit 1

        # R12: Fail closed if ANY principal is stuck in REENROLLMENT_PENDING (never silently activate!)
        reenroll_pending="$(python3 -c 'import json,sys; print(" ".join(json.loads(sys.argv[1])["reenroll_pending"]))' "$plan_json")"
        if [ -n "$reenroll_pending" ]; then
            kiq_log_err "Apply aborted (fail-closed): principal(s) in REENROLLMENT_PENDING state (${reenroll_pending}). Complete explicit '--reenroll-user <name> --confirm-reenroll <name>' or '--revoke-user <name>'."
            exit 1
        fi

        active_users="$(python3 -c 'import json,sys; print("\n".join(json.loads(sys.argv[1])["active"]))' "$plan_json")"
        revoked_or_pending="$(python3 -c 'import json,sys; print("\n".join(json.loads(sys.argv[1])["revoked_or_pending"]))' "$plan_json")"
        add_list="$(python3 -c 'import json,sys; print("\n".join(json.loads(sys.argv[1])["add"]))' "$plan_json")"
        rem_list="$(python3 -c 'import json,sys; print("\n".join(json.loads(sys.argv[1])["remove"]))' "$plan_json")"
        active_json="$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["active"]))' "$plan_json")"
        revoked_json="$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["revoked_or_pending"]))' "$plan_json")"
        desired_json="$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["desired"]))' "$plan_json")"

        existing_users="$(query_live_users)" || exit 1

        # 2. Provision missing SCRAM credentials ONLY for ACTIVE users (never overwrite existing, never recreate revoked!)
        while IFS= read -r u; do
            [ -z "$u" ] && continue
            if printf "%s\n" "$existing_users" | grep -Eq "SCRAM credential configs for user-principal '${u}'.*SCRAM-SHA-512"; then
                continue
            fi
            provision_scram_user "$u" || exit 1
        done <<< "$active_users"

        # 3. Reconcile REVOCATION_PENDING / REVOKED / removed-from-policy obsolete principals idempotently
        while IFS= read -r ru; do
            [ -z "$ru" ] && continue
            if printf "%s\n" "$existing_users" | grep -Eq "SCRAM credential configs for user-principal '${ru}'.*SCRAM-SHA-512"; then
                delete_scram_user "$ru" || exit 1
            fi
        done <<< "$revoked_or_pending"

        # 4. Reconcile managed ACLs (add missing desired, remove obsolete/excessive managed; preserve unrelated admin ACLs)
        while IFS= read -r tup; do
            [ -z "$tup" ] && continue
            apply_single_acl_tuple "--add" "$tup" || exit 1
        done <<< "$add_list"

        while IFS= read -r tup; do
            [ -z "$tup" ] && continue
            apply_single_acl_tuple "--remove" "$tup" || exit 1
        done <<< "$rem_list"

        # 5. R14 Mandatory Post-Apply Verification: re-query actual Kafka SCRAM & ACL state BEFORE persisting state!
        post_users="$(query_live_users)" || exit 1
        post_acls="$(query_live_acls)" || exit 1
        post_summary=""
        if ! post_summary="$(run_acl_tuple_engine "verify" "$post_acls" "$post_users")"; then
            kiq_log_err "Post-apply verification FAILED: actual live Kafka SCRAM/ACL state does not match expected policy (state NOT updated)"
            exit 1
        fi

        # 6. Persist verified managed history, ACLs, and finalized ACTIVE/REVOKED states ONLY after verification passes!
        save_principal_state "commit_verified_apply" "$active_json" "$revoked_json" "$desired_json" || exit 1
        kiq_log_ok "Provisioned SCRAM-SHA-512 principals, reconciled managed ACLs, and verified live state (${post_summary})"
        ;;
esac
