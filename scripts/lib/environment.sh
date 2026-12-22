#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Environment Identity & Manifest Management
# (WP03.1, WP03.2 + FIX01 R03)
#
# Persists authoritative non-secret environment identity outside Git under:
#   ${KIQ_STATE_DIR:-$HOME/.kiq}/environments/<daemon_id>/<project>.json
#
# Guarantees:
#   - ZERO secrets ever persisted in environment manifests.
#   - Immutable fields once created: environment_id, environment_name,
#     runtime_mode, compose_project, docker_daemon_id, repo_root, security_mode,
#     fault_policy, network_name, volume_keys, subnet, cluster_id (once set).
#   - Explicitly controlled mutable fields: state (initializing -> initialized
#     only), updated_at_utc, and published_ports ONLY via the explicitly
#     validated kiq_env_update_ports_manifest procedure (never silent drift).
#   - Rejects initialized KRaft manifests with empty or malformed Cluster IDs.
#   - Compares complete expected published-port inventory (external + auxiliary
#     when applicable) against persisted manifest inventory before mutation.
#   - Rejects relabeling an existing environment (e.g., integration -> resilience-lab)
#     via shell overrides.
#   - Rejects silently downgrading an established sasl_ssl environment to plaintext
#     or accessing a secure environment via insecure lifecycle operations.
#   - Rejects silent adoption of pre-existing unnamed/unmanaged Docker projects
#     (containers, volumes, networks, or KRaft identity records) into a new
#     environment manifest.
#   - Compares environment manifest Cluster ID against authoritative persisted
#     KRaft identity records BEFORE any startup mutation.
#   - Validates manifest resource inventories (network_name, volume_keys, subnet,
#     published_ports) and valid state transitions (initializing -> initialized).
#   - Fails closed on malformed, unreadable, or symlinked sibling manifests during
#     cross-environment subnet/port collision detection.
#   - Preserves safe compatibility for legacy deployments lacking an environment
#     manifest (never silently adopts or reassigns legacy ownership).
# ==============================================================================

if [ -n "${_KIQ_ENVIRONMENT_SH_LOADED:-}" ]; then
    return 0 2>/dev/null || exit 0
fi
_KIQ_ENVIRONMENT_SH_LOADED=1

kiq_env_manifest_dir() {
    local daemon_id="$1"
    local base="${KIQ_STATE_DIR:-${HOME}/.kiq}"
    printf "%s/environments/%s\n" "$base" "$daemon_id"
}

kiq_env_manifest_file() {
    local daemon_id="$1"
    local project="$2"
    printf "%s/%s.json\n" "$(kiq_env_manifest_dir "$daemon_id")" "$project"
}

# Helper: compute the exact effective expected published port list for current config (R13)
kiq_env_expected_published_ports() {
    local ports="${EXTERNAL_KAFKA_1_PORT} ${EXTERNAL_KAFKA_2_PORT} ${EXTERNAL_KAFKA_3_PORT}"
    if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "plaintext" ]; then
        ports="${ports} ${KAFKA_1_JMX_HOST_PORT} ${KAFKA_2_JMX_HOST_PORT} ${KAFKA_3_JMX_HOST_PORT} ${KAFKA_UI_HOST_PORT} ${JMX_EXPORTER_HOST_PORT}"
    fi
    printf "%s\n" "$ports"
}

# Validate an existing environment manifest against active runtime configuration.
# Rejects: malformed JSON, unreadable/non-regular/symlinked file, invalid state,
# foreign daemon_id, foreign project, foreign repo_root, foreign runtime_mode,
# environment_name relabeling, security_mode downgrade/mismatch, fault_policy
# mismatch, resource inventory mismatch (network_name, volume_keys, subnet,
# complete published_ports), or missing/malformed/mismatched Cluster ID (R03, R13).
kiq_env_validate_manifest() {
    local manifest_file="$1"
    local daemon_id="$2"
    local expected_cluster_id="${3:-}"
    local ignore_port_drift="${4:-false}"

    if [ ! -e "$manifest_file" ] && [ ! -L "$manifest_file" ]; then
        kiq_log_err "Environment manifest missing: ${manifest_file}"
        return 1
    fi
    if [ -L "$manifest_file" ] || [ ! -f "$manifest_file" ] || [ ! -r "$manifest_file" ]; then
        kiq_log_err "Environment manifest is unreadable, symlinked, or not a regular file: ${manifest_file}"
        return 1
    fi

    local env_label="${ENVIRONMENT:-default}"
    local exp_net="" exp_ports=""
    exp_net="$(kiq_project_network_name)"
    exp_ports="$(kiq_env_expected_published_ports)"
    python3 -c '
import json, re, sys

(
    path, exp_daemon, exp_proj, exp_root, exp_rt,
    exp_env, exp_sec, exp_fp, exp_cid, exp_net, exp_vol_keys_s,
    exp_subnet, exp_ports_s, ignore_ports
) = sys.argv[1:15]

try:
    with open(path) as f:
        d = json.load(f)
except Exception as exc:
    print(f"invalid environment manifest JSON ({path}): {exc}", file=sys.stderr)
    sys.exit(1)

if not isinstance(d, dict) or d.get("schema_version") != 1:
    print(f"unsupported or malformed environment manifest schema ({path})", file=sys.stderr)
    sys.exit(1)

for req in ("environment_id", "environment_name", "runtime_mode", "compose_project",
            "docker_daemon_id", "repo_root", "security_mode", "fault_policy", "state"):
    if not isinstance(d.get(req), str) or not d.get(req).strip():
        print(f"environment manifest missing required field {req!r} ({path})", file=sys.stderr)
        sys.exit(1)

state = d["state"]
if state not in ("initializing", "initialized"):
    print(f"invalid environment manifest state {state!r} ({path})", file=sys.stderr)
    sys.exit(1)

found_did = d["docker_daemon_id"]
if found_did != exp_daemon:
    print(f"foreign daemon identity in environment manifest: expected {exp_daemon}, found {found_did}", file=sys.stderr)
    sys.exit(1)
found_proj = d["compose_project"]
if found_proj != exp_proj:
    print(f"project mismatch in environment manifest: expected {exp_proj}, found {found_proj}", file=sys.stderr)
    sys.exit(1)
found_root = d["repo_root"]
if found_root != exp_root:
    print(f"repository checkout mismatch in environment manifest: expected {exp_root}, found {found_root}", file=sys.stderr)
    sys.exit(1)
found_rt = d["runtime_mode"]
if found_rt != exp_rt:
    print(f"Cross-mode environment conflict: manifest runtime_mode={found_rt} != requested {exp_rt}", file=sys.stderr)
    sys.exit(1)

rec_env = d["environment_name"]
if exp_env and exp_env != "default" and rec_env != exp_env:
    print(f"Environment relabeling rejected: existing environment is {rec_env!r}, cannot relabel as {exp_env!r}", file=sys.stderr)
    sys.exit(1)

rec_sec = d["security_mode"]
if rec_sec == "sasl_ssl" and exp_sec != "sasl_ssl":
    print(f"Security downgrade rejected: existing environment requires security_mode={rec_sec!r}, refused {exp_sec!r}", file=sys.stderr)
    sys.exit(1)
if exp_sec and rec_sec != exp_sec:
    print(f"Security mode mismatch: existing environment uses {rec_sec!r}, requested {exp_sec!r}", file=sys.stderr)
    sys.exit(1)

rec_fp = d["fault_policy"]
if exp_env and exp_env != "default" and exp_fp and rec_fp != exp_fp:
    print(f"Fault policy mismatch/relabeling rejected: manifest has {rec_fp!r}, requested {exp_fp!r}", file=sys.stderr)
    sys.exit(1)

# R03 + R13: Validate complete resource inventories (network_name, volume_keys, published_ports, subnet)
rec_net = d.get("network_name")
if not isinstance(rec_net, str) or rec_net != exp_net:
    print(f"Network ownership mismatch in environment manifest: expected {exp_net!r}, found {rec_net!r}", file=sys.stderr)
    sys.exit(1)

rec_vkeys = d.get("volume_keys")
exp_vkeys = sorted(exp_vol_keys_s.split())
if not isinstance(rec_vkeys, list) or sorted(str(v) for v in rec_vkeys) != exp_vkeys:
    print(f"Volume inventory mismatch in environment manifest: expected {exp_vkeys}, found {rec_vkeys}", file=sys.stderr)
    sys.exit(1)

rec_ports = d.get("published_ports")
if not isinstance(rec_ports, list) or not rec_ports or not all(isinstance(p, int) and 1 <= p <= 65535 for p in rec_ports):
    print(f"Invalid published_ports inventory in environment manifest: {rec_ports!r}", file=sys.stderr)
    sys.exit(1)
exp_ports_sorted = sorted(set(int(p) for p in exp_ports_s.split() if p.isdigit()))
if ignore_ports != "true" and sorted(set(rec_ports)) != exp_ports_sorted:
    print(f"Published port inventory drift rejected: manifest has {sorted(set(rec_ports))}, active config resolves {exp_ports_sorted}", file=sys.stderr)
    sys.exit(1)

rec_subnet = d.get("subnet")
if not isinstance(rec_subnet, str) or not rec_subnet.strip():
    print(f"Missing subnet in environment manifest ({path})", file=sys.stderr)
    sys.exit(1)
if exp_subnet and rec_subnet != exp_subnet:
    print(f"Subnet mismatch in environment manifest: manifest has {rec_subnet!r}, requested {exp_subnet!r}", file=sys.stderr)
    sys.exit(1)

# R13: Validate Cluster ID format and non-empty presence for initialized KRaft manifests
cid_re = re.compile(r"^[A-Za-z0-9_-]{22}$")
banned_cid = "MkU3OEVBNTcwNTJENDM2Qk"
rec_cid = (d.get("cluster_id") or "").strip()
if found_rt == "kraft":
    if state == "initialized":
        if not rec_cid:
            print(f"Initialized KRaft environment manifest missing required cluster_id ({path})", file=sys.stderr)
            sys.exit(1)
    if rec_cid:
        if not cid_re.match(rec_cid) or rec_cid == banned_cid:
            print(f"Malformed KRaft cluster_id in environment manifest: {rec_cid!r} ({path})", file=sys.stderr)
            sys.exit(1)
if exp_cid:
    if found_rt == "kraft" and (not cid_re.match(exp_cid) or exp_cid == banned_cid):
        print(f"Malformed expected/observed KRaft cluster_id: {exp_cid!r}", file=sys.stderr)
        sys.exit(1)
    if state == "initialized" and not rec_cid:
        print(f"Initialized environment manifest lacks cluster_id to compare against {exp_cid!r}", file=sys.stderr)
        sys.exit(1)
    if rec_cid and rec_cid != exp_cid:
        print(f"Foreign Cluster ID rejected: manifest expects {rec_cid!r}, observed/requested {exp_cid!r}", file=sys.stderr)
        sys.exit(1)
' "$manifest_file" "$daemon_id" "$COMPOSE_PROJECT_NAME" "$KIQ_REPO_ROOT" "$KAFKA_RUNTIME" \
  "$env_label" "$KAFKA_SECURITY_MODE" "$ENVIRONMENT_FAULT_POLICY" "$expected_cluster_id" \
  "$exp_net" "$KIQ_EXPECTED_VOLUME_KEYS" "${SUBNET:-}" "$exp_ports" "$ignore_port_drift"
}

# Check for cross-environment subnet or published port collisions across ALL sibling
# environment manifests on the same Docker daemon (EU09, EU11, EU12, R03).
# Fails closed if ANY sibling manifest is symlinked, unreadable, or malformed!
kiq_env_check_cross_env_collisions() {
    local daemon_id="$1"
    local current_project="$2"
    local env_dir
    env_dir="$(kiq_env_manifest_dir "$daemon_id")"
    if [ ! -d "$env_dir" ]; then
        return 0
    fi

    local my_ports="${EXTERNAL_KAFKA_1_PORT} ${EXTERNAL_KAFKA_2_PORT} ${EXTERNAL_KAFKA_3_PORT}"
    if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "plaintext" ]; then
        my_ports="${my_ports} ${KAFKA_1_JMX_HOST_PORT} ${KAFKA_2_JMX_HOST_PORT} ${KAFKA_3_JMX_HOST_PORT} ${KAFKA_UI_HOST_PORT} ${JMX_EXPORTER_HOST_PORT}"
    fi

    python3 -c '
import glob, ipaddress, json, os, sys

env_dir, cur_proj, cur_subnet, cur_ports_str = sys.argv[1:5]
try:
    cur_net = ipaddress.ip_network(cur_subnet, strict=False)
except ValueError as exc:
    print(f"Invalid active SUBNET {cur_subnet!r}: {exc}", file=sys.stderr)
    sys.exit(1)
cur_ports = set(int(p) for p in cur_ports_str.split() if p.isdigit())

for path in sorted(glob.glob(os.path.join(env_dir, "*.json"))):
    if os.path.islink(path) or not os.path.isfile(path):
        print(f"Malformed or symlinked sibling environment manifest rejected (fail-closed): {path}", file=sys.stderr)
        sys.exit(1)
    try:
        with open(path) as f:
            d = json.load(f)
    except Exception as exc:
        print(f"Malformed or unreadable sibling environment manifest rejected (fail-closed): {path}: {exc}", file=sys.stderr)
        sys.exit(1)
    if not isinstance(d, dict) or d.get("schema_version") != 1:
        print(f"Malformed sibling environment manifest schema rejected (fail-closed): {path}", file=sys.stderr)
        sys.exit(1)
    other_proj = d.get("compose_project")
    if not isinstance(other_proj, str) or not other_proj.strip():
        print(f"Sibling environment manifest missing compose_project (fail-closed): {path}", file=sys.stderr)
        sys.exit(1)
    if other_proj == cur_proj:
        continue
    other_subnet = d.get("subnet")
    if not isinstance(other_subnet, str) or not other_subnet.strip():
        print(f"Sibling environment manifest {other_proj!r} missing subnet (fail-closed): {path}", file=sys.stderr)
        sys.exit(1)
    try:
        other_net = ipaddress.ip_network(other_subnet, strict=False)
    except ValueError as exc:
        print(f"Sibling environment manifest {other_proj!r} has invalid subnet {other_subnet!r} (fail-closed): {exc}", file=sys.stderr)
        sys.exit(1)
    if cur_net.overlaps(other_net):
        print(f"Cross-environment subnet overlap: {cur_proj} ({cur_subnet}) overlaps {other_proj} ({other_subnet})", file=sys.stderr)
        sys.exit(1)
    raw_other_ports = d.get("published_ports")
    if not isinstance(raw_other_ports, list):
        print(f"Sibling environment manifest {other_proj!r} has invalid published_ports (fail-closed): {path}", file=sys.stderr)
        sys.exit(1)
    other_ports = set()
    for p in raw_other_ports:
        if isinstance(p, int) and 1 <= p <= 65535:
            other_ports.add(p)
        else:
            print(f"Sibling environment manifest {other_proj!r} has malformed port {p!r} (fail-closed): {path}", file=sys.stderr)
            sys.exit(1)
    overlap = sorted(cur_ports.intersection(other_ports))
    if overlap:
        print(f"Cross-environment published port conflict: {cur_proj} collides with {other_proj} on port(s) {overlap}", file=sys.stderr)
        sys.exit(1)
' "$env_dir" "$current_project" "$SUBNET" "$my_ports"
}

# R03: Reject silent adoption of an existing unnamed Docker project into a new
# environment manifest. Queries containers, volumes, network, and KRaft persisted
# identity record fail-closed BEFORE creating a new environment manifest.
kiq_env_reject_unmanaged_adoption() {
    local daemon_id="$1"
    local project="$COMPOSE_PROJECT_NAME"
    local net_name
    net_name="$(kiq_project_network_name)"

    # 1. Existing KRaft persisted identity record without an environment manifest
    if type kiq_kraft_identity_file >/dev/null 2>&1; then
        local kraft_id_file
        kraft_id_file="$(kiq_kraft_identity_file "$daemon_id" "$project")"
        if [ -e "$kraft_id_file" ] || [ -L "$kraft_id_file" ]; then
            kiq_log_err "Silent adoption rejected (fail-closed): existing KRaft identity record '${kraft_id_file}' found for project '${project}' without an environment manifest"
            return 1
        fi
    fi

    # 2. Existing containers for this project
    local c_rows=""
    if ! c_rows="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps -a \
        --filter "label=com.docker.compose.project=${project}" \
        --format '{{.ID}}' 2>&1)"; then
        kiq_log_err "Silent adoption check aborted (fail-closed): unable to enumerate containers for project '${project}': ${c_rows}"
        return 1
    fi
    if [ -n "$c_rows" ]; then
        kiq_log_err "Silent adoption rejected (fail-closed): existing container(s) found for project '${project}' without an environment manifest"
        return 1
    fi

    # 3. Existing volumes for this project
    local v_rows=""
    if ! v_rows="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls \
        --filter "label=com.docker.compose.project=${project}" \
        --format '{{.Name}}' 2>&1)"; then
        kiq_log_err "Silent adoption check aborted (fail-closed): unable to enumerate volumes for project '${project}': ${v_rows}"
        return 1
    fi
    if [ -n "$v_rows" ]; then
        kiq_log_err "Silent adoption rejected (fail-closed): existing volume(s) found for project '${project}' without an environment manifest"
        return 1
    fi

    # 4. Existing project network
    local n_rows=""
    if ! n_rows="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" network ls \
        --filter "name=^${net_name}$" \
        --format '{{.Name}}' 2>&1)"; then
        kiq_log_err "Silent adoption check aborted (fail-closed): unable to enumerate network '${net_name}': ${n_rows}"
        return 1
    fi
    if printf "%s\n" "$n_rows" | grep -qx "$net_name"; then
        kiq_log_err "Silent adoption rejected (fail-closed): existing network '${net_name}' found for project '${project}' without an environment manifest"
        return 1
    fi

    return 0
}

# R03: Cross-check environment manifest Cluster ID against authoritative persisted
# KRaft identity record BEFORE any startup or security mutation.
kiq_env_verify_kraft_identity_consistency() {
    local daemon_id="$1"
    local require_if_initialized="${2:-false}"
    local manifest_file
    manifest_file="$(kiq_env_manifest_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    if [ ! -f "$manifest_file" ]; then
        return 0
    fi
    if ! type kiq_kraft_identity_file >/dev/null 2>&1; then
        return 0
    fi
    local kraft_id_file
    kraft_id_file="$(kiq_kraft_identity_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    if [ ! -e "$kraft_id_file" ] && [ ! -L "$kraft_id_file" ]; then
        if [ "$require_if_initialized" != "true" ]; then
            return 0
        fi
        # If manifest claims initialized with a cluster_id during full lifecycle startup, KRaft identity cannot be missing
        python3 -c '
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
cid = d.get("cluster_id")
if d.get("runtime_mode") == "kraft" and d.get("state") == "initialized" and cid:
    print(f"KRaft identity consistency failed: manifest is initialized (cluster_id={cid}) but KRaft identity record is missing ({sys.argv[2]})", file=sys.stderr)
    sys.exit(1)
' "$manifest_file" "$kraft_id_file"
        return $?
    fi
    if [ -L "$kraft_id_file" ] || [ ! -f "$kraft_id_file" ] || [ ! -r "$kraft_id_file" ]; then
        kiq_log_err "KRaft identity record is unreadable or symlinked: ${kraft_id_file}"
        return 1
    fi
    python3 -c '
import json, sys
m_path, k_path, exp_daemon, exp_proj, exp_root = sys.argv[1:6]
try:
    with open(m_path) as f:
        m = json.load(f)
    with open(k_path) as f:
        k = json.load(f)
except Exception as exc:
    print(f"Failed to read manifest/KRaft identity for consistency check: {exc}", file=sys.stderr)
    sys.exit(1)

if not isinstance(k, dict) or k.get("runtime_mode") != "kraft":
    print(f"Invalid KRaft identity record ({k_path})", file=sys.stderr)
    sys.exit(1)
if k.get("docker_daemon_id") != exp_daemon or k.get("project") != exp_proj or k.get("repo_root") != exp_root:
    print(f"KRaft identity ownership mismatch against manifest ({k_path})", file=sys.stderr)
    sys.exit(1)
m_cid = (m.get("cluster_id") or "").strip()
k_cid = (k.get("cluster_id") or "").strip()
if m.get("state") == "initialized":
    if not m_cid or not k_cid:
        print(f"KRaft identity consistency failed: initialized environment requires non-empty cluster_id in both manifest ({m_cid!r}) and KRaft identity ({k_cid!r})", file=sys.stderr)
        sys.exit(1)
if m_cid and k_cid and m_cid != k_cid:
    print(f"Foreign Cluster ID rejected before startup: manifest cluster_id={m_cid!r} != KRaft identity cluster_id={k_cid!r}", file=sys.stderr)
    sys.exit(1)
' "$manifest_file" "$kraft_id_file" "$daemon_id" "$COMPOSE_PROJECT_NAME" "$KIQ_REPO_ROOT"
}

# Validate existing environment manifest if present (used by stop/restart/down/purge
# so an established secure environment can NEVER be accessed via insecure operations, R03).
kiq_env_enforce_existing_manifest_if_present() {
    local daemon_id="$1"
    local expected_cluster_id="${2:-}"
    local manifest_file
    manifest_file="$(kiq_env_manifest_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    if [ ! -e "$manifest_file" ] && [ ! -L "$manifest_file" ]; then
        return 0
    fi
    kiq_env_validate_manifest "$manifest_file" "$daemon_id" "$expected_cluster_id"
}

# Create or verify the persistent environment manifest (under active lifecycle lock).
# Legacy deployments without ENVIRONMENT set and without an existing manifest keep
# their backward-compatible path (no silent adoption).
kiq_env_prepare_manifest() {
    local daemon_id="$1"
    local expected_cluster_id="${2:-}"
    local check_adoption="${3:-false}"
    local manifest_file
    manifest_file="$(kiq_env_manifest_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    KIQ_ENV_MANIFEST_FILE="$manifest_file"
    export KIQ_ENV_MANIFEST_FILE

    # If a manifest already exists for this (daemon, project), ALWAYS validate it
    # AND revalidate cross-environment collisions + KRaft identity consistency!
    if [ -e "$manifest_file" ] || [ -L "$manifest_file" ]; then
        kiq_env_validate_manifest "$manifest_file" "$daemon_id" "$expected_cluster_id" || return 1
        kiq_env_check_cross_env_collisions "$daemon_id" "$COMPOSE_PROJECT_NAME" || return 1
        kiq_env_verify_kraft_identity_consistency "$daemon_id" "$check_adoption" || return 1
        return 0
    fi

    # Legacy compatibility: if no named ENVIRONMENT and plaintext mode, do not force manifest creation
    if [ -z "${ENVIRONMENT:-}" ] && [ "${KAFKA_SECURITY_MODE:-plaintext}" = "plaintext" ]; then
        return 0
    fi

    # R03: Reject silent adoption of pre-existing unnamed Docker resources when creating a new manifest
    if [ "$check_adoption" = "true" ]; then
        kiq_env_reject_unmanaged_adoption "$daemon_id" || return 1
    fi

    # Verify no cross-environment subnet/port conflict with sibling environments on same daemon
    kiq_env_check_cross_env_collisions "$daemon_id" "$COMPOSE_PROJECT_NAME" || return 1

    local env_dir
    env_dir="$(kiq_env_manifest_dir "$daemon_id")"
    if ! mkdir -p -m 0700 "$env_dir" 2>/dev/null; then
        kiq_log_err "Failed to create environment manifest directory '${env_dir}'"
        return 1
    fi

    local env_name="${ENVIRONMENT:-custom}"
    local pub_ports="${EXTERNAL_KAFKA_1_PORT} ${EXTERNAL_KAFKA_2_PORT} ${EXTERNAL_KAFKA_3_PORT}"
    if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "plaintext" ]; then
        pub_ports="${pub_ports} ${KAFKA_1_JMX_HOST_PORT} ${KAFKA_2_JMX_HOST_PORT} ${KAFKA_3_JMX_HOST_PORT} ${KAFKA_UI_HOST_PORT} ${JMX_EXPORTER_HOST_PORT}"
    fi

    python3 -c '
import json, os, secrets, sys, time

(
    path, daemon_id, proj, repo_root, rt_mode, env_name,
    sec_mode, fault_policy, subnet, net_name, vol_keys_s, pub_ports_s, cid
) = sys.argv[1:14]

now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
record = {
    "schema_version": 1,
    "environment_id": f"env-{secrets.token_hex(8)}",
    "environment_name": env_name,
    "runtime_mode": rt_mode,
    "compose_project": proj,
    "docker_daemon_id": daemon_id,
    "repo_root": repo_root,
    "cluster_id": cid,
    "security_mode": sec_mode,
    "fault_policy": fault_policy,
    "subnet": subnet,
    "network_name": net_name,
    "published_ports": sorted(set(int(p) for p in pub_ports_s.split() if p.isdigit())),
    "volume_keys": vol_keys_s.split(),
    "state": "initializing",
    "created_at_utc": now,
    "updated_at_utc": now,
}

tmp_path = f"{path}.tmp.{os.getpid()}"
fd = os.open(tmp_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
try:
    with os.fdopen(fd, "w") as f:
        json.dump(record, f, indent=2)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp_path, path)
except OSError as exc:
    try:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
    except OSError:
        pass
    print(f"Failed to write environment manifest {path}: {exc}", file=sys.stderr)
    sys.exit(1)
' "$manifest_file" "$daemon_id" "$COMPOSE_PROJECT_NAME" "$KIQ_REPO_ROOT" "$KAFKA_RUNTIME" \
  "$env_name" "$KAFKA_SECURITY_MODE" "$ENVIRONMENT_FAULT_POLICY" "$SUBNET" \
  "$(kiq_project_network_name)" "$KIQ_EXPECTED_VOLUME_KEYS" "$pub_ports" "$expected_cluster_id"
}

# Update environment manifest with verified Cluster ID and initialized state
# Validates allowed state transitions (initializing -> initializing|initialized, initialized -> initialized).
kiq_env_finalize_manifest() {
    local daemon_id="$1"
    local cluster_id="$2"
    local new_state="${3:-initialized}"
    local manifest_file
    manifest_file="$(kiq_env_manifest_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    if [ ! -f "$manifest_file" ]; then
        return 0
    fi
    kiq_env_validate_manifest "$manifest_file" "$daemon_id" "$cluster_id" || return 1
    python3 -c '
import json, os, sys, time
path, cid, new_state = sys.argv[1:4]
if new_state not in ("initializing", "initialized"):
    print(f"Invalid target manifest state: {new_state!r}", file=sys.stderr)
    sys.exit(1)
with open(path) as f:
    d = json.load(f)
cur_state = d.get("state")
if cur_state == "initialized" and new_state != "initialized":
    print(f"Invalid state transition: {cur_state!r} -> {new_state!r}", file=sys.stderr)
    sys.exit(1)
existing_cid = d.get("cluster_id")
if existing_cid and cid and existing_cid != cid:
    print(f"Cannot overwrite established Cluster ID {existing_cid} with {cid}", file=sys.stderr)
    sys.exit(1)
if new_state == "initialized" and not (cid or existing_cid):
    print("Cannot mark environment manifest initialized without verified cluster_id", file=sys.stderr)
    sys.exit(1)
if cid:
    d["cluster_id"] = cid
d["state"] = new_state
d["updated_at_utc"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
tmp_path = f"{path}.tmp.{os.getpid()}"
fd = os.open(tmp_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(d, f, indent=2)
    f.write("\n")
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp_path, path)
' "$manifest_file" "$cluster_id" "$new_state"
}

# R13: Explicitly authorized published-port manifest update procedure.
# Validates all immutable identity fields (daemon, project, checkout, runtime,
# environment_name, security_mode, subnet, network, volumes, cluster_id) AND
# checks cross-environment port collisions before atomically updating published_ports.
kiq_env_update_ports_manifest() {
    local daemon_id="$1"
    local manifest_file
    manifest_file="$(kiq_env_manifest_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    kiq_env_validate_manifest "$manifest_file" "$daemon_id" "" "true" || return 1
    kiq_env_check_cross_env_collisions "$daemon_id" "$COMPOSE_PROJECT_NAME" || return 1
    local new_ports
    new_ports="$(kiq_env_expected_published_ports)"
    python3 -c '
import json, os, sys, time
path, ports_s = sys.argv[1:3]
with open(path) as f:
    d = json.load(f)
d["published_ports"] = sorted(set(int(p) for p in ports_s.split() if p.isdigit()))
d["updated_at_utc"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
tmp_path = f"{path}.tmp.{os.getpid()}"
fd = os.open(tmp_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(d, f, indent=2)
    f.write("\n")
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp_path, path)
' "$manifest_file" "$new_ports"
}

# Pre-mutation purge check & post-purge removal of environment manifest
kiq_env_verify_manifest_for_purge() {
    local daemon_id="$1"
    local manifest_file
    manifest_file="$(kiq_env_manifest_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    if [ ! -e "$manifest_file" ] && [ ! -L "$manifest_file" ]; then
        return 0
    fi
    kiq_env_validate_manifest "$manifest_file" "$daemon_id" ""
}

kiq_env_remove_manifest() {
    local daemon_id="$1"
    local manifest_file
    manifest_file="$(kiq_env_manifest_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    if [ ! -e "$manifest_file" ] && [ ! -L "$manifest_file" ]; then
        return 0
    fi
    kiq_env_validate_manifest "$manifest_file" "$daemon_id" "" || return 1
    if ! rm -f "$manifest_file" 2>/dev/null || [ -e "$manifest_file" ]; then
        kiq_log_err "Failed to remove environment manifest '${manifest_file}'"
        return 1
    fi
    return 0
}
