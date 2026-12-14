.PHONY: help preflight start stop restart restart-core down purge clean status health readiness \
        quorum topics test logs logs-kafka logs-zk logs-controllers ui \
        shell-kafka shell-zk shell-controller pull validate \
        test-static test-unit test-config test-local test-integration \
        test-integration-legacy test-integration-kraft

# Optional overrides passed via environment or make arguments:
#   KAFKA_RUNTIME=zookeeper|kraft          (default: zookeeper)
#   PROFILE=local-dev|integration|performance|legacy-8g
#   ENV_FILE=/path/to/custom.env
#   COMPOSE_PROJECT_NAME=<project-name>
#   CORE_ONLY=true|false                   (optional for make restart; or use make restart-core)
#   CONFIRM_PROJECT=<exact-project-name>   (required for purge/clean)

help: ## Show this help message and override options
	@echo 'Usage: make [target] [KAFKA_RUNTIME=zookeeper|kraft] [PROFILE=local-dev|integration|performance|legacy-8g] [ENV_FILE=path]'
	@echo ''
	@echo 'Available targets:'
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-24s\033[0m %s\n", $$1, $$2}'

preflight: ## Run resource, configuration, port, network, and Docker storage preflight checks
	@./scripts/preflight.sh

start: ## Start or reconcile the Kafka cluster with preflight, health, and readiness checks
	@./scripts/start-cluster.sh

stop: ## Stop project containers gracefully while preserving containers and data volumes
	@./scripts/stop-cluster.sh stop

restart: ## Safely restart project containers (full deployment by default; pass CORE_ONLY=true or use restart-core for core-only)
	@if [ "$${CORE_ONLY:-false}" = "true" ]; then \
		./scripts/stop-cluster.sh restart --core-only; \
	else \
		./scripts/stop-cluster.sh restart; \
	fi

restart-core: ## Safely restart required core services only (does not require or start Kafka UI / JMX Exporter)
	@./scripts/stop-cluster.sh restart --core-only

down: ## Remove project containers and network while preserving persistent data volumes
	@./scripts/stop-cluster.sh down

purge: ## Destructively remove project-owned volumes (requires CONFIRM_PROJECT=<exact-project-name>)
	@./scripts/stop-cluster.sh purge --confirm-project "$(CONFIRM_PROJECT)"

clean: ## Guarded alias for purge (will NOT delete volumes without CONFIRM_PROJECT=<exact-project-name>)
	@echo "Note: 'make clean' no longer silently deletes persistent volumes."
	@./scripts/stop-cluster.sh purge --confirm-project "$(CONFIRM_PROJECT)"

status: ## Show project container status
	@./scripts/compose.sh ps

health: ## Run strict cluster health qualification (0=HEALTHY, 1=DEGRADED/UNHEALTHY, 2=UNKNOWN)
	@./scripts/health-check.sh

readiness: ## Run bounded end-to-end Kafka produce/consume readiness probe
	@./scripts/readiness-probe.sh --mode internal

quorum: ## Inspect KRaft metadata quorum status & replication (requires KAFKA_RUNTIME=kraft)
	@if [ "$${KAFKA_RUNTIME:-zookeeper}" != "kraft" ]; then \
		echo "Error: 'make quorum' is only supported when KAFKA_RUNTIME=kraft" >&2; exit 2; \
	fi
	@./scripts/compose.sh exec -T kafka-controller-1 kafka-metadata-quorum --bootstrap-controller localhost:9093 describe --status
	@echo ""
	@./scripts/compose.sh exec -T kafka-controller-1 kafka-metadata-quorum --bootstrap-controller localhost:9093 describe --replication

topics: ## Create missing sample topics and verify configuration drift
	@./scripts/create-topics.sh

test: ## Run quick Kafka producer/consumer performance test
	@./scripts/performance-test.sh

logs: ## View all project logs
	@./scripts/compose.sh logs -f

logs-kafka: ## View Kafka broker logs
	@./scripts/compose.sh logs -f kafka-1 kafka-2 kafka-3

logs-zk: ## View ZooKeeper logs (KAFKA_RUNTIME=zookeeper)
	@./scripts/compose.sh logs -f zookeeper-1 zookeeper-2 zookeeper-3

logs-controllers: ## View KRaft controller logs (KAFKA_RUNTIME=kraft)
	@KAFKA_RUNTIME=kraft ./scripts/compose.sh logs -f kafka-controller-1 kafka-controller-2 kafka-controller-3

ui: ## Open Kafka UI in browser (uses configured host port)
	@UI_PORT="$${KAFKA_UI_HOST_PORT:-8080}"; \
	echo "Opening Kafka UI at http://127.0.0.1:$${UI_PORT}"; \
	command -v xdg-open >/dev/null 2>&1 && xdg-open "http://127.0.0.1:$${UI_PORT}" || \
	open "http://127.0.0.1:$${UI_PORT}" || \
	echo "Please open http://127.0.0.1:$${UI_PORT} in your browser"

shell-kafka: ## Open interactive shell in project-scoped kafka-1 broker
	@./scripts/compose.sh exec kafka-1 bash

shell-zk: ## Open interactive shell in project-scoped zookeeper-1 node
	@./scripts/compose.sh exec zookeeper-1 bash

shell-controller: ## Open interactive shell in project-scoped kafka-controller-1 node (KAFKA_RUNTIME=kraft)
	@KAFKA_RUNTIME=kraft ./scripts/compose.sh exec kafka-controller-1 bash

pull: ## Pull configured pinned Docker images
	@./scripts/compose.sh pull

validate: ## Validate configuration contract and effective Compose rendering for active KAFKA_RUNTIME
	@./scripts/compose.sh config --quiet && echo "✓ Effective $${KAFKA_RUNTIME:-zookeeper} Compose configuration is valid"

test-static: ## Run T0 static validation (git diff --check, bash -n, both compose configs, optional shellcheck)
	@./tests/run_static.sh

test-unit: ## Run T1 unit regression test suite (PR01 98 + PR02 KU01-KU24 + FIX01 36 + FIX02/Closure 27)
	@./tests/unit/run_unit_tests.sh
	@./tests/unit/run_review_fix_tests.sh
	@./tests/unit/run_review_fix02_tests.sh
	@./tests/unit/run_kraft_unit_tests.sh
	@./tests/unit/run_kraft_review_fix_tests.sh
	@./tests/unit/run_kraft_review_fix02_tests.sh

test-config: ## Run T2 effective Compose configuration test suite (PR01 CT01-CT12 + PR02 KC01-KC15)
	@python3 ./tests/configuration/test_effective_config.py
	@python3 ./tests/configuration/test_kraft_effective_config.py

test-local: test-static test-unit test-config ## Run all local non-destructive test tiers (T0 + T1 + T2)

test-integration: ## Run T3/T4 real Docker runtime qualification for active KAFKA_RUNTIME (default: legacy zookeeper)
	@if [ "$${KAFKA_RUNTIME:-zookeeper}" = "kraft" ]; then \
		./tests/integration/run_kraft_integration_tests.sh; \
	else \
		./tests/integration/run_integration_tests.sh; \
	fi

test-integration-legacy: ## Run T5 legacy ZooKeeper real Docker runtime qualification (IT01-IT17, NET01-NET04)
	@KAFKA_RUNTIME=zookeeper ./tests/integration/run_integration_tests.sh

test-integration-kraft: ## Run T3/T4 modern KRaft real Docker runtime qualification (KI01-KI20, KN01-KN05)
	@KAFKA_RUNTIME=kraft ./tests/integration/run_kraft_integration_tests.sh
