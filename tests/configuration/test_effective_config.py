#!/usr/bin/env python3
"""Effective Docker Compose configuration tests (T2: CT01-CT12) for KIQ-PR01.

Validates the rendered Compose configuration emitted by ``scripts/compose.sh``
rather than pattern-matching raw YAML source files.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import unittest
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
COMPOSE_WRAPPER = REPO_ROOT / "scripts" / "compose.sh"
FIXTURE_ENV = REPO_ROOT / "tests" / "fixtures" / "custom.env"

EXPECTED_SERVICES: set[str] = {
    "zookeeper-1",
    "zookeeper-2",
    "zookeeper-3",
    "kafka-1",
    "kafka-2",
    "kafka-3",
    "kafka-ui",
    "jmx-exporter",
}

EXPECTED_VOLUMES: set[str] = {
    "zookeeper-1-data",
    "zookeeper-1-logs",
    "zookeeper-2-data",
    "zookeeper-2-logs",
    "zookeeper-3-data",
    "zookeeper-3-logs",
    "kafka-1-data",
    "kafka-2-data",
    "kafka-3-data",
}

CONFIG_ENV_KEYS_TO_STRIP: tuple[str, ...] = (
    "COMPOSE_PROJECT_NAME",
    "KAFKA_VERSION",
    "KAFKA_UI_IMAGE",
    "JMX_EXPORTER_IMAGE",
    "EXTERNAL_KAFKA_1_HOST",
    "EXTERNAL_KAFKA_2_HOST",
    "EXTERNAL_KAFKA_3_HOST",
    "EXTERNAL_KAFKA_1_PORT",
    "EXTERNAL_KAFKA_2_PORT",
    "EXTERNAL_KAFKA_3_PORT",
    "KAFKA_EXTERNAL_BIND_ADDRESS",
    "LOCAL_ADMIN_BIND_ADDRESS",
    "ZK_1_HOST_PORT",
    "ZK_2_HOST_PORT",
    "ZK_3_HOST_PORT",
    "KAFKA_1_JMX_HOST_PORT",
    "KAFKA_2_JMX_HOST_PORT",
    "KAFKA_3_JMX_HOST_PORT",
    "KAFKA_UI_HOST_PORT",
    "JMX_EXPORTER_HOST_PORT",
    "RESOURCE_PROFILE",
    "KAFKA_HEAP_SIZE",
    "KAFKA_MEMORY_LIMIT",
    "KAFKA_CPU_LIMIT",
    "ZK_HEAP_SIZE",
    "ZK_MEMORY_LIMIT",
    "ZK_CPU_LIMIT",
    "KAFKA_UI_MEMORY_LIMIT",
    "KAFKA_UI_CPU_LIMIT",
    "JMX_EXPORTER_MEMORY_LIMIT",
    "JMX_EXPORTER_CPU_LIMIT",
    "LOG_RETENTION_HOURS",
    "SUBNET",
    "PROFILE",
    "ENV_FILE",
    "ALLOW_UNQUALIFIED_KAFKA_VERSION",
    "ALLOW_FLOATING_AUX_IMAGES",
)


def render_effective_config(
    env_overrides: dict[str, str] | None = None,
    cwd: Path | None = None,
) -> dict[str, Any]:
    """Render effective Compose JSON via ``scripts/compose.sh config --format json``.

    :param env_overrides: Optional environment overrides applied for this invocation.
    :param cwd: Optional working directory to verify CWD independence.
    :return: Parsed Compose configuration dictionary.
    :raises RuntimeError: If ``scripts/compose.sh`` exits with a nonzero status.
    """
    env = {k: v for k, v in os.environ.items() if k not in CONFIG_ENV_KEYS_TO_STRIP}
    if env_overrides:
        env.update(env_overrides)

    proc = subprocess.run(
        [str(COMPOSE_WRAPPER), "config", "--format", "json"],
        cwd=str(cwd or REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"compose config failed (rc={proc.returncode}): {proc.stderr.strip()}"
        )
    return json.loads(proc.stdout)


def extract_published_ports(service: dict[str, Any]) -> list[tuple[str, int, int]]:
    """Extract normalized ``(host_ip, published_port, target_port)`` tuples.

    :param service: Rendered Compose service dictionary.
    :return: Sorted list of published port tuples.
    """
    result: list[tuple[str, int, int]] = []
    for port in service.get("ports", []):
        host_ip = str(port.get("host_ip", ""))
        published = int(port["published"])
        target = int(port["target"])
        result.append((host_ip, published, target))
    return sorted(result)


class EffectiveConfigTests(unittest.TestCase):
    """Qualification tests CT01-CT12 for effective Compose configuration."""

    def test_ct01_default_local_configuration(self) -> None:
        """CT01: Verify default local configuration, listeners, bindings, and aux fixes."""
        cfg = render_effective_config(cwd=Path("/tmp"))
        self.assertEqual(cfg["name"], "kafka-prod-cluster")

        for idx, ext_port in ((1, 9092), (2, 9093), (3, 9094)):
            svc = cfg["services"][f"kafka-{idx}"]
            env = svc["environment"]
            self.assertEqual(svc["image"], "confluentinc/cp-kafka:7.5.0")
            self.assertEqual(
                env["KAFKA_ADVERTISED_LISTENERS"],
                f"INTERNAL://kafka-{idx}:{19091 + idx},EXTERNAL://localhost:{ext_port}",
            )
            self.assertEqual(env["KAFKA_HEAP_OPTS"], "-Xmx1G -Xms1G")
            self.assertEqual(str(env["KAFKA_LOG_RETENTION_HOURS"]), "168")
            ports = extract_published_ports(svc)
            # External port + JMX port on 127.0.0.1; internal listener port NOT published
            self.assertIn(("127.0.0.1", ext_port, ext_port), ports)
            self.assertNotIn(19091 + idx, [p[2] for p in ports])

        ui_svc = cfg["services"]["kafka-ui"]
        self.assertEqual(ui_svc["image"], "provectuslabs/kafka-ui:v0.7.2")
        self.assertNotIn(
            "KAFKA_CLUSTERS_0_KAFKACONNECT_0_ADDRESS", ui_svc["environment"]
        )
        jmx_svc = cfg["services"]["jmx-exporter"]
        self.assertEqual(jmx_svc["image"], "bitnamilegacy/jmx-exporter:1.4.0")
        self.assertEqual(
            jmx_svc["command"], ["5556", "/etc/jmx-exporter/config.yml"]
        )
        self.assertEqual(
            cfg["networks"]["kafka-network"]["ipam"]["config"][0]["subnet"],
            "172.25.0.0/16",
        )

    def test_ct02_custom_external_advertised_hostname(self) -> None:
        """CT02: Verify custom external advertised hostname binds to all brokers."""
        cfg = render_effective_config(
            {
                "EXTERNAL_KAFKA_1_HOST": "10.20.30.40",
                "EXTERNAL_KAFKA_2_HOST": "10.20.30.40",
                "EXTERNAL_KAFKA_3_HOST": "10.20.30.40",
                "KAFKA_EXTERNAL_BIND_ADDRESS": "0.0.0.0",
            }
        )
        for idx, ext_port in ((1, 9092), (2, 9093), (3, 9094)):
            svc = cfg["services"][f"kafka-{idx}"]
            self.assertEqual(
                svc["environment"]["KAFKA_ADVERTISED_LISTENERS"],
                f"INTERNAL://kafka-{idx}:{19091 + idx},EXTERNAL://10.20.30.40:{ext_port}",
            )
            ports = extract_published_ports(svc)
            self.assertIn(("0.0.0.0", ext_port, ext_port), ports)

    def test_ct03_different_hostname_per_broker(self) -> None:
        """CT03: Verify distinct advertised hostnames for brokers 1, 2, and 3."""
        cfg = render_effective_config(
            {
                "EXTERNAL_KAFKA_1_HOST": "kafka1.lab.internal",
                "EXTERNAL_KAFKA_2_HOST": "kafka2.lab.internal",
                "EXTERNAL_KAFKA_3_HOST": "kafka3.lab.internal",
            }
        )
        self.assertIn(
            "EXTERNAL://kafka1.lab.internal:9092",
            cfg["services"]["kafka-1"]["environment"]["KAFKA_ADVERTISED_LISTENERS"],
        )
        self.assertIn(
            "EXTERNAL://kafka2.lab.internal:9093",
            cfg["services"]["kafka-2"]["environment"]["KAFKA_ADVERTISED_LISTENERS"],
        )
        self.assertIn(
            "EXTERNAL://kafka3.lab.internal:9094",
            cfg["services"]["kafka-3"]["environment"]["KAFKA_ADVERTISED_LISTENERS"],
        )

    def test_ct04_custom_jvm_heap_size(self) -> None:
        """CT04: Verify custom JVM heap size binds to all three Kafka brokers."""
        cfg = render_effective_config(
            {"KAFKA_HEAP_SIZE": "2G", "KAFKA_MEMORY_LIMIT": "4G"}
        )
        for idx in (1, 2, 3):
            env = cfg["services"][f"kafka-{idx}"]["environment"]
            self.assertEqual(env["KAFKA_HEAP_OPTS"], "-Xmx2G -Xms2G")
            self.assertEqual(
                int(cfg["services"][f"kafka-{idx}"]["mem_limit"]),
                4 * 1024 * 1024 * 1024,
            )

    def test_ct05_custom_log_retention(self) -> None:
        """CT05: Verify custom LOG_RETENTION_HOURS binds to all three brokers."""
        cfg = render_effective_config({"LOG_RETENTION_HOURS": "72"})
        for idx in (1, 2, 3):
            self.assertEqual(
                str(cfg["services"][f"kafka-{idx}"]["environment"]["KAFKA_LOG_RETENTION_HOURS"]),
                "72",
            )

    def test_ct06_custom_docker_subnet(self) -> None:
        """CT06: Verify custom SUBNET binds to kafka-network IPAM configuration."""
        cfg = render_effective_config({"SUBNET": "172.31.0.0/16"})
        self.assertEqual(
            cfg["networks"]["kafka-network"]["ipam"]["config"][0]["subnet"],
            "172.31.0.0/16",
        )

    def test_ct07_configurable_host_port_bindings(self) -> None:
        """CT07: Verify host port overrides update both port mappings and advertised ports."""
        cfg = render_effective_config(
            {
                "EXTERNAL_KAFKA_1_PORT": "19192",
                "EXTERNAL_KAFKA_2_PORT": "19193",
                "EXTERNAL_KAFKA_3_PORT": "19194",
                "ZK_1_HOST_PORT": "12181",
                "ZK_2_HOST_PORT": "12182",
                "ZK_3_HOST_PORT": "12183",
                "KAFKA_1_JMX_HOST_PORT": "19999",
                "KAFKA_2_JMX_HOST_PORT": "20000",
                "KAFKA_3_JMX_HOST_PORT": "20001",
                "KAFKA_UI_HOST_PORT": "18080",
                "JMX_EXPORTER_HOST_PORT": "15556",
            }
        )
        for idx, ext_port, target_port in ((1, 19192, 9092), (2, 19193, 9093), (3, 19194, 9094)):
            svc = cfg["services"][f"kafka-{idx}"]
            self.assertIn(
                f"EXTERNAL://localhost:{ext_port}",
                svc["environment"]["KAFKA_ADVERTISED_LISTENERS"],
            )
            self.assertIn(("127.0.0.1", ext_port, target_port), extract_published_ports(svc))

        self.assertIn(
            ("127.0.0.1", 12181, 2181),
            extract_published_ports(cfg["services"]["zookeeper-1"]),
        )
        self.assertIn(
            ("127.0.0.1", 18080, 8080),
            extract_published_ports(cfg["services"]["kafka-ui"]),
        )
        self.assertIn(
            ("127.0.0.1", 15556, 5556),
            extract_published_ports(cfg["services"]["jmx-exporter"]),
        )

    def test_ct08_cpu_and_memory_resource_presets(self) -> None:
        """CT08: Verify all four resource presets bind effective heap, memory, and CPUs."""
        expected_profiles = {
            "local-dev": ("-Xmx1G -Xms1G", 2 * 1024**3, 2.0),
            "integration": ("-Xmx2G -Xms2G", 3584 * 1024**2, 2.0),
            "performance": ("-Xmx4G -Xms4G", 6 * 1024**3, 4.0),
            "legacy-8g": ("-Xmx8G -Xms8G", 10 * 1024**3, 4.0),
        }
        for profile, (exp_heap, exp_mem, exp_cpus) in expected_profiles.items():
            with self.subTest(profile=profile):
                cfg = render_effective_config({"PROFILE": profile})
                k1 = cfg["services"]["kafka-1"]
                self.assertEqual(k1["environment"]["KAFKA_HEAP_OPTS"], exp_heap)
                self.assertEqual(int(k1["mem_limit"]), exp_mem)
                self.assertAlmostEqual(float(k1["cpus"]), exp_cpus)

    def test_ct09_baseline_image_version_enforced(self) -> None:
        """CT09: Verify 7.5.0 baseline binding and fail-closed rejection of unqualified versions."""
        cfg = render_effective_config()
        for idx in (1, 2, 3):
            self.assertEqual(
                cfg["services"][f"zookeeper-{idx}"]["image"],
                "confluentinc/cp-zookeeper:7.5.0",
            )
            self.assertEqual(
                cfg["services"][f"kafka-{idx}"]["image"],
                "confluentinc/cp-kafka:7.5.0",
            )

        with self.assertRaises(RuntimeError):
            render_effective_config({"KAFKA_VERSION": "latest"})
        with self.assertRaises(RuntimeError):
            render_effective_config({"KAFKA_VERSION": "7.6.0"})

    def test_ct10_explicit_env_file_and_precedence(self) -> None:
        """CT10: Verify Shell > ENV_FILE > PROFILE > .env deterministic precedence."""
        cfg = render_effective_config(
            {
                "PROFILE": "local-dev",
                "ENV_FILE": str(FIXTURE_ENV),
                "LOG_RETENTION_HOURS": "24",
            }
        )
        # ENV_FILE overrides PROFILE and .env
        self.assertEqual(cfg["name"], "kiq-fixture-cluster")
        self.assertEqual(
            cfg["services"]["kafka-1"]["environment"]["KAFKA_HEAP_OPTS"],
            "-Xmx2G -Xms2G",
        )
        self.assertIn(
            "EXTERNAL://broker1.fixture.internal:29092",
            cfg["services"]["kafka-1"]["environment"]["KAFKA_ADVERTISED_LISTENERS"],
        )
        self.assertEqual(
            cfg["networks"]["kafka-network"]["ipam"]["config"][0]["subnet"],
            "172.29.0.0/16",
        )
        # Shell override beats ENV_FILE (24 beats fixture's 48)
        self.assertEqual(
            str(cfg["services"]["kafka-1"]["environment"]["KAFKA_LOG_RETENTION_HOURS"]),
            "24",
        )

    def test_ct11_preservation_of_durability_baseline(self) -> None:
        """CT11: Verify RF=3, min.insync.replicas=2, and auto-create=false across profiles."""
        for profile in ("local-dev", "integration", "performance", "legacy-8g"):
            cfg = render_effective_config({"PROFILE": profile})
            for idx in (1, 2, 3):
                env = cfg["services"][f"kafka-{idx}"]["environment"]
                self.assertEqual(str(env["KAFKA_DEFAULT_REPLICATION_FACTOR"]), "3")
                self.assertEqual(str(env["KAFKA_MIN_INSYNC_REPLICAS"]), "2")
                self.assertEqual(
                    str(env["KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR"]), "3"
                )
                self.assertEqual(
                    str(env["KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR"]), "3"
                )
                self.assertEqual(
                    str(env["KAFKA_TRANSACTION_STATE_LOG_MIN_ISR"]), "2"
                )
                self.assertEqual(str(env["KAFKA_AUTO_CREATE_TOPICS_ENABLE"]), "false")

    def test_ct12_preservation_of_service_and_volume_identities(self) -> None:
        """CT12: Verify all 8 service identifiers and 9 persistent volume keys are preserved."""
        cfg = render_effective_config()
        self.assertEqual(set(cfg["services"].keys()), EXPECTED_SERVICES)
        self.assertEqual(set(cfg["volumes"].keys()), EXPECTED_VOLUMES)


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(EffectiveConfigTests)
    runner = unittest.TextTestRunner(verbosity=2)
    result = runner.run(suite)
    sys.exit(0 if result.wasSuccessful() else 1)
