#!/usr/bin/env sh
# ==============================================================================
# KIQ-PR02 Guarded KRaft Container Entrypoint (R01)
#
# Protects dedicated KRaft controller and broker volumes against silent
# reformatting by Confluent's `/etc/confluent/docker/ensure`
# (`kafka-storage format --ignore-formatted`) on automatic Docker container
# restarts (`restart: unless-stopped`) or recreated containers.
#
# Contract:
#   - Validates CLUSTER_ID (non-empty, 22-char base64url, not banned example)
#     and numeric KAFKA_NODE_ID.
#   - If meta.properties exists: validates readable format, version=1, and
#     exact cluster.id + node.id match BEFORE exec'ing the image entrypoint.
#   - If meta.properties is absent:
#       * Rejects unreadable data directory or failed directory listing.
#       * Rejects non-empty directory without meta.properties (damaged storage).
#       * Allows first-time formatting ONLY when BOTH:
#           1. KIQ_KRAFT_ALLOW_INITIAL_FORMAT=true was explicitly passed, AND
#           2. The container-local one-time format marker does NOT yet exist.
#         Any subsequent automatic container restart sees the marker and
#         REFUSES to auto-format missing metadata (exits 1 fail-closed).
# ==============================================================================

set -eu

DATA_DIR="${KAFKA_LOG_DIRS:-/var/lib/kafka/data}"
MARKER_FILE="${KIQ_KRAFT_FORMAT_MARKER:-/var/tmp/kiq-kraft-formatted.once}"
ALLOW_INIT="${KIQ_KRAFT_ALLOW_INITIAL_FORMAT:-false}"
NODE_ID="${KAFKA_NODE_ID:-}"
CID="${CLUSTER_ID:-}"

err() {
    printf "[kiq-kraft-entrypoint] ERROR: %s\n" "$*" >&2
}

if [ -z "$CID" ]; then
    err "CLUSTER_ID is empty; refusing to start KRaft node."
    exit 1
fi
if [ "$CID" = "MkU3OEVBNTcwNTJENDM2Qk" ]; then
    err "CLUSTER_ID uses banned hard-coded example ID; refusing to start."
    exit 1
fi
case "$CID" in
    *[!A-Za-z0-9_-]*)
        err "CLUSTER_ID '${CID}' contains invalid characters."
        exit 1
        ;;
esac
if [ "${#CID}" -ne 22 ]; then
    err "CLUSTER_ID '${CID}' must be 22 base64url characters."
    exit 1
fi

case "$NODE_ID" in
    ""|*[!0-9]*)
        err "KAFKA_NODE_ID '${NODE_ID}' must be a non-negative integer."
        exit 1
        ;;
esac

if [ ! -d "$DATA_DIR" ] || [ ! -r "$DATA_DIR" ] || [ ! -x "$DATA_DIR" ]; then
    err "Storage directory '${DATA_DIR}' is missing or unreadable (fail-closed)."
    exit 1
fi

META_FILE="${DATA_DIR}/meta.properties"

if [ -e "$META_FILE" ]; then
    if [ ! -f "$META_FILE" ] || [ ! -r "$META_FILE" ]; then
        err "Metadata file '${META_FILE}' is unreadable (fail-closed)."
        exit 1
    fi
    meta_cid="$(awk -F= '/^cluster\.id=/ {gsub(/\r/, "", $2); print $2; exit}' "$META_FILE")"
    meta_nid="$(awk -F= '/^node\.id=/ {gsub(/\r/, "", $2); print $2; exit}' "$META_FILE")"
    meta_ver="$(awk -F= '/^version=/ {gsub(/\r/, "", $2); print $2; exit}' "$META_FILE")"
    if [ -z "$meta_cid" ] || [ -z "$meta_nid" ] || [ "$meta_ver" != "1" ]; then
        err "Corrupt or unsupported '${META_FILE}' (version='${meta_ver:-unset}', cluster.id='${meta_cid:-unset}', node.id='${meta_nid:-unset}'). Refusing startup."
        exit 1
    fi
    if [ "$meta_cid" != "$CID" ]; then
        err "Stored cluster.id '${meta_cid}' in '${META_FILE}' does not match CLUSTER_ID '${CID}'. Refusing startup."
        exit 1
    fi
    if [ "$meta_nid" != "$NODE_ID" ]; then
        err "Stored node.id '${meta_nid}' in '${META_FILE}' does not match KAFKA_NODE_ID '${NODE_ID}'. Refusing startup."
        exit 1
    fi
    # Persist container-local restart guard marker fail-closed (R11):
    # Never ignore marker creation failures on an initialized node — otherwise a
    # subsequent container restart with missing meta.properties could lose its
    # automatic-restart protection and become eligible for formatting.
    if [ -e "$MARKER_FILE" ] && [ ! -f "$MARKER_FILE" ]; then
        err "Container-local restart guard marker '${MARKER_FILE}' is not a regular file (fail-closed)."
        exit 1
    fi
    if [ ! -f "$MARKER_FILE" ]; then
        if ! printf "cluster_id=%s\nnode_id=%s\n" "$CID" "$NODE_ID" > "$MARKER_FILE" || [ ! -f "$MARKER_FILE" ]; then
            err "Failed to persist container-local restart guard marker '${MARKER_FILE}' for initialized node (fail-closed)."
            exit 1
        fi
    fi
    exec "$@"
fi

# meta.properties is absent — inspect directory fail-closed (never suppress ls errors)
if ! dir_entries="$(ls -A "$DATA_DIR" 2>&1)"; then
    err "Failed to list storage directory '${DATA_DIR}': ${dir_entries}"
    exit 1
fi
non_empty="$(printf "%s\n" "$dir_entries" | awk '$0 != "" && $0 != "lost+found" {print; exit}')"
if [ -n "$non_empty" ]; then
    err "Storage directory '${DATA_DIR}' is non-empty (found '${non_empty}') but lacks meta.properties. Preserving evidence; refusing automatic formatting."
    exit 1
fi

# Refuse auto-format on automatic container restart of an already-initialized container
if [ -e "$MARKER_FILE" ]; then
    err "Automatic restart protection triggered: container was previously initialized (${MARKER_FILE} exists) but '${META_FILE}' is missing. Refusing to auto-format damaged storage."
    exit 1
fi

if [ "$ALLOW_INIT" != "true" ]; then
    err "Missing '${META_FILE}' and KIQ_KRAFT_ALLOW_INITIAL_FORMAT is not 'true'. Refusing unguarded auto-format; initialize via 'KAFKA_RUNTIME=kraft make start'."
    exit 1
fi

# Authorized first-time initialization: record container-local once-marker before delegating to image entrypoint
if [ -e "$MARKER_FILE" ] && [ ! -f "$MARKER_FILE" ]; then
    err "Container-local initialization guard marker '${MARKER_FILE}' is not a regular file (fail-closed)."
    exit 1
fi
if ! printf "cluster_id=%s\nnode_id=%s\n" "$CID" "$NODE_ID" > "$MARKER_FILE" || [ ! -f "$MARKER_FILE" ]; then
    err "Failed to write container-local initialization guard marker '${MARKER_FILE}' (fail-closed)."
    exit 1
fi

# Secure KRaft first-time storage bootstrap (WP03.3):
# When KAFKA_SECURITY_MODE=sasl_ssl on a verified empty volume, generate kafka.properties via
# Confluent's configure step and invoke `kafka-storage format --add-scram` using pre-salted
# SCRAM-SHA-512 verifier records from the protected read-only file /etc/kafka/secrets/bootstrap-scram.args
# (never prints secrets, never formats initialized storage, never opens an anonymous listener).
if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ] && [ "${1:-}" = "/etc/confluent/docker/run" ]; then
    SCRAM_FILE="/etc/kafka/secrets/bootstrap-scram.args"
    if [ ! -f "$SCRAM_FILE" ] || [ ! -r "$SCRAM_FILE" ]; then
        err "Missing protected SCRAM bootstrap file '${SCRAM_FILE}' for secure KRaft initialization (fail-closed)."
        exit 1
    fi
    if [ -x /etc/confluent/docker/configure ]; then
        /etc/confluent/docker/configure
    fi
    set -- kafka-storage format --cluster-id "$CID" --config /etc/kafka/kafka.properties --ignore-formatted
    while IFS= read -r scram_spec; do
        [ -z "$scram_spec" ] && continue
        set -- "$@" --add-scram "$scram_spec"
    done < "$SCRAM_FILE"
    if ! "$@" >/dev/null 2>&1; then
        err "Secure KRaft 'kafka-storage format --add-scram' failed (secrets redacted)."
        exit 1
    fi
    exec /etc/confluent/docker/run
fi

exec "$@"
