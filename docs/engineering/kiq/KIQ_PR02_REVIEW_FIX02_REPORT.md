# KIQ-PR02 Review Fix02 Report (FIX02 — R09–R12 Lifecycle Safety Closure)

## 1. Executive Summary & Verdict

- **Remediation Assignment:** KIQ-PR02-FIX02 — Targeted Lifecycle Safety Closure (`R09`–`R12`)
- **Repository:** `https://github.com/PenHsuanWang/kafka-cluster-infra`
- **Verified `origin/master` Baseline:** `6aad04bd9ed7fc255563ed4ccf7066a0d4003d95` (`Merge pull request #2 from PenHsuanWang/fix/runtime-configuration-hardening`)
- **Feature Branch:** `feature/modern-kraft-runtime`
- **Starting Reviewed Feature HEAD:** `5221177d3e10d29f325ab542d327e33571c777c7`
- **Scope:** Narrowly scoped second-round remediation closing all four findings (`R09`–`R12`) while preserving Confluent `8.2.5`, three dedicated KRaft controllers (`101`–`103`), three dedicated brokers (`1`–`3`), static quorum, `RF=3`, `min.insync.replicas=2`, untouched legacy ZooKeeper `7.5.0` (`docker-compose.yml`), guarded entrypoint architecture, and all prior `R01`–`R08` improvements.
- **Verification Summary:**
  - `T0` Static Validation (`make test-static`): **6 PASS, 0 FAIL, 1 BLOCKED** (`T0.7` ShellCheck unavailable; `21` shell scripts checked)
  - `T1` Unit & Remediation Suites (`make test-unit`): **185 / 185 PASS, 0 FAIL** (`24` PR01 baseline + `42` PR01 FIX01 + `32` PR01 FIX02/Closure + `24` PR02 KRaft + `36` PR02 FIX01 + `24` PR02 FIX02 `R09`–`R12` + **`3` Final Lifecycle Boundary Closure `F01`–`F02`**)
  - `T2` Effective Compose Configuration (`make test-config`): **27 / 27 PASS, 0 FAIL** (`12` legacy + `15` KRaft)
  - `T3/T4` Live Clean-Shell KRaft Runtime Gate (`run_kraft_integration_tests.sh`): **0 PASS, 0 FAIL, 25 BLOCKED** (`exit 3`, `QUALIFICATION_PENDING`)
  - `T5` Separate Live Clean-Shell Legacy Gate (`run_integration_tests.sh`): **0 PASS, 0 FAIL, 21 BLOCKED** (`exit 3`, `QUALIFICATION_PENDING`)
- **Final Verdict:** **`KIQ_PR02_IMPLEMENTED_QUALIFICATION_PENDING`**

---

## 2. R09–R12 Remediation Matrix

| Finding | Reproduction | Root cause | Correction | Regression evidence | Status |
|---|---|---|---|---|---|
| **R09 (P0)** — Compose Wrapper Mutation Restrictions | `scripts/compose.sh down -v`, `scripts/compose.sh down --volumes`, `scripts/compose.sh rm`, or leading global option bypasses (`scripts/compose.sh -p foo down -v`) passed past the 5-command KRaft-only blacklist directly to Docker Compose | `scripts/compose.sh` used an incomplete KRaft-only mutation blacklist (`up\|start\|restart\|run\|create`) on `$1` without rejecting leading Compose global flags or destructive `down -v`/`rm` shortcuts | Replaced the blacklist in `scripts/compose.sh` with a strict documented supported-command allowlist enforced **before** Docker invocation in both `zookeeper` and `kraft` modes: read-only/diagnostic (`config`, `ps`, `logs`, `images`, `top`, `port`, `version`, `ls`, `events`), image preparation (`pull`), and privileged administrative access (`exec` — explicitly documented as privileged, not a read-only security boundary). Rejected leading global Compose options (`-*`), all mutating/volume-removing commands (`down`, `down -v`, `down --volumes`, `rm`, `up`, `start`, `stop`, `restart`, `run`, `create`, `kill`, `pause`, `unpause`, `scale`, `cp`, `attach`, `watch`, `build`, `push`), and `-v`/`--volumes`/`--remove-orphans` flags on non-`exec` commands. Documented clearly that the wrapper guards repository workflows without claiming to restrict direct Docker daemon administrators | `KRF2_R09_1`–`KRF2_R09_5` (5/5 PASS), `KRF_R01_5` (PASS), `T0.5` (PASS) | **RESOLVED** |
| **R10 (P0)** — Lifecycle Lock and Pre-Mutation Ownership | Concurrent `start` vs `purge` or `restart` vs `down` could race because only first-time initialization held `.init.lock`; `stop-cluster.sh purge` validated the persisted KRaft identity record only after `compose down` and `docker volume rm` had already deleted volumes | Lifecycle operations did not share one exclusive lock, nested `restart -> start` had no verified re-entrancy contract, and identity-record ownership verification ran only during post-volume cleanup (`kiq_kraft_remove_identity_record`) | Unified one daemon+project-scoped atomic `O_CREAT\|O_EXCL` lifecycle lock (`kiq_kraft_acquire_lifecycle_lock` / `kiq_kraft_release_lifecycle_lock` on `<state>/identities/<daemon_id>/<project>.init.lock`) across KRaft `start`, `restart`, `stop`, `down`, and `purge` in `scripts/lib/kraft-storage.sh`, `scripts/start-cluster.sh`, and `scripts/stop-cluster.sh`. Added verified nested lock re-entrancy via random per-lock `owner_token` (`KIQ_KRAFT_LOCK_HELD_FILE` + `KIQ_KRAFT_LOCK_OWNER_TOKEN`) so `restart -> start` never deadlocks while forged tokens are rejected. Never auto-removes an existing lock; emits explicit manual stale-lock recovery steps. Added pre-mutation `kiq_kraft_verify_identity_record_ownership` BEFORE `compose down` and revalidation before `docker volume rm` so mismatched checkout, daemon, project, runtime mode, or unreadable/malformed identity records abort with **zero destructive operations**. Explicitly propagated lock-release ownership/unlink failures | `KRF2_R10_1`–`KRF2_R10_8` (8/8 PASS), `KU14`, `KU21`, `KRF_R02_5`, `KRF_R03_1`, `KRF_R08_1`–`KRF_R08_4` (PASS) | **RESOLVED** |
| **R11 (P1)** — Marker Persistence and Ordered Restart Failures | In `config/kraft/guarded-entrypoint.sh`, writing the container-local restart guard marker on an initialized node ignored errors via `2>/dev/null \|\| true`; in `scripts/stop-cluster.sh`, `restart` and `down` ran `compose stop ... >/dev/null 2>&1 \|\| true`, suppressing broker/controller stop failures and passing unstarted auxiliary services | Suppressed marker creation error could leave an initialized container without automatic-restart protection; suppressed `compose stop` errors allowed ordered restart to proceed to controller stop or `start-cluster.sh` after broker stop failed/timed out | Removed `2>/dev/null \|\| true` from `config/kraft/guarded-entrypoint.sh` so marker persistence failures (or non-regular marker paths) on initialized nodes fail closed (`exit 1`) before exec'ing Confluent's entrypoint. Replaced suppressed stops in `scripts/stop-cluster.sh` with fail-closed `kiq_stop_kraft_ordered`: queries actual project containers, skips never-started optional auxiliary services cleanly (supporting `--core-only` deployments), stops running brokers while controllers remain up, **aborts immediately** with full diagnostics and exact nonzero exit code (`124`/other) before stopping controllers or invoking `start-cluster.sh` if broker stop fails, and aborts before `start-cluster.sh` if controller stop fails | `KRF2_R11_1`–`KRF2_R11_6` (6/6 PASS), `KRF_R01_1`–`KRF_R01_6` (PASS) | **RESOLVED** |
| **R12 (P1)** — Exact Consumer Offset Qualification | `parse_group_committed_offset_sum` summed numeric offsets across all partitions, allowing swapped partition offsets with identical sums (e.g., `0->1, 1->0` vs `0->0, 1->1`) or duplicate rows to produce a false `KI10` PASS | Aggregate summing discarded partition identity, group verification, and duplicate/malformed row validation | Replaced `parse_group_committed_offset_sum` in `tests/integration/run_kraft_integration_tests.sh` with `parse_group_committed_offsets`, producing a deterministic sorted canonical JSON mapping `{"group":"...","offsets":{"0":1,...},"topic":"..."}` after validating exact group match, non-negative integer partition IDs, absence of duplicate partitions, valid integer/`-` offsets, absence of Kafka CLI errors, and at least one committed positive offset (`>= 1`). Compared complete pre-down and post-up canonical mappings byte-for-byte in `KI10` while preserving topic config and payload assertions | `KRF2_R12_1`–`KRF2_R12_5` (5/5 PASS), `KRF_R07_1` (PASS) | **RESOLVED** |
| **F01** — Cross-Runtime Lifecycle Serialization | Simultaneous `KAFKA_RUNTIME=zookeeper` and `KAFKA_RUNTIME=kraft` lifecycle commands targeting the same `COMPOSE_PROJECT_NAME` could race because only KRaft acquired the daemon+project lifecycle lock | `start-cluster.sh` and `stop-cluster.sh` gated lifecycle lock acquisition behind `KAFKA_RUNTIME=kraft` and acquired the lock after initial `kiq_verify_project_identity` | Extended the existing daemon+project-scoped atomic `O_CREAT\|O_EXCL` lifecycle lock (`scripts/lib/kraft-storage.sh`, now recording `runtime_mode`) to BOTH `zookeeper` and `kraft` modes in `scripts/start-cluster.sh` and `scripts/stop-cluster.sh`; acquired the lock **before** mandatory ownership checks and runtime mutation, and revalidated cross-mode ownership under the lock right before container startup and before purge volume deletion while preserving KRaft nested `restart -> start` re-entrancy, legacy storage/default behavior, and the documented single-authoritative-operator limitation | `KRF2_F01_1`, `KRF2_F01_2` (2/2 PASS), all 98 PR01 + 84 PR02 existing regressions PASS | **RESOLVED** |
| **F02** — Core-Only Restart Interface | `Makefile` exposed only full `make restart` without an explicit core-only restart entry point | No `restart-core` target or `CORE_ONLY` propagation in `Makefile`, and legacy `stop-cluster.sh restart` did not narrow to `$KIQ_REQUIRED_SERVICES` when `--core-only` was requested | Added explicit documented `make restart-core` (`./scripts/stop-cluster.sh restart --core-only`) and optional `CORE_ONLY=true make restart` in `Makefile` while preserving full-deployment `make restart`; updated `stop-cluster.sh restart --core-only` to restart only required core services without requiring or starting optional Kafka UI or JMX Exporter in both `kraft` and `zookeeper` modes | `KRF2_F02_1` (PASS — verified KRaft `make restart-core`, `CORE_ONLY=true make restart`, full `make restart` preservation, and ZooKeeper `make restart-core`) | **RESOLVED** |

---

## 3. Exact Changed Files

- **Runtime, Entrypoint & Lifecycle:**
  - `scripts/compose.sh` — Strict supported-command allowlist, leading option bypass rejection, pre-Docker `down -v`/`down --volumes` blocking, documented privileged `exec` boundary (`R09`).
  - `scripts/lib/kraft-storage.sh` — Unified daemon+project exclusive lifecycle lock with verified `owner_token` re-entrancy, manual stale-lock recovery diagnostics, fail-closed lock-release verification, and pre-mutation `kiq_kraft_verify_identity_record_ownership` (`R10`).
  - `scripts/start-cluster.sh` — Acquires shared KRaft lifecycle lock before storage verification/mutation and propagates lock-release failures on exit (`R10`).
  - `scripts/stop-cluster.sh` — Acquires shared KRaft lifecycle lock across `stop`/`restart`/`down`/`purge`, validates persisted identity ownership before any destructive mutation and revalidates before volume deletion, replaces suppressed stops with fail-closed `kiq_stop_kraft_ordered`, and supports `--core-only` restart (`R10`, `R11`).
  - `config/kraft/guarded-entrypoint.sh` — Fails closed (`exit 1`) if container-local restart guard marker persistence fails on an initialized node (`R11`).
- **Tests & Tooling:**
  - `tests/integration/run_kraft_integration_tests.sh` — Replaced aggregate offset sum with exact canonical `(group, topic, partition -> offset)` mapping comparison in `KI10` (`R12`).
  - `tests/unit/run_kraft_review_fix02_tests.sh` (new) — 24 executable regression tests covering `R09`–`R12`.
  - `tests/unit/run_kraft_review_fix_tests.sh` — Aligned `KRF_R08_3` mid-purge read-only trigger with pre-mutation locking and aligned `KRF_R07_1` `KI10` canonical-mapping assertion.
  - `Makefile` & `tests/run_static.sh` — Registered `tests/unit/run_kraft_review_fix02_tests.sh` in `make test-unit` and `T0` static checks (`21` scripts).
- **Documentation & Engineering Reports:**
  - `README.md`, `docs/engineering/kiq/KIQ_PR02_ARCHITECTURE.md`, `KIQ_PR02_IMPLEMENTATION_REPORT.md`, `KIQ_PR02_QUALIFICATION_REPORT.md`, `KIQ_PR02_REVIEW_FIX02_REPORT.md` (new).

---

## 4. Exact Verification Commands & Exit Codes

| Command | Result | Exit Code |
|---|---|---:|
| `git diff --check` | Clean (no whitespace/conflict markers) | `0` |
| `make test-static` | `T0`: **6 PASS, 0 FAIL, 1 BLOCKED** (`T0.7` ShellCheck unavailable; `21` scripts checked) | `0` |
| `make test-unit` | `T1`: **185 PASS, 0 FAIL** (`UT`: `24/24`, `RF`: `42/42`, `RF2+F01-F03`: `32/32`, `KU`: `24/24`, `KRF`: `36/36`, **`KRF2_R09-R12 + F01-F02`: `27/27`**) | `0` |
| `make test-config` | `T2`: **27 PASS, 0 FAIL** (`CT01`–`CT12`: `12/12`, `KC01`–`KC15`: `15/15`) | `0` |
| `KAFKA_RUNTIME=zookeeper make validate` | Effective ZooKeeper Compose config valid | `0` |
| `KAFKA_RUNTIME=kraft make validate` | Effective KRaft Compose config valid | `0` |
| `env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" ./tests/integration/run_kraft_integration_tests.sh` | Live KRaft preflight (`2026-12-14T18:16:31Z`, `core_only=true`, `memory_budget=9216 MiB`, `host_ports=6`, `docker_storage=UNKNOWN/BLOCKED`); `PASS=0 FAIL=0 BLOCKED=25` | `3` |
| `env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" ./tests/integration/run_integration_tests.sh` | Separate live legacy preflight (`2026-12-14T18:16:45Z`, `docker_storage=FATAL: 0 MiB available`); `PASS=0 FAIL=0 BLOCKED=21` | `3` |

---

## 5. Re-Audited Acceptance Criteria (AC02-01 through AC02-38)

All lifecycle, ownership, storage, and qualification criteria were re-audited after `R09`–`R12`:
- **PASS (`24 / 38`):** `AC02-01`–`AC02-12`, `AC02-15`, `AC02-16`, `AC02-20`, `AC02-21`, `AC02-30`, `AC02-32`–`AC02-38` (now backed by `R09` Compose allowlist, `R10` shared lifecycle lock & pre-mutation identity verification, `R11` fail-closed marker persistence & ordered shutdown, `F01`–`F02` closure, and `185/185` `T1` + `27/27` `T2`).
- **BLOCKED (`14 / 38`):** `AC02-13`, `AC02-14`, `AC02-17`, `AC02-18`, `AC02-19`, `AC02-22`, `AC02-23`, `AC02-24` (offset check strengthened via `R12` `KRF2_R12_1`–`KRF2_R12_5`; live execution still blocked by disk), `AC02-25`, `AC02-26`, `AC02-27`, `AC02-28`, `AC02-29`, `AC02-31` (live disposable KRaft purge still blocked by disk).
- **FAIL (`0 / 38`):** None.

---

## 6. Actual Runtime Blockers & Scope Compliance

- **Remaining Blockers:**
  1. Docker Desktop VM `/dev/vda1` storage exhaustion (`0 MiB` free for broker UID `1000`, preventing live image pull and container startup; unrelated user Docker resources preserved untouched).
  2. No independent remote client VM (`KN03`/`NET03`).
  3. `shellcheck` binary not installed on workstation (`T0.7` `BLOCKED`).
- **Scope Compliance:**
  - `git diff origin/master -- docker-compose.yml` is empty.
  - Confluent `8.2.5`, 3 controllers (`101`–`103`), 3 brokers (`1`–`3`), static quorum, `RF=3`, `min.insync.replicas=2`, legacy ZooKeeper `7.5.0`, and all `R01`–`R08` improvements preserved.
  - Zero global Docker pruning, zero deletion of unrelated resources, no Kafka upgrade, no ZooKeeper-to-KRaft migration, no new CI workflows, and no PR03–PR12 functionality.
