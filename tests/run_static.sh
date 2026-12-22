#!/usr/bin/env bash
# ==============================================================================
# T0 — Static Validation Suite for KIQ-PR01
# ==============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

PASS=0
FAIL=0
BLOCKED=0

record_pass() {
    printf "[PASS]    %s\n" "$1"
    PASS=$((PASS + 1))
}

record_fail() {
    printf "[FAIL]    %s\n" "$1" >&2
    FAIL=$((FAIL + 1))
}

record_blocked() {
    printf "[BLOCKED] %s\n" "$1"
    BLOCKED=$((BLOCKED + 1))
}

printf "=== T0 Static Validation ===\n"

# 1. git diff --check
if git diff --check; then
    record_pass "T0.1 git diff --check (no whitespace/conflict-marker issues)"
else
    record_fail "T0.1 git diff --check failed"
fi

# 2. Bash syntax check on all repository shell scripts
SHELL_SCRIPTS=(
    config/kraft/guarded-entrypoint.sh
    scripts/lib/runtime.sh
    scripts/lib/kraft-storage.sh
    scripts/lib/environment.sh
    scripts/lib/security.sh
    scripts/compose.sh
    scripts/preflight.sh
    scripts/start-cluster.sh
    scripts/stop-cluster.sh
    scripts/health-check.sh
    scripts/create-topics.sh
    scripts/readiness-probe.sh
    scripts/performance-test.sh
    scripts/security-bootstrap.sh
    scripts/acl-bootstrap.sh
    scripts/environment-admission.sh
    stress-test/run_stress_test.sh
    tests/run_static.sh
    tests/unit/run_unit_tests.sh
    tests/unit/run_review_fix_tests.sh
    tests/unit/run_review_fix02_tests.sh
    tests/unit/run_kraft_unit_tests.sh
    tests/unit/run_kraft_review_fix_tests.sh
    tests/unit/run_kraft_review_fix02_tests.sh
    tests/unit/run_pr03_unit_tests.sh
    tests/unit/run_pr03_review_fix_tests.sh
    tests/unit/run_pr03_review_fix02_tests.sh
    tests/unit/run_pr03_final_closure_tests.sh
    tests/integration/run_integration_tests.sh
    tests/integration/run_kraft_integration_tests.sh
    tests/integration/run_pr03_isolation_tests.sh
    tests/integration/run_pr03_security_tests.sh
)

SYNTAX_ERR=0
for s in "${SHELL_SCRIPTS[@]}"; do
    if [ ! -f "$s" ]; then
        record_fail "T0.2 Missing expected script: ${s}"
        SYNTAX_ERR=1
        continue
    fi
    if ! bash -n "$s"; then
        record_fail "T0.2 bash -n failed for ${s}"
        SYNTAX_ERR=1
    fi
done
if [ "$SYNTAX_ERR" -eq 0 ]; then
    record_pass "T0.2 bash -n syntax validation (${#SHELL_SCRIPTS[@]} scripts)"
fi

# 3. Verify executable permissions on entry-point scripts
EXEC_ERR=0
for s in "${SHELL_SCRIPTS[@]}"; do
    if [ -f "$s" ] && [ ! -x "$s" ]; then
        record_fail "T0.3 Script is not executable: ${s}"
        EXEC_ERR=1
    fi
done
if [ "$EXEC_ERR" -eq 0 ]; then
    record_pass "T0.3 Executable permissions verified on all scripts"
fi

# 4. Verify no legacy unsafe patterns remain in hardened scripts/ (ignoring comment lines)
PATTERN_ERR=0
if grep -En '\(\([A-Za-z_][A-Za-z0-9_]*\+\+\)\)' scripts/*.sh scripts/lib/*.sh | grep -Ev '^[^:]+:[0-9]+:[[:space:]]*#'; then
    record_fail "T0.4 Found unsafe ((VAR++)) arithmetic under set -e in scripts/"
    PATTERN_ERR=1
fi
if grep -En '^[[:space:]]*GROUPS=' scripts/*.sh scripts/lib/*.sh; then
    record_fail "T0.4 Found reserved Bash GROUPS variable assignment in scripts/"
    PATTERN_ERR=1
fi
if grep -En 'grep -c.*\|\|[[:space:]]*echo' scripts/*.sh scripts/lib/*.sh | grep -Ev '^[^:]+:[0-9]+:[[:space:]]*#'; then
    record_fail "T0.4 Found unsafe 'grep -c || echo' numeric parsing in scripts/"
    PATTERN_ERR=1
fi
if grep -En 'kafka-metadata[[:space:]]+--bootstrap-server' scripts/*.sh | grep -Ev '^[^:]+:[0-9]+:[[:space:]]*#'; then
    record_fail "T0.4 Found unsupported KRaft kafka-metadata command in ZooKeeper scripts/"
    PATTERN_ERR=1
fi
if [ "$PATTERN_ERR" -eq 0 ]; then
    record_pass "T0.4 Confirmed baseline Bash/CLI anti-patterns absent from scripts/"
fi

# 5. Effective Compose validation (legacy zookeeper + plaintext kraft + secure kraft environments)
if KAFKA_RUNTIME=zookeeper ./scripts/compose.sh config --quiet && \
   KAFKA_RUNTIME=kraft ./scripts/compose.sh config --quiet && \
   ENVIRONMENT=integration ./scripts/compose.sh config --quiet && \
   ENVIRONMENT=resilience-lab ./scripts/compose.sh config --quiet; then
    record_pass "T0.5 Effective docker-compose.yml (zookeeper), docker-compose.kraft.yml (kraft), and docker-compose.kraft.security.yml (sasl_ssl) validated"
else
    record_fail "T0.5 Effective Compose validation failed for zookeeper, kraft, or secure kraft mode"
fi

# 6. Legacy preservation, Compose hygiene, & secret-leak guard
if git diff --quiet origin/master -- docker-compose.yml 2>/dev/null && \
   ! grep -Eq '^[[:space:]]*container_name:' docker-compose.yml docker-compose.kraft.yml docker-compose.kraft.security.yml && \
   ! grep -q 'MkU3OEVBNTcwNTJENDM2Qk' docker-compose.kraft.yml docker-compose.kraft.security.yml && \
   ! git ls-files | grep -Eq '\.(key|p12|jks|srl)$|_creds$|jaas.*\.conf$' && \
   ! git grep -q 'BEGIN [A-Z0-9 ]*PRIVATE KEY' -- ':!scripts/lib/security.sh' ':!tests/unit/run_pr03_unit_tests.sh' ':!tests/unit/run_pr03_review_fix02_tests.sh' ':!tests/configuration/test_pr03_effective_config.py' 2>/dev/null; then
    record_pass "T0.6 Scope & secret hygiene guard passed (legacy compose untouched, no fixed container_name, zero tracked keys/keystores)"
else
    record_fail "T0.6 Scope or secret hygiene guard failed"
fi

# 7. ShellCheck (if installed; record honestly as BLOCKED/NOT_RUN if unavailable)
if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck -x "${SHELL_SCRIPTS[@]}"; then
        record_pass "T0.7 ShellCheck static analysis passed"
    else
        record_fail "T0.7 ShellCheck reported warnings/errors"
    fi
else
    record_blocked "T0.7 ShellCheck NOT_RUN (shellcheck binary not installed in environment)"
fi

printf "\nT0 Summary: passed=%d failed=%d blocked=%d\n" "$PASS" "$FAIL" "$BLOCKED"
if [ "$FAIL" -gt 0 ]; then
    exit 1
fi
exit 0
