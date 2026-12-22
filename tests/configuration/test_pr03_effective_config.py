#!/usr/bin/env python3
"""Effective Compose configuration test suite for KIQ-PR03 (EC01-EC16).

Validates the rendered effective Docker Compose JSON emitted by
``scripts/compose.sh config --format json`` across all four PR03 reference
environments and secure KRaft (``KAFKA_SECURITY_MODE=sasl_ssl``) deployments.
"""

from __future__ import annotations

import ipaddress
import json
import os
from pathlib import Path
import subprocess
from typing import Any
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
COMPOSE_WRAPPER = REPO_ROOT / "scripts" / "compose.sh"

CONTROLLERS = ("kafka-controller-1", "kafka-controller-2", "kafka-controller-3")
BROKERS = ("kafka-1", "kafka-2", "kafka-3")
ALL_KRAFT_NODES = CONTROLLERS + BROKERS


def render_effective_config(
    env_overrides: dict[str, str] | None = None,
) -> dict[str, Any]:
    """Render effective Compose JSON via ``scripts/compose.sh``.

    :param env_overrides: Environment variable overrides applied to a clean env.
    :return: Parsed effective Compose configuration dictionary.
    :raises RuntimeError: If ``scripts/compose.sh`` fails.
    """
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "HOME": os.environ.get("HOME", "/tmp"),
        "KIQ_STATE_DIR": "/tmp/kiq-ec-test-state",
    }
    if env_overrides:
        env.update(env_overrides)

    proc = subprocess.run(
        [str(COMPOSE_WRAPPER), "config", "--format", "json"],
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"compose.sh config failed (rc={proc.returncode}): "
            f"{proc.stderr.strip() or proc.stdout.strip()}"
        )
    return json.loads(proc.stdout)


class Pr03EffectiveConfigTests(unittest.TestCase):
    """Effective configuration qualification tests for KIQ-PR03 (EC01-EC16)."""

    def test_ec01_environment_specific_project_names(self) -> None:
        """EC01: Each named reference environment resolves a distinct project name."""
        expected = {
            "local-dev": "kiq-local-dev",
            "integration": "kiq-integration",
            "resilience-lab": "kiq-resilience-lab",
            "performance": "kiq-performance",
        }
        seen: set[str] = set()
        for env_name, proj_name in expected.items():
            cfg = render_effective_config({"ENVIRONMENT": env_name})
            actual = cfg.get("name")
            self.assertEqual(actual, proj_name)
            seen.add(actual)
        self.assertEqual(len(seen), 4)

    def test_ec02_independent_network_identities_and_subnets(self) -> None:
        """EC02: Reference environments have distinct networks and non-overlapping CIDRs."""
        networks: list[ipaddress.IPv4Network] = []
        net_names: set[str] = set()
        for env_name in ("local-dev", "integration", "resilience-lab", "performance"):
            cfg = render_effective_config({"ENVIRONMENT": env_name})
            net_cfg = cfg["networks"]["kafka-network"]
            net_names.add(net_cfg.get("name", f"{cfg['name']}_kafka-network"))
            subnet = net_cfg["ipam"]["config"][0]["subnet"]
            cidr = ipaddress.ip_network(subnet, strict=False)
            for prev in networks:
                self.assertFalse(
                    cidr.overlaps(prev),
                    f"Environment {env_name} subnet {cidr} overlaps {prev}",
                )
            networks.append(cidr)
        self.assertEqual(len(net_names), 4)

    def test_ec03_distinct_persistent_volume_identities(self) -> None:
        """EC03: Independent environments produce distinct project-scoped volume names."""
        int_cfg = render_effective_config({"ENVIRONMENT": "integration"})
        lab_cfg = render_effective_config({"ENVIRONMENT": "resilience-lab"})
        int_vols = {v.get("name") for v in int_cfg["volumes"].values()}
        lab_vols = {v.get("name") for v in lab_cfg["volumes"].values()}
        self.assertEqual(len(int_vols), 6)
        self.assertEqual(len(lab_vols), 6)
        self.assertTrue(int_vols.isdisjoint(lab_vols))
        for spec in int_cfg["volumes"].values():
            self.assertEqual(spec.get("labels", {}).get("com.kiq.environment"), "integration")
            self.assertEqual(spec.get("labels", {}).get("com.kiq.security_mode"), "sasl_ssl")

    def test_ec04_non_overlapping_reference_port_allocations(self) -> None:
        """EC04: All four reference environments publish non-overlapping host ports."""
        used_ports: dict[str, str] = {}
        for env_name in ("local-dev", "integration", "resilience-lab", "performance"):
            cfg = render_effective_config({"ENVIRONMENT": env_name})
            for svc_name, svc in cfg["services"].items():
                for p in svc.get("ports", []):
                    pub = str(p.get("published"))
                    self.assertNotIn(
                        pub,
                        used_ports,
                        f"Port {pub} collides between {env_name}/{svc_name} and {used_ports.get(pub)}",
                    )
                    used_ports[pub] = f"{env_name}/{svc_name}"

    def test_ec05_no_fixed_global_container_names(self) -> None:
        """EC05: Multi-project configs contain zero fixed global container_name fields."""
        for overrides in (
            {"KAFKA_RUNTIME": "zookeeper"},
            {"ENVIRONMENT": "local-dev", "KAFKA_RUNTIME": "kraft"},
            {"ENVIRONMENT": "integration"},
            {"ENVIRONMENT": "resilience-lab"},
        ):
            cfg = render_effective_config(overrides)
            for svc_name, svc in cfg["services"].items():
                self.assertNotIn(
                    "container_name",
                    svc,
                    f"Fixed container_name found on {svc_name} under {overrides}",
                )

    def test_ec06_secure_profile_selects_valid_listener_protocols(self) -> None:
        """EC06: Secure environments configure SSL controller and SASL_SSL SCRAM-SHA-512 brokers."""
        cfg = render_effective_config({"ENVIRONMENT": "integration"})
        for brk in BROKERS:
            env = cfg["services"][brk]["environment"]
            self.assertEqual(
                env["KAFKA_LISTENER_SECURITY_PROTOCOL_MAP"],
                "CONTROLLER:SSL,INTERNAL:SASL_SSL,EXTERNAL:SASL_SSL",
            )
            self.assertEqual(env["KAFKA_SASL_ENABLED_MECHANISMS"], "SCRAM-SHA-512")
            self.assertEqual(
                env["KAFKA_SASL_MECHANISM_INTER_BROKER_PROTOCOL"], "SCRAM-SHA-512"
            )
            self.assertEqual(env["KAFKA_SSL_ENDPOINT_IDENTIFICATION_ALGORITHM"], "HTTPS")

    def test_ec07_dedicated_controller_security_configuration(self) -> None:
        """EC07: Controllers enforce mTLS SSL, hostname verification, and zero published ports."""
        cfg = render_effective_config({"ENVIRONMENT": "integration"})
        for ctrl in CONTROLLERS:
            svc = cfg["services"][ctrl]
            env = svc["environment"]
            self.assertEqual(svc.get("ports", []), [])
            self.assertEqual(
                env["KAFKA_LISTENER_SECURITY_PROTOCOL_MAP"],
                "CONTROLLER:SSL,INTERNAL:SASL_SSL",
            )
            self.assertEqual(env["KAFKA_SSL_CLIENT_AUTH"], "required")
            self.assertEqual(env["KAFKA_SSL_ENDPOINT_IDENTIFICATION_ALGORITHM"], "HTTPS")
            self.assertEqual(env["KAFKA_SSL_ENABLED_PROTOCOLS"], "TLSv1.3,TLSv1.2")

    def test_ec08_broker_to_broker_security_configuration(self) -> None:
        """EC08: Brokers use SASL_SSL SCRAM-SHA-512 inter-broker auth with protected JAAS file."""
        cfg = render_effective_config({"ENVIRONMENT": "integration"})
        for brk in BROKERS:
            env = cfg["services"][brk]["environment"]
            self.assertEqual(env["KAFKA_INTER_BROKER_LISTENER_NAME"], "INTERNAL")
            self.assertEqual(
                env["KAFKA_SASL_MECHANISM_INTER_BROKER_PROTOCOL"], "SCRAM-SHA-512"
            )
            self.assertIn(
                "-Djava.security.auth.login.config=/etc/kafka/secrets/broker_jaas.conf",
                env["KAFKA_OPTS"],
            )

    def test_ec09_external_broker_advertised_address_consistency(self) -> None:
        """EC09: Custom external advertised hostnames and ports bind consistently in secure mode."""
        cfg = render_effective_config(
            {
                "ENVIRONMENT": "integration",
                "EXTERNAL_KAFKA_1_HOST": "kafka1.int.example",
                "EXTERNAL_KAFKA_2_HOST": "kafka2.int.example",
                "EXTERNAL_KAFKA_3_HOST": "kafka3.int.example",
                "EXTERNAL_KAFKA_1_PORT": "19192",
                "EXTERNAL_KAFKA_2_PORT": "19193",
                "EXTERNAL_KAFKA_3_PORT": "19194",
            }
        )
        for idx, brk in enumerate(BROKERS, 1):
            env = cfg["services"][brk]["environment"]
            exp_port = 19191 + idx
            self.assertIn(
                f"EXTERNAL://kafka{idx}.int.example:{exp_port}",
                env["KAFKA_ADVERTISED_LISTENERS"],
            )
            ports = cfg["services"][brk]["ports"]
            self.assertEqual(len(ports), 1)
            self.assertEqual(str(ports[0]["published"]), str(exp_port))

    def test_ec10_standard_authorizer_on_all_required_nodes(self) -> None:
        """EC10: StandardAuthorizer is enabled on all 3 controllers and all 3 brokers."""
        cfg = render_effective_config({"ENVIRONMENT": "integration"})
        for node in ALL_KRAFT_NODES:
            self.assertEqual(
                cfg["services"][node]["environment"]["KAFKA_AUTHORIZER_CLASS_NAME"],
                "org.apache.kafka.metadata.authorizer.StandardAuthorizer",
            )

    def test_ec11_deny_by_default_acl_configuration(self) -> None:
        """EC11: allow.everyone.if.no.acl.found is explicitly false on all 6 nodes."""
        cfg = render_effective_config({"ENVIRONMENT": "integration"})
        for node in ALL_KRAFT_NODES:
            self.assertEqual(
                str(
                    cfg["services"][node]["environment"][
                        "KAFKA_ALLOW_EVERYONE_IF_NO_ACL_FOUND"
                    ]
                ).lower(),
                "false",
            )

    def test_ec12_application_principals_not_super_users(self) -> None:
        """EC12: Canonical SSL principal mapping and infrastructure-only KAFKA_SUPER_USERS on all 6 nodes."""
        cfg = render_effective_config({"ENVIRONMENT": "integration"})
        expected_super_users = (
            "User:kafka-controller-1;User:kafka-controller-2;User:kafka-controller-3;"
            "User:kafka-1;User:kafka-2;User:kafka-3;User:kiq-broker;User:kiq-admin"
        )
        expected_mapping = (
            "RULE:^CN=([a-zA-Z0-9._-]+)(,.*)?$/$1/,"
            "RULE:^.*,CN=([a-zA-Z0-9._-]+)(,.*)?$/$1/,DEFAULT"
        )
        for node in ALL_KRAFT_NODES:
            env = cfg["services"][node]["environment"]
            su = env["KAFKA_SUPER_USERS"]
            self.assertEqual(su, expected_super_users)
            # Docker Compose `config --format json` re-escapes literal `$` as `$$`
            # so rendered output remains re-parseable; container runtime receives single `$`.
            rendered_mapping = env["KAFKA_SSL_PRINCIPAL_MAPPING_RULES"].replace("$$", "$")
            self.assertEqual(rendered_mapping, expected_mapping)
            for forbidden in ("app-a", "app-b", "kiq-readiness", "kiq-monitor", "User:CN="):
                self.assertNotIn(forbidden, su)

    def test_ec13_secret_references_file_based_and_no_plaintext_passwords(self) -> None:
        """EC13: Secret delivery uses read-only /etc/kafka/secrets mounts with zero inline passwords."""
        cfg = render_effective_config({"ENVIRONMENT": "integration"})
        raw_json = json.dumps(cfg)
        for forbidden_key in (
            "KAFKA_SSL_KEYSTORE_PASSWORD",
            "KAFKA_SSL_KEY_PASSWORD",
            "KAFKA_SSL_TRUSTSTORE_PASSWORD",
            "ScramLoginModule",
            "BEGIN PRIVATE KEY",
        ):
            self.assertNotIn(forbidden_key, raw_json)
        for node in ALL_KRAFT_NODES:
            vols = cfg["services"][node]["volumes"]
            sec_mounts = [
                v for v in vols if v.get("target") == "/etc/kafka/secrets"
            ]
            self.assertEqual(len(sec_mounts), 1)
            self.assertTrue(sec_mounts[0].get("read_only"))

    def test_ec14_no_plaintext_bypass_or_unauthenticated_jmx_in_secure_mode(self) -> None:
        """EC14: Secure mode has zero PLAINTEXT listeners and zero published JMX ports."""
        cfg = render_effective_config({"ENVIRONMENT": "resilience-lab"})
        for node in ALL_KRAFT_NODES:
            env = cfg["services"][node]["environment"]
            self.assertNotIn("PLAINTEXT", env["KAFKA_LISTENER_SECURITY_PROTOCOL_MAP"])
        for brk in BROKERS:
            ports = cfg["services"][brk]["ports"]
            self.assertEqual(len(ports), 1)
            self.assertNotEqual(str(ports[0]["target"]), "9999")
            self.assertEqual(cfg["services"][brk]["environment"]["KAFKA_JMX_OPTS"], "")

    def test_ec15_core_only_secure_mode_excludes_optional_unsecured_services(self) -> None:
        """EC15: Default secure KRaft rendering excludes unauthenticated kafka-ui and jmx-exporter."""
        cfg = render_effective_config({"ENVIRONMENT": "integration"})
        self.assertEqual(set(cfg["services"].keys()), set(ALL_KRAFT_NODES))
        self.assertNotIn("kafka-ui", cfg["services"])
        self.assertNotIn("jmx-exporter", cfg["services"])

    def test_ec16_legacy_mode_rejects_unsupported_secure_settings(self) -> None:
        """EC16: Legacy ZooKeeper mode rejects KAFKA_SECURITY_MODE=sasl_ssl fail-closed."""
        for overrides in (
            {"KAFKA_RUNTIME": "zookeeper", "KAFKA_SECURITY_MODE": "sasl_ssl"},
            {"KAFKA_RUNTIME": "zookeeper", "ENVIRONMENT": "integration"},
        ):
            with self.assertRaises(RuntimeError) as ctx:
                render_effective_config(overrides)
            self.assertIn("zookeeper", str(ctx.exception).lower())


if __name__ == "__main__":
    unittest.main(verbosity=2)
