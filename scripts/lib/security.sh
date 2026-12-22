#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 TLS Certificate, Secret Management & Redaction Library
# (WP03.3, WP03.5, WP03.7 + FIX01 R02, R04, R07)
#
# Responsibilities:
#   - Resolve daemon+project-scoped protected secrets directory outside Git.
#   - Reject path traversal, symlinks, missing secrets, and world-readable perms.
#   - Enforce canonical infrastructure principal contract (R02): full X.509 DN
#     mapping rules match KAFKA_SUPER_USERS, and reserved infrastructure names
#     cannot collide with application principals or be arbitrarily overridden.
#   - Generate environment-scoped CA + per-node TLS certs & PKCS12 stores via
#     OpenSSL with strict CA immutability (R04): never silently regenerates a
#     missing CA for an initialized or partially initialized environment, and
#     stages/validates replacements atomically before swapping.
#   - Validate existing certificates and PKCS12 keystores/truststores (R07):
#     exact SAN matching (no substring matches), CA cert/key correspondence,
#     mandatory tls-metadata.json environment binding, PKCS12 password &
#     fingerprint verification, and per-principal isolated client secret dirs.
#   - Redact diagnostic outputs before writing logs or reports.
#   - Fail-closed ownership verification and cleanup propagation during purge.
#
# Trust boundary note: Protected files enforce least-privilege filesystem
# discipline on the host (0700 dirs, 0600 files), but host root and Docker
# daemon administrators remain trusted entities.
# ==============================================================================

if [ -n "${_KIQ_SECURITY_SH_LOADED:-}" ]; then
    return 0 2>/dev/null || exit 0
fi
_KIQ_SECURITY_SH_LOADED=1

# Canonical Kafka 4.2 SslPrincipalMapper rule matching docker-compose.kraft.security.yml (R02)
KIQ_SSL_PRINCIPAL_MAPPING_RULES='RULE:^CN=([a-zA-Z0-9._-]+)(,.*)?$/$1/,RULE:^.*,CN=([a-zA-Z0-9._-]+)(,.*)?$/$1/,DEFAULT'

kiq_sec_secrets_root() {
    if [ -n "${KIQ_SECRETS_ROOT:-}" ]; then
        printf "%s\n" "$KIQ_SECRETS_ROOT"
    else
        printf "%s/secrets\n" "${KIQ_STATE_DIR:-${HOME}/.kiq}"
    fi
}

kiq_sec_env_secrets_dir() {
    local daemon_id="$1"
    local project="$2"
    local safe_daemon
    safe_daemon="$(printf "%s" "$daemon_id" | tr -cd 'A-Za-z0-9._-')"
    [ -z "$safe_daemon" ] && safe_daemon="unknown-daemon"
    printf "%s/%s/%s\n" "$(kiq_sec_secrets_root)" "$safe_daemon" "$project"
}

# Reject path traversal ('..') and symlinks on any path component within a root (EU22, R04, R07)
kiq_sec_assert_safe_path() {
    local target="$1"
    local expected_root="${2:-}"
    python3 -c '
import os, sys
target, root = sys.argv[1], sys.argv[2]
if not target or ".." in target.split(os.sep):
    print(f"Unsafe path traversal rejected: {target}", file=sys.stderr)
    sys.exit(1)
if os.path.islink(target):
    print(f"Symlink secret path rejected (fail-closed): {target}", file=sys.stderr)
    sys.exit(1)
if root:
    real_root = os.path.realpath(root)
    real_target = os.path.realpath(target)
    if real_target != real_root and not real_target.startswith(real_root + os.sep):
        print(f"Path escape outside secrets root rejected: {target} (root={root})", file=sys.stderr)
        sys.exit(1)
    rel = os.path.relpath(target, root)
    cur = root
    for comp in rel.split(os.sep):
        if comp in ("", "."):
            continue
        cur = os.path.join(cur, comp)
        if os.path.islink(cur):
            print(f"Symlink component rejected in secret path: {cur}", file=sys.stderr)
            sys.exit(1)
' "$target" "$expected_root"
}

# Validate restrictive permissions (no group-write or world permissions) on secret files/dirs (EU21)
kiq_sec_assert_permissions() {
    local target="$1"
    local kind="${2:-file}"
    python3 -c '
import os, stat, sys
path, kind = sys.argv[1], sys.argv[2]
if not os.path.exists(path):
    print(f"Required secret {kind} missing: {path}", file=sys.stderr)
    sys.exit(1)
if os.path.islink(path):
    print(f"Symlink rejected for secret {kind}: {path}", file=sys.stderr)
    sys.exit(1)
st = os.lstat(path)
mode = stat.S_IMODE(st.st_mode)
if kind == "dir" and not stat.S_ISDIR(st.st_mode):
    print(f"Expected directory for secret path: {path}", file=sys.stderr)
    sys.exit(1)
if kind == "file" and not stat.S_ISREG(st.st_mode):
    print(f"Expected regular file for secret path: {path}", file=sys.stderr)
    sys.exit(1)
if kind == "file" and st.st_size == 0:
    print(f"Required secret file is empty: {path}", file=sys.stderr)
    sys.exit(1)
# Reject world-readable/writable/executable (o+rwx) or group-writable (g+w)
if (mode & 0o027) != 0:
    print(f"Unsafe permissions {oct(mode)} on secret {kind} {path} (expected 0700 for dir or 0600/0640 for file)", file=sys.stderr)
    sys.exit(1)
' "$target" "$kind"
}

# Redact any password, secret, JAAS credential, SCRAM verifier, or PEM private key from stdin -> stdout (EU23)
kiq_sec_redact_stream() {
    python3 -c '
import re, sys
text = sys.stdin.read()
text = re.sub(
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----",
    "-----BEGIN PRIVATE KEY-----\n[REDACTED]\n-----END PRIVATE KEY-----",
    text,
    flags=re.DOTALL,
)
patterns = [
    (r"(?i)(password\s*=\s*)(\"[^\"]*\"|\x27[^\x27]*\x27|[^\s;,\"'\'']+)", r"\1[REDACTED]"),
    (r"(?i)(saltedpassword\s*=\s*)([^\s,\]\"'\'']+)", r"\1[REDACTED]"),
    (r"(?i)(salt\s*=\s*)([^\s,\]\"'\'']+)", r"\1[REDACTED]"),
    (r"(?i)(user_[A-Za-z0-9._-]+\s*=\s*)(\"[^\"]*\"|\x27[^\x27]*\x27|[^\s;,]+)", r"\1[REDACTED]"),
    (r"(?i)((?:keystore|truststore|key)_password\s*[:=]\s*)([^\s,;]+)", r"\1[REDACTED]"),
    (r"(?i)(ssl\.(?:keystore|truststore|key)\.password\s*=\s*)([^\s]+)", r"\1[REDACTED]"),
]
for pat, repl in patterns:
    text = re.sub(pat, repl, text)
sys.stdout.write(text)
'
}

# Evaluate Kafka 4.2 SslPrincipalMapper rules against an RFC2253 X.500 subject DN (R02).
# Mirrors org.apache.kafka.common.security.ssl.SslPrincipalMapper behavior.
kiq_sec_map_ssl_principal() {
    local dn="$1"
    python3 -c '
import re, sys
dn = sys.argv[1].strip()
if dn.startswith("subject="):
    dn = dn[len("subject="):].strip()
rules = [
    (r"^CN=([a-zA-Z0-9._-]+)(?:,.*)?$", r"\1"),
    (r"^.*,CN=([a-zA-Z0-9._-]+)(?:,.*)?$", r"\1"),
]
for pat, repl in rules:
    m = re.match(pat, dn)
    if m:
        print(m.group(1))
        sys.exit(0)
print(dn)
' "$dn"
}

# Parse and validate declarative principals/namespace YAML policy (EU24, R02).
# Enforces canonical reserved infrastructure principals:
#   - system_principals.admin MUST be 'kiq-admin' and broker MUST be 'kiq-broker'
#     (matching docker-compose.kraft.security.yml KAFKA_SUPER_USERS).
#   - No operator/readiness/monitor or application principal may collide with
#     reserved infrastructure names (kafka-controller-1..3, kafka-1..3, kiq-broker, kiq-admin).
#   - Application principals NEVER receive super-user status.
kiq_sec_parse_principals_policy() {
    local policy_file="$1"
    if [ ! -f "$policy_file" ] || [ ! -r "$policy_file" ]; then
        kiq_log_err "Principals policy file missing or unreadable: ${policy_file}"
        return 1
    fi
    python3 -c '
import json, re, sys

path = sys.argv[1]
with open(path) as f:
    lines = f.readlines()

data = {"schema_version": None, "system_principals": {}, "readiness_scope": {}, "applications": {}}
section = None
current_app = None

for idx, raw in enumerate(lines, 1):
    line = raw.split("#", 1)[0].rstrip()
    if not line.strip():
        continue
    indent = len(line) - len(line.lstrip(" "))
    stripped = line.strip()
    if indent == 0:
        if ":" not in stripped:
            print(f"Syntax error in {path}:{idx}: {stripped}", file=sys.stderr)
            sys.exit(1)
        k, v = [p.strip() for p in stripped.split(":", 1)]
        if k == "schema_version":
            data["schema_version"] = v
            section = None
        elif k in ("system_principals", "readiness_scope", "applications"):
            section = k
            current_app = None
        else:
            print(f"Unsupported top-level key {k!r} in {path}:{idx}", file=sys.stderr)
            sys.exit(1)
    elif indent == 2 and section in ("system_principals", "readiness_scope"):
        k, v = [p.strip() for p in stripped.split(":", 1)]
        data[section][k] = v.strip("\"\x27")
    elif indent == 2 and section == "applications":
        k, v = [p.strip() for p in stripped.split(":", 1)]
        if k in data["applications"]:
            print(f"Duplicate application {k!r} in {path}:{idx}", file=sys.stderr)
            sys.exit(1)
        current_app = k
        data["applications"][current_app] = {}
    elif indent == 4 and section == "applications" and current_app is not None:
        k, v = [p.strip() for p in stripped.split(":", 1)]
        data["applications"][current_app][k] = v.strip("\"\x27")
    else:
        print(f"Unsupported structure at {path}:{idx}: {stripped}", file=sys.stderr)
        sys.exit(1)

sv = data["schema_version"]
if str(sv) != "1":
    print(f"Unsupported principals policy schema_version: {sv!r}", file=sys.stderr)
    sys.exit(1)

id_re = re.compile(r"^[a-z0-9][a-z0-9._-]{1,48}$")
prefix_re = re.compile(r"^[a-z0-9][a-z0-9._-]{0,47}[.-]$")

reserved_infra_nodes = {
    "kafka-controller-1", "kafka-controller-2", "kafka-controller-3",
    "kafka-1", "kafka-2", "kafka-3",
}
reserved_infra_all = reserved_infra_nodes | {"kiq-broker", "kiq-admin"}

required_sys = ("admin", "broker", "operator", "readiness", "monitor")
seen_principals = set()
sys_principals = data["system_principals"]
for role in required_sys:
    p = sys_principals.get(role, "")
    if not id_re.match(p):
        print(f"Invalid system principal for role {role!r}: {p!r}", file=sys.stderr)
        sys.exit(1)
    if p in seen_principals:
        print(f"Duplicate system principal {p!r}", file=sys.stderr)
        sys.exit(1)
    seen_principals.add(p)

# R02: Enforce canonical infrastructure super-user identities
if sys_principals["admin"] != "kiq-admin":
    bad_admin = sys_principals["admin"]
    print(f"Unsupported infrastructure principal override: system_principals.admin must be \x27kiq-admin\x27 (got {bad_admin!r})", file=sys.stderr)
    sys.exit(1)
if sys_principals["broker"] != "kiq-broker":
    bad_broker = sys_principals["broker"]
    print(f"Unsupported infrastructure principal override: system_principals.broker must be \x27kiq-broker\x27 (got {bad_broker!r})", file=sys.stderr)
    sys.exit(1)
for non_super_role in ("operator", "readiness", "monitor"):
    p = sys_principals[non_super_role]
    if p in reserved_infra_all:
        print(f"Role {non_super_role!r} collides with reserved infrastructure principal {p!r}", file=sys.stderr)
        sys.exit(1)

rs = data["readiness_scope"]
for rk in ("topic_prefix", "consumer_group_prefix"):
    rv = rs.get(rk, "")
    if not prefix_re.match(rv):
        print(f"Invalid readiness_scope.{rk}: {rv!r}", file=sys.stderr)
        sys.exit(1)

apps = data["applications"]
if not apps:
    print("Principals policy must define at least one application namespace", file=sys.stderr)
    sys.exit(1)

topic_prefixes = [rs["topic_prefix"]]
group_prefixes = [rs["consumer_group_prefix"]]
tx_prefixes = []

for app_name, cfg in apps.items():
    if not id_re.match(app_name):
        print(f"Invalid application identifier: {app_name!r}", file=sys.stderr)
        sys.exit(1)
    if cfg.get("super_user", "").lower() == "true":
        print(f"Application {app_name!r} may NOT request super_user privileges", file=sys.stderr)
        sys.exit(1)
    prod = cfg.get("producer_principal") or f"{app_name}-producer"
    cons = cfg.get("consumer_principal") or f"{app_name}-consumer"
    for p in (prod, cons):
        if not id_re.match(p):
            print(f"Invalid application principal {p!r} for {app_name!r}", file=sys.stderr)
            sys.exit(1)
        if p in reserved_infra_all:
            print(f"Application principal {p!r} collides with reserved privileged infrastructure principal", file=sys.stderr)
            sys.exit(1)
        if p in seen_principals:
            print(f"Principal collision detected: {p!r}", file=sys.stderr)
            sys.exit(1)
        seen_principals.add(p)
    cfg["producer_principal"] = prod
    cfg["consumer_principal"] = cons

    tp = cfg.get("topic_prefix", "")
    gp = cfg.get("consumer_group_prefix", "")
    txp = cfg.get("transactional_id_prefix", "")
    for pname, pval in (("topic_prefix", tp), ("consumer_group_prefix", gp), ("transactional_id_prefix", txp)):
        if not prefix_re.match(pval):
            print(f"Invalid {pname} {pval!r} for {app_name!r} (must match ^[a-z0-9][a-z0-9._-]*[.-]$)", file=sys.stderr)
            sys.exit(1)
    for existing in topic_prefixes:
        if tp.startswith(existing) or existing.startswith(tp):
            print(f"Topic prefix collision: {tp!r} overlaps {existing!r}", file=sys.stderr)
            sys.exit(1)
    for existing in group_prefixes:
        if gp.startswith(existing) or existing.startswith(gp):
            print(f"Consumer group prefix collision: {gp!r} overlaps {existing!r}", file=sys.stderr)
            sys.exit(1)
    for existing in tx_prefixes:
        if txp.startswith(existing) or existing.startswith(txp):
            print(f"Transactional ID prefix collision: {txp!r} overlaps {existing!r}", file=sys.stderr)
            sys.exit(1)
    topic_prefixes.append(tp)
    group_prefixes.append(gp)
    tx_prefixes.append(txp)

print(json.dumps(data, sort_keys=True))
' "$policy_file"
}

# Build OpenSSL SAN extension string for a node (handles DNS hostnames AND IPv4/IPv6 SANs accurately)
_kiq_sec_build_san_line() {
    local service="$1"
    local external_host="${2:-}"
    python3 -c '
import ipaddress, sys
svc, ext = sys.argv[1], sys.argv[2]
entries = [f"DNS:{svc}", "DNS:localhost", "IP:127.0.0.1"]
if ext:
    try:
        ipaddress.ip_address(ext)
        item = f"IP:{ext}"
    except ValueError:
        item = f"DNS:{ext}"
    if item not in entries:
        entries.append(item)
print(",".join(entries))
' "$service" "$external_host"
}

# R15: Enumerate and validate the COMPLETE trust-anchor inventory inside a PKCS12
# truststore. Rejects missing expected CA OR any unexpected additional trusted CA
# (unless explicitly listed in KIQ_EXTRA_TRUSTED_CA_FINGERPRINTS).
kiq_sec_validate_truststore_anchors() {
    local ts_path="$1"
    local ts_creds="$2"
    local expected_ca_fp="$3"

    local ts_certs_pem=""
    if ! ts_certs_pem="$(openssl pkcs12 -in "$ts_path" -passin "file:${ts_creds}" -nokeys 2>/dev/null)" || [ -z "$ts_certs_pem" ]; then
        kiq_log_err "Failed to open PKCS12 truststore '${ts_path}' with credentials '${ts_creds}'"
        return 1
    fi

    python3 -c '
import re, subprocess, sys

pem_blob, expected_fp, extra_raw, ts_path = sys.argv[1:5]
blocks = re.findall(
    r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----",
    pem_blob,
    flags=re.DOTALL,
)
if not blocks:
    print(f"PKCS12 truststore {ts_path} contains zero certificates", file=sys.stderr)
    sys.exit(1)

found_fps = []
for blk in blocks:
    proc = subprocess.run(
        ["openssl", "x509", "-noout", "-fingerprint", "-sha256"],
        input=blk + "\n",
        text=True,
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0 or "=" not in proc.stdout:
        print(f"PKCS12 truststore {ts_path} contains an unreadable certificate entry", file=sys.stderr)
        sys.exit(1)
    fp = proc.stdout.strip().split("=", 1)[1].strip()
    found_fps.append(fp)

allowed = {expected_fp.strip()}
for tok in extra_raw.replace(",", " ").split():
    if tok.strip():
        allowed.add(tok.strip())

found_set = set(found_fps)
if expected_fp.strip() not in found_set:
    print(f"PKCS12 truststore {ts_path} is missing expected environment CA fingerprint ({expected_fp})", file=sys.stderr)
    sys.exit(1)

unexpected = sorted(found_set - allowed)
if unexpected:
    print(f"PKCS12 truststore {ts_path} contains {len(unexpected)} unexpected unauthorized trust anchor(s): {unexpected}", file=sys.stderr)
    sys.exit(1)
' "$ts_certs_pem" "$expected_ca_fp" "${KIQ_EXTRA_TRUSTED_CA_FINGERPRINTS:-}" "$ts_path"
}

# R15 + F03: Verify actual container runtime UID/GID read access to mounted secret
# files across ALL THREE controllers and ALL THREE brokers without ever weakening
# host permissions or printing secret contents.
#
# Parameters:
#   $1 secrets_dir
#   $2 mode ("direct" default, or "qualification" used by preflight.sh)
#
# Returns:
#   0 - Read access confirmed across all 6 nodes (output carries explicit EVIDENCE_SOURCE)
#   1 - Missing, symlinked, or container-unreadable secret file (FATAL)
#   3 - Selected Kafka image not locally cached or Docker unavailable (BLOCKED/UNKNOWN)
#   4 - Qualification mode rejected KIQ_SEC_CONTAINER_ACCESS_CMD test hook (NOT live evidence)
kiq_sec_verify_container_secret_access() {
    local secrets_dir="$1"
    local verify_mode="${2:-direct}"
    local kafka_image="confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION:-8.2.5}"
    local node
    local nodes_checked=0

    # F03: In normal qualification (preflight.sh), NEVER accept a test hook as genuine
    # live container-readability evidence!
    if [ "$verify_mode" = "qualification" ] && [ -n "${KIQ_SEC_CONTAINER_ACCESS_CMD:-}" ]; then
        printf "EVIDENCE_SOURCE=MOCK_TEST_HOOK_REJECTED (NOT_LIVE_RUNTIME) hook_set=true\n" >&2
        return 4
    fi

    # Pre-check image availability once for real Docker runtime path (before iterating 6 nodes)
    if [ -z "${KIQ_SEC_CONTAINER_ACCESS_CMD:-}" ]; then
        if ! kiq_docker_timeout "${COMMAND_TIMEOUT_SECONDS:-15}" image inspect "$kafka_image" >/dev/null 2>&1; then
            kiq_log_warn "Container secret read-access check BLOCKED: image '${kafka_image}' is not cached locally (EVIDENCE_SOURCE=LIVE_RUNTIME_BLOCKED)"
            return 3
        fi
    fi

    for node in kafka-controller-1 kafka-controller-2 kafka-controller-3 kafka-1 kafka-2 kafka-3; do
        local node_dir="${secrets_dir}/nodes/${node}"
        if [ ! -d "$node_dir" ] || [ -L "$node_dir" ]; then
            kiq_log_err "Container secret access check failed: node secrets dir missing or symlinked (${node_dir})"
            return 1
        fi
        kiq_sec_assert_safe_path "$node_dir" "$secrets_dir" || return 1
        kiq_sec_assert_permissions "$node_dir" "dir" || return 1

        local req_files="kafka.keystore.p12 kafka.truststore.p12 keystore_creds key_creds truststore_creds bootstrap-scram.args"
        case "$node" in
            kafka-controller-*)
                req_files="${req_files} controller-admin.properties"
                ;;
            *)
                req_files="${req_files} broker_jaas.conf broker-admin.properties readiness-client.properties"
                ;;
        esac

        local rf=""
        for rf in $req_files; do
            kiq_sec_assert_safe_path "${node_dir}/${rf}" "$secrets_dir" || return 1
            kiq_sec_assert_permissions "${node_dir}/${rf}" "file" || return 1
        done

        if [ -n "${KIQ_SEC_CONTAINER_ACCESS_CMD:-}" ]; then
            local hook_rc=0
            "$KIQ_SEC_CONTAINER_ACCESS_CMD" "$node" "$node_dir" "$req_files" || hook_rc=$?
            if [ "$hook_rc" -ne 0 ]; then
                return "$hook_rc"
            fi
            nodes_checked=$((nodes_checked + 1))
            continue
        fi

        local probe_out="" probe_rc=0
        probe_out="$(kiq_docker_timeout "${COMMAND_TIMEOUT_SECONDS:-15}" run --rm \
            --entrypoint sh \
            -v "${node_dir}:/etc/kafka/secrets:ro" \
            "$kafka_image" \
            -c '
set -eu
uid_info="$(id -u):$(id -g)"
for f in '"${req_files}"'; do
    p="/etc/kafka/secrets/${f}"
    if [ ! -f "$p" ]; then
        printf "MISSING_SECRET:%s (container_uid_gid=%s)\n" "$f" "$uid_info" >&2
        exit 1
    fi
    if [ ! -r "$p" ] || ! head -c 1 "$p" >/dev/null 2>&1; then
        printf "UNREADABLE_SECRET:%s (container_uid_gid=%s; adjust host UID/GID or 0640 group ownership without making secrets world-readable)\n" "$f" "$uid_info" >&2
        exit 1
    fi
    if [ ! -s "$p" ]; then
        printf "EMPTY_SECRET:%s (container_uid_gid=%s)\n" "$f" "$uid_info" >&2
        exit 1
    fi
done
printf "OK:%s\n" "$uid_info"
' 2>&1)" || probe_rc=$?
        if [ "$probe_rc" -ne 0 ]; then
            kiq_log_err "Container runtime secret access check FAILED for '${node}': $(printf "%s" "$probe_out" | kiq_sec_redact_stream)"
            return 1
        fi
        nodes_checked=$((nodes_checked + 1))
    done

    if [ -n "${KIQ_SEC_CONTAINER_ACCESS_CMD:-}" ]; then
        printf "EVIDENCE_SOURCE=MOCK_TEST_HOOK (NOT_LIVE_RUNTIME) nodes_checked=%d\n" "$nodes_checked"
    else
        printf "EVIDENCE_SOURCE=LIVE_CONTAINER_RUNTIME image=%s nodes_checked=%d\n" "$kafka_image" "$nodes_checked"
    fi
    return 0
}

# Validate CA certificate + CA private key correspondence, CA:TRUE, and minimum lifetime (R04, R07)
kiq_sec_validate_ca_pair() {
    local ca_crt="$1"
    local ca_key="$2"
    local min_valid_secs=$(( ${KIQ_TLS_MIN_VALID_DAYS:-14} * 86400 ))

    if [ ! -f "$ca_crt" ] || [ -L "$ca_crt" ] || [ ! -f "$ca_key" ] || [ -L "$ca_key" ]; then
        kiq_log_err "CA certificate or private key is missing or symlinked (${ca_crt}, ${ca_key})"
        return 1
    fi
    if ! openssl x509 -in "$ca_crt" -noout >/dev/null 2>&1; then
        kiq_log_err "Invalid CA certificate X.509 format: ${ca_crt}"
        return 1
    fi
    if ! openssl x509 -in "$ca_crt" -checkend "$min_valid_secs" -noout >/dev/null 2>&1; then
        kiq_log_err "CA certificate is expired or expires within ${KIQ_TLS_MIN_VALID_DAYS:-14} days: ${ca_crt}"
        return 1
    fi
    local bc_text=""
    bc_text="$(openssl x509 -in "$ca_crt" -noout -ext basicConstraints 2>/dev/null || true)"
    if ! printf "%s" "$bc_text" | grep -q "CA:TRUE"; then
        kiq_log_err "CA certificate lacks basicConstraints CA:TRUE: ${ca_crt}"
        return 1
    fi
    local ca_crt_pub="" ca_key_pub=""
    ca_crt_pub="$(openssl x509 -in "$ca_crt" -pubkey -noout 2>/dev/null || true)"
    ca_key_pub="$(openssl pkey -in "$ca_key" -pubout 2>/dev/null || true)"
    if [ -z "$ca_crt_pub" ] || [ -z "$ca_key_pub" ] || [ "$ca_crt_pub" != "$ca_key_pub" ]; then
        kiq_log_err "CA certificate and CA private key do not match (${ca_crt} vs ${ca_key})"
        return 1
    fi
    return 0
}

# R04: Determine whether an environment already has initialized/established Kafka storage
# or identity records (so missing CA/secrets can NEVER trigger silent CA regeneration!).
kiq_sec_is_environment_initialized() {
    local daemon_id="$1"
    local project="$2"
    local base="${KIQ_STATE_DIR:-${HOME}/.kiq}"
    local env_manifest="${base}/environments/${daemon_id}/${project}.json"
    local kraft_id="${base}/identities/${daemon_id}/${project}.json"

    python3 -c '
import json, os, sys
env_m, kraft_i = sys.argv[1:3]
for path in (env_m, kraft_i):
    if not os.path.exists(path):
        continue
    try:
        with open(path) as f:
            d = json.load(f)
    except Exception:
        # Unreadable/corrupt identity record must be treated conservatively as initialized (fail-closed)
        sys.exit(0)
    if isinstance(d, dict):
        if d.get("state") == "initialized" or d.get("initialized") is True:
            sys.exit(0)
        if isinstance(d.get("cluster_id"), str) and d.get("cluster_id").strip():
            sys.exit(0)
sys.exit(1)
' "$env_manifest" "$kraft_id"
}

# Internal helper: build all node certs, PKCS12 stores, JAAS, client properties,
# isolated per-principal client dirs, and tls-metadata.json into target_dir
# assuming target_dir/ca/ca.crt and target_dir/ca/ca.key are already present & valid.
_kiq_sec_build_nodes_into_dir() {
    local target_dir="$1"
    local daemon_id="$2"
    local project="$3"
    local policy_json="$4"

    umask 077
    mkdir -p -m 0700 "${target_dir}/ca" "${target_dir}/nodes" "${target_dir}/clients" "${target_dir}/clients/by-principal" "${target_dir}/credentials"

    # Generate or reuse stable store passwords and principal SCRAM passwords (never overwrite existing!)
    local creds_json_file="${target_dir}/credentials/principals.secret.json"
    python3 -c '
import base64, hashlib, json, os, secrets, sys

creds_path, policy_str = sys.argv[1:3]
policy = json.loads(policy_str)

existing = {}
if os.path.exists(creds_path):
    with open(creds_path) as f:
        existing = json.load(f)

if not existing.get("store_password"):
    existing["store_password"] = secrets.token_urlsafe(24)

principals = existing.setdefault("principals", {})
all_users = list(policy["system_principals"].values())
for cfg in policy["applications"].values():
    all_users.append(cfg["producer_principal"])
    all_users.append(cfg["consumer_principal"])

for u in all_users:
    if u not in principals:
        pw = secrets.token_urlsafe(24)
        salt_bytes = secrets.token_bytes(24)
        iterations = 8192
        salted = hashlib.pbkdf2_hmac("sha512", pw.encode("utf-8"), salt_bytes, iterations)
        principals[u] = {
            "password": pw,
            "iterations": iterations,
            "salt_b64": base64.b64encode(salt_bytes).decode("ascii"),
            "salted_password_b64": base64.b64encode(salted).decode("ascii"),
        }

tmp = f"{creds_path}.tmp.{os.getpid()}"
fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(existing, f, indent=2, sort_keys=True)
    f.write("\n")
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp, creds_path)
' "$creds_json_file" "$policy_json" || return 1

    local store_pass_file="${target_dir}/credentials/store.pass"
    python3 -c '
import json, os, sys
with open(sys.argv[1]) as f:
    pw = json.load(f)["store_password"]
fd = os.open(sys.argv[2], os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
with os.fdopen(fd, "w") as out:
    out.write(pw + "\n")
' "$creds_json_file" "$store_pass_file" || return 1

    # Generate shared truststore (PKCS12 containing ONLY CA cert)
    local truststore_p12="${target_dir}/clients/truststore.p12"
    rm -f "$truststore_p12"
    if command -v keytool >/dev/null 2>&1; then
        local spw
        spw="$(cat "$store_pass_file")"
        if ! printf "%s\n%s\n" "$spw" "$spw" | keytool -importcert -noprompt \
            -alias kiq-ca \
            -file "${target_dir}/ca/ca.crt" \
            -keystore "$truststore_p12" \
            -storetype PKCS12 >/dev/null 2>&1; then
            kiq_log_err "Failed to build PKCS12 truststore with keytool"
            return 1
        fi
    else
        if ! openssl pkcs12 -export -nokeys -cacerts \
            -in "${target_dir}/ca/ca.crt" \
            -out "$truststore_p12" \
            -name "kiq-ca" \
            -passout "file:${store_pass_file}" >/dev/null 2>&1; then
            kiq_log_err "Failed to build PKCS12 truststore with openssl"
            return 1
        fi
    fi
    chmod 600 "$truststore_p12"

    # Generate per-node certs, PKCS12 keystores, credential files (subject DN: O=KIQ, OU=<project>, CN=<node>)
    local node_specs="
kafka-controller-1:
kafka-controller-2:
kafka-controller-3:
kafka-1:${EXTERNAL_KAFKA_1_HOST:-localhost}
kafka-2:${EXTERNAL_KAFKA_2_HOST:-localhost}
kafka-3:${EXTERNAL_KAFKA_3_HOST:-localhost}
kiq-admin:
"
    local spec node ext_host node_dir san_line ext_cfg
    for spec in $node_specs; do
        node="${spec%%:*}"
        ext_host="${spec#*:}"
        node_dir="${target_dir}/nodes/${node}"
        mkdir -p -m 0700 "$node_dir"
        san_line="$(_kiq_sec_build_san_line "$node" "$ext_host")"
        ext_cfg="${node_dir}/ext.cnf"
        cat > "$ext_cfg" <<EOF
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth,clientAuth
subjectAltName=${san_line}
EOF
        if ! openssl req -newkey rsa:2048 -nodes \
            -keyout "${node_dir}/${node}.key" \
            -out "${node_dir}/${node}.csr" \
            -subj "/O=KIQ/OU=${project}/CN=${node}" >/dev/null 2>&1; then
            kiq_log_err "Failed to generate CSR for '${node}'"
            return 1
        fi
        if ! openssl x509 -req \
            -in "${node_dir}/${node}.csr" \
            -CA "${target_dir}/ca/ca.crt" \
            -CAkey "${target_dir}/ca/ca.key" \
            -CAcreateserial \
            -out "${node_dir}/${node}.crt" \
            -days "${KIQ_TLS_CERT_DAYS:-365}" \
            -extfile "$ext_cfg" >/dev/null 2>&1; then
            kiq_log_err "Failed to sign certificate for '${node}'"
            return 1
        fi
        if ! openssl pkcs12 -export \
            -in "${node_dir}/${node}.crt" \
            -inkey "${node_dir}/${node}.key" \
            -certfile "${target_dir}/ca/ca.crt" \
            -name "$node" \
            -out "${node_dir}/kafka.keystore.p12" \
            -passout "file:${store_pass_file}" >/dev/null 2>&1; then
            kiq_log_err "Failed to export PKCS12 keystore for '${node}'"
            return 1
        fi
        cp "$truststore_p12" "${node_dir}/kafka.truststore.p12"
        cp "$store_pass_file" "${node_dir}/keystore_creds"
        cp "$store_pass_file" "${node_dir}/key_creds"
        cp "$store_pass_file" "${node_dir}/truststore_creds"
        rm -f "${node_dir}/${node}.csr" "$ext_cfg"
        chmod 600 "${node_dir}/${node}.key" "${node_dir}/${node}.crt" \
            "${node_dir}/kafka.keystore.p12" "${node_dir}/kafka.truststore.p12" \
            "${node_dir}/keystore_creds" "${node_dir}/key_creds" "${node_dir}/truststore_creds"
    done

    # Generate per-node JAAS, controller-admin.properties, broker-admin.properties,
    # pre-salted bootstrap-scram.args, and isolated per-principal client directories (R07)
    python3 -c '
import json, os, shutil, sys

secrets_dir, creds_path, policy_str = sys.argv[1:4]
with open(creds_path) as f:
    creds = json.load(f)
policy = json.loads(policy_str)
spw = creds["store_password"]
principals = creds["principals"]
sys_p = policy["system_principals"]
broker_u = sys_p["broker"]
broker_pw = principals[broker_u]["password"]
admin_u = sys_p["admin"]
admin_pw = principals[admin_u]["password"]

def write_secret(path, content):
    fd = os.open(path, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(content)

# Pre-salted SCRAM-SHA-512 bootstrap records for kafka-storage format --add-scram
scram_lines = []
for u in (broker_u, admin_u):
    rec = principals[u]
    iters = rec["iterations"]
    salt_b64 = rec["salt_b64"]
    salted_b64 = rec["salted_password_b64"]
    scram_lines.append(
        f"SCRAM-SHA-512=[name={u},iterations={iters},salt={salt_b64},saltedpassword={salted_b64}]"
    )
scram_content = "\n".join(scram_lines) + "\n"

# Controller mTLS admin properties (runs inside controller containers)
ctrl_props = (
    "security.protocol=SSL\n"
    "ssl.keystore.type=PKCS12\n"
    "ssl.keystore.location=/etc/kafka/secrets/kafka.keystore.p12\n"
    f"ssl.keystore.password={spw}\n"
    f"ssl.key.password={spw}\n"
    "ssl.truststore.type=PKCS12\n"
    "ssl.truststore.location=/etc/kafka/secrets/kafka.truststore.p12\n"
    f"ssl.truststore.password={spw}\n"
    "ssl.endpoint.identification.algorithm=HTTPS\n"
    "ssl.enabled.protocols=TLSv1.3,TLSv1.2\n"
)

for ctrl in ("kafka-controller-1", "kafka-controller-2", "kafka-controller-3"):
    nd = os.path.join(secrets_dir, "nodes", ctrl)
    write_secret(os.path.join(nd, "controller-admin.properties"), ctrl_props)
    write_secret(os.path.join(nd, "bootstrap-scram.args"), scram_content)

# Broker JAAS + internal admin/readiness client properties (runs inside broker containers)
jaas_content = (
    "KafkaServer {\n"
    "    org.apache.kafka.common.security.scram.ScramLoginModule required\n"
    f"    username=\"{broker_u}\"\n"
    f"    password=\"{broker_pw}\";\n"
    "};\n"
)

def sasl_client_props(username, password, truststore_path):
    return (
        "security.protocol=SASL_SSL\n"
        "sasl.mechanism=SCRAM-SHA-512\n"
        f"sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required username=\"{username}\" password=\"{password}\";\n"
        "ssl.truststore.type=PKCS12\n"
        f"ssl.truststore.location={truststore_path}\n"
        f"ssl.truststore.password={spw}\n"
        "ssl.endpoint.identification.algorithm=HTTPS\n"
        "ssl.enabled.protocols=TLSv1.3,TLSv1.2\n"
    )

broker_admin_props = sasl_client_props(admin_u, admin_pw, "/etc/kafka/secrets/kafka.truststore.p12")
readiness_u = sys_p["readiness"]
readiness_props = sasl_client_props(readiness_u, principals[readiness_u]["password"], "/etc/kafka/secrets/kafka.truststore.p12")

for brk in ("kafka-1", "kafka-2", "kafka-3"):
    nd = os.path.join(secrets_dir, "nodes", brk)
    write_secret(os.path.join(nd, "broker_jaas.conf"), jaas_content)
    write_secret(os.path.join(nd, "broker-admin.properties"), broker_admin_props)
    write_secret(os.path.join(nd, "readiness-client.properties"), readiness_props)
    write_secret(os.path.join(nd, "bootstrap-scram.args"), scram_content)

# Host & per-principal isolated container client directories (R07: never share all credentials with one client!)
clients_dir = os.path.join(secrets_dir, "clients")
host_ts = os.path.join(clients_dir, "truststore.p12")
by_principal_root = os.path.join(clients_dir, "by-principal")
os.makedirs(by_principal_root, mode=0o700, exist_ok=True)
for u, rec in principals.items():
    write_secret(os.path.join(clients_dir, f"{u}.properties"), sasl_client_props(u, rec["password"], host_ts))
    write_secret(os.path.join(clients_dir, f"{u}.container.properties"), sasl_client_props(u, rec["password"], "/kiq-client-secrets/truststore.p12"))
    p_dir = os.path.join(by_principal_root, u)
    os.makedirs(p_dir, mode=0o700, exist_ok=True)
    os.chmod(p_dir, 0o700)
    p_ts = os.path.join(p_dir, "truststore.p12")
    shutil.copy2(host_ts, p_ts)
    os.chmod(p_ts, 0o600)
    write_secret(os.path.join(p_dir, f"{u}.properties"), sasl_client_props(u, rec["password"], p_ts))
    write_secret(os.path.join(p_dir, "client.properties"), sasl_client_props(u, rec["password"], "/kiq-client-secrets/truststore.p12"))
' "$target_dir" "$creds_json_file" "$policy_json" || return 1

    # Record non-secret tls-metadata.json (fingerprints, RFC2253 subjects, mapped principals, expiration — ZERO secrets!)
    python3 -c '
import json, os, re, subprocess, sys, time

secrets_dir, daemon_id, proj, env_name = sys.argv[1:5]

def map_dn(dn):
    dn = dn.strip()
    if dn.startswith("subject="):
        dn = dn[len("subject="):].strip()
    for pat in (r"^CN=([a-zA-Z0-9._-]+)(?:,.*)?$", r"^.*,CN=([a-zA-Z0-9._-]+)(?:,.*)?$"):
        m = re.match(pat, dn)
        if m:
            return m.group(1)
    return dn

def cert_info(cert_path):
    fp = subprocess.check_output(
        ["openssl", "x509", "-in", cert_path, "-noout", "-fingerprint", "-sha256"],
        text=True,
    ).strip().split("=", 1)[-1]
    end_s = subprocess.check_output(
        ["openssl", "x509", "-in", cert_path, "-noout", "-enddate"],
        text=True,
    ).strip().split("=", 1)[-1]
    subj = subprocess.check_output(
        ["openssl", "x509", "-in", cert_path, "-noout", "-subject", "-nameopt", "RFC2253"],
        text=True,
    ).strip()
    return {
        "sha256_fingerprint": fp,
        "not_after": end_s,
        "subject_rfc2253": subj,
        "mapped_principal": map_dn(subj),
    }

meta = {
    "schema_version": 1,
    "docker_daemon_id": daemon_id,
    "compose_project": proj,
    "environment_name": env_name,
    "generated_at_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "ca": cert_info(os.path.join(secrets_dir, "ca", "ca.crt")),
    "nodes": {},
}
for node in ("kafka-controller-1", "kafka-controller-2", "kafka-controller-3", "kafka-1", "kafka-2", "kafka-3", "kiq-admin"):
    meta["nodes"][node] = cert_info(os.path.join(secrets_dir, "nodes", node, f"{node}.crt"))

meta_path = os.path.join(secrets_dir, "tls-metadata.json")
fd = os.open(meta_path, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(meta, f, indent=2, sort_keys=True)
    f.write("\n")
' "$target_dir" "$daemon_id" "$project" "${ENVIRONMENT:-custom}" || return 1

    return 0
}

# Atomically swap validated staging directory into live secrets_dir, preserving
# previous valid material on any failure (R04).
_kiq_sec_atomic_swap_staged_dir() {
    local staging_dir="$1"
    local live_dir="$2"
    local backup_dir="${live_dir}.prev.$$"
    rm -rf "$backup_dir"

    if [ -e "$live_dir" ]; then
        if ! mv "$live_dir" "$backup_dir"; then
            kiq_log_err "Failed to move existing security material to backup '${backup_dir}'; aborting swap"
            rm -rf "$staging_dir"
            return 1
        fi
        if ! mv "$staging_dir" "$live_dir"; then
            kiq_log_err "Failed to activate staged security material; restoring previous valid material"
            mv "$backup_dir" "$live_dir" 2>/dev/null || true
            rm -rf "$staging_dir"
            return 1
        fi
        rm -rf "$backup_dir"
    else
        mkdir -p -m 0700 "$(dirname "$live_dir")"
        if ! mv "$staging_dir" "$live_dir"; then
            kiq_log_err "Failed to activate staged security material at '${live_dir}'"
            rm -rf "$staging_dir"
            return 1
        fi
    fi
    return 0
}

# Generate environment-scoped CA, per-node certs + PKCS12 stores, SCRAM secrets,
# JAAS, and client properties strictly under secrets_dir (0700 dirs, 0600 files).
# R04 guarantees:
#   - NEVER silently regenerates a missing CA or missing secrets directory for
#     an already-initialized environment (fails closed instead).
#   - NEVER silently regenerates when partial/ambiguous CA material exists.
#   - On replace_certs=true: requires existing valid CA pair, stages and validates
#     all replacement material in a temporary directory BEFORE swapping, and
#     preserves previous valid material if replacement fails.
kiq_sec_generate_environment_material() {
    local secrets_dir="$1"
    local daemon_id="$2"
    local project="$3"
    local replace_certs="${4:-false}"
    local policy_json="$5"

    if ! command -v openssl >/dev/null 2>&1; then
        kiq_log_err "OpenSSL binary not found; cannot generate TLS certificates"
        return 1
    fi

    kiq_sec_assert_safe_path "$secrets_dir" "$(kiq_sec_secrets_root)" || return 1

    local is_initialized=false
    if kiq_sec_is_environment_initialized "$daemon_id" "$project"; then
        is_initialized=true
    fi

    local has_ca_crt=false has_ca_key=false
    [ -f "${secrets_dir}/ca/ca.crt" ] && [ ! -L "${secrets_dir}/ca/ca.crt" ] && has_ca_crt=true
    [ -f "${secrets_dir}/ca/ca.key" ] && [ ! -L "${secrets_dir}/ca/ca.key" ] && has_ca_key=true

    if [ "$replace_certs" != "true" ]; then
        # R04: Already-initialized environment MUST NEVER regenerate missing CA/secrets!
        if [ "$is_initialized" = "true" ]; then
            if [ ! -d "$secrets_dir" ] || [ "$has_ca_crt" != "true" ] || [ "$has_ca_key" != "true" ]; then
                kiq_log_err "Refusing silent CA/security regeneration for already-initialized environment '${project}': required security material is missing under '${secrets_dir}'. Restore backed-up CA/secrets or run explicit offline certificate recovery without reformatting Kafka storage."
                return 1
            fi
            kiq_sec_validate_environment_security "$secrets_dir" "$daemon_id" "$project" || return 1
            return 0
        fi

        # Existing complete CA pair on non-initialized env: reuse & validate (EU19)
        if [ "$has_ca_crt" = "true" ] && [ "$has_ca_key" = "true" ]; then
            kiq_sec_validate_environment_security "$secrets_dir" "$daemon_id" "$project" || return 1
            return 0
        fi

        # R04: Reject partially missing / ambiguous CA or existing partial secrets dir
        if [ "$has_ca_crt" = "true" ] || [ "$has_ca_key" = "true" ]; then
            kiq_log_err "Partially missing CA material detected under '${secrets_dir}' (ca.crt=${has_ca_crt}, ca.key=${has_ca_key}); refusing silent CA regeneration."
            return 1
        fi
        if [ -d "$secrets_dir" ]; then
            local existing_entries=""
            existing_entries="$(ls -A "$secrets_dir" 2>/dev/null || true)"
            if [ -n "$existing_entries" ]; then
                kiq_log_err "Non-empty security directory '${secrets_dir}' lacks CA material (partial/corrupt state); refusing silent CA regeneration."
                return 1
            fi
        fi

        # Fresh authorized environment: stage full generation and validate before activating
        umask 077
        mkdir -p -m 0700 "$(dirname "$secrets_dir")"
        local staging_dir="${secrets_dir}.staging.$$"
        rm -rf "$staging_dir"
        mkdir -p -m 0700 "${staging_dir}/ca"

        if ! openssl req -x509 -newkey rsa:2048 -nodes \
            -keyout "${staging_dir}/ca/ca.key" \
            -out "${staging_dir}/ca/ca.crt" \
            -days "${KIQ_TLS_CERT_DAYS:-365}" \
            -subj "/O=KIQ/OU=${ENVIRONMENT:-custom}/CN=kiq-ca-${project}" \
            -addext "basicConstraints=critical,CA:TRUE" \
            -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1; then
            kiq_log_err "Failed to generate environment CA certificate"
            rm -rf "$staging_dir"
            return 1
        fi
        chmod 600 "${staging_dir}/ca/ca.key" "${staging_dir}/ca/ca.crt"

        if ! _kiq_sec_build_nodes_into_dir "$staging_dir" "$daemon_id" "$project" "$policy_json"; then
            rm -rf "$staging_dir"
            return 1
        fi
        if ! kiq_sec_validate_environment_security "$staging_dir" "$daemon_id" "$project"; then
            kiq_log_err "Staged security material failed validation; aborting without activating"
            rm -rf "$staging_dir"
            return 1
        fi
        _kiq_sec_atomic_swap_staged_dir "$staging_dir" "$secrets_dir" || return 1
        return 0
    fi

    # replace_certs == true: NEVER generate a new CA; stage & validate before swapping!
    if [ "$has_ca_crt" != "true" ] || [ "$has_ca_key" != "true" ]; then
        kiq_log_err "Certificate replacement aborted: existing CA certificate and private key are required under '${secrets_dir}/ca' (refusing to generate a new CA)"
        return 1
    fi
    kiq_sec_validate_ca_pair "${secrets_dir}/ca/ca.crt" "${secrets_dir}/ca/ca.key" || return 1

    umask 077
    local staging_dir="${secrets_dir}.staging.$$"
    rm -rf "$staging_dir"
    mkdir -p -m 0700 "${staging_dir}/ca" "${staging_dir}/credentials"
    cp "${secrets_dir}/ca/ca.crt" "${staging_dir}/ca/ca.crt"
    cp "${secrets_dir}/ca/ca.key" "${staging_dir}/ca/ca.key"
    chmod 600 "${staging_dir}/ca/ca.crt" "${staging_dir}/ca/ca.key"
    if [ -f "${secrets_dir}/credentials/principals.secret.json" ] && [ ! -L "${secrets_dir}/credentials/principals.secret.json" ]; then
        cp "${secrets_dir}/credentials/principals.secret.json" "${staging_dir}/credentials/principals.secret.json"
        chmod 600 "${staging_dir}/credentials/principals.secret.json"
    fi
    if [ -L "${secrets_dir}/credentials/principal-state.json" ]; then
        kiq_log_err "Refusing certificate replacement: principal-state.json is a symlink"
        rm -rf "$staging_dir"
        return 1
    fi
    if [ -f "${secrets_dir}/credentials/principal-state.json" ]; then
        kiq_sec_assert_permissions "${secrets_dir}/credentials/principal-state.json" "file" || { rm -rf "$staging_dir"; return 1; }
        cp "${secrets_dir}/credentials/principal-state.json" "${staging_dir}/credentials/principal-state.json" || { rm -rf "$staging_dir"; return 1; }
        chmod 600 "${staging_dir}/credentials/principal-state.json"
    fi

    if ! _kiq_sec_build_nodes_into_dir "$staging_dir" "$daemon_id" "$project" "$policy_json"; then
        kiq_log_err "Staged node certificate replacement failed; previous valid material preserved at '${secrets_dir}'"
        rm -rf "$staging_dir"
        return 1
    fi
    if ! kiq_sec_validate_environment_security "$staging_dir" "$daemon_id" "$project"; then
        kiq_log_err "Staged replacement security material failed validation; previous valid material preserved at '${secrets_dir}'"
        rm -rf "$staging_dir"
        return 1
    fi
    _kiq_sec_atomic_swap_staged_dir "$staging_dir" "$secrets_dir" || return 1
    return 0
}

# Staged externally supplied CA import (R04): validates imported CA cert/key
# correspondence, trust properties, and complete generated node stores in a
# staging directory BEFORE replacing live secrets_dir (preserves prior valid
# material if import fails!).
kiq_sec_import_ca_material() {
    local import_dir="$1"
    local secrets_dir="$2"
    local daemon_id="$3"
    local project="$4"
    local policy_json="$5"

    if [ ! -d "$import_dir" ] || [ -L "$import_dir" ]; then
        kiq_log_err "Import directory missing or symlinked: ${import_dir}"
        return 1
    fi
    kiq_sec_assert_safe_path "$import_dir" || return 1
    kiq_sec_assert_safe_path "${import_dir}/ca.crt" "$import_dir" || return 1
    kiq_sec_assert_safe_path "${import_dir}/ca.key" "$import_dir" || return 1
    kiq_sec_assert_safe_path "$secrets_dir" "$(kiq_sec_secrets_root)" || return 1

    if ! kiq_sec_validate_ca_pair "${import_dir}/ca.crt" "${import_dir}/ca.key"; then
        kiq_log_err "Imported CA validation failed; existing security material untouched"
        return 1
    fi

    umask 077
    mkdir -p -m 0700 "$(dirname "$secrets_dir")"
    local staging_dir="${secrets_dir}.staging.$$"
    rm -rf "$staging_dir"
    mkdir -p -m 0700 "${staging_dir}/ca" "${staging_dir}/credentials"
    cp "${import_dir}/ca.crt" "${staging_dir}/ca/ca.crt"
    cp "${import_dir}/ca.key" "${staging_dir}/ca/ca.key"
    chmod 600 "${staging_dir}/ca/ca.crt" "${staging_dir}/ca/ca.key"

    if [ -f "${secrets_dir}/credentials/principals.secret.json" ] && [ ! -L "${secrets_dir}/credentials/principals.secret.json" ]; then
        cp "${secrets_dir}/credentials/principals.secret.json" "${staging_dir}/credentials/principals.secret.json"
        chmod 600 "${staging_dir}/credentials/principals.secret.json"
    fi
    if [ -L "${secrets_dir}/credentials/principal-state.json" ]; then
        kiq_log_err "Refusing certificate replacement: principal-state.json is a symlink"
        rm -rf "$staging_dir"
        return 1
    fi
    if [ -f "${secrets_dir}/credentials/principal-state.json" ]; then
        kiq_sec_assert_permissions "${secrets_dir}/credentials/principal-state.json" "file" || { rm -rf "$staging_dir"; return 1; }
        cp "${secrets_dir}/credentials/principal-state.json" "${staging_dir}/credentials/principal-state.json" || { rm -rf "$staging_dir"; return 1; }
        chmod 600 "${staging_dir}/credentials/principal-state.json"
    fi

    if ! _kiq_sec_build_nodes_into_dir "$staging_dir" "$daemon_id" "$project" "$policy_json"; then
        kiq_log_err "Failed building node material for imported CA; existing security material untouched"
        rm -rf "$staging_dir"
        return 1
    fi
    if ! kiq_sec_validate_environment_security "$staging_dir" "$daemon_id" "$project"; then
        kiq_log_err "Imported CA staged validation failed; existing security material untouched"
        rm -rf "$staging_dir"
        return 1
    fi
    _kiq_sec_atomic_swap_staged_dir "$staging_dir" "$secrets_dir" || return 1
    return 0
}

# Fail-closed validation of all TLS certificates, CA pair, exact SAN entries,
# PKCS12 keystore & truststore contents/passwords/fingerprints, canonical DN
# principal mapping, mandatory tls-metadata.json environment binding, required
# server/client secret files, permissions, and symlink hygiene (EU15-EU22, R02, R07).
kiq_sec_validate_environment_security() {
    local secrets_dir="$1"
    local daemon_id="$2"
    local project="$3"

    if [ ! -d "$secrets_dir" ]; then
        kiq_log_err "Security material missing for project '${project}': directory '${secrets_dir}' does not exist. Run './scripts/security-bootstrap.sh --init'."
        return 1
    fi

    kiq_sec_assert_safe_path "$secrets_dir" "$(kiq_sec_secrets_root)" || return 1
    kiq_sec_assert_permissions "$secrets_dir" "dir" || return 1

    local ca_crt="${secrets_dir}/ca/ca.crt"
    local ca_key="${secrets_dir}/ca/ca.key"
    kiq_sec_assert_safe_path "$ca_crt" "$secrets_dir" || return 1
    kiq_sec_assert_safe_path "$ca_key" "$secrets_dir" || return 1
    kiq_sec_assert_permissions "$ca_crt" "file" || return 1
    kiq_sec_assert_permissions "$ca_key" "file" || return 1

    # R07: Mandatory environment-binding metadata (missing/corrupt metadata fails closed!)
    local meta_file="${secrets_dir}/tls-metadata.json"
    kiq_sec_assert_safe_path "$meta_file" "$secrets_dir" || return 1
    kiq_sec_assert_permissions "$meta_file" "file" || return 1
    python3 -c '
import json, sys
path, exp_daemon, exp_proj, allow_shared = sys.argv[1:5]
try:
    with open(path) as f:
        d = json.load(f)
except Exception as exc:
    print(f"Malformed tls-metadata.json ({path}): {exc}", file=sys.stderr)
    sys.exit(1)
if not isinstance(d, dict) or d.get("schema_version") != 1:
    print(f"Unsupported or malformed tls-metadata.json schema ({path})", file=sys.stderr)
    sys.exit(1)
did = d.get("docker_daemon_id")
proj = d.get("compose_project")
if not isinstance(did, str) or not did or not isinstance(proj, str) or not proj:
    print(f"tls-metadata.json missing required binding fields ({path})", file=sys.stderr)
    sys.exit(1)
if allow_shared != "true" and (did != exp_daemon or proj != exp_proj):
    print(f"Cross-environment security material reuse rejected: metadata bound to ({did}, {proj}), current ({exp_daemon}, {exp_proj})", file=sys.stderr)
    sys.exit(1)
' "$meta_file" "$daemon_id" "$project" "${KIQ_ALLOW_SHARED_CERTS:-false}" || return 1

    # Validate CA cert, CA:TRUE, lifetime, and CA cert/key correspondence (R04, R07)
    kiq_sec_validate_ca_pair "$ca_crt" "$ca_key" || return 1
    local ca_fp=""
    ca_fp="$(openssl x509 -in "$ca_crt" -noout -fingerprint -sha256 2>/dev/null | awk -F= '{print $2}')"
    if [ -z "$ca_fp" ]; then
        kiq_log_err "Failed to compute CA certificate SHA-256 fingerprint"
        return 1
    fi

    local min_valid_secs=$(( ${KIQ_TLS_MIN_VALID_DAYS:-14} * 86400 ))
    local node_specs="
kafka-controller-1:
kafka-controller-2:
kafka-controller-3:
kafka-1:${EXTERNAL_KAFKA_1_HOST:-localhost}
kafka-2:${EXTERNAL_KAFKA_2_HOST:-localhost}
kafka-3:${EXTERNAL_KAFKA_3_HOST:-localhost}
kiq-admin:
"
    local spec node ext_host node_dir crt key ks ts ks_creds key_creds ts_creds
    for spec in $node_specs; do
        node="${spec%%:*}"
        ext_host="${spec#*:}"
        node_dir="${secrets_dir}/nodes/${node}"
        crt="${node_dir}/${node}.crt"
        key="${node_dir}/${node}.key"
        ks="${node_dir}/kafka.keystore.p12"
        ts="${node_dir}/kafka.truststore.p12"
        ks_creds="${node_dir}/keystore_creds"
        key_creds="${node_dir}/key_creds"
        ts_creds="${node_dir}/truststore_creds"

        kiq_sec_assert_safe_path "$node_dir" "$secrets_dir" || return 1
        kiq_sec_assert_permissions "$node_dir" "dir" || return 1
        kiq_sec_assert_safe_path "$crt" "$secrets_dir" || return 1
        kiq_sec_assert_safe_path "$key" "$secrets_dir" || return 1
        kiq_sec_assert_safe_path "$ks" "$secrets_dir" || return 1
        kiq_sec_assert_safe_path "$ts" "$secrets_dir" || return 1
        kiq_sec_assert_permissions "$crt" "file" || return 1
        kiq_sec_assert_permissions "$key" "file" || return 1
        kiq_sec_assert_permissions "$ks" "file" || return 1
        kiq_sec_assert_permissions "$ts" "file" || return 1
        kiq_sec_assert_permissions "$ks_creds" "file" || return 1
        kiq_sec_assert_permissions "$key_creds" "file" || return 1
        kiq_sec_assert_permissions "$ts_creds" "file" || return 1

        # 1. Valid X.509 certificate
        if ! openssl x509 -in "$crt" -noout >/dev/null 2>&1; then
            kiq_log_err "Invalid X.509 certificate for '${node}': ${crt}"
            return 1
        fi
        # 2. Expiration / minimum remaining validity check (EU16)
        if ! openssl x509 -in "$crt" -checkend "$min_valid_secs" -noout >/dev/null 2>&1; then
            kiq_log_err "Certificate expired or below minimum remaining lifetime (${KIQ_TLS_MIN_VALID_DAYS:-14}d) for '${node}': ${crt}"
            return 1
        fi
        # 3. Trust chain verification against environment CA (EU15)
        if ! openssl verify -CAfile "$ca_crt" "$crt" >/dev/null 2>&1; then
            kiq_log_err "Certificate trust chain verification failed for '${node}' against '${ca_crt}'"
            return 1
        fi
        # 4. Certificate / private key public-key match (EU18)
        local crt_pub key_pub crt_fp
        crt_pub="$(openssl x509 -in "$crt" -pubkey -noout 2>/dev/null || true)"
        key_pub="$(openssl pkey -in "$key" -pubout 2>/dev/null || true)"
        if [ -z "$crt_pub" ] || [ -z "$key_pub" ] || [ "$crt_pub" != "$key_pub" ]; then
            kiq_log_err "Certificate and private key mismatch for '${node}' (${crt} vs ${key})"
            return 1
        fi
        crt_fp="$(openssl x509 -in "$crt" -noout -fingerprint -sha256 2>/dev/null | awk -F= '{print $2}')"

        # 5. R02: Canonical RFC2253 DN principal mapping matches expected node identity
        local rfc2253_subj mapped_principal
        rfc2253_subj="$(openssl x509 -in "$crt" -noout -subject -nameopt RFC2253 2>/dev/null || true)"
        mapped_principal="$(kiq_sec_map_ssl_principal "$rfc2253_subj")"
        if [ "$mapped_principal" != "$node" ]; then
            kiq_log_err "Certificate subject DN '${rfc2253_subj}' maps to principal '${mapped_principal}', expected '${node}'"
            return 1
        fi

        # 6. R07: Exact SAN entry matching (NO substring matches like kafka-1 matching kafka-10!)
        local san_text
        san_text="$(openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null || true)"
        if ! python3 -c '
import ipaddress, sys
san_text, node, ext_host = sys.argv[1:4]
parsed = set()
for line in san_text.splitlines():
    stripped = line.strip()
    if not stripped or stripped.startswith("X509v3 Subject Alternative Name"):
        continue
    for token in stripped.split(","):
        tok = token.strip()
        if tok.startswith("DNS:"):
            parsed.add(("DNS", tok[4:].strip().lower()))
        elif tok.startswith("IP Address:"):
            raw_ip = tok[len("IP Address:"):].strip()
            try:
                parsed.add(("IP", str(ipaddress.ip_address(raw_ip))))
            except ValueError:
                parsed.add(("IP", raw_ip))
        elif tok.startswith("IP:"):
            raw_ip = tok[3:].strip()
            try:
                parsed.add(("IP", str(ipaddress.ip_address(raw_ip))))
            except ValueError:
                parsed.add(("IP", raw_ip))

required = [("DNS", node.lower())]
if ext_host:
    try:
        required.append(("IP", str(ipaddress.ip_address(ext_host))))
    except ValueError:
        required.append(("DNS", ext_host.lower()))

for kind, val in required:
    if (kind, val) not in parsed:
        print(f"Exact certificate SAN mismatch for {node}: missing required ({kind}:{val}) in parsed SAN set {sorted(parsed)}", file=sys.stderr)
        sys.exit(1)
' "$san_text" "$node" "$ext_host"; then
            return 1
        fi

        # 7. R07: Validate actual PKCS12 keystore password, leaf cert fingerprint & key match
        local ks_cert_pem="" ks_fp="" ks_key_pem="" ks_key_pub=""
        if ! ks_cert_pem="$(openssl pkcs12 -in "$ks" -passin "file:${ks_creds}" -nokeys -clcerts 2>/dev/null)" || [ -z "$ks_cert_pem" ]; then
            kiq_log_err "Failed to open PKCS12 keystore '${ks}' with credentials '${ks_creds}'"
            return 1
        fi
        ks_fp="$(printf "%s\n" "$ks_cert_pem" | openssl x509 -noout -fingerprint -sha256 2>/dev/null | awk -F= '{print $2}')"
        if [ -z "$ks_fp" ] || [ "$ks_fp" != "$crt_fp" ]; then
            kiq_log_err "PKCS12 keystore '${ks}' certificate fingerprint (${ks_fp:-empty}) does not match '${crt}' (${crt_fp})"
            return 1
        fi
        if ! ks_key_pem="$(openssl pkcs12 -in "$ks" -passin "file:${key_creds}" -nocerts -nodes 2>/dev/null)" || [ -z "$ks_key_pem" ]; then
            kiq_log_err "Failed to extract private key from PKCS12 keystore '${ks}' using '${key_creds}'"
            return 1
        fi
        ks_key_pub="$(printf "%s\n" "$ks_key_pem" | openssl pkey -pubout 2>/dev/null || true)"
        if [ -z "$ks_key_pub" ] || [ "$ks_key_pub" != "$crt_pub" ]; then
            kiq_log_err "PKCS12 keystore '${ks}' private key does not match leaf certificate '${crt}'"
            return 1
        fi

        # 8. R07 + R15: Validate complete PKCS12 truststore anchor inventory (exact CA only, zero unexpected CAs)
        kiq_sec_validate_truststore_anchors "$ts" "$ts_creds" "$ca_fp" || return 1
    done

    # 9. Verify required server & client secret files + shared & EVERY per-principal client truststore (R07, R15, F03)
    kiq_sec_assert_safe_path "${secrets_dir}/credentials/principals.secret.json" "$secrets_dir" || return 1
    kiq_sec_assert_permissions "${secrets_dir}/credentials/principals.secret.json" "file" || return 1
    kiq_sec_assert_safe_path "${secrets_dir}/credentials/store.pass" "$secrets_dir" || return 1
    kiq_sec_assert_permissions "${secrets_dir}/credentials/store.pass" "file" || return 1
    kiq_sec_assert_safe_path "${secrets_dir}/clients/truststore.p12" "$secrets_dir" || return 1
    kiq_sec_assert_permissions "${secrets_dir}/clients/truststore.p12" "file" || return 1
    kiq_sec_validate_truststore_anchors "${secrets_dir}/clients/truststore.p12" "${secrets_dir}/credentials/store.pass" "$ca_fp" || return 1

    # F03: Validate EVERY issued per-principal client directory, properties, and complete
    # PKCS12 truststore anchor inventory (single Python invocation for low latency without
    # weakening any path, symlink, permission, or cryptographic check).
    local by_princ_root="${secrets_dir}/clients/by-principal"
    kiq_sec_assert_safe_path "$by_princ_root" "$secrets_dir" || return 1
    kiq_sec_assert_permissions "$by_princ_root" "dir" || return 1
    python3 -c '
import json, os, re, stat, subprocess, sys

secrets_dir, creds_path, by_root, pass_file, expected_fp, extra_raw = sys.argv[1:7]
try:
    with open(creds_path) as f:
        d = json.load(f)
except Exception as exc:
    print(f"Malformed principals.secret.json ({creds_path}): {exc}", file=sys.stderr)
    sys.exit(1)
pmap = d.get("principals")
if not isinstance(pmap, dict) or not pmap:
    print(f"principals.secret.json missing principals map ({creds_path})", file=sys.stderr)
    sys.exit(1)

names = set(pmap.keys())
if os.path.isdir(by_root):
    for entry in os.listdir(by_root):
        names.add(entry)

real_root = os.path.realpath(secrets_dir)
allowed = {expected_fp.strip()}
for tok in extra_raw.replace(",", " ").split():
    if tok.strip():
        allowed.add(tok.strip())

def check_safe_and_perms(target, kind):
    if not target or ".." in target.split(os.sep):
        print(f"Unsafe path traversal rejected: {target}", file=sys.stderr)
        sys.exit(1)
    if not os.path.exists(target) or os.path.islink(target):
        print(f"Required per-principal secret {kind} missing or symlinked: {target}", file=sys.stderr)
        sys.exit(1)
    real_t = os.path.realpath(target)
    if real_t != real_root and not real_t.startswith(real_root + os.sep):
        print(f"Path escape outside secrets root rejected: {target}", file=sys.stderr)
        sys.exit(1)
    rel = os.path.relpath(target, secrets_dir)
    cur = secrets_dir
    for comp in rel.split(os.sep):
        if comp in ("", "."):
            continue
        cur = os.path.join(cur, comp)
        if os.path.islink(cur):
            print(f"Symlink component rejected in secret path: {cur}", file=sys.stderr)
            sys.exit(1)
    st = os.lstat(target)
    mode = stat.S_IMODE(st.st_mode)
    if kind == "dir" and not stat.S_ISDIR(st.st_mode):
        print(f"Expected directory for per-principal secret path: {target}", file=sys.stderr)
        sys.exit(1)
    if kind == "file" and (not stat.S_ISREG(st.st_mode) or st.st_size == 0):
        print(f"Expected non-empty regular file for per-principal secret: {target}", file=sys.stderr)
        sys.exit(1)
    if (mode & 0o027) != 0:
        print(f"Unsafe permissions {oct(mode)} on per-principal secret {kind} {target}", file=sys.stderr)
        sys.exit(1)

for p_name in sorted(names):
    p_dir = os.path.join(by_root, p_name)
    p_ts = os.path.join(p_dir, "truststore.p12")
    p_cprops = os.path.join(p_dir, "client.properties")
    p_hprops = os.path.join(p_dir, f"{p_name}.properties")
    check_safe_and_perms(p_dir, "dir")
    check_safe_and_perms(p_ts, "file")
    check_safe_and_perms(p_cprops, "file")
    check_safe_and_perms(p_hprops, "file")

    p12 = subprocess.run(
        ["openssl", "pkcs12", "-in", p_ts, "-passin", f"file:{pass_file}", "-nokeys"],
        text=True, capture_output=True, check=False,
    )
    if p12.returncode != 0 or not p12.stdout.strip():
        print(f"Failed to open per-principal PKCS12 truststore {p_ts}", file=sys.stderr)
        sys.exit(1)
    blocks = re.findall(
        r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----",
        p12.stdout, flags=re.DOTALL,
    )
    if not blocks:
        print(f"Per-principal PKCS12 truststore {p_ts} contains zero certificates", file=sys.stderr)
        sys.exit(1)
    found_fps = set()
    for blk in blocks:
        xp = subprocess.run(
            ["openssl", "x509", "-noout", "-fingerprint", "-sha256"],
            input=blk + "\n", text=True, capture_output=True, check=False,
        )
        if xp.returncode != 0 or "=" not in xp.stdout:
            print(f"Per-principal PKCS12 truststore {p_ts} contains an unreadable certificate entry", file=sys.stderr)
            sys.exit(1)
        found_fps.add(xp.stdout.strip().split("=", 1)[1].strip())
    if expected_fp.strip() not in found_fps:
        print(f"Per-principal PKCS12 truststore {p_ts} missing expected CA fingerprint ({expected_fp})", file=sys.stderr)
        sys.exit(1)
    unexpected = sorted(found_fps - allowed)
    if unexpected:
        print(f"Per-principal PKCS12 truststore {p_ts} contains {len(unexpected)} unexpected unauthorized trust anchor(s): {unexpected}", file=sys.stderr)
        sys.exit(1)
' "$secrets_dir" "${secrets_dir}/credentials/principals.secret.json" "$by_princ_root" \
  "${secrets_dir}/credentials/store.pass" "$ca_fp" "${KIQ_EXTRA_TRUSTED_CA_FINGERPRINTS:-}" || return 1

    local ctrl brk
    for ctrl in kafka-controller-1 kafka-controller-2 kafka-controller-3; do
        kiq_sec_assert_safe_path "${secrets_dir}/nodes/${ctrl}/controller-admin.properties" "$secrets_dir" || return 1
        kiq_sec_assert_permissions "${secrets_dir}/nodes/${ctrl}/controller-admin.properties" "file" || return 1
        kiq_sec_assert_safe_path "${secrets_dir}/nodes/${ctrl}/bootstrap-scram.args" "$secrets_dir" || return 1
        kiq_sec_assert_permissions "${secrets_dir}/nodes/${ctrl}/bootstrap-scram.args" "file" || return 1
    done
    for brk in kafka-1 kafka-2 kafka-3; do
        kiq_sec_assert_safe_path "${secrets_dir}/nodes/${brk}/broker_jaas.conf" "$secrets_dir" || return 1
        kiq_sec_assert_permissions "${secrets_dir}/nodes/${brk}/broker_jaas.conf" "file" || return 1
        kiq_sec_assert_safe_path "${secrets_dir}/nodes/${brk}/broker-admin.properties" "$secrets_dir" || return 1
        kiq_sec_assert_permissions "${secrets_dir}/nodes/${brk}/broker-admin.properties" "file" || return 1
        kiq_sec_assert_safe_path "${secrets_dir}/nodes/${brk}/readiness-client.properties" "$secrets_dir" || return 1
        kiq_sec_assert_permissions "${secrets_dir}/nodes/${brk}/readiness-client.properties" "file" || return 1
        kiq_sec_assert_safe_path "${secrets_dir}/nodes/${brk}/bootstrap-scram.args" "$secrets_dir" || return 1
        kiq_sec_assert_permissions "${secrets_dir}/nodes/${brk}/bootstrap-scram.args" "file" || return 1
    done

    return 0
}

# R07: Verify environment secrets directory ownership BEFORE destructive purge.
# Rejects symlinked/path-escaped directories or foreign tls-metadata.json binding.
kiq_sec_verify_secrets_ownership_for_purge() {
    local daemon_id="$1"
    local project="$2"
    local env_sec_dir
    env_sec_dir="$(kiq_sec_env_secrets_dir "$daemon_id" "$project")"

    if [ ! -e "$env_sec_dir" ] && [ ! -L "$env_sec_dir" ]; then
        return 0
    fi
    kiq_sec_assert_safe_path "$env_sec_dir" "$(kiq_sec_secrets_root)" || return 1
    if [ ! -d "$env_sec_dir" ]; then
        kiq_log_err "Environment secrets path is not a directory: '${env_sec_dir}'"
        return 1
    fi

    local meta_file="${env_sec_dir}/tls-metadata.json"
    if [ -e "$meta_file" ] || [ -L "$meta_file" ]; then
        kiq_sec_assert_safe_path "$meta_file" "$env_sec_dir" || return 1
        python3 -c '
import json, sys
path, exp_daemon, exp_proj = sys.argv[1:4]
try:
    with open(path) as f:
        d = json.load(f)
except Exception as exc:
    print(f"Malformed secrets metadata before purge ({path}): {exc}", file=sys.stderr)
    sys.exit(1)
if not isinstance(d, dict) or d.get("schema_version") != 1:
    print(f"Unsupported secrets metadata schema before purge ({path})", file=sys.stderr)
    sys.exit(1)
if d.get("docker_daemon_id") != exp_daemon or d.get("compose_project") != exp_proj:
    found_d = d.get("docker_daemon_id")
    found_p = d.get("compose_project")
    print(f"Foreign secret ownership rejected before purge: bound to ({found_d}, {found_p}), target ({exp_daemon}, {exp_proj})", file=sys.stderr)
    sys.exit(1)
' "$meta_file" "$daemon_id" "$project" || return 1
    elif [ -d "${env_sec_dir}/ca" ] || [ -d "${env_sec_dir}/nodes" ]; then
        kiq_log_err "Environment secrets directory '${env_sec_dir}' contains TLS material without verifiable tls-metadata.json ownership record (fail-closed)"
        return 1
    fi
    return 0
}

# R07: Fail-closed removal of verified environment secrets directory during purge.
# Propagates removal failure (never silently warns and returns 0!).
kiq_sec_remove_env_secrets_dir() {
    local daemon_id="$1"
    local project="$2"
    local env_sec_dir
    env_sec_dir="$(kiq_sec_env_secrets_dir "$daemon_id" "$project")"

    if [ ! -e "$env_sec_dir" ] && [ ! -L "$env_sec_dir" ]; then
        return 0
    fi
    kiq_sec_verify_secrets_ownership_for_purge "$daemon_id" "$project" || return 1

    if ! rm -rf "$env_sec_dir" 2>/dev/null || [ -e "$env_sec_dir" ] || [ -L "$env_sec_dir" ]; then
        kiq_log_err "Failed to remove environment secrets directory '${env_sec_dir}' (residual secrets remain)"
        return 1
    fi
    return 0
}
