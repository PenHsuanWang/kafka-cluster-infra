.PHONY: help preflight start stop restart down purge clean status health readiness \
        topics test logs logs-kafka logs-zk ui shell-kafka shell-zk pull validate \
        test-static test-unit test-config test-local test-integration

# Optional overrides passed via environment or make arguments:
#   PROFILE=local-dev|integration|performance|legacy-8g
#   ENV_FILE=/path/to/custom.env
#   COMPOSE_PROJECT_NAME=<project-name>
#   CONFIRM_PROJECT=<exact-project-name>   (required for purge/clean)

help: ## Show this help message and override options
	@echo 'Usage: make [target] [PROFILE=local-dev|integration|performance|legacy-8g] [ENV_FILE=path]'
	@echo ''
	@echo 'Available targets:'
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}'

preflight: ## Run resource, configuration, port, network, and Docker storage preflight checks
	@./scripts/preflight.sh

start: ## Start or reconcile the Kafka cluster with preflight, health, and readiness checks
	@./scripts/start-cluster.sh

stop: ## Stop project containers gracefully while preserving containers and data volumes
	@./scripts/stop-cluster.sh stop

restart: ## Restart project containers without deleting persistent volumes
	@./scripts/compose.sh restart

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

topics: ## Create missing sample topics and verify configuration drift
	@./scripts/create-topics.sh

test: ## Run quick Kafka producer/consumer performance test
	@./scripts/performance-test.sh

logs: ## View all project logs
	@./scripts/compose.sh logs -f

logs-kafka: ## View Kafka broker logs
	@./scripts/compose.sh logs -f kafka-1 kafka-2 kafka-3

logs-zk: ## View ZooKeeper logs
	@./scripts/compose.sh logs -f zookeeper-1 zookeeper-2 zookeeper-3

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

pull: ## Pull configured pinned Docker images
	@./scripts/compose.sh pull

validate: ## Validate configuration contract and effective Compose rendering
	@./scripts/compose.sh config --quiet && echo "✓ Effective docker-compose.yml configuration is valid"

test-static: ## Run T0 static validation (git diff --check, bash -n, compose config, optional shellcheck)
	@./tests/run_static.sh

test-unit: ## Run T1 unit regression test suite (UT01-UT24 + R01-R15 review-fix regressions)
	@./tests/unit/run_unit_tests.sh
	@./tests/unit/run_review_fix_tests.sh
	@./tests/unit/run_review_fix02_tests.sh

test-config: ## Run T2 effective Compose configuration test suite (CT01-CT12)
	@python3 ./tests/configuration/test_effective_config.py

test-local: test-static test-unit test-config ## Run all local non-destructive test tiers (T0 + T1 + T2)

test-integration: ## Run T3/T4 real Docker runtime qualification against a disposable test project
	@./tests/integration/run_integration_tests.sh
