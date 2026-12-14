# Kafka Cluster Infrastructure (KIQ-PR01 Hardened Baseline)

> **Qualification Scope:** Isolated development and integration-test Apache Kafka infrastructure (Confluent Platform `7.5.0`, ZooKeeper ensemble mode).
>
> **Security Notice:** Listeners currently use unencrypted, unauthenticated **PLAINTEXT**. Do **not** deploy this baseline to untrusted networks or declare it production-ready. Full TLS/SASL/ACL hardening and environment isolation are planned for **KIQ-PR03**.

---

## Architecture

- **3 ZooKeeper nodes** (`zookeeper-1..3`) — Ensemble quorum coordination (`confluentinc/cp-zookeeper:7.5.0`)
- **3 Kafka brokers** (`kafka-1..3`) — Rack-aware placement with preserved durability baseline (`confluentinc/cp-kafka:7.5.0`):
  - `default.replication.factor = 3`
  - `min.insync.replicas = 2`
  - `offsets.topic.replication.factor = 3`
  - `transaction.state.log.replication.factor = 3`
  - `transaction.state.log.min.isr = 2`
  - `auto.create.topics.enable = false`
- **Auxiliary services (optional observability, pinned tags):**
  - **Kafka UI** (`provectuslabs/kafka-ui:v0.7.2`) — Web UI on `http://127.0.0.1:8080`
  - **JMX Exporter** (`bitnamilegacy/jmx-exporter:1.4.0`) — Metrics endpoint on `http://127.0.0.1:5556/metrics`
- **Deferred work:** `docker-compose.kraft.yml` belongs to **KIQ-PR02** (KRaft architecture) and is intentionally unmodified. Observability stacks (Prometheus/Grafana/Alertmanager), security (TLS/SASL/ACL), admin toolkit, workload engine, and chaos injection belong to **KIQ-PR03–PR12**.

---

## Prerequisites

- **Docker Engine** 20.10+
- **Docker Compose v2+** plugin (`docker compose` — preferred). Standalone `docker-compose` v2+ is supported as a fallback with `DOCKER_CONTEXT` endpoint propagation; legacy Compose v1.x is rejected.
- **Python 3.10+** (standard library only, required for JSON output, effective configuration tests, and portable stdin-safe process-group timeout enforcement when GNU `timeout`/`gtimeout` is absent)
- **Fresh Docker host image preparation:** Run `make pull` (or `docker pull confluentinc/cp-kafka:7.5.0`) before `make preflight` so daemon-side volume storage capacity can be authoritatively verified without needing `PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true`.
- **Host / Docker VM resources** (select a matching preset in `config/profiles/`):

| Profile | Kafka Broker Heap | Kafka Container Limit | ZooKeeper Heap / Limit | Suggested Host/VM RAM |
|---|---:|---:|---:|---:|
| `local-dev` (default) | `1G` | `2G` / `2.0` CPU | `256M` / `512M` | 8–12 GiB |
| `integration` | `2G` | `3584M` / `2.0` CPU | `512M` / `1G` | 16–24 GiB |
| `performance` | `4G` | `6G` / `4.0` CPU | `1G` / `2G` | 32–64 GiB |
| `legacy-8g` (historical) | `8G` | `10G` / `4.0` CPU | `1G` / `2G` | 40–64 GiB |

> These are initial sizing estimates; verify actual available memory and Docker daemon volume storage with `make preflight`.

---

## Configuration Contract & Precedence

All runtime scripts (`start`, `stop`, `down`, `purge`, `preflight`, `health`, `readiness`, `topics`, `performance-test`, and `Makefile` targets) resolve configuration through `scripts/lib/runtime.sh` without executing `.env` files as shell code.

**Precedence (highest to lowest):**
1. Explicit process environment variables (e.g., `KAFKA_HEAP_SIZE=2G KAFKA_MEMORY_LIMIT=4G make start`)
2. Explicit environment file (`ENV_FILE=/path/to/custom.env`)
3. Named resource preset (`PROFILE=local-dev|integration|performance|legacy-8g`)
4. Repository root `.env` (non-secret local defaults; see `.env.example` for full documentation)
5. Fallback defaults in `docker-compose.yml`

Verify effective rendered configuration at any time:
```bash
make validate
./scripts/compose.sh config --format json
```

---

## Quick Start

```bash
# 1. Run resource, port, network, and Docker storage preflight
make preflight

# 2. Start cluster (11-stage fail-closed startup including health & E2E readiness probe)
make start

# 3. Verify strict cluster health (0=HEALTHY, 1=DEGRADED/UNHEALTHY, 2=UNKNOWN)
make health
./scripts/health-check.sh --json

# 4. Run bounded end-to-end readiness probe explicitly
make readiness

# 5. Create baseline topics and verify zero configuration drift
make topics
```

Select a different resource profile:
```bash
PROFILE=integration make preflight
PROFILE=integration make start
```

---

## Connectivity Modes

| Client Context | Bootstrap Servers | Notes |
|---|---|---|
| **Local host** (default) | `localhost:9092,localhost:9093,localhost:9094` | Bound to `127.0.0.1` by default (`KAFKA_EXTERNAL_BIND_ADDRESS=127.0.0.1`) |
| **Docker network** | `kafka-1:19092,kafka-2:19093,kafka-3:19094` | Internal listener on `<COMPOSE_PROJECT_NAME>_kafka-network`; internal ports are not published to host |
| **Remote VM** (trusted network only) | `<host1>:9092,<host2>:9093,<host3>:9094` | Explicitly set `EXTERNAL_KAFKA_{1,2,3}_HOST` to reachable DNS/IP (never `0.0.0.0`) and `KAFKA_EXTERNAL_BIND_ADDRESS=<nic-ip or 0.0.0.0>` |

Verify external connectivity from a remote VM using the pinned Kafka client container:
```bash
./scripts/readiness-probe.sh --mode external \
  --bootstrap-servers "<vm-host>:9092,<vm-host>:9093,<vm-host>:9094"
```

---

## Safe Lifecycle Operations

| Command | Behavior | Persistent Data Volumes |
|---|---|---|
| `make start` | Non-destructive idempotent start/reconcile + preflight + health + readiness | Preserved |
| `make stop` | Graceful `docker compose stop` (non-interactive) | Preserved |
| `make restart` | Project-scoped `docker compose restart` | Preserved |
| `make down` | Remove project containers and network only (`docker compose down`) | Preserved |
| `make purge CONFIRM_PROJECT=<exact-project-name>` | Explicitly removes ONLY verified project-owned volumes (for volume-only `down`-ed clusters without checkout labels, also pass `CONFIRM_VOLUME_ONLY=true`) | **Deleted (guarded)** |
| `make clean CONFIRM_PROJECT=<exact-project-name>` | Guarded alias for `make purge` (refuses to run without `CONFIRM_PROJECT`) | **Deleted (guarded)** |

---

## Automated Testing & Qualification

```bash
# Run all local non-destructive test tiers (T0 Static + T1 Unit + T2 Effective Config)
make test-local

# Or individually:
make test-static       # git diff --check, bash -n, anti-pattern audit, compose config, optional shellcheck
make test-unit         # UT01-UT24 mocked unit & fail-closed regression tests
make test-config       # CT01-CT12 effective Compose JSON configuration tests

# Run real Docker runtime integration suite against a disposable isolated project (IT01-IT17, NET01-NET02)
make test-integration
```

> **Note on historical reports:** `TEST_RESULTS.md`, `STRESS_TEST_SUMMARY.md`, and `stress-test/test-results/STRESS_TEST_REPORT.md` are **historical baselines** from prior commits and do not constitute KIQ-PR01 qualification evidence.

---

## Documentation Index

- **[USER-GUIDE.md](USER-GUIDE.md)** — Operations, configuration contract, health exit codes, topic drift, lifecycle safety, and troubleshooting.
- **[DEVELOPER-GUIDE-COMPLETE.md](DEVELOPER-GUIDE-COMPLETE.md)** — Application connectivity, producer/consumer patterns, and code examples.
- **[docs/engineering/kiq/KIQ_PR01_IMPLEMENTATION_REPORT.md](docs/engineering/kiq/KIQ_PR01_IMPLEMENTATION_REPORT.md)** — KIQ-PR01 implementation details, findings resolution (F01–F18), and configuration contract.
- **[docs/engineering/kiq/KIQ_PR01_QUALIFICATION_REPORT.md](docs/engineering/kiq/KIQ_PR01_QUALIFICATION_REPORT.md)** — KIQ-PR01 test execution summary, acceptance traceability (AC01–AC32), and runtime evidence.
- **`archived-docs/`** — Historical legacy documentation (preserved for archival reference only).
