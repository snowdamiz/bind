#!/usr/bin/env python3
"""Dry staging host contract checks. Never contacts hosts or reads real exports.

Default: dependency-free fixture, negative controls, actual selected unit +
T0.4.4 generated drop-in audit. --render adds complete strict Jinja rendering
and YAML parsing when PyYAML/Jinja2 are available (CI).
"""
from __future__ import annotations

import argparse
import configparser
import copy
import hashlib
import importlib.util
import itertools
import json
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

from check_admin_network import validate as check_admin
from prepare_inventory import ROOT, ROLES, handoff_gaps, prepare, reference_firewall

SCRIPTS = ROOT / "scripts"
ROLES_DIR = ROOT / "roles"
FIXTURE = ROOT / "inventories/staging"
HOST_UNITS = {
    "gateway": ("bind-gateway@.service", "bind-loader@.service"),
    "api": ("bind-api@.service", "bind-worker.service", "bind-worker-sandbox.service"),
}
SECRET_ROOT = ROOT.parent / "secrets"
DOC = json.loads((FIXTURE / "tofu-output.fixture.json").read_text())
INVENTORY = json.loads((FIXTURE / "hosts.yml").read_text())
GROUPS = INVENTORY["all"]["children"]["staging"]["children"]
TANG = importlib.util.spec_from_file_location(
    "tang_binding", ROLES_DIR / "disk_encryption/files/check-tang-binding.py")
tang = importlib.util.module_from_spec(TANG)
TANG.loader.exec_module(tang)


def host_vars(role):
    return {**INVENTORY["all"]["vars"], **GROUPS[role + "_hosts"]["hosts"][role],
            "inventory_hostname": role, "bind_services_shard_count": 1}


def scalar_render(template, variables):
    """Exact substitution for the current scalar-only Mesh unit templates.

    Fail if a template gains arbitrary Jinja logic; full CI Jinja rendering
    must then become mandatory rather than silently dropping expressions.
    """
    def replace(match):
        value = variables[match[1]]
        if type(value) not in (str, int) or "\n" in str(value):
            raise ValueError("non-scalar unit variable")
        return str(value)
    rendered = re.sub(r"{{\s*([A-Za-z_][A-Za-z0-9_]*)\s*}}", replace, template)
    assert not any(token in rendered for token in ("{{", "{%", "{#"))
    return rendered


def unit_config(text):
    unit = configparser.ConfigParser(strict=False, interpolation=None)
    unit.read_string(text)
    return unit


def assert_mesh_unit(name, text, role):
    parser = unit_config(text)
    svc = parser["Service"]
    unit = parser["Unit"]
    identity = name.split("@")[0].removesuffix(".service")
    assert svc["User"] == svc["Group"] == identity
    assert svc["Restart"] == "always" and svc["NoNewPrivileges"] == "yes"
    assert "MemoryMax" in svc
    assert "bind-encrypted-data-ready.service" in unit["Requires"]
    assert "bind-firewall.service" in unit["Requires"]
    assert "bind-encrypted-data-ready.service" in unit["BindsTo"]
    assert "AssertPathIsMountPoint=/srv/bind" in text
    assert "AssertPathExists=/etc/bind/service-runtime-qualified" in text
    env = dict(line.removeprefix("Environment=").split("=", 1)
               for line in text.splitlines() if line.startswith("Environment="))
    assert env["BIND_PG_HOST"] == "10.42.0.11" and env["BIND_PG_PORT"] == "5432"
    assert env["BIND_PG_SSLMODE"] == "verify-full"
    assert env["BIND_PRIVATE_LISTEN_ADDR"] == host_vars(role)["vrack_ip"]
    assert "EnvironmentFile=" not in text
    for forbidden in ("PASSWORD", "SECRET", "TOKEN", "PRIVATE_KEY", "API_KEY"):
        assert not any(forbidden in key for key in env)
    if name in ("bind-gateway@.service", "bind-api@.service"):
        assert env["BIND_LISTEN_ADDR"] == "0.0.0.0:443"
        assert env["BIND_TLS_HOSTNAME"] == host_vars(role)["tls_hostname"]
        assert "BIND_TLS_CERT" not in env and "BIND_TLS_KEY_PATH" not in env
        assert "AssertPathExists=/etc/bind/native-tls-qualified" in text
        assert svc["CapabilityBoundingSet"] == svc["AmbientCapabilities"] == "CAP_NET_BIND_SERVICE"
    else:
        assert svc["CapabilityBoundingSet"] == svc["AmbientCapabilities"] == ""
        assert "BIND_LISTEN_ADDR" not in env
    if name == "bind-loader@.service":
        assert svc["WatchdogSec"] == "60s"
    if name == "bind-worker-sandbox.service":
        assert "BIND_CLICKHOUSE_URL" not in env and "BIND_R2_ENDPOINT" not in env
    if name != "bind-gateway@.service":
        if "BIND_CLICKHOUSE_URL" in env:
            assert env["BIND_CLICKHOUSE_URL"] == "https://10.42.0.11:8443"


class ContractTests(unittest.TestCase):
    def test_fixture_exact_output_and_roles(self):
        self.assertEqual(prepare(DOC, fixture=True), INVENTORY)
        self.assertTrue(INVENTORY["all"]["vars"]["bind_fixture_inventory"])
        self.assertFalse(INVENTORY["all"]["vars"]["bind_host_config_approved"])
        self.assertEqual(set(GROUPS["clickhouse_hosts"]["hosts"]), {"api"})
        self.assertEqual(set(GROUPS["postgres_hosts"]["hosts"]), {"api"})
        self.assertEqual(set(GROUPS["tang_hosts"]["hosts"]), set(ROLES))
        for role in ROLES:
            host = host_vars(role)
            nft = DOC["nftables_by_host"]["value"][role]
            self.assertEqual(host["bind_nftables_rules"], nft)
            self.assertEqual(host["bind_nftables_sha256"], hashlib.sha256(nft.encode()).hexdigest())
            self.assertEqual(host["ansible_host"], "{{ wireguard_ip }}")
            self.assertEqual(host["origin_https_url"], DOC["origin_https_urls"]["value"][role])
        self.assertIn("gateway: peer TCP 7500 missing from #48 output", handoff_gaps(INVENTORY))
        self.assertIn("api: peer TCP 7500 missing from #48 output", handoff_gaps(INVENTORY))
        self.assertEqual(len(handoff_gaps(INVENTORY)), 5)

    def test_updated_reviewed_ports_not_silently_added(self):
        doc = copy.deepcopy(DOC)
        for role in ROLES:
            host = doc["host_inventory"]["value"][role]
            host["peer_tcp_ports"] += [7500, 9100] + ([9363] if role == "api" else [])
            doc["nftables_by_host"]["value"][role] = reference_firewall(
                host, ["192.0.2.0/24"], ["2001:db8::/32"], ["203.0.113.1/32"])
        inv = prepare(doc, fixture=True)
        self.assertEqual(handoff_gaps(inv), [])
        self.assertEqual(inv["all"]["children"]["staging"]["children"]["gateway_hosts"]["hosts"]["gateway"]["bind_nftables_rules"],
                         doc["nftables_by_host"]["value"]["gateway"])

    def test_reject_synthetic_as_live(self):
        with self.assertRaises(ValueError):
            prepare(DOC)

    def test_reject_wrong_host_handoff(self):
        for key, value in {
            "server_id": 2, "vrack_interface_id": "not-a-vni", "private_ipv4": "10.42.0.10/16",
            "public_interface": "eno2", "peer_ipv4": "10.42.0.99", "peer_tcp_ports": [22],
            "tls_port": 8081, "wireguard_port": 22, "tls_hostname": "api-staging.example.invalid",
        }.items():
            with self.subTest(key=key):
                doc = copy.deepcopy(DOC)
                doc["host_inventory"]["value"]["gateway"][key] = value
                with self.assertRaises(ValueError):
                    prepare(doc, fixture=True)

    def test_reject_swapped_firewall_and_policy_changes(self):
        doc = copy.deepcopy(DOC)
        rules = doc["nftables_by_host"]["value"]
        rules["api"], rules["gateway"] = rules["gateway"], rules["api"]
        with self.assertRaises(ValueError):
            prepare(doc, fixture=True)
        for old, new in (("policy drop;", "policy accept;"), ("tcp dport 443", "tcp dport 22"),
                         ("192.0.2.0/24", "0.0.0.0/0"), ("203.0.113.1/32", "203.0.0.0/16"),
                         ("destroy table inet bind_staging", "flush ruleset"),
                         ("ct state invalid drop", "ct state invalid accept")):
            doc = copy.deepcopy(DOC)
            rules = doc["nftables_by_host"]["value"]
            rules["api"] = rules["api"].replace(old, new)
            with self.subTest(old=old), self.assertRaises(ValueError):
                prepare(doc, fixture=True)

    def test_reject_non_us_or_inconsistent_r2_and_origin(self):
        for key, value in (("jurisdiction", "eu"), ("s3_endpoint", "http://example.invalid"),
                           ("buckets", {"segments": "bind-staging-segments"})):
            doc = copy.deepcopy(DOC)
            doc["r2"]["value"][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                prepare(doc, fixture=True)
        doc = copy.deepcopy(DOC)
        doc["origin_https_urls"]["value"]["api"] = "https://wrong.example.invalid"
        with self.assertRaises(ValueError):
            prepare(doc, fixture=True)

    def test_admin_network_rejects_broad_or_duplicate_peers(self):
        data = {"address": "10.99.0.10/24", "other_address": "10.99.0.11/24",
                "ip": "10.99.0.10", "private": "10.42.0.0/24",
                "peers": [{"name": "synthetic", "public_key": "B"*43+"=", "allowed_ips": "10.99.0.1/32"}]}
        check_admin(data)
        for field, value in (("allowed_ips", "0.0.0.0/0"), ("allowed_ips", "10.99.0.11/32"),
                             ("allowed_ips", "10.42.0.1/32"), ("public_key", "A"*43+"="),
                             ("name", "bad\nname")):
            invalid = copy.deepcopy(data)
            invalid["peers"][0][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                check_admin(invalid)
        invalid = copy.deepcopy(data)
        invalid["peers"] *= 2
        with self.assertRaises(ValueError):
            check_admin(invalid)
        invalid = {**data, "private": "10.99.0.0/24"}
        with self.assertRaises(ValueError):
            check_admin(invalid)

    def test_pinned_tang_rejects_wrong_binding(self):
        url, thp = "http://10.42.0.11:7500", "X"*43
        row = "1: tang '" + json.dumps({"url": url, "thp": thp}) + "'"
        self.assertTrue(tang.valid(row, url, thp))
        for bad in ("", row + "\n" + row, row.replace("tang", "sss"), row.replace(thp, "Y"*43),
                    row.replace(url, url+"-wrong"), "1: tang " + json.dumps({"url": url})):
            self.assertFalse(tang.valid(bad, url, thp))

    def test_no_destructive_storage_or_origin_key_distribution(self):
        disk = (ROLES_DIR / "disk_encryption/tasks/main.yml").read_text()
        for command in ("luksFormat", "mkfs", "luks bind", "wipefs"):
            self.assertNotIn(command, disk)
        self.assertLess(disk.index("Verify exact LUKS mapping"), disk.index("Start encrypted data mount"))
        self.assertLess(disk.index("Verify exact encrypted mount"), disk.index("Create encrypted core dump directory"))
        tls = (ROLES_DIR / "tls/tasks/main.yml").read_text()
        self.assertIn("bind-pg-tls", tls)
        self.assertIn("bind-ch-tls", tls)
        self.assertNotIn("tls_origin_key", tls)
        self.assertNotIn("bind-tls", tls)
        self.assertNotIn("openssl req", tls)
        services = (ROLES_DIR / "bind_services/tasks/main.yml").read_text()
        self.assertNotIn("state: started", services)
        self.assertIn('mode: "0700"', services)
        self.assertIn("20-credentials.conf", services)
        self.assertIn('loop: "{{ bind_services_units }}"', services)
        self.assertIn('groups: ""', services)
        firewall = (ROLES_DIR / "firewall/tasks/main.yml").read_text()
        self.assertIn('content: "{{ bind_nftables_rules }}"', firewall)
        self.assertIn("nft -c -f %s", firewall)
        self.assertIn("installed_firewall.stat.checksum == bind_nftables_sha256", firewall)

    def test_source_secret_hygiene(self):
        private_begin = "-----BEGIN " + r"[A-Z0-9 ]*PRIVATE KEY-----"
        raw_wireguard = r"(?m)^\s*PrivateKey\s*=\s*[A-Za-z0-9+/=]{40,}\s*$"
        for path in ROOT.rglob("*"):
            if path.is_file() and path.suffix not in (".pyc",) and path != Path(__file__):
                source = path.read_text(errors="ignore")
                self.assertIsNone(re.search(private_begin, source), path.name)
                self.assertIsNone(re.search(raw_wireguard, source), path.name)

    def test_all_entrypoints_have_preflight(self):
        for path in (ROOT / "playbooks").glob("*.yml"):
            if path.name != "preflight.yml":
                self.assertIn("import_playbook: preflight.yml", path.read_text())
        preflight = (ROOT / "playbooks/preflight.yml").read_text()
        self.assertLess(preflight.index("gather_facts: false"), preflight.index("gather_facts: true"))
        self.assertIn("not (bind_fixture_inventory | default(true) | bool)", preflight)
        self.assertIn("bind_host_config_approved | default(false)", preflight)


def audit_selected_units():
    if not (SECRET_ROOT / "scripts/audit-secrets.py").is_file():
        raise RuntimeError("T0.4.4 generated drop-ins and audit tool are required")
    failures = []
    with tempfile.TemporaryDirectory(prefix="bind-config-fixture-") as temp:
        for role, names in HOST_UNITS.items():
            directory = Path(temp) / role
            directory.mkdir()
            for name in names:
                template = (ROLES_DIR / "bind_services/templates" / (name + ".j2")).read_text()
                rendered = scalar_render(template, host_vars(role))
                assert_mesh_unit(name, rendered, role)
                (directory / name).write_text(rendered)
                dropin = directory / (name + ".d")
                dropin.mkdir()
                shutil.copyfile(SECRET_ROOT / "systemd" / (name + ".d") / "20-credentials.conf",
                                dropin / "20-credentials.conf")
            run = subprocess.run([sys.executable, "-B", str(SECRET_ROOT / "scripts/audit-secrets.py"),
                                  "--systemd-only", "--host", role, "--systemd-dir", str(directory)], check=False)
            if run.returncode != 0:
                failures.append(role)
            else:
                print(f"PASS: {role} {len(names)} selected base units + T0.4.4 generated drop-ins", flush=True)
    return not failures


def render_all():
    import yaml
    from jinja2 import Environment, StrictUndefined
    env = Environment(undefined=StrictUndefined, keep_trailing_newline=True,
                      trim_blocks=True, lstrip_blocks=False)
    env.filters["bool"] = lambda value: value is True or str(value).lower() in ("yes", "on", "1", "true")
    count = 0
    for path in itertools.chain(ROOT.rglob("*.yml"), [ROOT / ".ansible-lint", ROOT / ".yamllint"]):
        yaml.safe_load(path.read_text())
    for rolepath in sorted(ROLES_DIR.iterdir()):
        if not (rolepath / "templates").is_dir():
            continue
        role = rolepath.name
        defaults_path = rolepath / "defaults/main.yml"
        defaults = yaml.safe_load(defaults_path.read_text()) if defaults_path.exists() else {}
        hosts = ("api",) if role in ("clickhouse", "postgres") else ROLES
        for host in hosts:
            vals = {**defaults, **host_vars(host)}
            # Resolve role default expressions in context, recursively for Keeper nodes.
            def resolve(value):
                if isinstance(value, str) and "{{" in value:
                    return env.from_string(value).render(vals)
                if isinstance(value, list):
                    return [resolve(v) for v in value]
                if isinstance(value, dict):
                    return {k: resolve(v) for k, v in value.items()}
                return value
            for _ in range(4):
                vals = {k: resolve(v) for k, v in vals.items()}
            for tpl in sorted((rolepath / "templates").glob("*.j2")):
                name = tpl.name.removesuffix(".j2")
                if role == "bind_services" and name not in HOST_UNITS[host]:
                    continue
                content = env.from_string(tpl.read_text()).render(vals)
                assert "{{" not in content and "{%" not in content, tpl
                count += 1
                if role == "bind_services":
                    assert content == scalar_render(tpl.read_text(), host_vars(host))
                    assert_mesh_unit(name, content, host)
                elif name.endswith(".xml"):
                    xml = ET.fromstring(content)
                    assert xml.tag == "clickhouse"
                    if name == "10-network-tls.xml":
                        assert [n.text for n in xml.findall("listen_host")] == [vals["vrack_ip"]]
                        assert xml.findtext("https_port") == "8443"
                        assert xml.find("http_port").get("remove") == "1"
                        assert xml.find("tcp_port").get("remove") == "1"
                        assert xml.findtext("./openSSL/server/privateKeyFile") == vals["tls_clickhouse_key"]
                    elif name == "20-storage-policy.xml":
                        assert xml.find("./storage_configuration/policies/hot_cold/volumes/cold") is not None
                        assert xml.findtext("./storage_configuration/disks/cold_local/path") != xml.findtext("path")
                    elif name == "40-metrics.xml":
                        assert xml.findtext("./access_control_improvements/throw_on_unmatched_row_policies") == "true"
                        assert xml.findtext("custom_settings_prefixes") == "SQL_"
                    elif name == "50-access-profiles.xml":
                        assert xml.findtext("./profiles/ops_agent/readonly") == "1"
                        for profile in ("bind_chat", "bind_chat_long", "bind_dash", "bind_dash_long"):
                            assert xml.findtext(f"./profiles/{profile}/readonly") == "0"
                            assert xml.find(f"./profiles/{profile}/constraints/serialize_query_plan/const") is not None
                    elif name == "60-disable-default.xml":
                        assert xml.find("./users/default").get("remove") == "1"
                elif name == "99-bind.conf":
                    assert "ssl = on" in content and "password_encryption = 'scram-sha-256'" in content
                    assert f"listen_addresses = '{vals['vrack_ip']}'" in content
                    assert "ssl_key_file = '/etc/bind/tls/postgres.key'" in content
                elif name == "pg_hba.conf":
                    rules = [line.split() for line in content.splitlines() if line and not line.startswith("#")]
                    assert all(rule[0] == "hostssl" and rule[3].endswith("/32") and rule[4] == "scram-sha-256"
                               for rule in rules if rule[0] != "local")
                elif name == "pgbackrest.conf":
                    parser = unit_config(content)
                    assert parser["global"]["repo1-cipher-type"] == "aes-256-cbc"
                elif name == "init-roles.sql" and role == "postgres":
                    assert "NOBYPASSRLS" in content and "ALTER ROLE bind_api SET statement_timeout = '5s';" in content
                elif name == "init-roles.sql" and role == "clickhouse":
                    assert "CREATE ROLE IF NOT EXISTS bind_migrator_role" in content
                    assert "CREATE USER" not in "\n".join(line for line in content.splitlines() if not line.startswith("--"))
                elif name == "vrack.yaml":
                    net = yaml.safe_load(content)["network"]["ethernets"][vals["vrack_interface"]]
                    assert net["addresses"] == [vals["vrack_address"]]
                    assert not net["dhcp4"] and not net["dhcp6"] and not net["accept-ra"]
                    assert "gateway4" not in net and "routes" not in net
                elif name == "wg0.conf":
                    assert f"Address = {vals['wireguard_address']}" in content
                    assert "PrivateKey =" not in content and "AllowedIPs = 10.99.0.1/32" in content
                elif name == "sshd-bind.conf":
                    assert re.findall(r"(?m)^ListenAddress (.+)$", content) == [vals["wireguard_ip"]]
                    assert "PasswordAuthentication no" in content and "AuthorizedKeysFile none" in content
                elif name == "prometheus-node-exporter.default":
                    assert f"--web.listen-address={vals['vrack_ip']}:9100" in content
                elif name == "overrides.json":
                    assert json.loads(content)["ingest_pause"] is False
    print(f"PASS: {count} placed templates rendered; YAML/XML/unit invariants")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--render", action="store_true", help="also require PyYAML and Jinja2 for full template validation")
    args = parser.parse_args()
    result = unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(ContractTests))
    if not result.wasSuccessful():
        return 1
    if not audit_selected_units():
        return 1
    if args.render:
        render_all()
    else:
        print("NOTE: full Jinja/YAML rendering requires --render and its CI dependencies.")
    print("PASS: offline fixture only; no host, TLS handshake, package or staging smoke qualification")
    return 0


if __name__ == "__main__":
    sys.exit(main())
