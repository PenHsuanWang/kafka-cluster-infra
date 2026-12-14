#!/usr/bin/env python3
"""Effective Docker Compose configuration tests (T2: KC01-KC15) for KIQ-PR02.

Validates the rendered KRaft Compose configuration emitted by ``scripts/compose.sh``
with ``KAFKA_RUNTIME=kraft`` rather than pattern-matching raw YAML source files.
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

EXPECTED_CONTROLLERS: tuple[str, ...] = (
    "kafka-controller-1",
    "kafka-controller-2",
    "kafka-controller-3",
)
EXPECTED_BROKERS: tuple[str, ...] = ("kafka-1", "kafka-2", "kafka-3")
EXPECTED_SERVICES: set[str] = {
    *EXPECTED_CONTROLLERS,
    *EXPECTED_BROKERS,
    "kafka-ui",
    "jmx-exporter",
}
EXPECTED_VOLUMES: set[str] = {
    "kraft-controller-1-metadata",
    "kraft-controller-2-metadata",
    "kraft-controller-3-metadata",
    "kraft-broker-1-data",
    "kraft-broker-2-data",
    "kraft-broker-3-data",
}
LEGACY_VOLUMES: set[str] = {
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
EXPECTED_VOTERS = (
    "101@kafka-controller-1:9093,"
    "102@kafka-controller-2:9093,"
    "103@kafka-controller-3:9093"
)

CONFIG_ENV_KEYS_TO_STRIP: tuple[str, ...] = (
    "KAFKA_RUNTIME",
    "COMPOSE_PROJECT_NAME",
    "KRAFT_COMPOSE_PROJECT_NAME",
    "KAFKA_VERSION",
    "KRAFT_KAFKA_VERSION",
    "KRAFT_CLUSTER_ID",
    "KAFKA_UI_IMAGE",
    "KRAFT_KAFKA_UI_IMAGE",
    "JMX_EXPORTER_IMAGE",
    "EXTERNAL_KAFKA_1_HOST",
    "EXTERNAL_KAFKA_2_HOST",
    "EXTERNAL_KAFKA_3_HOST",
    "EXTERNAL_KAFKA_1_PORT",
    "EXTERNAL_KAFKA_2_PORT",
    "EXTERNAL_KAFKA_3_PORT",
    "KAFKA_EXTERNAL_BIND_ADDRESS",
    "LOCAL_ADMIN_BIND_ADDRESS",
    "KAFKA_1_JMX_HOST_PORT",
    "KAFKA_2_JMX_HOST_PORT",
    "KAFKA_3_JMX_HOST_PORT",
    "KAFKA_UI_HOST_PORT",
    "JMX_EXPORTER_HOST_PORT",
    "RESOURCE_PROFILE",
    "KAFKA_HEAP_SIZE",
    "KAFKA_MEMORY_LIMIT",
    "KAFKA_CPU_LIMIT",
    "KRAFT_CONTROLLER_HEAP_SIZE",
    "KRAFT_CONTROLLER_MEMORY_LIMIT",
    "KRAFT_CONTROLLER_CPU_LIMIT",
    "KAFKA_UI_MEMORY_LIMIT",
    "KAFKA_UI_CPU_LIMIT",
    "JMX_EXPORTER_MEMORY_LIMIT",
    "JMX_EXPORTER_CPU_LIMIT",
    "LOG_RETENTION_HOURS",
    "SUBNET",
    "KRAFT_SUBNET",
    "PROFILE",
    "ENV_FILE",
    "KIQ_COMPOSE_FILE",
    "ALLOW_UNQUALIFIED_KAFKA_VERSION",
    "ALLOW_FLOATING_AUX_IMAGES",
)


def render_kraft_config(
    env_overrides: dict[str, str] | None = None,
    cwd: Path | None = None,
) -> dict[str, Any]:
    """Render effective KRaft Compose JSON via ``scripts/compose.sh``.

    :param env_overrides: Optional environment overrides for this invocation.
    :param cwd: Optional working directory to test CWD independence.
    :return: Parsed effective Compose JSON dictionary.
    :raises RuntimeError: If ``scripts/compose.sh`` fails.
    """
    env = {k: v for k, v in os.environ.items() if k not in CONFIG_ENV_KEYS_TO_STRIP}
    env["KAFKA_RUNTIME"] = "kraft"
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
            f"kraft compose config failed (rc={proc.returncode}): "
            f"{proc.stderr.strip()}"
        )
    return json.loads(proc.stdout)


def extract_published_ports(service: dict[str, Any]) -> list[tuple[str, int, int]]:
    """Extract normalized ``(host_ip, published_port, target_port)`` tuples.

    :param service: Rendered Compose service dictionary.
    :return: Sorted list of published port mappings.
    """
    ports: list[tuple[str, int, int]] = []
    for entry in service.get("ports") or []:
        if isinstance(entry, dict):
            ports.append(
                (
                    str(entry.get("host_ip", "")),
                    int(entry["published"]),
                    int(entry["target"]),
                )
            )
    return sorted(ports)


class KraftEffectiveConfigTests(unittest.TestCase):
    """Automated T2 effective configuration tests (KC01-KC15) for KIQ-PR02."""

    @classmethod
    def setUpClass(cls) -> None:
        """Render default KRaft Compose JSON once for read-only assertions."""
        cls.default_cfg = render_kraft_config()

    def test_kc01_three_dedicated_controllers(self) -> None:
        """KC01: Exactly three dedicated controller services configured."""
        services = self.default_cfg["services"]
        controllers = [
            name
            for name, svc in services.items()
            if str(svc.get("environment", {}).get("KAFKA_PROCESS_ROLES", ""))
            == "controller"
        ]
        self.assertEqual(sorted(controllers), sorted(EXPECTED_CONTROLLERS))

    def test_kc02_three_dedicated_brokers(self) -> None:
        """KC02: Exactly three dedicated broker services configured."""
        services = self.default_cfg["services"]
        brokers = [
            name
            for name, svc in services.items()
            if str(svc.get("environment", {}).get("KAFKA_PROCESS_ROLES", ""))
            == "broker"
        ]
        self.assertEqual(sorted(brokers), sorted(EXPECTED_BROKERS))

    def test_kc03_no_zookeeper_services_or_dependencies(self) -> None:
        """KC03: No ZooKeeper services, env vars, or depends_on references exist."""
        services = self.default_cfg["services"]
        self.assertEqual(set(services.keys()), EXPECTED_SERVICES)
        for name, svc in services.items():
            self.assertNotIn("zookeeper", name.lower())
            self.assertNotIn("zookeeper", str(svc.get("image", "")).lower())
            for dep in (svc.get("depends_on") or {}).keys():
                self.assertNotIn("zookeeper", dep.lower())
            for env_key, env_val in (svc.get("environment") or {}).items():
                self.assertNotIn("ZOOKEEPER", env_key.upper())
                self.assertNotIn("zookeeper", str(env_val or "").lower())

    def test_kc04_six_unique_node_ids(self) -> None:
        """KC04: Six unique node IDs (101, 102, 103 for controllers; 1, 2, 3 for brokers)."""
        services = self.default_cfg["services"]
        expected_ids = {
            "kafka-controller-1": 101,
            "kafka-controller-2": 102,
            "kafka-controller-3": 103,
            "kafka-1": 1,
            "kafka-2": 2,
            "kafka-3": 3,
        }
        seen_ids: set[int] = set()
        for svc_name, exp_id in expected_ids.items():
            nid = int(services[svc_name]["environment"]["KAFKA_NODE_ID"])
            self.assertEqual(nid, exp_id)
            seen_ids.add(nid)
        self.assertEqual(len(seen_ids), 6)

    def test_kc05_identical_valid_quorum_voters(self) -> None:
        """KC05: All six Kafka nodes share identical valid controller.quorum.voters."""
        services = self.default_cfg["services"]
        for svc_name in (*EXPECTED_CONTROLLERS, *EXPECTED_BROKERS):
            env = services[svc_name]["environment"]
            self.assertEqual(env["KAFKA_CONTROLLER_QUORUM_VOTERS"], EXPECTED_VOTERS)
            self.assertEqual(env["KAFKA_CONTROLLER_LISTENER_NAMES"], "CONTROLLER")

    def test_kc06_controller_listeners_match_voters(self) -> None:
        """KC06: Controller listener ports (9093) match static quorum voter endpoints."""
        services = self.default_cfg["services"]
        for svc_name in EXPECTED_CONTROLLERS:
            env = services[svc_name]["environment"]
            self.assertEqual(env["KAFKA_LISTENERS"], "CONTROLLER://0.0.0.0:9093")
            self.assertIn("CONTROLLER:PLAINTEXT", env["KAFKA_LISTENER_SECURITY_PROTOCOL_MAP"])
            self.assertNotIn("KAFKA_ADVERTISED_LISTENERS", env)

    def test_kc07_broker_and_controller_roles_isolated(self) -> None:
        """KC07: No combined roles; controllers lack client listeners; brokers lack CONTROLLER listener."""
        services = self.default_cfg["services"]
        for ctrl in EXPECTED_CONTROLLERS:
            env = services[ctrl]["environment"]
            self.assertEqual(env["KAFKA_PROCESS_ROLES"], "controller")
            self.assertNotIn("EXTERNAL://", env["KAFKA_LISTENERS"])
            self.assertNotIn("INTERNAL://", env["KAFKA_LISTENERS"])
        for idx, broker in enumerate(EXPECTED_BROKERS, start=1):
            env = services[broker]["environment"]
            self.assertEqual(env["KAFKA_PROCESS_ROLES"], "broker")
            self.assertNotIn("CONTROLLER://", env["KAFKA_LISTENERS"])
            self.assertIn(f"INTERNAL://0.0.0.0:{19091 + idx}", env["KAFKA_LISTENERS"])
            self.assertIn(f"EXTERNAL://0.0.0.0:{9091 + idx}", env["KAFKA_LISTENERS"])

    def test_kc08_controller_and_internal_ports_not_published(self) -> None:
        """KC08: Controller (9093) and internal broker (19092-19094) ports are never published."""
        services = self.default_cfg["services"]
        for ctrl in EXPECTED_CONTROLLERS:
            self.assertEqual(extract_published_ports(services[ctrl]), [])
        for idx, broker in enumerate(EXPECTED_BROKERS, start=1):
            ports = extract_published_ports(services[broker])
            target_ports = {t for _, _, t in ports}
            self.assertNotIn(19091 + idx, target_ports)
            self.assertIn(9091 + idx, target_ports)

    def test_kc09_external_advertised_listeners_configurable(self) -> None:
        """KC09: External advertised hostnames, ports, and bind addresses bind effectively."""
        cfg = render_kraft_config(
            {
                "EXTERNAL_KAFKA_1_HOST": "kraft-1.lab.internal",
                "EXTERNAL_KAFKA_2_HOST": "kraft-2.lab.internal",
                "EXTERNAL_KAFKA_3_HOST": "kraft-3.lab.internal",
                "EXTERNAL_KAFKA_1_PORT": "19192",
                "EXTERNAL_KAFKA_2_PORT": "19193",
                "EXTERNAL_KAFKA_3_PORT": "19194",
                "KAFKA_EXTERNAL_BIND_ADDRESS": "0.0.0.0",
            }
        )
        services = cfg["services"]
        for idx, (host, port) in enumerate(
            [
                ("kraft-1.lab.internal", 19192),
                ("kraft-2.lab.internal", 19193),
                ("kraft-3.lab.internal", 19194),
            ],
            start=1,
        ):
            svc = services[f"kafka-{idx}"]
            adv = svc["environment"]["KAFKA_ADVERTISED_LISTENERS"]
            self.assertEqual(
                adv,
                f"INTERNAL://kafka-{idx}:{19091 + idx},EXTERNAL://{host}:{port}",
            )
            self.assertIn(("0.0.0.0", port, 9091 + idx), extract_published_ports(svc))

    def test_kc10_pinned_modern_kafka_image_no_legacy_leak(self) -> None:
        """KC10: Pinned 8.2.5 image selected despite legacy .env KAFKA_VERSION=7.5.0; 7.5.0 rejected."""
        services = self.default_cfg["services"]
        self.assertEqual(self.default_cfg["name"], "kafka-kraft-cluster")
        for svc_name in (*EXPECTED_CONTROLLERS, *EXPECTED_BROKERS):
            self.assertEqual(services[svc_name]["image"], "confluentinc/cp-kafka:8.2.5")

        # Legacy 7.5.0 must be rejected even if supplied as KRAFT_KAFKA_VERSION
        env = {k: v for k, v in os.environ.items() if k not in CONFIG_ENV_KEYS_TO_STRIP}
        env["KAFKA_RUNTIME"] = "kraft"
        env["KRAFT_KAFKA_VERSION"] = "7.5.0"
        proc = subprocess.run(
            [str(COMPOSE_WRAPPER), "config", "--quiet"],
            cwd=str(REPO_ROOT),
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(proc.returncode, 0)

    def test_kc11_mode_specific_resource_presets(self) -> None:
        """KC11: Controller and broker heap, memory, and CPU bind across all resource presets."""
        expected_profiles = {
            "local-dev": ("1G", 2 * 1024**3, 2.0, "512M", 1 * 1024**3, 1.0),
            "integration": ("2G", 3584 * 1024**2, 2.0, "1G", 2 * 1024**3, 1.0),
            "performance": ("4G", 6 * 1024**3, 4.0, "2G", 4 * 1024**3, 2.0),
            "legacy-8g": ("8G", 10 * 1024**3, 4.0, "2G", 4 * 1024**3, 2.0),
        }
        for prof, (b_heap, b_mem, b_cpu, c_heap, c_mem, c_cpu) in expected_profiles.items():
            cfg = render_kraft_config({"PROFILE": prof})
            b1 = cfg["services"]["kafka-1"]
            c1 = cfg["services"]["kafka-controller-1"]
            self.assertEqual(b1["environment"]["KAFKA_HEAP_OPTS"], f"-Xmx{b_heap} -Xms{b_heap}")
            self.assertEqual(int(b1["mem_limit"]), b_mem)
            self.assertAlmostEqual(float(b1["cpus"]), b_cpu)
            self.assertEqual(c1["environment"]["KAFKA_HEAP_OPTS"], f"-Xmx{c_heap} -Xms{c_heap}")
            self.assertEqual(int(c1["mem_limit"]), c_mem)
            self.assertAlmostEqual(float(c1["cpus"]), c_cpu)

    def test_kc12_durability_baseline_preserved(self) -> None:
        """KC12: RF=3, min.insync.replicas=2, offsets/tx replication, auto-create=false, unclean=false preserved."""
        services = self.default_cfg["services"]
        for broker in EXPECTED_BROKERS:
            env = services[broker]["environment"]
            self.assertEqual(int(env["KAFKA_DEFAULT_REPLICATION_FACTOR"]), 3)
            self.assertEqual(int(env["KAFKA_MIN_INSYNC_REPLICAS"]), 2)
            self.assertEqual(int(env["KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR"]), 3)
            self.assertEqual(int(env["KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR"]), 3)
            self.assertEqual(int(env["KAFKA_TRANSACTION_STATE_LOG_MIN_ISR"]), 2)
            self.assertEqual(str(env["KAFKA_AUTO_CREATE_TOPICS_ENABLE"]).lower(), "false")
            self.assertEqual(str(env["KAFKA_UNCLEAN_LEADER_ELECTION_ENABLE"]).lower(), "false")

    def test_kc13_independent_volumes_no_legacy_reuse(self) -> None:
        """KC13: Six independent controller/broker volumes with runtime=kraft labels and zero legacy overlap."""
        vols = self.default_cfg["volumes"]
        self.assertEqual(set(vols.keys()), EXPECTED_VOLUMES)
        self.assertTrue(set(vols.keys()).isdisjoint(LEGACY_VOLUMES))
        for vname, vspec in vols.items():
            self.assertEqual((vspec.get("labels") or {}).get("com.kiq.runtime"), "kraft", vname)
        services = self.default_cfg["services"]
        mounted_sources: set[str] = set()
        for svc_name in (*EXPECTED_CONTROLLERS, *EXPECTED_BROKERS):
            mounts = services[svc_name].get("volumes") or []
            named_mounts = [m for m in mounts if m.get("type") == "volume"]
            bind_mounts = [m for m in mounts if m.get("type") == "bind"]
            self.assertEqual(len(named_mounts), 1, svc_name)
            src = named_mounts[0]["source"]
            self.assertNotIn(src, mounted_sources)
            self.assertIn(src, EXPECTED_VOLUMES)
            mounted_sources.add(src)
            # Verify guarded entrypoint script is mounted read-only on all 6 KRaft nodes (R01)
            self.assertTrue(
                any(
                    m.get("target") == "/usr/local/bin/kiq-kraft-entrypoint.sh"
                    and m.get("read_only") is True
                    for m in bind_mounts
                ),
                f"{svc_name} missing read-only guarded entrypoint mount",
            )
            self.assertEqual(
                services[svc_name].get("entrypoint"),
                ["/usr/local/bin/kiq-kraft-entrypoint.sh"],
                svc_name,
            )
            self.assertEqual(
                services[svc_name]["environment"].get("KIQ_KRAFT_ALLOW_INITIAL_FORMAT"),
                "false",
                svc_name,
            )

    def test_kc14_optional_ui_kraft_compatible_no_zk(self) -> None:
        """KC14: Optional Kafka UI uses pinned kafbat/kafka-ui:v1.5.1 with no ZooKeeper config."""
        ui = self.default_cfg["services"]["kafka-ui"]
        self.assertEqual(ui["image"], "kafbat/kafka-ui:v1.5.1")
        env = ui["environment"]
        self.assertNotIn("KAFKA_CLUSTERS_0_ZOOKEEPER", env)
        self.assertEqual(
            env["KAFKA_CLUSTERS_0_BOOTSTRAPSERVERS"],
            "kafka-1:19092,kafka-2:19093,kafka-3:19094",
        )

    def test_kc15_no_fixed_container_names_or_example_cluster_id(self) -> None:
        """KC15: No fixed global container_name fields and no hard-coded example Cluster ID."""
        services = self.default_cfg["services"]
        for name, svc in services.items():
            self.assertNotIn("container_name", svc, f"{name} must not define fixed container_name")
            cid = str((svc.get("environment") or {}).get("CLUSTER_ID", "") or "")
            self.assertNotEqual(cid, "MkU3OEVBNTcwNTJENDM2Qk")
            self.assertEqual(cid, "")


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(KraftEffectiveConfigTests)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    sys.exit(0 if result.wasSuccessful() else 1)
