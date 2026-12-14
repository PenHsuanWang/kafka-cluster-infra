# KIQ-PR01 Review Fix 02 Report — Final Runtime Safety & Qualification Remediation

## A. Executive Summary

- **Work Package:** KIQ-PR01-FIX02 + Final Targeted Closure (`R10`–`R15`, `F01`–`F03`)
- **Repository Baseline (`origin/master`):** `4703982a6c680094f94afbffdd4f679933850bcf`
- **Starting Feature HEAD (Reviewed Commit):** `12972c743b883ed84162cf6e791e2d8220561424` (second closure from `8ccf359ec0405e68ad241a1ad06c882c3e67ed43`)
- **Feature Branch:** `fix/runtime-configuration-hardening`
- **Implementation Status:** All second-round findings (`R10`–`R15`) and final targeted closure findings (`F01`–`F03`) resolved with executable failure-path regression tests (`tests/unit/run_review_fix02_tests.sh`: 32 tests), zero regressions in existing static (`T0`), unit (`UT01`–`UT24`, `RF_R01`–`RF_R09`), or effective configuration (`CT01`–`CT12`) suites (total `T1`: **98/98 PASS**).
- **Runtime Qualification Status:** Live Docker runtime qualification (`IT01`–`IT17`, `NET01`–`NET04`) remains **BLOCKED** by Docker Desktop VM `/dev/vda1` storage exhaustion (`0 MiB` free to broker UID `1000`) and absence of a second remote client VM (`NET03`). Unrelated user Docker resources remain untouched.
- **Overall Verdict:** **`KIQ_PR01_IMPLEMENTED_QUALIFICATION_PENDING`**

---

## B. Second-Round Findings Resolution Matrix (R10–R15)

| Finding | Reproduction | Correction | Regression Evidence | Status |
|---|---|---|---|---|
| **R10 — Global Integration Runner Finalization (P0)** | Under `set -euo pipefail`, unexpected command errors inside `IT10`/`IT11`/persistence setup bypassed `emit_final_summary_and_exit`, skipping cleanup and summary; redirected function failures could also silence trap stdout in Bash 3.2; `ERR` trap fired on `var="$(cmd)" \|\| rc=$?`. | Installed a single idempotent `finalize_run` handler covering normal exit, `ERR` (`set -Eeuo pipefail`), `EXIT`, `INT` (`130`), and `TERM` (`143`) with `FINALIZED=true` re-entry guard, saved original stdout on fd 3 (`exec 3>&1` / `exec 1>&3`), converted expected-nonzero checks to `if ...; then ... else ... fi`, saved diagnostic evidence before cleanup, bound `IT17` and automatic purge to verified run manifest, preserved manifest on cleanup failure, and documented manual recovery for uncatchable `SIGKILL`/host power loss. | `RF2_R10_1`–`RF2_R10_6`, `RF2_R10_8` (unexpected persist-create/stop/down errors, mid-run `SIGTERM` exit `143`, missing manifest guard, cleanup failure manifest preservation, single-execution count=1) | **RESOLVED** |
| **R11 — Uncertain Readiness Topic Ownership (P0)** | Previously, `topic_create` timeout (`rc=124`) checked `kafka-topics --list` and deleted `PROBE_TOPIC` if found — risking deletion of a pre-existing same-named topic without acknowledged creation ownership. | Added cryptographic collision-resistant Run ID (`secrets.token_hex(4)`), mandatory pre-creation `kafka-topics --list` collision guard (`topic_collision` aborts before `--create` with zero `--delete`), strict separation between `TOPIC_OWNED_ACKNOWLEDGED` (`--create` returned `0`) and `TOPIC_CREATE_UNCERTAIN` (`rc=124`), never auto-deleting unacknowledged topics (`uncertain_ownership_retained_for_manual_inspection`), and bounded polling verification of deletion completion. | `RF2_R11_1`–`RF2_R11_4`, `RF_R05_6`–`RF_R05_8` (pre-existing collision rejected, ambiguous create timeout retains without delete, delayed deletion succeeds, cleanup list error fails closed) | **RESOLVED** |
| **R12 — Strict Purge Ownership (P0)** | In `kiq_verify_project_identity strict`, containers missing `com.docker.compose.project.working_dir` were skipped by `[ -z "$dir_line" ] && continue`; failed `docker network inspect` was treated as absent network; volume-only projects (after `down`) lacked positive checkout-bound ownership verification. | Updated `kiq_verify_project_identity strict` to parse `{{.ID}}\|{{.Label "...working_dir"}}` and fail closed on missing labels, list networks via `network ls` first so failed `network ls`/`inspect` always aborts, added `kiq_verify_run_manifest` (`--run-manifest`/`--run-id`), and required positive ownership evidence for volume-only purges (verified containers, volume `working_dir`, verified run manifest, or explicit operator `--confirm-volume-only` while always rejecting conflicting `working_dir` labels). | `RF2_R12_1`–`RF2_R12_6` (missing container label, network `ls`/`inspect` failure, volume-only without evidence, different-checkout volume rejected even with `--confirm-volume-only`, missing manifest, valid verified purges) | **RESOLVED** |
| **R13 — Timeout & Docker Context Consistency (P1)** | Reproduced on macOS: when parent exited on `SIGTERM`, a `SIGTERM`-ignoring child survived (`pid 45179`) because `proc.wait()` returned early and skipped `os.killpg(..., SIGKILL)`; `kiq_detect_compose_cmd` version checks were unbounded; standalone `docker-compose` did not propagate `DOCKER_CONTEXT`. | Updated Python timeout backend to poll the entire owned process group (`os.killpg(pgid, 0)`) and unconditionally send `os.killpg(pgid, SIGKILL)` after grace period even if the leader exited (closing any retained stdout/stderr FDs); removed weak pure-Bash fallback (fails closed `exit 2` without `timeout`/`gtimeout`/`python3`); bounded `kiq_detect_compose_cmd` with `COMMAND_TIMEOUT_SECONDS`; resolved and propagated `DOCKER_HOST` from `docker context inspect` in standalone legacy Compose mode (failing closed if unresolvable). | `RF2_R13_1`–`RF2_R13_4` (surviving child killed on parent SIGTERM exit, FD-retaining child does not hang command substitution, hanging `compose version` returns `124`, context propagated in both plugin and legacy modes) | **RESOLVED** |
| **R14 — Authoritative Storage & Daemon Identity (P1)** | Reproduced: `preflight.sh` returned exit `0` when `docker_storage` was `UNKNOWN`; failed `docker context inspect` could fall back to assuming local `unix:///var/run/docker.sock`. | Resolved effective Docker endpoint strictly by Docker CLI precedence (`DOCKER_CONTEXT` -> `DOCKER_HOST` -> `context show`+`inspect`) without assuming `local_linux` on inspect failure (`daemon_topology="unknown"` disables client `df` and client `socket.bind()`); separated mandatory-precondition `UNKNOWN` (`mandatory_unknown`, fail-closed `verdict="BLOCKED"`, `exit 1`) from optional telemetry `UNKNOWN`; added explicit opt-in `PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true` recorded in JSON `"overrides"` (never bypassing confirmed insufficient storage `FATAL`). | `RF2_R14_1`–`RF2_R14_5` (failed context inspect, opaque endpoint, uncached image fail-closed + explicit override recorded, confirmed `0 GiB` remains `FATAL` even with override, `90 GiB` returns `PASS`) | **RESOLVED** |
| **R15 — Qualification Evidence Accuracy (P1)** | `NET04` accepted any nonzero exit code without asserting JSON `failed_stage`; `IT09` accepted any nonzero exit without verifying exact drift message or restoration; `SKIPPED` was not treated as incomplete; AC summary counts previously mixed implementation-only passes with unexecuted live runtime ACs. | Updated `NET04` to assert `rc == 1` and exact JSON `failed_stage` (`connect`/`advertised_endpoint` and `cluster_id` + `"Cluster ID mismatch"`); updated `IT09` to assert exact `DRIFT [low-latency-commands]: config 'retention.ms' expected='86400000', actual='123456789'` and verify restoration via `create-topics.sh --verify-only`; treated `SKIPPED` as `QUALIFICATION_PENDING` (`exit 3`); re-audited and corrected all `AC01`–`AC32` statuses and counts (`19 PASS`, `13 BLOCKED`, `0 FAIL`, exact sum `32`). | `RF2_R15_1`, `RF2_R15_2` (full mocked happy path verifying structured `NET04` JSON, exact `IT09` drift+restore, and `exit 3` while `NET03=BLOCKED`; `IT09` restoration failure caught) | **RESOLVED** |

---

## B.2 Final Targeted Closure Findings (F01–F03)

| Finding | Reproduction / Risk | Correction | Regression Evidence | Status |
|---|---|---|---|---|
| **F01 — Bind Run Manifest to Docker Daemon Identity (P0)** | A run manifest containing only `run_id`, `project`, and `repo_root` could match on a second Docker daemon B (different `DOCKER_CONTEXT`/`DOCKER_HOST`) if the same project name existed there. | Added `kiq_get_docker_daemon_id` (`docker info --format '{{.ID}}'`), recorded `docker_daemon_id` in the atomic exclusive run manifest, and updated `kiq_verify_run_manifest` (called before `IT17`, automatic cleanup, and manual `stop-cluster.sh purge --run-manifest`) to fail closed and preserve the manifest whenever `docker_daemon_id` is missing (legacy manifest), unverifiable, or mismatched. Legacy manifests without `docker_daemon_id` require manual operator verification of the target daemon followed by `--confirm-project <project> --confirm-volume-only`. | `RF3_F01_1` (daemon A manifest rejected on daemon B with zero mutations & manifest preserved), `RF3_F01_2` (legacy manifest & unverifiable daemon ID rejected), `RF2_R12_6` (matching daemon A succeeds) | **RESOLVED** |
| **F02 — Mandatory Daemon Identity Verification (P1)** | `daemon_identity=UNKNOWN` was previously recorded with `is_mandatory=false`, allowing startup approval (`exit 0`) when the storage probe succeeded or `PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true` was set. | Promoted `daemon_identity=UNKNOWN` in `scripts/preflight.sh` to a mandatory precondition (`is_mandatory=true`, `mandatory_unknown >= 1`, `verdict="BLOCKED"`, `exit 1`). `PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true` remains narrowly scoped to `docker_storage` and never bypasses unresolved daemon identity. | `RF3_F02_1` (unresolved daemon identity returns `BLOCKED` / `exit 1` even when `docker_storage=PASS` at `90 GiB` and `PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true`) | **RESOLVED** |
| **F03 — NET04 Negative Test Accuracy (P1)** | A missing client image, Docker runtime error, or broken CLI inside `NET04` could return `exit 1` with `failed_stage="connect"` and falsely pass the unreachable-endpoint negative test. | Added a baseline client-context pre-check in `NET04` executing `kafka-broker-api-versions` from the identical `confluentinc/cp-kafka:${KAFKA_VERSION}` Docker network client container against live `kafka-1:19092` before running negative probes (`--mode docker-net`); added structured `failure_reason` validation requiring genuine Kafka connectivity rejection evidence while explicitly rejecting Docker/image/tool prerequisite errors; preserved wrong-cluster-ID assertion. | `RF3_F03_1` (client/image prerequisite error on `NET04` produces `FAIL`, never false `PASS`), `RF2_R15_1` (valid Kafka rejection + wrong cluster ID passes `NET04`) | **RESOLVED** |

---

## C. Changed Files

- Runtime & Lifecycle Core: `scripts/lib/runtime.sh`, `scripts/compose.sh`, `scripts/stop-cluster.sh`, `scripts/readiness-probe.sh`, `scripts/preflight.sh`
- Integration & Regression Suites: `tests/integration/run_integration_tests.sh`, `tests/run_static.sh`, `tests/unit/run_unit_tests.sh`, `tests/unit/run_review_fix_tests.sh`, `tests/unit/run_review_fix02_tests.sh` (new), `Makefile`
- Documentation & Reports: `README.md`, `docs/engineering/kiq/KIQ_PR01_REVIEW_FIX02_REPORT.md` (new), `docs/engineering/kiq/KIQ_PR01_IMPLEMENTATION_REPORT.md`, `docs/engineering/kiq/KIQ_PR01_QUALIFICATION_REPORT.md`

---

## D. Re-Audited Acceptance Criteria (AC01–AC32 — Separating Implementation vs Runtime Qualification)

Per R15, acceptance criteria whose verification requires live Docker broker execution are strictly classified as **`BLOCKED`** until executed against a live cluster (never counted as fully `PASS` based on static or mocked tests alone).

| AC ID | Previous Status | Updated Status | Implementation / Mocked Evidence | Live Runtime Status |
|---|---|---|---|---|
| AC01 | PASS | **PASS** | Starting master SHA (`4703982a...`) & feature HEADs verified | N/A |
| AC02 | PASS | **PASS** | `CT01`–`CT08` PASS (rendered JSON) | N/A |
| AC03 | PASS | **PASS** | `CT10`, `UT12`, `RF_R02_6` PASS | N/A |
| AC04 | PASS | **PASS** | `UT08`, `UT09`, `CT09`, `RF_R02_1`–`RF_R02_5` PASS | N/A |
| AC05 | PASS | **PASS** | `CT02`, `CT03`, `CT07` PASS | N/A |
| AC06 | PASS | **PASS** | `CT01`–`CT03`, `CT07` PASS | N/A |
| AC07 | BLOCKED | **BLOCKED** | Runner & probe logic verified (`RF2_R15_1`) | `NET01`/`NET02` blocked by Docker VM `/dev/vda1` 0 MiB |
| AC08 | BLOCKED | **BLOCKED** | External mode verified (`UT24`, `RF_R05_1`–`8`) | `NET03` blocked (no independent remote VM) |
| AC09 | PASS | **PASS** | `T0.4`, `UT01` PASS | N/A |
| AC10 | PASS | **PASS** | `UT02`–`UT04`, `RF_R04_1`–`4`, `RF2_R13_1`–`4` PASS | N/A |
| AC11 | BLOCKED | **BLOCKED** | Startup orchestration verified (`UT02`, `RF2_R15_1`) | `IT01`–`IT03` blocked by Docker VM `/dev/vda1` 0 MiB |
| AC12 | PASS | **BLOCKED** | Health logic & error rejection PASS (`UT05`/`UT06`/`UT21`/`UT22`/`RF_R09_1`–`2`) | Live healthy cluster check (`IT04`) blocked by Docker VM storage |
| AC13 | PASS | **PASS** | `UT05`, `UT06`, `RF_R09_1` PASS (fail-closed `UNKNOWN`) | N/A |
| AC14 | BLOCKED | **BLOCKED** | Mocked outage PASS (`UT21`, `RF2_R15_1`) | Live `IT12` blocked by Docker VM storage |
| AC15 | BLOCKED | **BLOCKED** | Recovery loop verified (`RF2_R15_1`) | Live `IT13` blocked by Docker VM storage |
| AC16 | BLOCKED | **BLOCKED** | Probe end-to-end logic PASS (`UT02`, `RF2_R11_3`, `RF2_R15_1`) | Live `IT05` blocked by Docker VM storage |
| AC17 | PASS | **PASS** | `UT18`, `UT19`, `UT24`, `RF_R05_1`–`8`, `RF2_R11_1`–`4` PASS | N/A |
| AC18 | PASS | **BLOCKED** | Scoped cleanup & uncertain-create safety PASS (`UT18`, `UT20`, `RF2_R11_1`–`4`) | Live residual check (`IT15`) blocked by Docker VM storage |
| AC19 | PASS | **BLOCKED** | Effective Compose limits PASS (`CT04`, `CT08`, live `legacy-8g` preflight) | Live `docker inspect` (`IT14`) blocked by Docker VM storage |
| AC20 | PASS | **PASS** | Live `preflight.sh` caught real Docker VM `0 MiB` & subnet overlap + `RF_R08_1`–`5`, `RF2_R14_1`–`5` | Verified live |
| AC21 | PASS | **PASS** | `UT23`, `RF_R08_1`, `RF2_R14_1`–`3` PASS | N/A |
| AC22 | PASS | **PASS** | `CT11` PASS (RF=3, min ISR=2, auto-create=false preserved) | N/A |
| AC23 | BLOCKED | **BLOCKED** | Non-volume-deletion contract PASS (`UT14`, `RF2_R15_1`) | Live persistence (`IT10`, `IT11`, `IT16`) blocked by Docker VM storage |
| AC24 | PASS | **BLOCKED** | Fail-closed purge & ownership guards PASS (`UT13`/`UT15`/`UT16`/`RF_R03_1`–`6`/`RF2_R12_1`–`6`, live `make clean`) | Live disposable volume purge (`IT17`) blocked by Docker VM storage |
| AC25 | PASS | **BLOCKED** | Mocked drift & restore PASS (`UT17`, `RF2_R15_1`, `RF2_R15_2`) | Live `IT09` blocked by Docker VM storage |
| AC26 | PASS | **PASS** | `CT01` PASS | N/A |
| AC27 | PASS | **PASS** | `CT01`, `UT08`, verified multi-arch image pulls & digests | Verified live |
| AC28 | PASS | **PASS** | `RF_R09_3`, `RF_R09_4` PASS | N/A |
| AC29 | BLOCKED | **BLOCKED** | `T0` (6/6 + 1 blocked), `T1` (98/98), `T2` (12/12) PASS | Live `T3`/`T4` (21 tests) blocked by Docker VM storage |
| AC30 | PASS | **PASS** | Docs & reports aligned with exact implemented behavior | N/A |
| AC31 | PASS | **PASS** | `T0.6`, `docker-compose.kraft.yml` untouched | N/A |
| AC32 | PASS | **PASS** | Pushed strictly to `origin/fix/runtime-configuration-hardening` | Verified live |

**Exact Re-Audited Totals:** `PASS=19`, `BLOCKED=13`, `FAIL=0`, `NOT_RUN=0`, `SKIPPED=0` (Total = `32`).

---

## E. Resource Ownership, Blockers & Scope Compliance

- **Resource Ownership & Cleanup:** All integration-test purges are bound to an atomic per-run manifest (`O_CREAT|O_EXCL`) validated before `IT17` and inside `finalize_run`; cleanup failures preserve the manifest and return `exit 1`; strict manual purges reject missing container `working_dir` labels, network inspection errors, conflicting-checkout volumes, and unconfirmed volume-only projects.
- **Remaining Environmental Blockers:**
  1. Docker Desktop VM `/dev/vda1` exhausted (`0 MiB` free to broker UID `1000`).
  2. Default `172.25.0.0/16` subnet overlaps existing unrelated `redis_default` network on this host.
  3. No independent remote client VM available for `NET03`.
  4. `shellcheck` unavailable (`T0.7` remains `BLOCKED` / `NOT_RUN`).
- **Scope Compliance:** Confluent `7.5.0`, 3 brokers, 3 ZooKeeper nodes, `RF=3`, `min.insync.replicas=2`, `docker-compose.kraft.yml` untouched, zero global Docker pruning, zero unrelated user data deleted, no PR/merge/tag created.
- **Final Verdict:** **`KIQ_PR01_IMPLEMENTED_QUALIFICATION_PENDING`**
