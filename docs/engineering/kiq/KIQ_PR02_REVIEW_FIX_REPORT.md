# KIQ-PR02 Review Fix Report (FIX01 — R01–R08 Remediation)

## 1. Executive Summary & Verdict

- **Remediation Assignment:** KIQ-PR02-FIX01 — KRaft Runtime Safety & Qualification Remediation (`R01`–`R08`)
- **Repository:** `https://github.com/PenHsuanWang/kafka-cluster-infra`
- **Verified `origin/master` Baseline:** `6aad04bd9ed7fc255563ed4ccf7066a0d4003d95` (`Merge pull request #2 from PenHsuanWang/fix/runtime-configuration-hardening`)
- **Feature Branch:** `feature/modern-kraft-runtime`
- **Reviewed Starting Feature HEAD:** `75e00d4c4b276aabde146f7e49b274e0742b113d`
- **Remediation Scope:** All eight review findings (`R01`–`R08`) remediated surgically while preserving the dedicated 3-controller / 3-broker KRaft topology (`confluentinc/cp-kafka:8.2.5`, static quorum, `RF=3`, `min.insync.replicas=2`), the untouched legacy ZooKeeper 7.5.0 runtime (`docker-compose.yml`), and all PR01 safety/configuration guarantees.
- **Verification Summary:**
  - `T0` Static Validation (`make test-static`): **6 PASS, 0 FAIL, 1 BLOCKED** (`T0.7` ShellCheck binary unavailable; 20 shell scripts validated)
  - `T1` Unit & Remediation Suites (`make test-unit`): **158 / 158 PASS, 0 FAIL** (`24` PR01 baseline + `42` PR01 FIX01 + `32` PR01 FIX02/Closure + `24` PR02 KRaft + **`36` PR02 FIX01**)
  - `T2` Effective Compose Configuration (`make test-config`): **27 / 27 PASS, 0 FAIL** (`12` legacy + `15` KRaft)
  - `T3/T4` Live Clean-Shell KRaft Runtime Qualification (`run_kraft_integration_tests.sh`): **0 PASS, 0 FAIL, 25 BLOCKED** (`exit 3`, `QUALIFICATION_PENDING`)
  - `T5` Separate Live Clean-Shell Legacy Qualification (`run_integration_tests.sh`): **0 PASS, 0 FAIL, 21 BLOCKED** (`exit 3`, `QUALIFICATION_PENDING`)
- **Final Verdict:** **`KIQ_PR02_IMPLEMENTED_QUALIFICATION_PENDING`**

---

## 2. R01–R08 Remediation Matrix

| Finding | Reproduction | Root cause | Correction | Regression evidence | Status |
|---|---|---|---|---|---|
| **R01 (P0)** — KRaft Restart and Storage Safety Boundary | `make restart` called `compose.sh restart` directly; `compose.sh` loaded persisted `cluster_id` without auditing all 6 volumes; Docker `restart: unless-stopped` invoked `/etc/confluent/docker/run` (`kafka-storage format --ignore-formatted`) outside operator storage verification | Mutating lifecycle paths (`restart`, low-level `compose.sh up/start/restart/run/create`, and container-level automatic restarts) bypassed `kiq_kraft_prepare_identity_and_storage` | Added read-only mounted `config/kraft/guarded-entrypoint.sh` to all 6 KRaft services in `docker-compose.kraft.yml` gated by `KIQ_KRAFT_ALLOW_INITIAL_FORMAT` (default `false`) plus a container-local one-time format marker (`/var/tmp/kiq-kraft-formatted.once`) that blocks auto-format on container restarts and verifies `meta.properties` (`cluster.id`, `node.id`); routed `make restart` through guarded `scripts/stop-cluster.sh restart` (`--require-initialized` pre-audit + ordered stop + guarded start); restricted `scripts/compose.sh` mutating subcommands (`up`, `start`, `restart`, `run`, `create`) in KRaft mode while preserving read-only/diagnostic commands | `KRF_R01_1`–`KRF_R01_6` (6/6 PASS), `KC13` (PASS), `T0.2`–`T0.6` (PASS) | **RESOLVED** |
| **R02 (P0)** — Fail-Closed Storage Inspection and Identity Persistence | Volume `ls -A` failure returned empty output and fell through to `EMPTY`; corrupt `meta.properties` fields were under-validated; `kiq_kraft_write_identity_record` failures during initial write or finalization were not explicitly propagated | Inspection shell snippet suppressed errors via `2>/dev/null` and defaulted to `EMPTY`; identity persistence helpers lacked explicit failure-propagation guards and lock/evidence preservation on finalization error | Rewrote `kiq_kraft_inspect_volume_metadata` in `scripts/lib/kraft-storage.sh` to classify `UNREADABLE`, `UNREADABLE_META`, `LIST_FAILED`, `CORRUPT_META` (validating `version=1`, 22-char Base64url `cluster.id`, numeric `node.id`), `NON_EMPTY_UNFORMATTED`, `EMPTY`, and `FORMATTED`; explicitly propagated initial and finalization identity-record write failures (`return 1`) and preserved the init lock + `initialized=false` evidence when finalization fails | `KRF_R02_1`–`KRF_R02_6` (6/6 PASS) | **RESOLVED** |
| **R03 (P0)** — Initialization Concurrency and Cross-Mode Ownership | Storage/identity inspection ran before acquiring the init lock; local lock files could not guard multi-operator init against a remote Docker daemon; `docker volume ls` failure in `standard` `kiq_verify_project_identity` was ignored | Lock acquisition happened late (after TOCTOU inspection window); remote daemons lacked an explicit single-authoritative-operator safeguard; `standard` ownership mode silently fell through on `docker volume ls` errors | Moved atomic `O_CREAT\|O_EXCL` daemon+project lock acquisition in `kiq_kraft_prepare_identity_and_storage` BEFORE all volume/identity checks so the full check-and-mutate interval is protected; added explicit remote-daemon single-authoritative-operator contract requiring `KIQ_CONFIRM_SINGLE_OPERATOR_INIT=true` for first initialization on non-local daemons; made `docker volume ls` in `kiq_verify_project_identity` (`scripts/lib/runtime.sh`) fail closed in BOTH `standard` and `strict` modes | `KRF_R03_1`–`KRF_R03_4` (4/4 PASS), `KU07`, `KU08`, `KU14` (PASS) | **RESOLVED** |
| **R04 (P1)** — Strict Metadata Quorum Health | Missing follower row, duplicate voter ID, unexpected voter ID, leader contradicting `describe --status`, or non-numeric `Lag` could pass or leave `controller_quorum` overwritten to `healthy` | `scripts/health-check.sh` accepted any non-empty replication row set, converted non-numeric lag softly, and overwrote `QUORUM_STATUS` sequentially without monotonicity | Added monotonic `set_quorum_status` (`healthy < degraded < unhealthy < unknown`) and strict replication-table validator in `scripts/health-check.sh` requiring exact expected voter IDs `{101, 102, 103}` (1 `Leader` matching `LeaderId` + 2 `Follower` rows; allowing broker `Observer` rows), rejecting missing/duplicate/unexpected voters, negative or non-numeric `Lag`, excessive lag (`> KRAFT_QUORUM_MAX_LAG`), replication query failures, and cross-controller leader disagreement | `KRF_R04_1`–`KRF_R04_9` (9/9 PASS), `KU15`, `KU16`, `KU22`, `KU23` (PASS) | **RESOLVED** |
| **R05 (P1)** — Separate Core and Auxiliary Preflight Requirements | `scripts/start-cluster.sh --core-only` invoked `scripts/preflight.sh` without core-only intent, causing missing optional `kafbat/kafka-ui` or `jmx-exporter` images to trigger `FATAL` and inflating memory/port budgets | Preflight lacked a `--core-only` / `PREFLIGHT_CORE_ONLY` switch separating mandatory Kafka runtime prerequisites from optional auxiliary services | Added `--core-only` and `PREFLIGHT_CORE_ONLY` to `scripts/preflight.sh` and propagated `--core-only` from `scripts/start-cluster.sh` and `tests/integration/run_kraft_integration_tests.sh`; in core-only mode optional UI/JMX images are reported as `auxiliary_images: WARNING` (never `FATAL`), memory budget checks core-only limits (`9216 MiB` vs `9984 MiB`), and host port checks validate the 6 core broker/JMX ports (vs 8 full), while mandatory Kafka image, storage, and daemon identity checks remain strictly enforced | `KRF_R05_1`–`KRF_R05_5` (5/5 PASS); live clean-shell preflight confirmed `core_only=true`, `memory_budget=9216 MiB`, `host_ports=6`, `auxiliary_images=WARNING` | **RESOLVED** |
| **R06 (P1)** — Transactional Isolation Qualification | `KraftTxProbe.java` exited after consuming the committed record + 1 poll without pinning partition or proving the aborted record was physically written on the inspected partition | Multi-partition placement or early poll termination could hide an unread aborted record and produce a false isolation PASS | Upgraded `tests/fixtures/KraftTxProbe.java` to write committed record (`offset 0`), aborted record (`offset 1`), and a post-abort committed sentinel barrier (`offset 2`) explicitly to partition `0`; executed a `read_uncommitted` positive control verifying `uncommitted_saw_aborted=true` on partition `0`; then consumed through the sentinel barrier under `read_committed` proving `committed_visible=true`, `sentinel_visible=true`, and `aborted_visible_read_committed=false`; pre-verified `java` and `/usr/share/java/kafka/kafka-clients-*.jar` in `run_kraft_integration_tests.sh` | `KRF_R06_1` (PASS), `KRF_R07_1` (`KI11` + `KI12` mocked harness PASS); live execution remains BLOCKED by Docker VM disk | **RESOLVED** |
| **R07 (P1)** — Strengthen Real Integration Assertions | `KI07`/`KI08` lacked full CID+payload verification; `KI10` lacked exact before/after committed offset capture; `KI17` inspected brokers only; `KI19` could fail on inherited `KIQ_COMPOSE_FILE` instead of ownership guard; `KI20` checked only volume count | Integration assertions left qualification gaps and could accept unintended rejection paths | Strengthened `tests/integration/run_kraft_integration_tests.sh`: `KI07` verifies persisted payload + Cluster ID after repeated startup; `KI08` verifies original Cluster ID + persisted payload after stop/start; `KI10` captures numeric committed consumer offset before `down`/`up`, asserts exact offset + topic configs after `up`; `KI17` inspects all 3 brokers + all 3 controllers; `KI19` clears `KIQ_COMPOSE_FILE` (`env -u`), asserts explicit `Cross-mode` ownership rejection, and verifies all 6 KRaft nodes remain running; `KI20` asserts zero disposable volumes, persisted identity file absent, and all unrelated pre-existing volumes intact; guarded `finalize_run`/`on_err_trap`/`on_sig_trap` against Bash 3.2 `set -E` command-substitution subshell firing (`BASH_SUBSHELL > 0`) | `KRF_R07_1` (PASS — full mocked KRaft integration runner verified all strengthened assertions and exited `3` with `PASS=23 FAIL=0 BLOCKED=2`) | **RESOLVED** |
| **R08 (P1)** — Identity Record Cleanup and Residual Evidence | `kiq_kraft_remove_identity_record` suppressed daemon ID query failures and `rm` errors; `stop-cluster.sh purge` could report success while leaving stale KRaft identity state | Identity cleanup lacked fail-closed daemon verification, exact ownership field matching, file-removal error propagation, and post-delete absence verification | Hardened `kiq_kraft_remove_identity_record` in `scripts/lib/kraft-storage.sh` to fail closed on daemon ID query failure, verify exact `(runtime_mode=kraft, docker_daemon_id, project, repo_root)` ownership before deleting (refusing and preserving mismatched records), propagate `rm` failure, and confirm file absence; updated `scripts/stop-cluster.sh purge` to report `PARTIAL PURGE FAILURE` (`exit 1`) and preserve recovery evidence if identity cleanup fails | `KRF_R08_1`–`KRF_R08_4` (4/4 PASS), `KU21` (PASS) | **RESOLVED** |

---

## 3. Exact Changed Files

- **New Files:**
  - `config/kraft/guarded-entrypoint.sh` — Container-level KRaft entrypoint safety gate blocking automatic-restart auto-formatting and validating `CLUSTER_ID`, `KAFKA_NODE_ID`, `meta.properties`, and directory readability.
  - `tests/unit/run_kraft_review_fix_tests.sh` — 36 executable remediation regression tests covering `R01`–`R08`.
  - `docs/engineering/kiq/KIQ_PR02_REVIEW_FIX_REPORT.md` — This remediation report.
- **Modified Runtime, Topology & Lifecycle Files:**
  - `docker-compose.kraft.yml` — Mounted `config/kraft/guarded-entrypoint.sh` read-only with `entrypoint`, `command: ["/etc/confluent/docker/run"]`, and `KIQ_KRAFT_ALLOW_INITIAL_FORMAT: ${KIQ_KRAFT_ALLOW_INITIAL_FORMAT:-false}` on all 6 KRaft services.
  - `Makefile` — Routed `make restart` through `./scripts/stop-cluster.sh restart`; added `tests/unit/run_kraft_review_fix_tests.sh` to `make test-unit`.
  - `scripts/compose.sh` — Removed unverified persisted-identity injection; restricted low-level mutating subcommands (`up`, `start`, `restart`, `run`, `create`) in KRaft mode while preserving read-only/diagnostic subcommands.
  - `scripts/stop-cluster.sh` — Added guarded `restart` action (`--require-initialized` pre-audit + ordered stop + `KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false` start); propagated `kiq_kraft_remove_identity_record` failure as `PARTIAL PURGE FAILURE` (`exit 1`).
  - `scripts/lib/runtime.sh` — Made `docker volume ls` in `kiq_verify_project_identity` fail closed in both `standard` and `strict` modes.
  - `scripts/lib/kraft-storage.sh` — Fail-closed volume inspection (`UNREADABLE`, `UNREADABLE_META`, `LIST_FAILED`, strict `CORRUPT_META`), lock-before-inspection covering full check-and-mutate interval, remote-daemon single-operator opt-in (`KIQ_CONFIRM_SINGLE_OPERATOR_INIT=true`), `--require-initialized` restart guard, explicit write/finalization error propagation with lock/evidence preservation, and ownership-verified fail-closed identity cleanup.
  - `scripts/health-check.sh` — Monotonic `set_quorum_status` and strict 3-voter replication-table validator (`{101, 102, 103}`, 1 Leader matching `LeaderId`, 2 Followers, Observer rows permitted, lag/duplicate/missing/unexpected rejection).
  - `scripts/preflight.sh` & `scripts/start-cluster.sh` — `--core-only` / `PREFLIGHT_CORE_ONLY` separation of mandatory core vs optional auxiliary images, memory, and ports.
- **Modified Test & Documentation Files:**
  - `tests/fixtures/KraftTxProbe.java` — Explicit partition `0`, committed + aborted + post-abort sentinel barrier, `read_uncommitted` positive control, and `read_committed` isolation check.
  - `tests/integration/run_kraft_integration_tests.sh` — `--core-only` preflight gate, strengthened `KI07`/`KI08`/`KI10`/`KI11`/`KI12`/`KI17`/`KI19`/`KI20` assertions, and Bash 3.2 `BASH_SUBSHELL` trap guard.
  - `tests/configuration/test_kraft_effective_config.py` — Updated `KC13` to verify read-only `guarded-entrypoint.sh` bind mount, `entrypoint`, and `KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false` on all 6 KRaft nodes.
  - `tests/unit/run_kraft_unit_tests.sh` — Updated `KU21` valid identity fixture with full ownership fields (`docker_daemon_id`, `project`, `repo_root`).
  - `tests/run_static.sh` — Added `config/kraft/guarded-entrypoint.sh` and `tests/unit/run_kraft_review_fix_tests.sh` (`20` shell scripts checked).
  - `docs/engineering/kiq/KIQ_PR02_ARCHITECTURE.md`, `KIQ_PR02_IMPLEMENTATION_REPORT.md`, `KIQ_PR02_QUALIFICATION_REPORT.md`.

---

## 4. Exact Verification Commands & Exit Codes

| Command | Result | Exit Code |
|---|---|---:|
| `git diff --check` | Clean (no whitespace/conflict markers) | `0` |
| `make test-static` | `T0`: **6 PASS, 0 FAIL, 1 BLOCKED** (`T0.7` ShellCheck unavailable; 20 scripts checked) | `0` |
| `make test-unit` | `T1`: **158 PASS, 0 FAIL** (`UT`: `24/24`, `RF`: `42/42`, `RF2+F01-F03`: `32/32`, `KU`: `24/24`, `KRF_R01-R08`: `36/36`) | `0` |
| `make test-config` | `T2`: **27 PASS, 0 FAIL** (`CT01`–`CT12`: `12/12`, `KC01`–`KC15`: `15/15`) | `0` |
| `KAFKA_RUNTIME=zookeeper make validate` | Effective ZooKeeper Compose config valid | `0` |
| `KAFKA_RUNTIME=kraft make validate` | Effective KRaft Compose config valid | `0` |
| `env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" ./tests/integration/run_kraft_integration_tests.sh` | Live KRaft preflight (`core_only=true`, `memory_budget=9216 MiB`, `host_ports=6`, `auxiliary_images=WARNING`, `docker_storage=UNKNOWN/BLOCKED`); `PASS=0 FAIL=0 BLOCKED=25` (`QUALIFICATION_PENDING`) | `3` |
| `env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" ./tests/integration/run_integration_tests.sh` | Separate live legacy preflight (`docker_storage=FATAL: 0 MiB available`); `PASS=0 FAIL=0 BLOCKED=21` (`QUALIFICATION_PENDING`) | `3` |

---

## 5. Re-Audited Acceptance Criteria (AC02-01 through AC02-38)

All 38 criteria were re-audited after `R01`–`R08` remediation. Criteria requiring live container execution remain explicitly **`BLOCKED`** — no mocked test was counted as live Kafka runtime evidence, and historical PR01 reports remain untouched.

- **PASS (`24 / 38`):** `AC02-01`–`AC02-12`, `AC02-15`, `AC02-16`, `AC02-20`, `AC02-21`, `AC02-30`, `AC02-32`–`AC02-38` (supporting evidence strengthened with `KRF_R01`–`KRF_R08` and updated `KC13` / `--core-only` preflight evidence).
- **BLOCKED (`14 / 38`):** `AC02-13`, `AC02-14`, `AC02-17`, `AC02-18`, `AC02-19`, `AC02-22`, `AC02-23`, `AC02-24`, `AC02-25`, `AC02-26`, `AC02-27`, `AC02-28`, `AC02-29`, `AC02-31` (pending live Docker host/VM with >= 20 GiB free storage and independent remote client VM for `KN03`).
- **FAIL (`0 / 38`):** None.

---

## 6. Remaining Environmental Blockers & Data Preservation

1. **Docker Desktop VM Storage Exhaustion:** `/dev/vda1` inside the workstation Docker Desktop VM has `0 MiB` free for broker UID `1000`, preventing live image pulls (`confluentinc/cp-kafka:8.2.5`) and broker/controller container startup.
2. **No Independent Remote Client VM:** Required for `KN03` (KRaft) and `NET03` (legacy).
3. **ShellCheck Unavailable:** `T0.7` remains `BLOCKED` on this workstation.

**Data-Preservation & Scope Confirmation:**
- `git diff origin/master -- docker-compose.yml` is empty (legacy runtime untouched).
- Zero global Docker pruning or deletion of unrelated user containers, images, networks, or volumes was performed.
- No ZooKeeper-to-KRaft migration, no weakening of `RF=3` / `min.insync.replicas=2`, no new CI workflows, and no PR03–PR12 scope introduced.
