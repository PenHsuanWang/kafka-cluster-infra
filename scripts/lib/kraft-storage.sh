#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR02 Persistent KRaft Cluster Identity & Safe Storage Initialization
# (WP02.4 + KIQ-PR02-FIX01 R01, R02, R03, R08)
#
# Safety guarantees:
#   - Protects the COMPLETE check-and-mutate initialization interval under an
#     atomic daemon+project-scoped O_CREAT|O_EXCL lock (no TOCTOU window).
#   - Enforces the single-authoritative-operator contract when targeting a
#     remote Docker daemon (requires KIQ_CONFIRM_SINGLE_OPERATOR_INIT=true for
#     first-time initialization because local FS locks do not span hosts).
#   - Fail-closed read-only storage inspection distinguishing ABSENT, EMPTY,
#     FORMATTED (strict version=1 + 22-char cluster.id + numeric node.id),
#     NON_EMPTY_UNFORMATTED, CORRUPT_META, UNREADABLE, UNREADABLE_META, and
#     LIST_FAILED — never converts ls/inspect errors into EMPTY.
#   - Explicitly checks and propagates identity-record initial write, final
#     update, and post-purge removal failures (never relies on implicit set -e).
#   - Controls KIQ_KRAFT_ALLOW_INITIAL_FORMAT=true ONLY for verified fresh
#     first-time initialization; sets false on all reuse/restart paths.
# ==============================================================================

if [ -n "${_KIQ_KRAFT_STORAGE_SH_LOADED:-}" ]; then
    return 0 2>/dev/null || exit 0
fi
_KIQ_KRAFT_STORAGE_SH_LOADED=1

# Node inventory for dedicated 6-node KRaft topology:
#   <service>:<node_id>:<role>:<volume_key>
KIQ_KRAFT_NODE_SPECS="
kafka-controller-1:101:controller:kraft-controller-1-metadata
kafka-controller-2:102:controller:kraft-controller-2-metadata
kafka-controller-3:103:controller:kraft-controller-3-metadata
kafka-1:1:broker:kraft-broker-1-data
kafka-2:2:broker:kraft-broker-2-data
kafka-3:3:broker:kraft-broker-3-data
"

_KIQ_KRAFT_INIT_LOCK_FILE=""
_KIQ_KRAFT_LOCK_OWNED_BY_SELF="false"
_KIQ_KRAFT_LOCK_SELF_TOKEN=""
_KIQ_KRAFT_LOCK_PRESERVE_ON_EXIT="false"

# Acquire daemon+project-scoped exclusive KRaft lifecycle lock (O_CREAT|O_EXCL).
# Shared across start, restart, stop, down, and purge (R10).
# Supports verified re-entrancy ONLY when an enclosing parent lifecycle process
# holds the exact same lock file and matching owner_token (e.g., stop-cluster.sh
# restart -> start-cluster.sh -> kiq_kraft_prepare_identity_and_storage).
# Never automatically removes an existing lock (safe stale-lock recovery is manual).
kiq_kraft_acquire_lifecycle_lock() {
    local daemon_id="$1"
    local project="$2"
    local operation="${3:-lifecycle}"
    local id_dir
    id_dir="$(kiq_kraft_identity_dir "$daemon_id")"
    if ! mkdir -p "$id_dir" 2>/dev/null; then
        kiq_log_err "Failed to create KRaft identity/lock directory '${id_dir}'"
        return 1
    fi
    local lock_file="${id_dir}/${project}.init.lock"

    # Already owned by this exact shell process
    if [ "${_KIQ_KRAFT_LOCK_OWNED_BY_SELF:-false}" = "true" ] && \
       [ "${_KIQ_KRAFT_INIT_LOCK_FILE:-}" = "$lock_file" ] && \
       [ -n "${_KIQ_KRAFT_LOCK_SELF_TOKEN:-}" ]; then
        return 0
    fi

    # Verified nested re-entrancy from enclosing lifecycle parent (e.g., restart -> start)
    if [ -n "${KIQ_KRAFT_LOCK_HELD_FILE:-}" ] && \
       [ "$KIQ_KRAFT_LOCK_HELD_FILE" = "$lock_file" ] && \
       [ -n "${KIQ_KRAFT_LOCK_OWNER_TOKEN:-}" ]; then
        if python3 -c '
import json, sys
lock_path, exp_token, exp_daemon, exp_proj = sys.argv[1:5]
try:
    with open(lock_path) as f:
        d = json.load(f)
except Exception:
    sys.exit(1)
if not isinstance(d, dict):
    sys.exit(1)
if d.get("owner_token") != exp_token:
    sys.exit(1)
if d.get("docker_daemon_id") != exp_daemon or d.get("project") != exp_proj:
    sys.exit(1)
' "$lock_file" "$KIQ_KRAFT_LOCK_OWNER_TOKEN" "$daemon_id" "$project" 2>/dev/null; then
            _KIQ_KRAFT_INIT_LOCK_FILE="$lock_file"
            _KIQ_KRAFT_LOCK_OWNED_BY_SELF="false"
            return 0
        else
            kiq_log_err "Nested lifecycle lock token verification failed for '${lock_file}' (lock missing or owned by another operation)"
            return 1
        fi
    fi

    local new_token=""
    if ! new_token="$(python3 -c '
import json, os, secrets, sys, time
lock_path, proj, pid_str, daemon_id, op, rt_mode = sys.argv[1:7]
token = f"{pid_str}-{secrets.token_hex(12)}"
try:
    fd = os.open(lock_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
except FileExistsError:
    owner = "unreadable"
    try:
        with open(lock_path) as f:
            owner = f.read().strip()
    except Exception:
        pass
    print(f"Concurrent KRaft/ZooKeeper lifecycle/initialization lock already held ({lock_path}: {owner})", file=sys.stderr)
    print("Safe stale-lock recovery (NEVER delete a lock belonging to an active operation):", file=sys.stderr)
    print(f"  1. Verify no active start-cluster.sh/stop-cluster.sh process owns the PID recorded in {lock_path}.", file=sys.stderr)
    print(f"  2. Inspect persisted identity and volume meta.properties for project {proj!r}.", file=sys.stderr)
    print(f"  3. Only after confirming the prior operation terminated, remove the stale lock manually: rm {lock_path}", file=sys.stderr)
    sys.exit(1)
except OSError as exc:
    print(f"Failed to acquire lifecycle lock ({lock_path}): {exc}", file=sys.stderr)
    sys.exit(1)
try:
    with os.fdopen(fd, "w") as f:
        json.dump({
            "project": proj,
            "docker_daemon_id": daemon_id,
            "runtime_mode": rt_mode,
            "operation": op,
            "pid": int(pid_str),
            "owner_token": token,
            "acquired_at_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        }, f)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
except OSError as exc:
    try:
        os.unlink(lock_path)
    except OSError:
        pass
    print(f"Failed to write lifecycle lock metadata ({lock_path}): {exc}", file=sys.stderr)
    sys.exit(1)
print(token)
' "$lock_file" "$project" "$$" "$daemon_id" "$operation" "${KAFKA_RUNTIME:-zookeeper}")"; then
        return 1
    fi

    _KIQ_KRAFT_INIT_LOCK_FILE="$lock_file"
    _KIQ_KRAFT_LOCK_OWNED_BY_SELF="true"
    _KIQ_KRAFT_LOCK_SELF_TOKEN="$new_token"
    _KIQ_KRAFT_LOCK_PRESERVE_ON_EXIT="false"
    export KIQ_KRAFT_LOCK_HELD_FILE="$lock_file"
    export KIQ_KRAFT_LOCK_OWNER_TOKEN="$new_token"
    return 0
}

# Release the KRaft lifecycle lock ONLY if owned by this exact process (R10).
# Verifies owner_token before unlinking and propagates removal errors accurately.
kiq_kraft_release_lifecycle_lock() {
    if [ "${_KIQ_KRAFT_LOCK_PRESERVE_ON_EXIT:-false}" = "true" ]; then
        return 0
    fi
    if [ "${_KIQ_KRAFT_LOCK_OWNED_BY_SELF:-false}" != "true" ]; then
        return 0
    fi
    local lock_file="${_KIQ_KRAFT_INIT_LOCK_FILE:-}"
    local self_token="${_KIQ_KRAFT_LOCK_SELF_TOKEN:-}"
    if [ -z "$lock_file" ]; then
        _KIQ_KRAFT_LOCK_OWNED_BY_SELF="false"
        _KIQ_KRAFT_LOCK_SELF_TOKEN=""
        return 0
    fi
    if [ ! -e "$lock_file" ]; then
        kiq_log_err "KRaft lifecycle lock '${lock_file}' disappeared unexpectedly before release"
        _KIQ_KRAFT_INIT_LOCK_FILE=""
        _KIQ_KRAFT_LOCK_OWNED_BY_SELF="false"
        _KIQ_KRAFT_LOCK_SELF_TOKEN=""
        unset KIQ_KRAFT_LOCK_HELD_FILE KIQ_KRAFT_LOCK_OWNER_TOKEN 2>/dev/null || true
        return 1
    fi
    if [ -n "$self_token" ]; then
        if ! python3 -c '
import json, sys
lock_path, exp_token = sys.argv[1:3]
try:
    with open(lock_path) as f:
        d = json.load(f)
except Exception as exc:
    print(f"Unable to verify lock ownership before release ({lock_path}): {exc}", file=sys.stderr)
    sys.exit(1)
if not isinstance(d, dict) or d.get("owner_token") != exp_token:
    print(f"Refusing to remove KRaft lock ({lock_path}): owner_token mismatch (owned by another operation)", file=sys.stderr)
    sys.exit(1)
' "$lock_file" "$self_token"; then
            _KIQ_KRAFT_INIT_LOCK_FILE=""
            _KIQ_KRAFT_LOCK_OWNED_BY_SELF="false"
            _KIQ_KRAFT_LOCK_SELF_TOKEN=""
            unset KIQ_KRAFT_LOCK_HELD_FILE KIQ_KRAFT_LOCK_OWNER_TOKEN 2>/dev/null || true
            return 1
        fi
    fi
    if ! rm -f "$lock_file" 2>/dev/null || [ -e "$lock_file" ]; then
        kiq_log_err "Failed to release KRaft lifecycle lock '${lock_file}' (file still exists; manual inspection required)"
        return 1
    fi
    _KIQ_KRAFT_INIT_LOCK_FILE=""
    _KIQ_KRAFT_LOCK_OWNED_BY_SELF="false"
    _KIQ_KRAFT_LOCK_SELF_TOKEN=""
    unset KIQ_KRAFT_LOCK_HELD_FILE KIQ_KRAFT_LOCK_OWNER_TOKEN 2>/dev/null || true
    return 0
}

# Preserve lock on disk as recovery evidence (e.g., interrupted finalization write, R02/R10)
kiq_kraft_preserve_lock_as_evidence() {
    _KIQ_KRAFT_LOCK_PRESERVE_ON_EXIT="true"
    _KIQ_KRAFT_LOCK_OWNED_BY_SELF="false"
    _KIQ_KRAFT_INIT_LOCK_FILE=""
    _KIQ_KRAFT_LOCK_SELF_TOKEN=""
    unset KIQ_KRAFT_LOCK_HELD_FILE KIQ_KRAFT_LOCK_OWNER_TOKEN 2>/dev/null || true
}

# Backward-compatible aliases used by existing PR02 callers & unit tests
kiq_kraft_acquire_init_lock() {
    kiq_kraft_acquire_lifecycle_lock "$1" "$2" "init"
}

kiq_kraft_release_init_lock() {
    kiq_kraft_release_lifecycle_lock
}

# Detect whether the active Docker daemon endpoint is remote (R03 multi-operator guard)
kiq_kraft_is_remote_daemon() {
    local ep=""
    if [ -n "${DOCKER_CONTEXT:-}" ]; then
        ep="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" context inspect "$DOCKER_CONTEXT" --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)"
    elif [ -n "${DOCKER_HOST:-}" ]; then
        ep="$DOCKER_HOST"
    else
        local ctx=""
        ctx="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" context show 2>/dev/null || true)"
        if [ -n "$ctx" ]; then
            ep="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" context inspect "$ctx" --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)"
        fi
    fi
    case "$ep" in
        ssh://*|tcp://*|http://*|https://*|tls://*) return 0 ;;
        *) return 1 ;;
    esac
}

# Generate one Kafka-compatible 22-char base64url UUID via native kafka-storage random-uuid
kiq_kraft_generate_cluster_id() {
    local raw_id=""
    if [ -n "${KIQ_KRAFT_UUID_CMD:-}" ]; then
        if ! raw_id="$(kiq_run_with_timeout "$COMMAND_TIMEOUT_SECONDS" "$KIQ_KRAFT_UUID_CMD" 2>/dev/null)"; then
            kiq_log_err "KRaft Cluster ID generator command failed"
            return 1
        fi
        raw_id="$(printf "%s\n" "$raw_id" | head -n 1 | tr -d '\r\n[:space:]')"
    else
        if ! raw_id="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" run --rm \
            --entrypoint kafka-storage \
            "confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}" \
            random-uuid 2>/dev/null)"; then
            kiq_log_err "Failed to generate KRaft Cluster ID via 'kafka-storage random-uuid'"
            return 1
        fi
        raw_id="$(printf "%s\n" "$raw_id" | tail -n 1 | tr -d '\r\n[:space:]')"
    fi

    if [ -z "$raw_id" ] || [ "$raw_id" = "MkU3OEVBNTcwNTJENDM2Qk" ] || ! [[ "$raw_id" =~ ^[A-Za-z0-9_-]{22}$ ]]; then
        kiq_log_err "Generated KRaft Cluster ID is invalid: '${raw_id:-empty}'"
        return 1
    fi
    printf "%s\n" "$raw_id"
    return 0
}

# Inspect a single KRaft volume's /var/lib/kafka/data read-only (fail-closed, R02).
# Emits one line on stdout:
#   ABSENT
#   EMPTY
#   FORMATTED|<cluster_id>|<node_id>|<version>
#   NON_EMPTY_UNFORMATTED
#   CORRUPT_META
#   UNREADABLE / UNREADABLE_META / LIST_FAILED (and returns nonzero!)
kiq_kraft_inspect_volume_metadata() {
    local vol="$1"
    local vol_exists="$2"

    if [ "$vol_exists" != "true" ]; then
        printf "ABSENT\n"
        return 0
    fi

    local raw=""
    if [ -n "${KIQ_KRAFT_STORAGE_INSPECT_CMD:-}" ]; then
        if ! raw="$(kiq_run_with_timeout "$COMMAND_TIMEOUT_SECONDS" "$KIQ_KRAFT_STORAGE_INSPECT_CMD" "$vol" 2>/dev/null)"; then
            return 1
        fi
        raw="$(printf "%s\n" "$raw" | head -n 1 | tr -d '\r')"
    else
        if ! raw="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" run --rm \
            --entrypoint sh \
            -v "${vol}:/data:ro" \
            "confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}" \
            -c '
set -eu
if [ ! -d /data ] || [ ! -r /data ] || [ ! -x /data ]; then
    printf "UNREADABLE\n"
    exit 1
fi
if [ -e /data/meta.properties ]; then
    if [ ! -f /data/meta.properties ] || [ ! -r /data/meta.properties ]; then
        printf "UNREADABLE_META\n"
        exit 1
    fi
    cid="$(awk -F= "/^cluster\.id=/ {gsub(/\r/, \"\", \$2); print \$2; exit}" /data/meta.properties)"
    nid="$(awk -F= "/^node\.id=/ {gsub(/\r/, \"\", \$2); print \$2; exit}" /data/meta.properties)"
    ver="$(awk -F= "/^version=/ {gsub(/\r/, \"\", \$2); print \$2; exit}" /data/meta.properties)"
    if [ "$ver" != "1" ] || [ -z "$cid" ] || [ -z "$nid" ]; then
        printf "CORRUPT_META\n"
        exit 0
    fi
    printf "FORMATTED|%s|%s|%s\n" "$cid" "$nid" "$ver"
else
    if ! entries="$(ls -A /data 2>/dev/null)"; then
        printf "LIST_FAILED\n"
        exit 1
    fi
    non_empty="$(printf "%s\n" "$entries" | awk "\$0 != \"\" && \$0 != \"lost+found\" {print; exit}")"
    if [ -n "$non_empty" ]; then
        printf "NON_EMPTY_UNFORMATTED\n"
    else
        printf "EMPTY\n"
    fi
fi
' 2>/dev/null)"; then
            return 1
        fi
        raw="$(printf "%s\n" "$raw" | tail -n 1 | tr -d '\r')"
    fi

    # Validate parsed state strictly (R02)
    local k="" c="" n="" v=""
    IFS='|' read -r k c n v <<< "$raw"
    case "$k" in
        ABSENT|EMPTY|NON_EMPTY_UNFORMATTED|CORRUPT_META)
            printf "%s\n" "$k"
            return 0
            ;;
        FORMATTED)
            if [ "$v" != "1" ] || ! [[ "$c" =~ ^[A-Za-z0-9_-]{22}$ ]] || ! [[ "$n" =~ ^[0-9]+$ ]]; then
                printf "CORRUPT_META\n"
                return 0
            fi
            printf "FORMATTED|%s|%s|%s\n" "$c" "$n" "$v"
            return 0
            ;;
        UNREADABLE|UNREADABLE_META|LIST_FAILED|"")
            return 1
            ;;
        *)
            return 1
            ;;
    esac
}

# Persist or update the durable KRaft cluster identity record atomically (WP02.4, R02)
kiq_kraft_write_identity_record() {
    local id_file="$1"
    local daemon_id="$2"
    local cluster_id="$3"
    local initialized_flag="$4"

    if ! mkdir -p "$(dirname "$id_file")" 2>/dev/null; then
        kiq_log_err "Failed to create directory for KRaft identity record '${id_file}'"
        return 1
    fi
    if ! python3 -c '
import json, os, sys, time
id_file, daemon_id, project, repo_root, cluster_id, kafka_ver, init_flag = sys.argv[1:8]
created_at = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
if os.path.exists(id_file):
    try:
        with open(id_file) as f:
            prev = json.load(f)
            if isinstance(prev, dict) and prev.get("created_at_utc"):
                created_at = prev["created_at_utc"]
    except Exception:
        pass
record = {
    "schema_version": 1,
    "runtime_mode": "kraft",
    "docker_daemon_id": daemon_id,
    "project": project,
    "repo_root": repo_root,
    "cluster_id": cluster_id,
    "kafka_version": kafka_ver,
    "initialized": init_flag == "true",
    "created_at_utc": created_at,
    "updated_at_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "nodes": {
        "kafka-controller-1": {"node_id": 101, "role": "controller", "volume": f"{project}_kraft-controller-1-metadata", "data_dir": "/var/lib/kafka/data"},
        "kafka-controller-2": {"node_id": 102, "role": "controller", "volume": f"{project}_kraft-controller-2-metadata", "data_dir": "/var/lib/kafka/data"},
        "kafka-controller-3": {"node_id": 103, "role": "controller", "volume": f"{project}_kraft-controller-3-metadata", "data_dir": "/var/lib/kafka/data"},
        "kafka-1": {"node_id": 1, "role": "broker", "volume": f"{project}_kraft-broker-1-data", "data_dir": "/var/lib/kafka/data"},
        "kafka-2": {"node_id": 2, "role": "broker", "volume": f"{project}_kraft-broker-2-data", "data_dir": "/var/lib/kafka/data"},
        "kafka-3": {"node_id": 3, "role": "broker", "volume": f"{project}_kraft-broker-3-data", "data_dir": "/var/lib/kafka/data"},
    },
}
tmp_path = f"{id_file}.tmp.{os.getpid()}"
try:
    with open(tmp_path, "w") as f:
        json.dump(record, f, indent=2)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp_path, id_file)
except OSError as exc:
    try:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
    except OSError:
        pass
    print(f"Failed to persist KRaft identity record {id_file}: {exc}", file=sys.stderr)
    sys.exit(1)
' "$id_file" "$daemon_id" "$COMPOSE_PROJECT_NAME" "$KIQ_REPO_ROOT" "$cluster_id" "$KIQ_EFFECTIVE_KAFKA_VERSION" "$initialized_flag"; then
        return 1
    fi
    return 0
}

# Read-only pre-mutation verification of the persisted KRaft identity record (R10):
#   - Fails closed if Docker daemon identity cannot be queried.
#   - If no identity record exists at the expected path, succeeds (nothing to validate
#     unless --require-present is passed).
#   - If an identity record exists (or is a symlink/directory/unreadable file), verifies
#     readable JSON object with exact (runtime_mode=kraft, docker_daemon_id, project,
#     repo_root, non-empty cluster_id). Any mismatch or corruption fails closed BEFORE
#     any destructive operation executes.
kiq_kraft_verify_identity_record_ownership() {
    local require_present=false
    if [ "${1:-}" = "--require-present" ]; then
        require_present=true
    fi

    local daemon_id=""
    if ! daemon_id="$(kiq_get_docker_daemon_id)"; then
        kiq_log_err "Identity ownership verification failed (fail-closed): cannot query Docker daemon identity"
        return 1
    fi
    local id_file
    id_file="$(kiq_kraft_identity_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    if [ ! -e "$id_file" ] && [ ! -L "$id_file" ]; then
        if [ "$require_present" = "true" ]; then
            kiq_log_err "Identity ownership verification failed (fail-closed): missing persisted KRaft identity record '${id_file}'"
            return 1
        fi
        return 0
    fi
    if [ ! -f "$id_file" ] || [ ! -r "$id_file" ]; then
        kiq_log_err "Identity ownership verification failed (fail-closed): '${id_file}' is unreadable or not a regular file"
        return 1
    fi

    if ! python3 -c '
import json, sys
path, exp_daemon, exp_proj, exp_root = sys.argv[1:5]
try:
    with open(path) as f:
        d = json.load(f)
except Exception as exc:
    print(f"invalid identity record JSON ({path}): {exc}", file=sys.stderr)
    sys.exit(1)
if not isinstance(d, dict):
    print(f"identity record is not a JSON object ({path})", file=sys.stderr)
    sys.exit(1)
rt_mode = d.get("runtime_mode")
if rt_mode != "kraft":
    print(f"identity record runtime_mode mismatch ({path}: {rt_mode})", file=sys.stderr)
    sys.exit(1)
if d.get("docker_daemon_id") != exp_daemon:
    print(f"identity record docker_daemon_id mismatch ({path})", file=sys.stderr)
    sys.exit(1)
if d.get("project") != exp_proj:
    print(f"identity record project mismatch ({path})", file=sys.stderr)
    sys.exit(1)
if d.get("repo_root") != exp_root:
    print(f"identity record repo_root mismatch ({path})", file=sys.stderr)
    sys.exit(1)
if "cluster_id" in d:
    cid = d.get("cluster_id")
    if not isinstance(cid, str) or not cid.strip():
        print(f"identity record has invalid cluster_id ({path})", file=sys.stderr)
        sys.exit(1)
' "$id_file" "$daemon_id" "$COMPOSE_PROJECT_NAME" "$KIQ_REPO_ROOT"; then
        kiq_log_err "Identity ownership verification refused (fail-closed): '${id_file}' does not match active (kraft, daemon=${daemon_id}, project=${COMPOSE_PROJECT_NAME}, checkout=${KIQ_REPO_ROOT})"
        return 1
    fi
    return 0
}

# Fail-closed verified removal of the persistent KRaft identity record (R08, R10):
#   - Fails closed if Docker daemon ID cannot be queried.
#   - Verifies the record belongs to exact (kraft, daemon_id, project, repo_root) before deleting.
#   - Propagates rm failure and confirms file is actually absent after removal.
kiq_kraft_remove_identity_record() {
    if ! kiq_kraft_verify_identity_record_ownership; then
        kiq_log_err "Identity cleanup refused (fail-closed): pre-delete ownership verification failed"
        return 1
    fi
    local daemon_id=""
    if ! daemon_id="$(kiq_get_docker_daemon_id)"; then
        kiq_log_err "Identity cleanup failed (fail-closed): cannot query Docker daemon identity"
        return 1
    fi
    local id_file
    id_file="$(kiq_kraft_identity_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    if [ ! -e "$id_file" ]; then
        return 0
    fi

    if ! rm -f "$id_file" 2>/dev/null || [ -e "$id_file" ]; then
        kiq_log_err "Identity cleanup failed: unable to remove '${id_file}' (file still exists)"
        return 1
    fi
    return 0
}

# Pre-start storage & persistent Cluster ID qualification (WP02.4 + R01, R02, R03):
# Usage: kiq_kraft_prepare_identity_and_storage [--require-initialized]
# Protects the ENTIRE check-and-mutate interval under an atomic lock.
# Exports:
#   KRAFT_CLUSTER_ID
#   KIQ_KRAFT_IDENTITY_FILE
#   KIQ_KRAFT_DAEMON_ID
#   KIQ_KRAFT_FIRST_INIT (true|false)
#   KIQ_KRAFT_ALLOW_INITIAL_FORMAT (true ONLY on verified fresh first-time init; else false)
#   _KIQ_KRAFT_STORAGE_VERIFIED=true
kiq_kraft_prepare_identity_and_storage() {
    local require_initialized=false
    if [ "${1:-}" = "--require-initialized" ]; then
        require_initialized=true
    fi

    if [ "${KAFKA_RUNTIME:-}" != "kraft" ]; then
        kiq_log_err "kiq_kraft_prepare_identity_and_storage called outside KAFKA_RUNTIME=kraft"
        return 1
    fi

    local daemon_id=""
    if ! daemon_id="$(kiq_get_docker_daemon_id)"; then
        kiq_log_err "Cannot initialize or verify KRaft identity: Docker daemon identity unavailable"
        return 1
    fi

    local id_file
    id_file="$(kiq_kraft_identity_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    KIQ_KRAFT_IDENTITY_FILE="$id_file"
    KIQ_KRAFT_DAEMON_ID="$daemon_id"
    KIQ_KRAFT_ALLOW_INITIAL_FORMAT="false"
    _KIQ_KRAFT_STORAGE_VERIFIED="false"
    export KIQ_KRAFT_IDENTITY_FILE KIQ_KRAFT_DAEMON_ID KIQ_KRAFT_ALLOW_INITIAL_FORMAT _KIQ_KRAFT_STORAGE_VERIFIED

    # Acquire atomic lock BEFORE inspecting volumes/identity to close the TOCTOU gap (R03, R10).
    # Track whether THIS function acquired the lock vs re-entered an enclosing lifecycle lock.
    local lock_acquired_here=false
    if [ "${_KIQ_KRAFT_LOCK_OWNED_BY_SELF:-false}" != "true" ] && \
       [ "${KIQ_KRAFT_LOCK_HELD_FILE:-}" != "$(kiq_kraft_identity_dir "$daemon_id")/${COMPOSE_PROJECT_NAME}.init.lock" ]; then
        lock_acquired_here=true
    fi
    if ! kiq_kraft_acquire_lifecycle_lock "$daemon_id" "$COMPOSE_PROJECT_NAME" "init"; then
        return 1
    fi

    # Optional test hook invoked immediately after acquiring lock to simulate concurrent external mutation
    if [ -n "${KIQ_KRAFT_AFTER_LOCK_HOOK:-}" ]; then
        if ! "$KIQ_KRAFT_AFTER_LOCK_HOOK"; then
            kiq_kraft_release_init_lock
            return 1
        fi
    fi

    # Enumerate existing volumes under lock (fail-closed)
    local all_vols=""
    if ! all_vols="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls --format '{{.Name}}' 2>/dev/null)"; then
        kiq_kraft_release_init_lock
        kiq_log_err "Failed to enumerate Docker volumes before KRaft storage verification"
        return 1
    fi

    # Reject any foreign legacy volumes for this project (WP02.4, WP02.9, R03)
    local fkey fvol
    for fkey in $KIQ_FOREIGN_VOLUME_KEYS; do
        fvol="${COMPOSE_PROJECT_NAME}_${fkey}"
        if printf "%s\n" "$all_vols" | awk -v v="$fvol" '$0 == v {found=1; exit} END {exit found ? 0 : 1}'; then
            kiq_kraft_release_init_lock
            kiq_log_err "Refusing KRaft storage initialization: legacy/foreign volume '${fvol}' exists for project '${COMPOSE_PROJECT_NAME}'"
            return 1
        fi
    done

    # Inspect all 6 KRaft volumes read-only under lock
    local formatted_count=0
    local empty_or_absent_count=0
    local existing_vol_count=0
    local observed_cluster_id=""
    local spec svc exp_nid role vkey vname v_exists v_state st_kind st_cid st_nid st_ver
    KIQ_KRAFT_STORAGE_SUMMARY=""

    for spec in $KIQ_KRAFT_NODE_SPECS; do
        IFS=':' read -r svc exp_nid role vkey <<< "$spec"
        vname="${COMPOSE_PROJECT_NAME}_${vkey}"
        v_exists=false
        if printf "%s\n" "$all_vols" | awk -v v="$vname" '$0 == v {found=1; exit} END {exit found ? 0 : 1}'; then
            v_exists=true
            existing_vol_count=$((existing_vol_count + 1))
            if ! kiq_is_owned_volume "$vname"; then
                kiq_kraft_release_init_lock
                kiq_log_err "Refusing KRaft startup: existing volume '${vname}' failed ownership/runtime label verification"
                return 1
            fi
        fi

        if ! v_state="$(kiq_kraft_inspect_volume_metadata "$vname" "$v_exists")"; then
            kiq_kraft_release_init_lock
            kiq_log_err "Failed to inspect KRaft storage metadata for volume '${vname}' (unreadable or list error; fail-closed)"
            return 1
        fi

        st_kind=""; st_cid=""; st_nid=""; st_ver=""
        IFS='|' read -r st_kind st_cid st_nid st_ver <<< "$v_state"

        case "$st_kind" in
            ABSENT|EMPTY)
                empty_or_absent_count=$((empty_or_absent_count + 1))
                KIQ_KRAFT_STORAGE_SUMMARY="${KIQ_KRAFT_STORAGE_SUMMARY}${svc}:${exp_nid}:${vname}:${st_kind}"$'\n'
                ;;
            FORMATTED)
                if [ "$st_nid" != "$exp_nid" ]; then
                    kiq_kraft_release_init_lock
                    kiq_log_err "Stored node.id mismatch on '${vname}' (${svc}): expected node.id=${exp_nid}, found node.id=${st_nid}. Preserving storage; refusing startup."
                    return 1
                fi
                if [ -z "$observed_cluster_id" ]; then
                    observed_cluster_id="$st_cid"
                elif [ "$observed_cluster_id" != "$st_cid" ]; then
                    kiq_kraft_release_init_lock
                    kiq_log_err "Cluster ID split across volumes: '${vname}' has cluster.id='${st_cid}' vs '${observed_cluster_id}'. Preserving storage; refusing startup."
                    return 1
                fi
                formatted_count=$((formatted_count + 1))
                KIQ_KRAFT_STORAGE_SUMMARY="${KIQ_KRAFT_STORAGE_SUMMARY}${svc}:${exp_nid}:${vname}:FORMATTED:${st_cid}"$'\n'
                ;;
            NON_EMPTY_UNFORMATTED)
                kiq_kraft_release_init_lock
                kiq_log_err "Ambiguous/damaged storage on '${vname}' (${svc}): directory is non-empty but lacks meta.properties. Preserving evidence; refusing automatic formatting."
                return 1
                ;;
            CORRUPT_META)
                kiq_kraft_release_init_lock
                kiq_log_err "Corrupt or unsupported meta.properties on '${vname}' (${svc}). Preserving evidence; refusing automatic formatting."
                return 1
                ;;
            *)
                kiq_kraft_release_init_lock
                kiq_log_err "Unexpected storage inspection output for '${vname}': '${v_state}'"
                return 1
                ;;
        esac
    done

    # Evaluate identity record vs observed volume states (WP02.4 7-case contract)
    if [ -f "$id_file" ]; then
        local rec_info=""
        if ! rec_info="$(python3 -c '
import json, sys
path, exp_daemon, exp_proj, exp_root = sys.argv[1:5]
try:
    with open(path) as f:
        d = json.load(f)
except Exception as exc:
    print(f"ERR:invalid identity JSON: {exc}", file=sys.stderr)
    sys.exit(1)
rt_mode = d.get("runtime_mode")
if rt_mode != "kraft":
    print(f"ERR:identity record runtime_mode={rt_mode} != kraft", file=sys.stderr)
    sys.exit(1)
if d.get("docker_daemon_id") != exp_daemon:
    print("ERR:identity record daemon_id mismatch", file=sys.stderr)
    sys.exit(1)
if d.get("project") != exp_proj:
    print("ERR:identity record project mismatch", file=sys.stderr)
    sys.exit(1)
rec_root = d.get("repo_root")
if rec_root != exp_root:
    print(f"ERR:identity record repo_root mismatch ({rec_root} != {exp_root})", file=sys.stderr)
    sys.exit(1)
cid = d.get("cluster_id") or ""
if not cid:
    print("ERR:identity record missing cluster_id", file=sys.stderr)
    sys.exit(1)
init = "true" if d.get("initialized") is True else "false"
print(f"{cid}|{init}")
' "$id_file" "$daemon_id" "$COMPOSE_PROJECT_NAME" "$KIQ_REPO_ROOT")"; then
            kiq_kraft_release_init_lock
            kiq_log_err "KRaft identity record verification failed (${id_file})"
            return 1
        fi

        local rec_cid="" rec_init=""
        IFS='|' read -r rec_cid rec_init <<< "$rec_info"

        # Reject conflicting caller-supplied KRAFT_CLUSTER_ID
        if [ -n "${KRAFT_CLUSTER_ID:-}" ] && [ "$KRAFT_CLUSTER_ID" != "$rec_cid" ]; then
            kiq_kraft_release_init_lock
            kiq_log_err "Requested KRAFT_CLUSTER_ID='${KRAFT_CLUSTER_ID}' conflicts with persisted project Cluster ID '${rec_cid}'"
            return 1
        fi

        if [ "$rec_init" != "true" ]; then
            kiq_kraft_release_init_lock
            kiq_log_err "Interrupted or partial first initialization detected for project '${COMPOSE_PROJECT_NAME}' (identity=${id_file}, initialized=false, formatted_volumes=${formatted_count}/6)."
            kiq_log_err "Preserving evidence. Inspect volumes or purge disposable project explicitly before retrying."
            return 1
        fi

        # Previously initialized project MUST have all 6 formatted volumes matching rec_cid
        if [ "$formatted_count" -ne 6 ] || [ "$empty_or_absent_count" -ne 0 ]; then
            kiq_kraft_release_init_lock
            kiq_log_err "Missing metadata in previously initialized KRaft project '${COMPOSE_PROJECT_NAME}' (formatted=${formatted_count}/6, empty/absent=${empty_or_absent_count}/6)."
            kiq_log_err "Refusing to start because container auto-format would fabricate replacement metadata. Manual recovery required."
            return 1
        fi

        if [ "$observed_cluster_id" != "$rec_cid" ]; then
            kiq_kraft_release_init_lock
            kiq_log_err "Stored Cluster ID mismatch: volumes contain '${observed_cluster_id}' but persisted identity expects '${rec_cid}'. Refusing startup."
            return 1
        fi

        # Already initialized and verified: release lock ONLY if acquired inside this helper
        # (preserve enclosing start/restart lifecycle lock until the outer lifecycle script exits, R10)
        if [ "$lock_acquired_here" = "true" ]; then
            if ! kiq_kraft_release_lifecycle_lock; then
                return 1
            fi
        fi
        KRAFT_CLUSTER_ID="$rec_cid"
        KIQ_KRAFT_FIRST_INIT="false"
        KIQ_KRAFT_ALLOW_INITIAL_FORMAT="false"
        _KIQ_KRAFT_STORAGE_VERIFIED="true"
        export KRAFT_CLUSTER_ID KIQ_KRAFT_FIRST_INIT KIQ_KRAFT_ALLOW_INITIAL_FORMAT _KIQ_KRAFT_STORAGE_VERIFIED
        return 0
    fi

    # No identity record exists yet
    if [ "$require_initialized" = "true" ]; then
        kiq_kraft_release_init_lock
        kiq_log_err "Cannot restart uninitialized KRaft project '${COMPOSE_PROJECT_NAME}': no persisted identity record found (${id_file}). Run 'KAFKA_RUNTIME=kraft make start' first."
        return 1
    fi

    if [ "$formatted_count" -gt 0 ]; then
        kiq_kraft_release_init_lock
        kiq_log_err "Ambiguous KRaft storage: found ${formatted_count}/6 formatted volume(s) (cluster.id='${observed_cluster_id}') with no persisted identity record (${id_file})."
        kiq_log_err "Preserving storage; refusing to adopt or reformat untracked metadata."
        return 1
    fi

    # Under lock, also reject if pre-existing project containers exist for a supposedly brand-new project (R03)
    local existing_proj_c=""
    if ! existing_proj_c="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps -a --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" --format '{{.ID}}' 2>/dev/null)"; then
        kiq_kraft_release_init_lock
        kiq_log_err "Failed to verify absence of pre-existing containers during KRaft first initialization"
        return 1
    fi
    if [ -n "$existing_proj_c" ]; then
        kiq_kraft_release_init_lock
        kiq_log_err "Refusing first-time KRaft initialization: existing container(s) already exist for project '${COMPOSE_PROJECT_NAME}' without an identity record."
        return 1
    fi

    # Enforce single-authoritative-operator contract on remote Docker daemons (R03)
    if kiq_kraft_is_remote_daemon && [ "${KIQ_CONFIRM_SINGLE_OPERATOR_INIT:-false}" != "true" ]; then
        kiq_kraft_release_init_lock
        kiq_log_err "Refusing unconfirmed first-time KRaft initialization against a remote Docker daemon."
        kiq_log_err "Local filesystem locks do not provide multi-host exclusion across independent workstations sharing one remote daemon."
        kiq_log_err "Confirm single-authoritative-operator ownership with KIQ_CONFIRM_SINGLE_OPERATOR_INIT=true."
        return 1
    fi

    local new_cid="${KRAFT_CLUSTER_ID:-}"
    if [ -z "$new_cid" ]; then
        if ! new_cid="$(kiq_kraft_generate_cluster_id)"; then
            kiq_kraft_release_init_lock
            return 1
        fi
    fi

    # Explicitly propagate initial identity write failure (R02)
    if ! kiq_kraft_write_identity_record "$id_file" "$daemon_id" "$new_cid" "false"; then
        kiq_kraft_release_init_lock
        kiq_log_err "Failed to persist initial KRaft identity record (${id_file})"
        return 1
    fi

    # Keep exclusive lock HELD across first initialization until kiq_kraft_confirm_initialized completes!
    KRAFT_CLUSTER_ID="$new_cid"
    KIQ_KRAFT_FIRST_INIT="true"
    KIQ_KRAFT_ALLOW_INITIAL_FORMAT="true"
    _KIQ_KRAFT_STORAGE_VERIFIED="true"
    export KRAFT_CLUSTER_ID KIQ_KRAFT_FIRST_INIT KIQ_KRAFT_ALLOW_INITIAL_FORMAT _KIQ_KRAFT_STORAGE_VERIFIED
    return 0
}

# Mark project identity initialized=true ONLY after all 6 nodes have formatted and matched
# expected cluster.id and node.id (WP02.4, R02). Explicitly propagates write failures!
kiq_kraft_confirm_initialized() {
    if [ "${KIQ_KRAFT_FIRST_INIT:-false}" != "true" ]; then
        return 0
    fi

    local all_vols=""
    if ! all_vols="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls --format '{{.Name}}' 2>/dev/null)"; then
        kiq_kraft_release_init_lock
        kiq_log_err "Failed to list Docker volumes while confirming KRaft initialization"
        return 1
    fi

    local spec svc exp_nid role vkey vname v_exists v_state st_kind st_cid st_nid st_ver
    for spec in $KIQ_KRAFT_NODE_SPECS; do
        IFS=':' read -r svc exp_nid role vkey <<< "$spec"
        vname="${COMPOSE_PROJECT_NAME}_${vkey}"
        v_exists=false
        if printf "%s\n" "$all_vols" | awk -v v="$vname" '$0 == v {found=1; exit} END {exit found ? 0 : 1}'; then
            v_exists=true
        fi
        if ! v_state="$(kiq_kraft_inspect_volume_metadata "$vname" "$v_exists")"; then
            kiq_kraft_release_init_lock
            kiq_log_err "Failed to verify meta.properties on '${vname}' after first boot"
            return 1
        fi
        st_kind=""; st_cid=""; st_nid=""; st_ver=""
        IFS='|' read -r st_kind st_cid st_nid st_ver <<< "$v_state"
        if [ "$st_kind" != "FORMATTED" ] || [ "$st_cid" != "$KRAFT_CLUSTER_ID" ] || [ "$st_nid" != "$exp_nid" ]; then
            kiq_kraft_release_init_lock
            kiq_log_err "Post-init metadata verification failed for '${vname}' (${svc}): expected FORMATTED|${KRAFT_CLUSTER_ID}|${exp_nid}, got '${v_state}'"
            return 1
        fi
    done

    # Explicitly check & propagate final identity-record persistence failure (R02, R10)
    # Preserve lock file & evidence on disk so EXIT traps do NOT delete the recovery lock!
    if ! kiq_kraft_write_identity_record "$KIQ_KRAFT_IDENTITY_FILE" "$KIQ_KRAFT_DAEMON_ID" "$KRAFT_CLUSTER_ID" "true"; then
        kiq_kraft_preserve_lock_as_evidence
        kiq_log_err "Failed to finalize persisted KRaft identity record '${KIQ_KRAFT_IDENTITY_FILE}' (initialized=true write failed; initialization lock and evidence preserved)"
        return 1
    fi

    # Release lock only if not held by an enclosing parent lifecycle script (e.g., start-cluster.sh
    # releases at exit; direct unit-test callers of prepare+confirm release here)
    if [ "${_KIQ_KRAFT_LOCK_HELD_BY_LIFECYCLE_SCRIPT:-false}" != "true" ]; then
        if ! kiq_kraft_release_lifecycle_lock; then
            return 1
        fi
    fi
    KIQ_KRAFT_FIRST_INIT="false"
    KIQ_KRAFT_ALLOW_INITIAL_FORMAT="false"
    export KIQ_KRAFT_FIRST_INIT KIQ_KRAFT_ALLOW_INITIAL_FORMAT
    return 0
}
