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
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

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
INVENTORY = json.loads((FIXTURE / "hosts.json").read_text())
GROUPS = INVENTORY["all"]["children"]["staging"]["children"]
TANG = importlib.util.spec_from_file_location(
    "tang_binding", ROLES_DIR / "disk_encryption/files/check-tang-binding.py")
tang = importlib.util.module_from_spec(TANG)
TANG.loader.exec_module(tang)
CREDENTIAL_STORAGE = importlib.util.spec_from_file_location(
    "credential_storage", ROLES_DIR / "disk_encryption/files/assert-encrypted-credentials.py")
credential_storage = importlib.util.module_from_spec(CREDENTIAL_STORAGE)
CREDENTIAL_STORAGE.loader.exec_module(credential_storage)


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
    assert "bind-encrypted-credentials-ready.service" in unit["Requires"].split()
    assert "bind-encrypted-credentials-ready.service" in unit["After"].split()
    assert set(unit["RequiresMountsFor"].split()) == {"/etc/credstore.encrypted", "/var/lib/systemd"}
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

    def test_landed_credential_manifest_matches_inventory_and_units(self):
        manifest = json.loads((SECRET_ROOT / "manifest.json").read_text())
        self.assertEqual(manifest["credstore_root"], INVENTORY["all"]["vars"]["bind_credstore_dir"])
        self.assertEqual(manifest["generation_link"], "bind-current")
        self.assertEqual(set(manifest["host_profiles"]), set(ROLES))
        for role, names in HOST_UNITS.items():
            specs = [manifest["units"][unit] for unit in manifest["host_profiles"][role]]
            self.assertEqual(tuple(spec["systemd_unit"] for spec in specs), names)
            for spec in specs:
                self.assertEqual(spec["user"], spec["systemd_unit"].split("@")[0].removesuffix(".service"))
                dropin = (SECRET_ROOT / "systemd" / (spec["systemd_unit"] + ".d") / manifest["dropin_filename"]).read_text()
                for credential in spec["credentials"]:
                    name = credential["name"]
                    self.assertIn(f"LoadCredentialEncrypted={name}:"
                                  f"{manifest['credstore_root']}/bind-current/{spec['user']}/{name}.cred\n", dropin)
                if spec["user"] in ("bind-api", "bind-gateway"):
                    self.assertIn("Environment=BIND_TLS_CERT=%d/tls_certificate_pem\n", dropin)
                    self.assertIn("Environment=BIND_TLS_KEY_PATH=%d/tls_private_key_pem\n", dropin)
                else:
                    self.assertNotIn("tls_private_key_pem", dropin)
                    self.assertNotIn("tls_certificate_pem", dropin)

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

    def test_credential_storage_requires_both_paths_on_approved_mapper(self):
        # Model metadata only; no device nodes, mounts, host key, or host
        # filesystem reads. The exact credential paths are production constants.
        guard = credential_storage
        mapper_dev = 253 * 256 + 1
        os_dev = 8 * 256 + 1
        def directory(dev=os_dev, mode=0o755, uid=0, gid=0):
            return SimpleNamespace(st_dev=dev, st_mode=stat.S_IFDIR | mode, st_uid=uid, st_gid=gid)
        def key(dev=mapper_dev, mode=0o400, uid=0, gid=0, nlink=1, size=64, kind=stat.S_IFREG):
            return SimpleNamespace(st_dev=dev, st_mode=kind | mode, st_uid=uid, st_gid=gid,
                                   st_nlink=nlink, st_size=size)
        paths = {p: directory() for p in (Path("/"), Path("/srv"), Path("/etc"), Path("/var"), Path("/var/lib"))}
        paths.update({guard.DATA: directory(mapper_dev), guard.STORE: directory(mapper_dev, 0o700),
                      guard.HOST_KEY.parent: directory(mapper_dev), guard.HOST_KEY: key()})
        mounts = ["/", "/srv/bind", str(guard.STORE), str(guard.HOST_KEY.parent)]
        def verify(overrides=None, targets=mounts):
            fixture = {**paths, **(overrides or {})}
            def lstat(path):
                if fixture[path] is None:
                    raise FileNotFoundError(str(path))
                return fixture[path]
            guard.verify_paths(mapper_dev, targets, lstat=lstat)
        verify()
        verify({guard.HOST_KEY: key(mode=0o600)})
        cases = [
            ("plaintext data mount", guard.DATA, directory(os_dev)),
            ("plaintext credential store", guard.STORE, directory(os_dev, 0o700)),
            ("wrong mapper credential store", guard.STORE, directory(mapper_dev + 1, 0o700)),
            ("public credential store", guard.STORE, directory(mapper_dev, 0o755)),
            ("non-root credential store", guard.STORE, directory(mapper_dev, 0o700, uid=1000)),
            ("wrong credential store group", guard.STORE, directory(mapper_dev, 0o700, gid=1000)),
            ("missing credential store", guard.STORE, None),
            ("symlink credential store", guard.STORE, key(kind=stat.S_IFLNK)),
            ("plaintext host key", guard.HOST_KEY, key(os_dev)),
            ("wrong mapper host key", guard.HOST_KEY, key(mapper_dev + 1)),
            ("key-only bind on plaintext parent", guard.HOST_KEY.parent, directory(os_dev)),
            ("symlink ancestor", Path("/var/lib"), key(os_dev, kind=stat.S_IFLNK)),
            ("writable ancestor", Path("/var/lib"), directory(mode=0o775)),
            ("non-root ancestor", Path("/etc"), directory(uid=1000)),
            ("missing host key", guard.HOST_KEY, None),
            ("symlink host key", guard.HOST_KEY, key(kind=stat.S_IFLNK)),
            ("directory host key", guard.HOST_KEY, directory(mapper_dev)),
            ("public host key", guard.HOST_KEY, key(mode=0o644)),
            ("non-root host key", guard.HOST_KEY, key(uid=1000)),
            ("wrong host key group", guard.HOST_KEY, key(gid=1000)),
            ("hardlinked host key", guard.HOST_KEY, key(nlink=2)),
            ("empty host key", guard.HOST_KEY, key(size=0)),
        ]
        for label, path, metadata in cases:
            with self.subTest(label=label), self.assertRaises((ValueError, FileNotFoundError)):
                verify({path: metadata})
        for targets in ([], ["/"], mounts + [str(guard.STORE / ".bind-generations")],
                        mounts + [str(guard.STORE / ".bind-generations/generation-test/unit/key.cred")]):
            with self.subTest(targets=targets), self.assertRaises(ValueError):
                verify(targets=targets)

    def test_credential_storage_requires_exact_luks_check_first(self):
        guard = credential_storage
        with patch.object(guard.subprocess, "run") as run:
            for device, uuid in (("/dev/sda", "00000000-0000-0000-0000-000000000002"),
                                 ("/dev/disk/by-id/SYNTHETIC", "")):
                with self.assertRaises(ValueError):
                    guard.verify(device, uuid)
            run.assert_not_called()
        with patch.object(guard.subprocess, "run", side_effect=subprocess.CalledProcessError(1, "synthetic")) as run, \
                patch.object(guard.subprocess, "check_output") as findmnt, \
                patch.object(guard, "verify_paths") as paths:
            with self.assertRaises(subprocess.CalledProcessError):
                guard.verify("/dev/disk/by-id/SYNTHETIC", "00000000-0000-0000-0000-000000000002")
            run.assert_called_once_with(
                ["/usr/local/sbin/bind-assert-encrypted-mount", "/srv/bind", "bind-data",
                 "/dev/disk/by-id/SYNTHETIC", "00000000-0000-0000-0000-000000000002"], check=True, env=guard.ENV)
            findmnt.assert_not_called()
            paths.assert_not_called()
        with patch.object(guard.subprocess, "run"), \
                patch.object(Path, "stat", return_value=SimpleNamespace(st_mode=stat.S_IFBLK, st_rdev=253)), \
                patch.object(guard.subprocess, "check_output", return_value="/\n/srv/bind\n") as findmnt, \
                patch.object(guard, "verify_paths") as paths:
            guard.verify("/dev/disk/by-id/SYNTHETIC", "00000000-0000-0000-0000-000000000002")
            findmnt.assert_called_once_with(
                ["findmnt", "--kernel", "--all", "--raw", "--noheadings", "--output", "TARGET"],
                text=True, env=guard.ENV)
            paths.assert_called_once_with(253, ["/", "/srv/bind"])

    @unittest.skipUnless(shutil.which("findmnt", path=credential_storage.ENV["PATH"]),
                         "findmnt unavailable for synthetic mount-table check")
    def test_credential_storage_mount_table_command_on_fixture(self):
        guard = credential_storage
        # Exercise the real util-linux argument/parser contract with an
        # explicit synthetic mount table, never the machine's mount state.
        with tempfile.TemporaryDirectory(prefix="bind-config-mountinfo-") as temp:
            table = Path(temp) / "mountinfo"
            table.write_text(
                "24 1 8:1 / / rw - ext4 /dev/synthetic rw\n"
                "25 24 253:1 / /srv/bind rw - ext4 /dev/mapper/bind-data rw\n"
                "26 24 253:1 /creds /etc/credstore.encrypted rw - ext4 /dev/mapper/bind-data rw\n"
                "27 24 253:1 /systemd /var/lib/systemd rw - ext4 /dev/mapper/bind-data rw\n"
                "28 26 0:42 / /etc/credstore.encrypted/.bind-generations rw - tmpfs tmpfs rw\n")
            targets = subprocess.check_output(
                [*guard.FINDMNT_ARGS, "--tab-file", str(table)], text=True, env=guard.ENV).splitlines()
            self.assertEqual(set(targets), {"/", "/srv/bind", str(guard.STORE), str(guard.HOST_KEY.parent),
                                            str(guard.STORE / ".bind-generations")})

    def test_credential_storage_is_a_required_fresh_start_gate(self):
        disk = (ROLES_DIR / "disk_encryption/tasks/main.yml").read_text()
        self.assertIn("src: assert-encrypted-credentials.py", disk)
        self.assertIn("bind-encrypted-credentials-ready.service]", disk)
        self.assertLess(disk.index("Start encrypted data mount"),
                        disk.index("Verify both pre-provisioned credential paths"))
        tpl = ROLES_DIR / "disk_encryption/templates/bind-encrypted-credentials-ready.service.j2"
        for host in ROLES:
            vals = host_vars(host)
            gate = unit_config(scalar_render(tpl.read_text(), vals))
            self.assertEqual(gate["Unit"]["Requires"], "bind-encrypted-data-ready.service")
            self.assertEqual(gate["Unit"]["After"], "bind-encrypted-data-ready.service")
            self.assertEqual(gate["Unit"]["RequiresMountsFor"], "/etc/credstore.encrypted /var/lib/systemd")
            self.assertEqual(gate["Service"]["Type"], "oneshot")
            self.assertNotIn("RemainAfterExit", gate["Service"])
            self.assertNotIn("LoadCredentialEncrypted", gate["Service"])
            self.assertEqual(gate["Service"]["ExecStart"],
                             f"/usr/local/sbin/bind-assert-encrypted-credentials {vals['disk_encryption_data_device']} "
                             f"{vals['disk_encryption_luks_uuid']}")
        services = (ROLES_DIR / "bind_services/tasks/main.yml").read_text()
        self.assertLess(services.index("/usr/local/sbin/bind-assert-encrypted-credentials"),
                        services.index("Create dedicated Unix groups"))
        self.assertNotIn('path: "{{ bind_credstore_dir }}"', services)
        base = (ROLES_DIR / "base/tasks/main.yml").read_text()
        self.assertNotIn("credstore", base)
        self.assertNotIn("systemd-creds setup", disk + services)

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
        self.assertIn("firewall_installed_digest.stat.checksum == bind_nftables_sha256", firewall)

    def test_core_collection_uses_restricted_kernel_pipe(self):
        pattern = (ROLES_DIR / "base/templates/99-bind-hardening.conf.j2").read_text()
        self.assertIn("kernel.core_pattern = |/usr/local/sbin/bind-collect-core %u %g %P %t %d", pattern)
        self.assertIn("kernel.core_pipe_limit = 2", pattern)
        self.assertIn("fs.suid_dumpable = 0", pattern)
        self.assertLess(pattern.index("kernel.core_pipe_limit"), pattern.index("kernel.core_pattern"))
        for host, names in HOST_UNITS.items():
            for name in names:
                unit = (ROLES_DIR / "bind_services/templates" / (name + ".j2")).read_text()
                self.assertNotIn("coredumps", unit, (host, name))

    def test_staging_workflow_watches_authoritative_render_inputs(self):
        workflow = (ROOT.parent.parent / ".github/workflows/staging-config-qualification.yml").read_text()
        # Keep the existing triggers plus both input paths consumed by render_all.
        paths = workflow.split("paths:\n", 1)[1].split("\n  workflow_dispatch:", 1)[0]
        for entry in ("infra/config/**", "infra/tofu/**", "infra/secrets/**",
                      "evals/storage/bootstrap_postgres.sql", "db/migrations/clickhouse/**",
                      ".github/workflows/staging-config-qualification.yml"):
            self.assertIn(entry, paths)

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
    workflow = ROOT.parent.parent / ".github/workflows/staging-config-qualification.yml"
    triggers = yaml.load(workflow.read_text(), Loader=yaml.BaseLoader)["on"]
    assert set(triggers["pull_request"]["paths"]) == {
        "infra/config/**", "infra/tofu/**", "infra/secrets/**",
        "evals/storage/bootstrap_postgres.sql", "db/migrations/clickhouse/**",
        ".github/workflows/staging-config-qualification.yml",
    }
    assert "workflow_dispatch" in triggers
    base_tasks = yaml.safe_load((ROLES_DIR / "base/tasks/main.yml").read_text())
    collector = next(task["ansible.builtin.copy"] for task in base_tasks
                     if task["name"] == "Install the root-only bounded core pipe collector")
    assert collector["owner"] == collector["group"] == "root" and collector["mode"] == "0700"
    assert collector["dest"] == "/usr/local/sbin/bind-collect-core"
    config = next(task["ansible.builtin.template"] for task in base_tasks
                  if task["name"] == "Install the approved host profile and exact encrypted device for core collection")
    assert config["owner"] == config["group"] == "root" and config["mode"] == "0600"
    assert config["dest"] == "/etc/bind/core-collector.json"
    task_names = [task["name"] for task in base_tasks]
    assert max(task_names.index("Install the root-only bounded core pipe collector"),
               task_names.index("Install the approved host profile and exact encrypted device for core collection")) < (
        task_names.index("Configure kernel hardening and bounded encrypted core collection"))
    # Check the actual install tasks, not just the generated unit artifacts.
    install_tasks = yaml.safe_load((ROLES_DIR / "bind_services/tasks/main.yml").read_text())
    assert install_tasks[0]["ansible.builtin.import_tasks"] == "contract.yml"
    receiver = next(task for task in install_tasks if task["name"] == "Install the matching public credential manifest and receiver code")
    copy = receiver["ansible.builtin.copy"]
    assert copy["owner"] == copy["group"] == "root" and copy["mode"] == "0644"
    assert copy["dest"] == "/opt/bind/secrets/{{ item }}"
    assert receiver["loop"] == ["manifest.json", "scripts/deliver-credentials.py", "scripts/secret_contract.py"]
    for task in install_tasks:
        if task["name"] == "Copy only this host's T0.4.4 generated credential drop-ins":
            assert task["loop"] == "{{ bind_services_units }}"
            copy = task["ansible.builtin.copy"]
            assert copy["owner"] == copy["group"] == "root" and copy["mode"] == "0644"
            assert copy["dest"] == "/etc/systemd/system/{{ item }}.d/20-credentials.conf"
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
                        ddl = ROOT.parent.parent / "db/migrations/clickhouse/20261126000003_create_events.sql"
                        assert "storage_policy = 'hot_cold'" in ddl.read_text() and "TO VOLUME 'cold'" in ddl.read_text()
                    elif name == "30-keeper.xml":
                        assert xml.findtext("default_replica_path") == "/clickhouse/tables/{shard}/{database}/{table}"
                        assert xml.findtext("default_replica_name") == "{replica}"
                        assert xml.findtext("./keeper_server/tcp_port_secure") == str(vals["bind_clickhouse_keeper_tls_port"])
                        assert xml.findtext("./zookeeper/node/secure") == "1"
                    elif name == "40-metrics.xml":
                        assert xml.findtext("./access_control_improvements/throw_on_unmatched_row_policies") == "true"
                        assert xml.findtext("custom_settings_prefixes") == "SQL_"
                    elif name == "50-access-profiles.xml":
                        assert xml.findtext("./profiles/ops_agent/readonly") == "1"
                        migrations = ROOT.parent.parent / "db/migrations/clickhouse"
                        sql = "\n".join(p.read_text() for p in migrations.glob("*.sql"))
                        sql_profiles = set(re.findall(r"CREATE SETTINGS PROFILE IF NOT EXISTS (\w+)", sql))
                        assert sql_profiles
                        assert sql_profiles.isdisjoint(p.tag for p in xml.findall("./profiles/*"))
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
                    bootstrap = ROOT.parent.parent / "evals/storage/bootstrap_postgres.sql"
                    canonical_roles = set(re.findall(r"(?m)^CREATE ROLE (\w+) LOGIN", bootstrap.read_text()))
                    staged_roles = set(re.findall(r"(?m)^\s+CREATE ROLE (\w+) LOGIN", content))
                    assert canonical_roles == staged_roles - {"ops_agent"}
                    assert ("CREATE ROLE bind_load_dispatcher LOGIN NOSUPERUSER NOCREATEDB "
                            "NOCREATEROLE NOREPLICATION NOBYPASSRLS;" in content)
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
                elif name == "bind-core-collector.json":
                    assert json.loads(content) == {
                        "host_profile": host, "device": vals["disk_encryption_data_device"],
                        "uuid": vals["disk_encryption_luks_uuid"],
                    }
                elif name == "bind-coredump-cleanup.service":
                    service = unit_config(content)
                    assert service["Service"]["ExecStart"] == "/usr/local/sbin/bind-collect-core --cleanup"
                    assert service["Service"]["User"] == service["Service"]["Group"] == "root"
                    assert service["Service"]["ProtectSystem"] == "strict"
                    assert service["Service"]["ReadWritePaths"] == "/srv/bind/coredumps"
                    assert service["Unit"]["BindsTo"] == "bind-encrypted-data-ready.service"
    print(f"PASS: {count} placed templates rendered; YAML/XML/unit invariants")


def qualify_ansible_contract():
    ansible = shutil.which("ansible-playbook")
    if not ansible:
        print("NOTE: controller-side Ansible role selection not run (ansible-playbook unavailable).")
        return
    with tempfile.TemporaryDirectory(prefix="bind-config-ansible-") as temp:
        scratch = Path(temp)
        # Explicit fixture, isolated HOME and no inherited Ansible config or
        # host credentials. The playbook only includes contract.yml.
        subprocess.run([ansible, "-i", str(FIXTURE / "hosts.json"),
                        str(ROOT / "tests/credential-contract.yml")],
                       cwd=ROOT, check=True, env={
                           "PATH": os.environ["PATH"],
                           "HOME": str(scratch),
                           "ANSIBLE_CONFIG": str(ROOT / "ansible.cfg"),
                           "ANSIBLE_LOCAL_TEMP": str(scratch / "local"),
                           "PYTHONDONTWRITEBYTECODE": "1",
                       })


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--render", action="store_true", help="also require PyYAML and Jinja2 for full template validation")
    args = parser.parse_args()
    suite = unittest.TestSuite([
        unittest.defaultTestLoader.loadTestsFromTestCase(ContractTests),
        unittest.defaultTestLoader.discover(str(ROOT / "tests"), pattern="test_core_collector.py"),
    ])
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    if not result.wasSuccessful():
        return 1
    if not audit_selected_units():
        return 1
    if args.render:
        render_all()
        qualify_ansible_contract()
    else:
        print("NOTE: full Jinja/YAML rendering requires --render and its CI dependencies.")
    print("PASS: offline fixture only; no host, TLS handshake, package or staging smoke qualification")
    return 0


if __name__ == "__main__":
    sys.exit(main())
