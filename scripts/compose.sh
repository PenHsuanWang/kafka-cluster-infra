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

# Restrict unsafe low-level mutating Compose commands in KRaft mode (R01):
# Read-only and diagnostic commands (config, ps, logs, exec, pull, images, top, port, version, ls)
# remain permitted; up/start/restart/run/create must go through the guarded lifecycle scripts
# (scripts/start-cluster.sh or scripts/stop-cluster.sh) which verify all 6 KRaft volume identities.
SUBCMD="${1:-}"
if [ "${KAFKA_RUNTIME:-zookeeper}" = "kraft" ]; then
    case "$SUBCMD" in
        up|start|restart|run|create)
            kiq_log_err "Direct 'scripts/compose.sh ${SUBCMD}' is restricted in KAFKA_RUNTIME=kraft to prevent unverified storage formatting or Cluster ID bypass (R01)."
            kiq_log_err "Use guarded lifecycle entry points instead: 'KAFKA_RUNTIME=kraft make start' or 'KAFKA_RUNTIME=kraft make restart'."
            exit 1
            ;;
    esac
fi

# Only verify running project ownership when not simply rendering `config`
if [ "$SUBCMD" != "config" ]; then
    kiq_verify_project_identity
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
