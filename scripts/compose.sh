#!/usr/bin/env bash
# ==============================================================================
# KIQ Project-Scoped Compose Wrapper (PR01 + PR02-FIX01 R01 + PR02-FIX02 R09)
#
# Ensures Makefile and operator commands resolve the exact same configuration
# contract, precedence, Compose CLI, and project identity as startup/health.
#
# Supported-command allowlist (enforced BEFORE Docker invocation in both modes):
#   - Read-only / diagnostic: config, ps, logs, images, top, port, version, ls, events
#   - Image preparation:      pull
#   - Privileged admin:       exec  (explicitly privileged administrative access;
#                                    NOT a read-only security boundary)
#
# All mutating and volume-removing lifecycle commands (up, start, stop, restart,
# down, rm, kill, run, create, scale, pause, unpause, etc.) MUST go through the
# guarded lifecycle entry points:
#   - scripts/start-cluster.sh  (make start)
#   - scripts/stop-cluster.sh   (make stop | make restart | make down | make purge)
#
# Security boundary note: This wrapper protects repository operator workflows;
# it does not claim to restrict users who already hold direct Docker daemon
# administrator privileges.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"

usage() {
    cat <<'EOF'
Usage: scripts/compose.sh <subcommand> [args...]

Allowed subcommands:
  Read-only / diagnostic : config, ps, logs, images, top, port, version, ls, events
  Image preparation      : pull
  Privileged admin       : exec  (administrative container access; not read-only)

Guarded lifecycle operations must use:
  make start | make stop | make restart | make down | make purge CONFIRM_PROJECT=<project>
EOF
}

if [ "$#" -eq 0 ]; then
    kiq_log_err "scripts/compose.sh requires an allowlisted subcommand."
    usage >&2
    exit 2
fi

case "${1:-}" in
    -h|--help)
        usage
        exit 0
        ;;
    -*)
        kiq_log_err "Leading global Compose options ('${1}') are not permitted on scripts/compose.sh (project, file, and context are owned by the KIQ runtime contract)."
        kiq_log_err "Use environment overrides (KAFKA_RUNTIME, PROFILE, ENV_FILE, COMPOSE_PROJECT_NAME) or guarded lifecycle scripts instead."
        exit 1
        ;;
esac

SUBCMD="$1"

# Strict supported-command allowlist (R09): reject all mutating / volume-removing
# subcommands (including down -v / down --volumes, rm, up, start, stop, restart,
# run, create, kill, pause, unpause, scale, etc.) BEFORE invoking Docker.
case "$SUBCMD" in
    config|ps|logs|images|top|port|version|ls|events|pull|exec)
        ;;
    down|rm)
        kiq_log_err "Direct 'scripts/compose.sh ${SUBCMD}' is rejected before Docker invocation to prevent unguarded container or volume deletion (e.g. 'down -v' / 'down --volumes')."
        kiq_log_err "Use guarded lifecycle commands instead: 'make down' (preserves volumes) or 'make purge CONFIRM_PROJECT=<project>'."
        exit 1
        ;;
    up|start|stop|restart|run|create|kill|pause|unpause|scale|cp|attach|watch|build|push)
        kiq_log_err "Direct mutating command 'scripts/compose.sh ${SUBCMD}' is not permitted by the KIQ Compose wrapper allowlist (R09)."
        kiq_log_err "Use guarded lifecycle commands instead: 'make start', 'make stop', 'make restart', 'make down', or 'make purge CONFIRM_PROJECT=<project>'."
        exit 1
        ;;
    *)
        kiq_log_err "Unsupported subcommand 'scripts/compose.sh ${SUBCMD}' (not in the documented KIQ Compose wrapper allowlist)."
        usage >&2
        exit 1
        ;;
esac

# Defense-in-depth: reject volume-removal or orphan-removal flags on non-exec allowlisted commands
if [ "$SUBCMD" != "exec" ]; then
    shift_check=0
    for arg in "$@"; do
        if [ "$shift_check" -eq 0 ]; then
            shift_check=1
            continue
        fi
        case "$arg" in
            -v|--volumes|--remove-orphans)
                kiq_log_err "Flag '${arg}' is rejected by scripts/compose.sh (volume/orphan mutation is prohibited through the Compose wrapper)."
                exit 1
                ;;
        esac
    done
fi

kiq_load_runtime_config
kiq_validate_config
kiq_detect_compose_cmd

# Only verify running project ownership when not simply rendering `config` or checking `version`
if [ "$SUBCMD" != "config" ] && [ "$SUBCMD" != "version" ]; then
    kiq_verify_project_identity
fi

exec_compose() {
    local -a file_args=("-f" "$KIQ_COMPOSE_FILE")
    if [ -n "${KIQ_SECURITY_COMPOSE_FILE:-}" ]; then
        file_args+=("-f" "$KIQ_SECURITY_COMPOSE_FILE")
    fi
    if [ "$KIQ_COMPOSE_MODE" = "plugin" ]; then
        if [ -n "${DOCKER_CONTEXT:-}" ]; then
            exec "$KIQ_DOCKER_BIN" --context "$DOCKER_CONTEXT" compose \
                "${file_args[@]}" \
                --project-directory "$KIQ_REPO_ROOT" \
                -p "$COMPOSE_PROJECT_NAME" \
                "$@"
        else
            exec "$KIQ_DOCKER_BIN" compose \
                "${file_args[@]}" \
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
            "${file_args[@]}" \
            --project-directory "$KIQ_REPO_ROOT" \
            -p "$COMPOSE_PROJECT_NAME" \
            "$@"
    fi
}

exec_compose "$@"
