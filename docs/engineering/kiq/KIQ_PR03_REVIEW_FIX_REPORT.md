# KIQ-PR03-FIX01 Review Remediation Report — Security Boundary, Identity Lifecycle & Qualification

## 1. Executive Summary & Git Baseline

| Field | Value |
|---|---|
| **Work Package** | `KIQ-PR03-FIX01` — Security Boundary, Identity Lifecycle & Qualification Remediation |
| **Repository** | `https://github.com/PenHsuanWang/kafka-cluster-infra` |
| **Default Branch (`origin/master`)** | `24ed0046807a1101371fa84cc27e783ff145f1be` (verified unchanged) |
| **Feature Branch** | `feature/environment-isolation-security` |
| **Reviewed Starting HEAD** | `f14ec87e33f9bb3313d636ccdd4599bed75b2e20` (8 commits, 38 changed files) |
| **Remediation Verdict** | **`KIQ_PR03_IMPLEMENTED_QUALIFICATION_PENDING`** |
| **GATE-01 Status** | **`GATE_01_QUALIFICATION_PENDING`** (live Docker/VM qualification remains blocked) |

---

## 2. Findings Resolution Matrix (`R01`–`R09`)

| Finding | Reproduction | Root Cause | Correction | Regression Evidence | Status |
|---|---|---|---|---|---|
| **R01** (P0) Independent Live Identity for Lab Admission | Calling `scripts/environment-admission.sh --observed-cluster-id <manifest_cid>` returned `ALLOW` even when Kafka was unreachable or returned a different live Cluster ID. | `environment-admission.sh` skipped the live Kafka query whenever `--observed-cluster-id` was non-empty. | Converted `--expected-cluster-id` (and deprecated alias `--observed-cluster-id`) strictly into an assertion checked against an independent bounded live `kafka-metadata-quorum describe --status` query against the authenticated controller endpoint; rejects unreachable/empty/malformed/mismatched live IDs; marks JSON output `ephemeral_decision: true` and `revalidation_required: true`. | `PR3F_R01_1`–`PR3F_R01_6` (6/6 PASS), `EU27`–`EU29` (3/3 PASS) | **RESOLVED** (unit/static verified; live `ES18` `BLOCKED`) |
| **R02** (P0) TLS Principal & Infrastructure Auth Consistency | Generated node certificates carried `/CN=<node>/O=KIQ/OU=<project>`, while `KAFKA_SUPER_USERS` listed `User:CN=<node>` without `KAFKA_SSL_PRINCIPAL_MAPPING_RULES`, and `principals.example.yml` permitted overriding `admin`/`broker` away from `KAFKA_SUPER_USERS`. | Missing Kafka 4.2 `ssl.principal.mapping.rules`, inconsistent CN-only `super.users`, and unreserved infrastructure principal names in policy parser. | Standardized `-subj "/O=KIQ/OU=${project}/CN=${node}"`, configured `KAFKA_SSL_PRINCIPAL_MAPPING_RULES` (`RULE:^CN=([a-zA-Z0-9._-]+)(,.*)?$/$1/,RULE:^.*,CN=([a-zA-Z0-9._-]+)(,.*)?$/$1/,DEFAULT`) and canonical `KAFKA_SUPER_USERS` (`User:kafka-controller-1..3;User:kafka-1..3;User:kiq-broker;User:kiq-admin`) across all 6 KRaft nodes; reserved infrastructure names and enforced DN-to-principal validation in `scripts/lib/security.sh`. | `PR3F_R02_1`–`PR3F_R02_4` (4/4 PASS), `EC12` (PASS) | **RESOLVED** (config/unit verified; live quorum `ES01`/`ES02` `BLOCKED`) |
| **R03** (P0) Environment Ownership Before Mutation | `start-cluster.sh` wrote environment manifest and generated secrets before `kiq_verify_project_identity` and KRaft Cluster ID consistency checks; malformed sibling manifests were skipped with `continue`; `stop`/`down`/`restart` did not validate existing secure manifests; `state=initialized` was set before ACL/health/readiness. | Late ownership checks, permissive sibling parser, missing silent-adoption guard, and premature manifest finalization. | Moved `kiq_verify_project_identity` and `kiq_env_prepare_manifest` (with `kiq_env_reject_unmanaged_adoption`, resource inventory validation, fail-closed sibling parser, and pre-start KRaft identity cross-check) before any state/secret mutation under the lifecycle lock; enforced existing manifests on `stop`/`restart`/`down`/`purge`; deferred `state=initialized` until after ACL bootstrap, strict health, and readiness succeed. | `PR3F_R03_1`–`PR3F_R03_6` (6/6 PASS), `EU05`–`EU12` (8/8 PASS) | **RESOLVED** |
| **R04** (P0) Immutable CA & Safe Security Material Lifecycle | Removing `ca.key`, `ca.crt`, or `secrets_dir` on an initialized cluster caused `--init` to generate a brand-new CA; `--import-dir` and `--replace-certs` mutated live files without staging or lifecycle locking. | Missing initialized-environment check, in-place overwrite during import/replace, and unguarded standalone `security-bootstrap.sh`. | Added `kiq_sec_is_environment_initialized` and partial-CA rejection so initialized/partial environments fail closed instead of regenerating CAs; acquired shared daemon+project lifecycle lock and offline-cluster check in `security-bootstrap.sh`; staged and validated all generation, replacement, and import material in a temporary directory before atomic swap, preserving previous valid material on failure. | `PR3F_R04_1`–`PR3F_R04_7` (7/7 PASS), `EU19` (PASS) | **RESOLVED** |
| **R05** (P0) Disposable Qualification Ownership & Cleanup | `run_pr03_isolation_tests.sh` and `run_pr03_security_tests.sh` lacked pre-existing state/container/volume/network collision rejection, created no daemon-bound run manifests, only cleaned up after `STARTED=true`, suppressed purge errors with `\|\| true`, and invoked bare `docker`. | Incomplete port of PR01/PR02 hardened disposable integration runner patterns to PR03 runners. | Added pre-mutation clean-project checks rejecting pre-existing containers/volumes/networks/manifests/identities/secrets (`exit 2`), daemon+project-bound run manifests (`--run-manifest`/`--run-id`), `ATTEMPTED` tracking before `start-cluster.sh`, diagnostics capture before cleanup, fail-closed cleanup failure propagation preserving manifests, idempotent `EXIT`/`INT`/`TERM` finalization, and context-bound `kiq_docker_timeout` across all Docker calls. | `PR3F_R05_1`–`PR3F_R05_5` (5/5 PASS), clean-shell `EI`/`ES` `exit 3` (`CLEANUP_FAILED=false`) | **RESOLVED** |
| **R06** (P1) Durable Revocation & Exact ACL Policy Verification | Revoked users were recreated on next `acl-bootstrap.sh --apply`; `kafka-configs --alter` received storage-format `salt=`/`saltedpassword=` syntax; `--verify` checked only `User:<name>` substring presence; `--apply` never removed obsolete managed ACLs. | No durable revocation state, wrong `kafka-configs` SCRAM format, coarse substring verification, and add-only ACL loop. | Added durable `${SECRETS_DIR}/credentials/principal-state.json`, rejected reserved infra revocation (`exit 2`), switched dynamic SCRAM provisioning to Kafka 4.2 `--add-config-file /dev/stdin` (`SCRAM-SHA-512=[iterations=...,password=...]`, off argv & redacted), added explicit `--reenroll-user <u1> --confirm-reenroll <u1>`, and implemented exact 7-field ACL tuple parser/verifier/reconciler preserving unrelated admin ACLs. | `PR3F_R06_1`–`PR3F_R06_7` (7/7 PASS), `EU25` (PASS) | **RESOLVED** (unit verified; live `ES16`/`ES17` `BLOCKED`) |
| **R07** (P1) Complete Secret Validation & Residual Cleanup | `DNS:kafka-1` matched `DNS:kafka-10` via substring check; PKCS12 store contents/passwords were never opened; missing `tls-metadata.json` was skipped; all clients shared one mounted directory; purge ignored foreign secret ownership and swallowed `rm -rf` errors. | Substring SAN check, optional metadata check, shallow file checks, shared client mount, and `\|\| kiq_log_warn` in purge. | Implemented exact parsed SAN token sets, CA cert/key correspondence + `CA:TRUE` check, mandatory `tls-metadata.json` binding, OpenSSL PKCS12 keystore/truststore password + SHA-256 fingerprint validation, isolated `clients/by-principal/<principal>/` mounts, pre-purge secret ownership validation, and fail-closed `kiq_sec_remove_env_secrets_dir` (`PARTIAL PURGE FAILURE` on failure). | `PR3F_R07_1`–`PR3F_R07_7` (7/7 PASS), `EU15`–`EU22` (8/8 PASS) | **RESOLVED** |
| **R08** (P1) Real Security & Isolation Test Accuracy | `ES15` unconditionally emitted `PASS`; `ES04`/`ES05`/`ES08` accepted overly generic failures; `ES14` tested only delete; `ES17` lacked revocation check; `ES18` passed `--observed-cluster-id`; `EI06`/`EI07`/`EI09` lacked multi-record ranges, concurrent probes, and full sibling verification. | Placeholder assertions and coarse negative checks in live integration scripts. | Extended `KraftTxProbe.java` with backward-compatible `SASL_SSL` properties and `--expect-tx-auth-denied` mode; wired real `ES15` authorized/unauthorized tx checks, specific error classification for `ES04`/`ES05`/`ES08`, delete+alter in `ES14`, durable revocation + restart + re-enrollment in `ES17`, live Cluster ID admission in `ES18`, multi-record + cross-env CA rejection in `EI06`, concurrent background probes during lab stop/restart in `EI07`, exact sibling inventory in `EI09`, and bounded timeouts on all live commands. | `PR3F_R08_1`–`PR3F_R08_3` (3/3 PASS) | **RESOLVED** (live execution `BLOCKED` by host storage) |
| **R09** (P1) Restore Original Acceptance Criteria Traceability | `KIQ_PR03_QUALIFICATION_REPORT.md` had condensed/renumbered `AC03-01`–`AC03-44` and marked several runtime-dependent criteria `PASS`. | Rewritten AC descriptions during initial PR03 reporting instead of preserving the verbatim PR03 task contract. | Restored the exact verbatim original `AC03-01`–`AC03-44` requirements in `KIQ_PR03_QUALIFICATION_REPORT.md` with separate Static / Unit / Config / Live Kafka / Remote VM columns and re-audited every status truthfully (`19 PASS`, `25 BLOCKED`, `0 FAIL`). | Report audit verified | **RESOLVED** |

---

## 3. Changed Files in FIX01

### Modified Files
- `docker-compose.kraft.security.yml` (`R02`)
- `scripts/environment-admission.sh` (`R01`)
- `scripts/lib/environment.sh` (`R03`)
- `scripts/lib/security.sh` (`R02`, `R04`, `R07`)
- `scripts/security-bootstrap.sh` (`R04`)
- `scripts/acl-bootstrap.sh` (`R06`)
- `scripts/start-cluster.sh` (`R03`)
- `scripts/stop-cluster.sh` (`R03`, `R07`)
- `scripts/preflight.sh` (`R07`)
- `tests/fixtures/KraftTxProbe.java` (`R08`)
- `tests/integration/run_pr03_isolation_tests.sh` (`R05`, `R08`)
- `tests/integration/run_pr03_security_tests.sh` (`R05`, `R08`)
- `tests/configuration/test_pr03_effective_config.py` (`R02`)
- `tests/unit/run_pr03_unit_tests.sh` (`R01` live mock alignment for `EU28`)
- `tests/run_static.sh` (30 scripts)
- `Makefile` (wires `run_pr03_review_fix_tests.sh` into `test-unit`)
- `docs/engineering/kiq/KIQ_PR03_ARCHITECTURE.md`, `KIQ_PR03_IMPLEMENTATION_REPORT.md`, `KIQ_PR03_QUALIFICATION_REPORT.md`, `KIQ_GATE01_QUALIFICATION_REPORT.md` (`R09`)

### New Files
- `tests/unit/run_pr03_review_fix_tests.sh` (45 executable regressions for `R01`–`R08`)
- `docs/engineering/kiq/KIQ_PR03_REVIEW_FIX_REPORT.md`

---

## 4. Secret-Safe Diagnostic Policy & Scope Compliance

- **Secret-Safe Diagnostics:** All error outputs from `acl-bootstrap.sh`, `security-bootstrap.sh`, `stop-cluster.sh`, and disposable integration diagnostics pass through `kiq_sec_redact_stream` (verified by `EU23` and `PR3F_R06_7`). Dynamic SCRAM provisioning uses `--add-config-file /dev/stdin` so passwords never appear on process `argv`. Zero private keys, keystores, or real credentials are tracked in Git (`T0.6`).
- **Scope Compliance:** Legacy `docker-compose.yml` (`7.5.0`) untouched; Confluent `8.2.5` 3-controller + 3-broker static KRaft topology and durability baseline (`RF=3`, `min.insync.replicas=2`) preserved; zero PR04–PR12 features, zero global Docker pruning, zero unrelated resource deletion, and zero release tags created.
- **Unresolved Runtime Blockers:** Docker Desktop `/var/lib/docker` storage exhaustion (`0 MiB` free for UID 1000), uncached `confluentinc/cp-kafka:8.2.5`, unavailable independent remote client VM, and missing `shellcheck` binary.
