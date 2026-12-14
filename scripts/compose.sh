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
