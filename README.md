# Kafka Cluster Infrastructure (KIQ-PR01, KIQ-PR02 & KIQ-PR03)

> **Qualification Scope:** Multi-environment Apache Kafka infrastructure supporting isolated development, integration, performance, and resilience-lab deployments across two explicitly selected runtimes:
> - **Modern KRaft Runtime (`KAFKA_RUNTIME=kraft`):** Confluent Platform `8.2.5` (Apache Kafka `4.2`, Java 17+, 3 dedicated controllers + 3 dedicated brokers, static 3-voter quorum). Supports both `PLAINTEXT` (`local-dev`) and hardened **`SASL_SSL` (`CONTROLLER:SSL` mTLS + `SCRAM-SHA-512` + `StandardAuthorizer` deny-by-default)** via `docker-compose.kraft.security.yml`.
> - **Legacy ZooKeeper Runtime (`KAFKA_RUNTIME=zookeeper`, default):** Confluent Platform `7.5.0` (3 ZooKeeper nodes + 3 Kafka brokers; preserved unchanged for backward compatibility and existing data safety; rejects unsupported `sasl_ssl` rather than silently downgrading).
>
> **Architecture & Security Notices:**
> - **Single Failure Domain:** Running all containers on a single Docker host is suitable for development, integration testing, and controlled lab qualification — **not** production high availability or physical resource isolation.
> - **Security Modes:** Named `integration`, `resilience-lab`, and `performance` environments default to `KAFKA_SECURITY_MODE=sasl_ssl` (zero `PLAINTEXT` listeners, zero unauthenticated JMX host ports, optional unsecured auxiliary UI/exporter excluded by default). Omitted `ENVIRONMENT` and `local-dev` preserve loopback `127.0.0.1` `PLAINTEXT` defaults for trusted local development.
> - **No Automatic Migration:** Legacy ZooKeeper and modern KRaft deployments use independent project identities, subnets, and persistent volumes. Cross-mode operations fail closed and never migrate, adopt, or mutate foreign-mode data.

---

## Architecture

### Modern Dedicated KRaft Runtime (`KAFKA_RUNTIME=kraft`, `docker-compose.kraft.yml`)

- **3 dedicated KRaft controllers** (`kafka-controller-1..3`, node IDs `101..103`) — Static 3-voter metadata quorum (`101@kafka-controller-1:9093,102@kafka-controller-2:9093,103@kafka-controller-3:9093`). Controller ports are **not published** to the host.
- **3 dedicated Kafka brokers** (`kafka-1..3`, node IDs `1..3`) — Rack-aware placement (`confluentinc/cp-kafka:8.2.5`, Apache Kafka `4.2`, Community EOS `2027-03-04`).
- **6 independent persistent volumes:** `kraft-controller-1..3-metadata` + `kraft-broker-1..3-data`.
- **Persistent Cluster ID:** Generated once per authorized project via `kafka-storage random-uuid`, persisted per Docker daemon/project outside Git, and verified against all 6 `meta.properties` files before container start so damaged/missing metadata can never trigger silent auto-reformatting.
- **Optional auxiliary services (pinned tags):**
  - **Kafbat Kafka UI** (`kafbat/kafka-ui:v1.5.1`) — Kafka 4.x/KRaft-compatible web UI on `http://127.0.0.1:8080` (zero ZooKeeper config).
  - **JMX Exporter** (`bitnamilegacy/jmx-exporter:1.4.0`) — Metrics endpoint on `http://127.0.0.1:5556/metrics`.

### Legacy ZooKeeper Runtime (`KAFKA_RUNTIME=zookeeper`, default, `docker-compose.yml`)

- **3 ZooKeeper nodes** (`zookeeper-1..3`, `confluentinc/cp-zookeeper:7.5.0`) + **3 Kafka brokers** (`kafka-1..3`, `confluentinc/cp-kafka:7.5.0`).
- **9 original persistent volumes:** `zookeeper-1..3-{data,logs}` + `kafka-1..3-data`.
- **Optional auxiliary services:** `provectuslabs/kafka-ui:v0.7.2` and `bitnamilegacy/jmx-exporter:1.4.0`.

### Shared Durability Baseline (Both Runtimes)

- `default.replication.factor = 3`
- `min.insync.replicas = 2`
- `offsets.topic.replication.factor = 3`
- `transaction.state.log.replication.factor = 3`
- `transaction.state.log.min.isr = 2`
- `auto.create.topics.enable = false`
- `unclean.leader.election.enable = false`

### Deferred Work Packages

Phase I (**PR01** Runtime Hardening, **PR02** Dedicated KRaft, **PR03** Environment Isolation & Security) establishes the infrastructure foundation. Observability stacks (**PR04**), administrator toolkit (**PR05**), continuous workload/integrity engine (**PR06**), fault injection & chaos scenarios (**PR07–PR09**), performance qualification (**PR10**), and disaster recovery runbooks (**PR11–PR12**) remain deferred to Phase II–IV.

---

## Prerequisites & Resource Profiles

- **Docker Engine** 20.10+ and **Docker Compose v2+** (`docker compose` preferred; standalone `docker-compose` v2+ supported with `DOCKER_CONTEXT` propagation; v1.x rejected).
- **Python 3.10+** (standard library only, required for JSON output, effective configuration tests, and portable stdin-safe process-group timeout enforcement).
- **Fresh Docker host image preparation:** Run `KAFKA_RUNTIME=kraft make pull` (or `make pull` for legacy) before `make preflight` so daemon-side volume storage capacity can be authoritatively verified without needing `PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true`.

| Profile | Broker Heap / Limit / CPU | KRaft Controller Heap / Limit / CPU | ZooKeeper Heap / Limit | Suggested Host/VM RAM |
|---|---:|---:|---:|---:|
| `local-dev` (default) | `1G` / `2G` / `2.0` | `512M` / `1G` / `1.0` | `256M` / `512M` | 8–12 GiB |
| `integration` | `2G` / `3584M` / `2.0` | `1G` / `2G` / `1.0` | `512M` / `1G` | 16–24 GiB |
| `performance` | `4G` / `6G` / `4.0` | `2G` / `4G` / `2.0` | `1G` / `2G` | 32–64 GiB |
| `legacy-8g` (historical) | `8G` / `10G` / `4.0` | `2G` / `4G` / `2.0` | `1G` / `2G` | 40–64 GiB |

> These are initial engineering presets, not validated production minimum hardware requirements; verify available memory and Docker daemon storage with `make preflight`.

---

## Configuration Contract & Precedence

All runtime scripts resolve configuration through `scripts/lib/runtime.sh` without executing `.env` files as shell code and enforce an explicit configuration-key allowlist (`KIQ_SUPPORTED_CONFIG_KEYS`).

**Precedence (highest to lowest):**
1. Explicit process environment variables (e.g., `ENVIRONMENT=integration PROFILE=integration make start`)
2. Explicit environment file (`ENV_FILE=/path/to/custom.env`)
3. Named environment preset (`ENVIRONMENT=local-dev|integration|resilience-lab|performance` -> `config/environments/<ENVIRONMENT>.env`)
4. Named resource preset (`PROFILE=local-dev|integration|performance|legacy-8g` -> `config/profiles/<PROFILE>.env`)
5. Repository root `.env` (non-secret local defaults; see `.env.example`)
6. Fallback defaults in `docker-compose.yml` / `docker-compose.kraft.yml` / `docker-compose.kraft.security.yml`

### Independent Reference Environments (`ENVIRONMENT`)

| Environment | Default Runtime | Default Security | Fault Policy | Project | Subnet | Broker Ports |
|---|---|---|---|---|---|---|
| `local-dev` | `zookeeper` / `kraft` | `plaintext` | `deny` | `kiq-local-dev` | `172.26.0.0/16` | `9092–9094` |
| `integration` | `kraft` | `sasl_ssl` | `deny` | `kiq-integration` | `172.27.0.0/16` | `19092–19094` |
| `resilience-lab` | `kraft` | `sasl_ssl` | `allow_authorized` | `kiq-resilience-lab` | `172.28.0.0/16` | `29092–29094` |
| `performance` | `kraft` | `sasl_ssl` | `deny` | `kiq-performance` | `172.29.0.0/16` | `39092–39094` |

Each environment persists a non-secret manifest under `${KIQ_STATE_DIR:-~/.kiq}/environments/<daemon_id>/<project>.json` preventing silent relabeling (`integration` -> `resilience-lab`), security downgrades (`sasl_ssl` -> `plaintext`), or cross-environment subnet/port/volume collisions.

Verify effective rendered configuration at any time:
```bash
KAFKA_RUNTIME=zookeeper make validate
KAFKA_RUNTIME=kraft make validate
ENVIRONMENT=integration make validate
ENVIRONMENT=resilience-lab make validate
```

---

## Quick Start (Secure KRaft Environments — PR03)

```bash
# 1. Generate/verify environment-scoped CA, per-node TLS certs, PKCS12 stores & SCRAM bootstrap
ENVIRONMENT=integration make security-bootstrap
ENVIRONMENT=integration make security-validate

# 2. Preflight & start isolated secure KRaft cluster (CONTROLLER:SSL mTLS + SASL_SSL + StandardAuthorizer)
ENVIRONMENT=integration make preflight
ENVIRONMENT=integration make start

# 3. Provision least-privilege SCRAM-SHA-512 principals and StandardAuthorizer ACLs idempotently
ENVIRONMENT=integration make acl-bootstrap

# 4. Run secure health, quorum, and readiness checks
ENVIRONMENT=integration make health
ENVIRONMENT=integration make quorum
ENVIRONMENT=integration make readiness

# 5. Evaluate fail-closed fault-admission boundary (DENY by default; ALLOW only for verified resilience-lab)
ENVIRONMENT=resilience-lab make admission OPERATION=broker-stop AUTHORIZE_LAB="kiq-resilience-lab:<cluster-id>"
```

See `config/security/principals.example.yml` and `config/security/client-integration-example.properties` for declarative principal namespaces and generic `SASL_SSL` client integration.

## Quick Start (Modern KRaft Runtime — PLAINTEXT Local Dev)

```bash
# 1. Run KRaft resource, port, network, and authoritative Docker storage preflight
KAFKA_RUNTIME=kraft make preflight

# 2. Start KRaft cluster (persistent Cluster ID init + 3 controllers + quorum + 3 brokers + strict health + readiness)
KAFKA_RUNTIME=kraft make start

# 3. Inspect KRaft metadata quorum status & replication
KAFKA_RUNTIME=kraft make quorum

# 4. Run strict cluster health qualification (0=HEALTHY, 1=DEGRADED/UNHEALTHY, 2=UNKNOWN)
KAFKA_RUNTIME=kraft make health
KAFKA_RUNTIME=kraft ./scripts/health-check.sh --json

# 5. Run bounded end-to-end readiness probe & baseline topic drift verification
KAFKA_RUNTIME=kraft make readiness
KAFKA_RUNTIME=kraft make topics
```

Legacy ZooKeeper commands remain unchanged when `KAFKA_RUNTIME` is omitted (or set to `zookeeper`):
```bash
make preflight && make start && make health && make readiness && make topics
```

---

## Connectivity Modes

| Client Context | Bootstrap Servers | Notes |
|---|---|---|
| **Local host** (default) | `localhost:9092,localhost:9093,localhost:9094` | Bound to `127.0.0.1` by default (`KAFKA_EXTERNAL_BIND_ADDRESS=127.0.0.1`). Clients always connect to brokers, never controller ports. |
| **Docker network** | `kafka-1:19092,kafka-2:19093,kafka-3:19094` | Internal broker listener on `<COMPOSE_PROJECT_NAME>_kafka-network`; internal and controller ports are not published to the host. |
| **Remote VM** (trusted network only) | `<host1>:9092,<host2>:9093,<host3>:9094` | Set `EXTERNAL_KAFKA_{1,2,3}_HOST` to reachable DNS/IP (never `0.0.0.0`) and `KAFKA_EXTERNAL_BIND_ADDRESS=<nic-ip or 0.0.0.0>`. |

External VM qualification (`NET03` / `KN03`) requires an independently obtained expected Cluster ID:
```bash
CLUSTER_ID="$(KAFKA_RUNTIME=kraft ./scripts/health-check.sh --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["cluster_id"])')"
KAFKA_RUNTIME=kraft ./scripts/readiness-probe.sh --mode external \
  --expected-cluster-id "$CLUSTER_ID" \
  --bootstrap-servers "<vm-host>:9092,<vm-host>:9093,<vm-host>:9094" \
  --json
```

---

## Safe Lifecycle Operations & Cross-Mode Protection

| Command | Behavior | Persistent Data Volumes |
|---|---|---|
| `KAFKA_RUNTIME=<mode> make start` | Non-destructive idempotent start/reconcile + preflight + storage guard + health + readiness | Preserved |
| `KAFKA_RUNTIME=<mode> make stop` | Graceful stop (KRaft stops brokers before controllers so controlled shutdown completes) | Preserved |
| `KAFKA_RUNTIME=<mode> make restart` | Guarded full-deployment restart (in KRaft mode: acquires exclusive lifecycle lock, verifies all 6 volumes & Cluster ID, performs fail-closed ordered stop brokers -> controllers, then restarts with `KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false`; pass `CORE_ONLY=true` or use `make restart-core` for core-only) | Preserved |
| `KAFKA_RUNTIME=<mode> make restart-core` | Guarded core-only restart (restarts only required control-plane + broker services without requiring or starting optional Kafka UI or JMX Exporter) | Preserved |
| `KAFKA_RUNTIME=<mode> make down` | Remove project containers and network (no `--remove-orphans`, no `-v`) | Preserved |
| `KAFKA_RUNTIME=<mode> make purge CONFIRM_PROJECT=<exact-project-name>` | Fail-closed removal of verified mode-owned volumes ONLY (acquires lifecycle lock, validates persisted identity ownership BEFORE mutation, rejects foreign-mode/external/ambiguous volumes; for volume-only `down`-ed clusters also pass `CONFIRM_VOLUME_ONLY=true`) | **Deleted (guarded)** |
| `KAFKA_RUNTIME=<mode> make clean CONFIRM_PROJECT=<exact-project-name>` | Guarded alias for `make purge` | **Deleted (guarded)** |

### Compose Wrapper Allowlist & Lifecycle Lock Boundaries

- **`scripts/compose.sh` Allowlist:** Permits only read-only/diagnostic subcommands (`config`, `ps`, `logs`, `images`, `top`, `port`, `version`, `ls`, `events`), image preparation (`pull`), and privileged administrative container access (`exec` — explicitly privileged, **not** a read-only security boundary). Leading global Compose flags and all mutating or volume-removing subcommands (`up`, `start`, `stop`, `restart`, `down`, `down -v`, `down --volumes`, `rm`, `run`, `create`, etc.) are rejected before Docker invocation. This wrapper guards repository operator workflows and does not claim to restrict users who already hold direct Docker daemon administrator access.
- **Cross-Runtime Exclusive Lifecycle Lock:** Supported lifecycle mutations (`start`, `restart`, `stop`, `down`, `purge`) in **both** `zookeeper` and `kraft` modes share one daemon+project-scoped atomic lock (`${KIQ_STATE_DIR:-~/.kiq}/identities/<daemon_id>/<project>.init.lock`) acquired before mandatory ownership checks and runtime mutation, preventing concurrent legacy/KRaft races on the same Compose project. Nested `restart -> start` calls re-enter via verified `owner_token`. Stale locks (e.g., after `SIGKILL` or interrupted finalization) are never auto-deleted; verify no active process owns the recorded PID, inspect persisted identity/storage evidence, and remove the stale lock manually before retrying. Local filesystem locks assume a single authoritative operator workstation when targeting a remote Docker daemon (`KIQ_CONFIRM_SINGLE_OPERATOR_INIT=true`).

---

## Automated Testing & Qualification

```bash
# Run all local non-destructive test tiers (T0 Static + T1 Unit 307 tests + T2 Effective Config 43 tests)
make test-local

# Or individually:
make test-static              # T0: git diff --check, bash -n (32 scripts), 3 compose layers, secret hygiene, optional shellcheck
make test-unit                # T1: PR01 (98) + PR02 (87) + PR03 EU (30) + FIX01 (45) + FIX02 (32) + Final Closure (15) = 307 mocked unit tests
make test-config              # T2: Legacy CT01-CT12 (12) + KRaft KC01-KC15 (15) + PR03 EC01-EC16 (16) = 43 effective config tests

# Run real Docker runtime qualification against strictly disposable test projects:
make test-integration-isolation  # T3: Dual-environment simultaneous isolation (EI01-EI10)
make test-integration-security   # T4: Live TLS/SASL_SSL/SCRAM/ACL/admission security (ES01-ES18)
make test-integration-kraft      # T5: Modern KRaft KI01-KI20, KN01-KN05
make test-integration-legacy     # T5: Legacy ZooKeeper IT01-IT17, NET01-NET04
```

> **Note on historical reports:** `TEST_RESULTS.md`, `STRESS_TEST_SUMMARY.md`, and `stress-test/test-results/STRESS_TEST_REPORT.md` are **historical baselines** from prior commits and do not constitute KIQ Phase I qualification evidence.

---

## Documentation Index

- **[docs/engineering/kiq/KIQ_GATE01_QUALIFICATION_REPORT.md](docs/engineering/kiq/KIQ_GATE01_QUALIFICATION_REPORT.md)** — Phase I GATE-01 qualification status (`GATE_01_QUALIFICATION_PENDING`), unmet live criteria, and qualification VM runbook.
- **[docs/engineering/kiq/KIQ_PR03_ARCHITECTURE.md](docs/engineering/kiq/KIQ_PR03_ARCHITECTURE.md)** — KIQ-PR03 multi-environment isolation, TLS/SASL_SSL/SCRAM/ACL security, secret lifecycle, and lab admission architecture.
- **[docs/engineering/kiq/KIQ_PR03_IMPLEMENTATION_REPORT.md](docs/engineering/kiq/KIQ_PR03_IMPLEMENTATION_REPORT.md)**, **[KIQ_PR03_QUALIFICATION_REPORT.md](docs/engineering/kiq/KIQ_PR03_QUALIFICATION_REPORT.md)**, **[KIQ_PR03_REVIEW_FIX_REPORT.md](docs/engineering/kiq/KIQ_PR03_REVIEW_FIX_REPORT.md)** & **[KIQ_PR03_REVIEW_FIX02_REPORT.md](docs/engineering/kiq/KIQ_PR03_REVIEW_FIX02_REPORT.md)** — KIQ-PR03 implementation traceability (`E01`–`E12`, `WP03.1`–`WP03.10`, `D01`–`D04`), FIX01 (`R01`–`R09`), FIX02 (`R10`–`R15`), and verbatim `AC03-01`–`AC03-44` qualification evidence.
- **[docs/engineering/kiq/KIQ_PR02_ARCHITECTURE.md](docs/engineering/kiq/KIQ_PR02_ARCHITECTURE.md)**, **[KIQ_PR02_IMPLEMENTATION_REPORT.md](docs/engineering/kiq/KIQ_PR02_IMPLEMENTATION_REPORT.md)** & **[KIQ_PR02_QUALIFICATION_REPORT.md](docs/engineering/kiq/KIQ_PR02_QUALIFICATION_REPORT.md)** — Preserved KIQ-PR02 KRaft reports.
- **[docs/engineering/kiq/KIQ_PR01_IMPLEMENTATION_REPORT.md](docs/engineering/kiq/KIQ_PR01_IMPLEMENTATION_REPORT.md)** & **[KIQ_PR01_QUALIFICATION_REPORT.md](docs/engineering/kiq/KIQ_PR01_QUALIFICATION_REPORT.md)** — Preserved KIQ-PR01 baseline reports.
- **[USER-GUIDE.md](USER-GUIDE.md)** & **[DEVELOPER-GUIDE-COMPLETE.md](DEVELOPER-GUIDE-COMPLETE.md)** — Operator workflows and client integration guide.
- **`archived-docs/`** — Historical legacy documentation (archival reference only).
