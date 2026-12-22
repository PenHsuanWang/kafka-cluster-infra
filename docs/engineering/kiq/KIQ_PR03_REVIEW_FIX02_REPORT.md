# KIQ-PR03-FIX02 Review Remediation Report — Security State Consistency & Integration Contract Closure

## 1. Executive Summary & Git Baseline

| Field | Value |
|---|---|
| **Work Package** | `KIQ-PR03-FIX02` — Security State Consistency & Integration Contract Closure |
| **Repository** | `https://github.com/PenHsuanWang/kafka-cluster-infra` |
| **Default Branch (`origin/master`)** | `24ed0046807a1101371fa84cc27e783ff145f1be` (verified unchanged) |
| **Feature Branch** | `feature/environment-isolation-security` |
| **Reviewed Starting HEAD** | `c17b52c69f37f7d0bd4ce8fdefc6a17d344c4611` |
| **Remediation Verdict** | **`KIQ_PR03_IMPLEMENTED_QUALIFICATION_PENDING`** |
| **GATE-01 Decision** | **`GATE_01_QUALIFICATION_PENDING`** (live Docker/VM runtime qualification remains blocked) |

---

## 2. Findings Resolution Matrix (`R10`–`R15`)

| Finding | Reproduction | Root Cause | Correction | Regression Evidence | Status |
|---|---|---|---|---|---|
| **R10** (P0) Disposable Run Manifest Contract Compatibility | Running the PR03 manifest writer followed by real `kiq_verify_run_manifest()` / `stop-cluster.sh purge --run-manifest` failed with `manifest missing owned_by_current_run=true`. | Both PR03 integration runners implemented ad-hoc manifest writers omitting `owned_by_current_run=true` and `runtime_mode`, while `FIX01` mocked `stop-cluster.sh` with a stub. | Added authoritative shared `kiq_write_run_manifest()` and `kiq_remove_owned_run_manifest()` in `scripts/lib/runtime.sh` emitting `owned_by_current_run=true`, `runtime_mode`, `run_id`, `project`, `repo_root`, and verified `docker_daemon_id`, immediately validating every newly created manifest via `kiq_verify_run_manifest()`; migrated both PR03 runners to the shared helper. | `PR3F2_R10_1` (shared writer -> real verifier), `PR3F2_R10_2` (cross-component PR03 runner -> real `stop-cluster.sh` guarded purge) | **RESOLVED** |
| **R11** (P0) Preserve Foreign & Pre-existing Run Manifests | On `IT_RUN_ID` collision with an existing run manifest, `check_disposable_project_clean` exited `2`, and `finalize_run` hit `elif [ -f "$SEC_RUN_MANIFEST" ]` and deleted the pre-existing file. | Runners did not track per-project manifest creation ownership separately from the target manifest path and swallowed `rm -f` failures. | Added per-project `<X>_MANIFEST_CREATED` flags set strictly after exclusive `kiq_write_run_manifest()` succeeds; finalizer removes a manifest ONLY when `<X>_MANIFEST_CREATED=true` via `kiq_remove_owned_run_manifest()` (verifying current-run & daemon ownership before unlink and propagating removal failures as `CLEANUP_FAILED=true`, `exit 1`); preserves current-run manifests on cleanup failure and preserves original signal/error exit status. | `PR3F2_R11_1`–`PR3F2_R11_6` (6/6 PASS: pre-existing preservation, exclusive-create failure, 1-of-2 isolation collision, partial startup real purge, cleanup failure preservation, foreign/unlink guard) | **RESOLVED** |
| **R12** (P0) Durable Credential State Transitions & Serialization | Interrupting `--revoke-user` after `kafka-configs --delete-config` left no revocation record on disk so the next `--apply` recreated the revoked user; ACL commands did not acquire the shared lifecycle lock. | Revocation state was written only after Kafka mutations succeeded, and `acl-bootstrap.sh` lacked lifecycle lock acquisition and pre-mutation state validation. | Acquired shared daemon+project lifecycle lock in `scripts/acl-bootstrap.sh` (supporting verified nested re-entry from `start-cluster.sh` without deadlock), validated environment manifest & schema-v2 `principal-state.json` ownership/permissions before mutation, and implemented crash-safe 4-state transitions (`ACTIVE`, `REVOCATION_PENDING`, `REVOKED`, `REENROLLMENT_PENDING`) persisting pending intent BEFORE Kafka mutation and finalizing ONLY after re-querying Kafka. Normal `--apply` reconciles `REVOCATION_PENDING -> REVOKED` idempotently and refuses silent activation of `REENROLLMENT_PENDING`. | `PR3F2_R12_1`–`PR3F2_R12_8` (8/8 PASS: state-write failure, post-SCRAM failure, restart after interrupted revoke, concurrent lock contention, nested startup lock re-entry, interrupted re-enroll guard, explicit recovery, foreign/malformed/world-readable state) | **RESOLVED** (unit verified; live `ES17` `BLOCKED`) |
| **R13** (P1) Complete Environment Identity Validation | An initialized KRaft manifest with empty or malformed `cluster_id` or altered external/auxiliary published ports passed `kiq_env_validate_manifest()`. | `kiq_env_validate_manifest()` skipped Cluster ID validation when empty and only type-checked `published_ports` without comparing against active effective ports. | Enforced non-empty valid 22-char base64url `cluster_id` (excluding banned example ID) for initialized KRaft manifests and KRaft identity consistency checks; compared complete effective expected `published_ports` (external + auxiliary in plaintext) against persisted inventory rejecting unauthorized drift; added explicit validated `kiq_env_update_ports_manifest()` for authorized port transitions. | `PR3F2_R13_1`–`PR3F2_R13_5` (5/5 PASS) | **RESOLVED** |
| **R14** (P1) Managed ACL History & Post-Apply Verification | Removing an application or renaming a principal in `principals.yml` dropped the old principal from the managed set leaving active ACLs; unrecognized `kafka-acls --list` lines were ignored; `--apply` did not re-query live state before returning success. | Managed set derived solely from current policy, permissive line parser, and missing post-apply verification query. | Persisted `managed_principals_history` and `managed_acls` in `principal-state.json` so removed applications, renamed principals, and narrowed namespaces are detected and reconciled (SCRAM + ACLs removed) while unrelated administrator-owned ACLs (`User:ext-auditor`) remain untouched; enforced strict fail-closed `kafka-acls --list` parsing; added mandatory post-apply live SCRAM & ACL re-query verification before persisting state or returning `0`. | `PR3F2_R14_1`–`PR3F2_R14_6` (6/6 PASS), upgraded stateful `EU25` (PASS) | **RESOLVED** (unit verified; live `ES16` `BLOCKED`) |
| **R15** (P1) Container Secret Access & Complete Truststore Validation | Injecting a rogue 2nd CA certificate into `kafka.truststore.p12` bypassed `openssl x509` (which reads only the first PEM block); preflight did not verify container UID `1000` read access to mounted secrets. | Single-cert `openssl x509` inspection and missing container runtime readability probe. | Added `kiq_sec_validate_truststore_anchors()` enumerating EVERY PEM certificate in node & client PKCS12 truststores and rejecting any unexpected additional CA (unless explicitly allowlisted via `KIQ_EXTRA_TRUSTED_CA_FINGERPRINTS`); added `kiq_sec_verify_container_secret_access()` (wired into `scripts/preflight.sh`) checking container runtime user readability without weakening permissions or printing secret contents, returning `BLOCKED` (`exit 3` / `UNKNOWN`) when the Kafka image is uncached. | `PR3F2_R15_1`–`PR3F2_R15_5` (5/5 PASS) | **RESOLVED** (unit verified; live container check `BLOCKED` by uncached image) |

---

## 3. Cross-Component Regression Evidence (`tests/unit/run_pr03_review_fix02_tests.sh`)

Every FIX02 regression exercises real repository implementations across both sides of the contract boundary (mocking only external Docker/Kafka CLIs):
- **Manifest writer -> runtime verifier -> guarded purge:** `kiq_write_run_manifest` -> `kiq_verify_run_manifest` -> real `scripts/stop-cluster.sh purge` -> `kiq_remove_owned_run_manifest` (`PR3F2_R10_1`, `PR3F2_R10_2`, `PR3F2_R11_4`, `PR3F2_R11_5`).
- **Revocation state machine -> bootstrap reconciliation:** `acl-bootstrap.sh --revoke-user` -> `REVOCATION_PENDING` -> `acl-bootstrap.sh --apply` -> `REVOKED` -> `--reenroll-user` -> `REENROLLMENT_PENDING` -> `ACTIVE` (`PR3F2_R12_1`–`PR3F2_R12_8`).
- **ACL CLI output -> strict parser -> managed-history reconciliation -> post-apply verification:** (`PR3F2_R14_1`–`PR3F2_R14_6`, upgraded stateful `EU25`).
- **Environment descriptor -> port/Cluster ID contract validator:** (`PR3F2_R13_1`–`PR3F2_R13_5`).
- **PKCS12 truststore enumeration & container secret access -> security-bootstrap & preflight:** (`PR3F2_R15_1`–`PR3F2_R15_5`).

---

## 4. Changed Files in FIX02

### Modified Files
- `scripts/lib/runtime.sh` (`R10`, `R11`: `kiq_write_run_manifest`, `kiq_remove_owned_run_manifest`)
- `tests/integration/run_pr03_isolation_tests.sh` (`R10`, `R11`)
- `tests/integration/run_pr03_security_tests.sh` (`R10`, `R11`)
- `scripts/acl-bootstrap.sh` (`R12`, `R14`)
- `scripts/lib/environment.sh` (`R13`)
- `scripts/lib/security.sh` (`R15`)
- `scripts/preflight.sh` (`R15`)
- `tests/unit/run_pr03_unit_tests.sh` (upgraded stateful `EU25` mock for `R14`)
- `tests/run_static.sh` (31 scripts)
- `Makefile` (wires `run_pr03_review_fix02_tests.sh` into `test-unit`)
- `docs/engineering/kiq/KIQ_PR03_ARCHITECTURE.md`, `KIQ_PR03_IMPLEMENTATION_REPORT.md`, `KIQ_PR03_QUALIFICATION_REPORT.md`, `KIQ_GATE01_QUALIFICATION_REPORT.md`, `README.md`

### New Files
- `tests/unit/run_pr03_review_fix02_tests.sh` (32 cross-component regressions for `R10`–`R15`)
- `docs/engineering/kiq/KIQ_PR03_REVIEW_FIX02_REPORT.md`

---

## 5. Final Security Boundary Closure (`F01`–`F03`, Reviewed HEAD `77cd5f72`)

Following the third independent review of `KIQ-PR03`, three targeted security-boundary closures were implemented without broad refactoring:

| Finding | Priority | Root Cause | Correction | Executable Regressions | Status |
|---|---|---|---|---|---|
| **F01** Established Principal State Preservation | P0 | `validate_principal_state_file()` returned `0` whenever `principal-state.json` was missing, without distinguishing authorized first bootstrap (`state=initializing`) from an established environment (`state=initialized` or existing managed Kafka SCRAM/ACLs), risking recreation of previously revoked credentials. | Enforced fail-closed missing-state rejection for established environments (`state=initialized` manifest OR live managed Kafka SCRAM/ACLs detected in standalone mode) BEFORE any Kafka mutation with explicit state-recovery instructions; preserved authorized new and interrupted first-bootstrap recovery (`state=initializing`); enforced strict schema-v2 required fields and cross-field consistency (`principals`, `revoked_principals`, `managed_principals_history`, `managed_acls`); confirmed `principal-state.json` preservation across `--replace-certs` and `--import-dir`. | `PR3F3_F01_1`–`PR3F3_F01_5` (`5/5 PASS`, zero unauthorized Kafka mutations) | **RESOLVED** |
| **F02** Interrupted Re-enrollment Actual Access State | P1 | Local `REENROLLMENT_PENDING` status prevented normal `--apply` activation, but partial/complete SCRAM and ACL mutations already applied in Kafka could remain active if re-enrollment failed mid-way or right before `ACTIVE` persistence. | Explicitly distinguished local credential lifecycle state (`status`) from observed/compensated Kafka access state (`kafka_access_state`: `VERIFIED_ACTIVE`, `VERIFIED_REVOKED`, `COMPENSATED_REVOKED`, `RESIDUAL_ACCESS_POSSIBLE`) without claiming atomicity between local JSON and Kafka metadata; added best-effort `compensate_failed_reenrollment()` removing residual SCRAM and ACLs after failure at SCRAM, partial-ACL, post-verify, or pre-ACTIVE persistence stages and re-querying Kafka to record exact outcome; added pre-reconciliation on subsequent guarded `--reenroll-user` and idempotent cleanup on `--revoke-user`. | `PR3F3_F02_1`–`PR3F3_F02_5` (`5/5 PASS`, verified against actual mocked Kafka users/ACLs) | **RESOLVED** |
| **F03** Complete Mounted Secret Validation Coverage | P1 | `kiq_sec_verify_container_secret_access()` checked only 2 of 6 nodes (`kafka-controller-1`, `kafka-1`), `kiq_sec_validate_environment_security()` did not validate per-principal truststores under `clients/by-principal/`, `preflight.sh` had `DAEMON_UUID` unassigned, and `KIQ_SEC_CONTAINER_ACCESS_CMD` could produce an indistinguishable `PASS` during qualification. | Extended mounted secret access validation to ALL 6 nodes (`kafka-controller-1..3`, `kafka-1..3`); extended `kiq_sec_validate_environment_security()` to validate every issued per-principal directory, properties, and complete PKCS12 trust-anchor inventory while preserving `0700`/`0600` private permissions; populated `DAEMON_UUID` in `scripts/preflight.sh`; tagged mock hook output explicitly as `EVIDENCE_SOURCE=MOCK_TEST_HOOK (NOT_LIVE_RUNTIME)` and rejected test hooks in `preflight.sh` `"qualification"` mode (`UNKNOWN` / `mock_test_hook_rejected`, never `PASS`), preserving `UNKNOWN` / `BLOCKED` (`live_runtime_blocked`) when the Kafka image is uncached. | `PR3F3_F03_1`–`PR3F3_F03_5` (`5/5 PASS`) | **RESOLVED** |

### Additional Closure Files
- **Modified:** `scripts/acl-bootstrap.sh`, `scripts/lib/security.sh`, `scripts/preflight.sh`, `tests/unit/run_pr03_review_fix02_tests.sh`, `tests/run_static.sh`, `Makefile`, `docs/engineering/kiq/KIQ_PR03_ARCHITECTURE.md`, `KIQ_PR03_IMPLEMENTATION_REPORT.md`, `KIQ_PR03_QUALIFICATION_REPORT.md`, `KIQ_PR03_REVIEW_FIX02_REPORT.md`, `KIQ_GATE01_QUALIFICATION_REPORT.md`, `README.md`
- **New:** `tests/unit/run_pr03_final_closure_tests.sh` (`15/15 PASS`, bringing total unit/regression coverage to **307/307 PASS** across 10 suites and **43/43 PASS** effective config tests)

### Documentation & Exit-Code Clarifications
- **Remote VM vs Transactional Authorization:** `ES15` qualifies scoped transactional authorization (`AC03-32`), **not** independent remote-VM connectivity. Independent remote secure client connectivity is `T6` / `AC03-43` (alongside `NET03` and `KN03`).
- **Direct Script vs Makefile Exit Codes:** Direct integration scripts (`./tests/integration/run_*.sh`) return `0` (all mandatory cases passed), `1` (test or cleanup failure), `2` (usage or pre-mutation collision rejection), or `3` (`QUALIFICATION_PENDING` when mandatory cases remain `BLOCKED`). Invoking those targets through GNU `make` (`make test-integration-*`) wraps any nonzero recipe exit code (including `3`) into Make's standard recipe-failure exit code `2`.

---

## 6. Scope Compliance & Remaining Blockers

- **Preserved:** Legacy `docker-compose.yml` (`7.5.0`) untouched; Confluent `8.2.5` 3-controller + 3-broker static KRaft topology, `RF=3`, `min.insync.replicas=2`, `StandardAuthorizer` deny-by-default, shared lifecycle lock, and all `R01`–`R15` fixes preserved.
- **Unresolved Runtime Blockers:** Local Docker Desktop lacks cached Kafka images (`confluentinc/cp-kafka:8.2.5`, `confluentinc/cp-kafka:7.5.0`, `confluentinc/cp-zookeeper:7.5.0`) causing mandatory `docker_storage` `UNKNOWN` (`verdict=BLOCKED`) and keeping live container secret-access verification `BLOCKED`, has `11948 MiB` RAM (below the `18432 MiB` dual-cluster requirement for `EI01`–`EI10`), lacks an independent remote client VM (`T6` / `AC03-43`, `NET03`, `KN03`), and lacks `shellcheck` (`T0.7`).
- **GATE-01:** Remains **`GATE_01_QUALIFICATION_PENDING`** until all 74 live Docker tests and independent remote-VM verification execute and pass on an authorized qualification host.
