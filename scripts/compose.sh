#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR01 Project-Scoped Compose Wrapper
#
# Ensures Makefile and operator commands resolve the exact same configuration
# contract, precedence, Compose CLI, and project identity as startup/health.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"

kiq_load_runtime_config
kiq_validate_config
kiq_detect_compose_cmd

# Only verify running project ownership when not simply rendering `config`
if [ "${1:-}" != "config" ]; then
    kiq_verify_project_identity
    # In KRaft mode, load persisted KRAFT_CLUSTER_ID for lifecycle commands (restart, up, etc.)
    if [ "${KAFKA_RUNTIME:-zookeeper}" = "kraft" ] && [ -z "${KRAFT_CLUSTER_ID:-}" ]; then
        if _cur_did="$(kiq_get_docker_daemon_id 2>/dev/null)"; then
            _id_file="$(kiq_kraft_identity_file "$_cur_did" "$COMPOSE_PROJECT_NAME")"
            if [ -f "$_id_file" ]; then
                _persisted_cid="$(python3 -c 'import json, sys; print((json.load(open(sys.argv[1])).get("cluster_id") or "").strip())' "$_id_file" 2>/dev/null || true)"
                if [ -n "$_persisted_cid" ]; then
                    KRAFT_CLUSTER_ID="$_persisted_cid"
                    export KRAFT_CLUSTER_ID
                fi
            fi
        fi
    fi
fi

exec_compose() {
    if [ "$KIQ_COMPOSE_MODE" = "plugin" ]; then
        if [ -n "${DOCKER_CONTEXT:-}" ]; then
            exec "$KIQ_DOCKER_BIN" --context "$DOCKER_CONTEXT" compose \
                -f "$KIQ_COMPOSE_FILE" \
                --project-directory "$KIQ_REPO_ROOT" \
                -p "$COMPOSE_PROJECT_NAME" \
                "$@"
        else
            exec "$KIQ_DOCKER_BIN" compose \
                -f "$KIQ_COMPOSE_FILE" \
                --project-directory "$KIQ_REPO_ROOT" \
                -p "$COMPOSE_PROJECT_NAME" \
                "$@"
        fi
    else
        if [ -n "${KIQ_LEGACY_DOCKER_HOST:-}" ]; then
            export DOCKER_HOST="$KIQ_LEGACY_DOCKER_HOST"
            export DOCKER_CONTEXT="$DOCKER_CONTEXT"
        fi
        exec "$KIQ_LEGACY_COMPOSE_BIN" \
            -f "$KIQ_COMPOSE_FILE" \
            --project-directory "$KIQ_REPO_ROOT" \
            -p "$COMPOSE_PROJECT_NAME" \
            "$@"
    fi
}

exec_compose "$@"
