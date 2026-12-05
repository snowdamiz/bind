"""Synthetic process-only regression of build, host-wide rollout and rollback."""
from __future__ import annotations

import fcntl
import hashlib
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
import urllib.request
from contextlib import redirect_stderr
from pathlib import Path
from unittest.mock import patch

DEPLOY = Path(__file__).resolve().parents[1]
REPO = DEPLOY.parents[1]
sys.path.insert(0, str(DEPLOY))

from bind_deploy.contract import SERVICES, units
from bind_deploy.release import build_release, source_identity
from bind_deploy.config import load_inventory
from bind_deploy.orchestrator import node_spec
from tests.fake_systemd import FakeSystemdHost, allocate_free_ports, write_fake_service_binaries


class DisposableCluster:
    def __init__(self, base, migration=None):
        self.base = base
        self.bin = base / "bin"
        self.out = base / "bundles"
        self.hosts = {}
        self.inventory = base / "inventory.json"
        self.raw = {"mode": "synthetic", "environment": "disposable-test",
                    "watch": {"seconds": .3, "interval_seconds": .08},
                    "startup_timeout_seconds": 5.0, "lock_timeout_seconds": 2,
                    "migration_command": migration, "hosts": []}
        for role in ("gateway", "api"):
            root = base / role
            placed = units(role, "a")
            ports = allocate_free_ports(len(placed) + 1)
            specs = {unit: {"exec_path": root / "current" / binary, "port": port}
                     for (unit, binary), port in zip(placed.items(), ports)}
            specs[f"bind-{role}@b.service"] = specs[f"bind-{role}@a.service"].copy()
            if role == "gateway":
                specs["bind-loader@1.service"] = {"exec_path": root / "current" / "loader", "port": ports[-1]}
            host = FakeSystemdHost(role, root, specs)
            host.start()
            self.hosts[role] = host
            self.raw["hosts"].append({"name": role, "role": role, "slot": "a",
                                      "transport": "local", "root_dir": str(root),
                                      "health_bases": {unit: f"http://127.0.0.1:{specs[unit]['port']}"
                                                       for unit in placed}})
        self.save()

    def save(self):
        self.inventory.write_text(json.dumps(self.raw))

    def close(self):
        for host in self.hosts.values():
            host.shutdown()

    def cli(self, command, *args):
        return self.run([str(DEPLOY / "bind-deploy"), "--repo-root", str(REPO),
                         command, "--inventory", str(self.inventory), *args])

    def run(self, args, data=None):
        proc = subprocess.run([sys.executable, "-B", *args], input=data, capture_output=True,
                              timeout=45, check=False)
        try:
            return proc.returncode, json.loads(proc.stdout)
        except ValueError as exc:
            raise AssertionError(proc.stdout.decode() + proc.stderr.decode()) from exc

    def bundle(self, rid, behavior=None):
        write_fake_service_binaries(self.bin, rid, behavior)
        return build_release(REPO, self.bin, self.out, rid, synthetic=True, skip_build=True)

    def deploy(self, rid, behavior=None):
        return self.cli("deploy", "--bundle-dir", str(self.bundle(rid, behavior).bundle_dir))

    def direct(self, role, action, **fields):
        inv = load_inventory(self.inventory)
        h = next(h for h in inv.hosts if h.role == role)
        return self.run([str(DEPLOY / "tests/bind-node-fixture"), "--root-dir", h.root_dir, action],
                        json.dumps(node_spec(inv, h, **fields)).encode())

    def state(self, role):
        return json.loads((self.hosts[role].root_dir / "state/state.json").read_text())

    def audit(self, role):
        return [json.loads(line) for line in
                (self.hosts[role].root_dir / "state/deploy-log.jsonl").read_text().splitlines()]

    def assert_release(self, testcase, role, rid):
        root = self.hosts[role].root_dir
        testcase.assertEqual((root / "current").resolve(), root / "releases" / rid)
        testcase.assertEqual(self.state(role)["current"]["release_id"], rid)
        testcase.assertFalse((root / "slots").exists())
        expected_units = set(units(role, "a"))
        rc, stat = self.direct(role, "verify")
        testcase.assertEqual(rc, 0, stat)
        testcase.assertEqual(set(stat["active_units"]), expected_units)
        host = next(h for h in self.raw["hosts"] if h["role"] == role)
        for unit, base in host["health_bases"].items():
            with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(base + "/healthz", timeout=2) as res:
                body = json.load(res)
                testcase.assertEqual(body["release"], rid)
                testcase.assertEqual(body["service"], units(role, "a")[unit])


class DeployTests(unittest.TestCase):
    def run(self, result=None):
        self.receipt_result = result if result is not None else self.defaultTestResult()
        return super().run(self.receipt_result)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="bind-deploy-test-", dir="/tmp")
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name).resolve()

    def cluster(self, migration=None):
        cluster = DisposableCluster(self.base, migration)
        self.addCleanup(cluster.close)
        self.addCleanup(self.retain_failure, cluster)
        return cluster

    def retain_failure(self, cluster):
        failed = self.receipt_result.failures + self.receipt_result.errors
        if any(test is self or getattr(test, "test_case", None) is self for test, _ in failed):
            receipt = {"test": self.id(), "hosts": {
                role: host.failure_receipt() for role, host in cluster.hosts.items()
            }}
            print("\nsynthetic_fixture_failure=" + json.dumps(receipt), file=sys.stderr, flush=True)

    def good(self, c, rid="v1"):
        rc, result = c.deploy(rid)
        self.assertEqual(rc, 0, result)
        for role in c.hosts:
            c.assert_release(self, role, rid)
        return result

    def test_exact_roles_hostwide_switch_and_canary_order(self):
        log = self.base / "migration.log"
        c = self.cluster([sys.executable, "-c", f"from pathlib import Path; p=Path({str(log)!r}); p.open('a').write('forward\\n')"])
        first = self.good(c)
        self.assertTrue(first["hosts"]["gateway"]["canary"])
        self.assertEqual(first["hosts"]["api"]["order"], 2)
        before = {r: len(h.event_log) for r, h in c.hosts.items()}
        self.good(c, "v2")
        for role, host in c.hosts.items():
            expected = set(units(role, "a"))
            events = host.event_log[before[role]:]
            self.assertEqual({e["unit"] for e in events if e["event"] == "stopped"}, expected)
            starts = [e for e in events if e["event"] == "spawn"]
            self.assertEqual({e["unit"] for e in starts}, expected)
            self.assertTrue(all("/releases/v2/" in e["exec_path"] for e in starts))
            self.assertLess(max(e["ts"] for e in events if e["event"] == "stopped"),
                            min(e["ts"] for e in starts))
            drain = [json.loads(line) for line in host.drain_log.read_text().splitlines()]
            self.assertEqual({e["unit"] for e in drain if e["release"] == "v1"}, expected)
        self.assertLess(max(e["ts"] for e in c.hosts["gateway"].event_log if e["event"] == "spawn"),
                        max(e["ts"] for e in c.hosts["api"].event_log if e["event"] == "spawn"))
        self.assertEqual(log.read_text(), "forward\nforward\n")
        # Operational rollback can restore an unhealthy current release,
        # while an unplaced unit is always a refusal.
        c.hosts["api"].handle_command("stop", "bind-worker.service")
        rc, result = c.cli("rollback")
        self.assertEqual(rc, 0, result)
        for role in c.hosts:
            c.assert_release(self, role, "v1")
        self.assertEqual(log.read_text(), "forward\nforward\n")

    def test_broken_canary_rolls_back_and_api_untouched(self):
        c = self.cluster()
        self.good(c)
        before = len(c.hosts["api"].event_log)
        rc, result = c.deploy("v2", {"gateway": {"mode": "crash_on_boot"}})
        self.assertEqual(rc, 2, result)
        self.assertTrue(result["hosts"]["api"]["skipped"])
        self.assertEqual(before, len(c.hosts["api"].event_log))
        for role in c.hosts:
            c.assert_release(self, role, "v1")
        self.assertEqual(c.audit("gateway")[-1]["outcome"], "rolled_back")

    def test_failed_second_unit_reverts_entire_host(self):
        c = self.cluster()
        self.good(c)
        rc, result = c.deploy("v2", {"loader": {"mode": "unready"}})
        self.assertEqual(rc, 2, result)
        c.assert_release(self, "gateway", "v1")
        spawns = [e for e in c.hosts["gateway"].event_log if e["event"] == "spawn"]
        self.assertEqual({e["unit"] for e in spawns[-2:]}, set(units("gateway", "a")))
        self.assertTrue(all("/releases/v1/" in e["exec_path"] for e in spawns[-2:]))

    def test_bad_api_reverts_api_only_after_gateway_success(self):
        c = self.cluster()
        self.good(c)
        rc, result = c.deploy("v2", {"worker": {"mode": "unready"}})
        self.assertEqual(rc, 2, result)
        c.assert_release(self, "gateway", "v2")
        c.assert_release(self, "api", "v1")

    def test_metrics_and_watch_rollback(self):
        c = self.cluster()
        self.good(c)
        for idx, mode in enumerate(("high_5xx", "high_latency", "watch_crash")):
            rc, result = c.deploy(f"bad-{idx}", {"gateway": {"mode": mode}})
            self.assertEqual(rc, 2, result)
            reason = result["hosts"]["gateway"]["result"]["reason"]
            if mode != "watch_crash":
                self.assertIn("5xx" if mode == "high_5xx" else "P99", reason)
            c.assert_release(self, "gateway", "v1")

    def test_rollback_failure_is_critical_and_blocks_further_mutation(self):
        c = self.cluster()
        self.good(c)
        c.hosts["gateway"].start_fail_for.add(("bind-loader@0.service", "v1"))
        rc, result = c.deploy("v2", {"gateway": {"mode": "unready"}})
        self.assertEqual(rc, 3, result)
        self.assertEqual(c.audit("gateway")[-1]["outcome"], "rollback_failed")
        self.assertIn("pending", c.state("gateway"))
        self.assertTrue(result["hosts"]["api"]["skipped"])
        rc, diagnostic = c.cli("status", "--host", "gateway")
        self.assertEqual(rc, 0, diagnostic)
        self.assertIn("pending", diagnostic["hosts"]["gateway"]["result"]["state"])
        rc, result = c.cli("rollback", "--host", "gateway")
        self.assertEqual(rc, 1, result)
        self.assertIn("pending", json.dumps(result))

    def test_first_release_failure_never_claims_healthy_rollback(self):
        c = self.cluster()
        rc, result = c.deploy("v1", {"gateway": {"mode": "unready"}})
        self.assertEqual(rc, 3, result)
        self.assertFalse((c.hosts["gateway"].root_dir / "current").exists())
        self.assertIn("pending", c.state("gateway"))

    def test_tampered_archive_and_stale_source_before_any_switch(self):
        c = self.cluster()
        self.good(c)
        bundle = c.bundle("v2")
        # Alter payload while preserving original manifest and checksum files.
        with tarfile.open(bundle.tarball_path, "r:gz") as tf:
            files = {m.name: tf.extractfile(m).read() for m in tf}
        files["gateway"] += b"tampered"
        def replace_archive(extra=None):
            with tarfile.open(bundle.tarball_path, "w:gz") as tf:
                for name, contents in files.items():
                    info = tarfile.TarInfo(name)
                    info.size = len(contents)
                    tf.addfile(info, io.BytesIO(contents))
                if extra:
                    tf.addfile(tarfile.TarInfo(extra), io.BytesIO(b""))
        count = len(c.hosts["gateway"].event_log)
        replace_archive()
        rc, result = c.cli("deploy", "--bundle-dir", str(bundle.bundle_dir))
        self.assertEqual(rc, 1, result)
        self.assertIn("Artifact verification failed", json.dumps(result))
        replace_archive("../escape")
        rc, result = c.cli("upload", "--bundle-dir", str(bundle.bundle_dir))
        self.assertEqual(rc, 1, result)
        self.assertIn("Unsafe", json.dumps(result))
        self.assertFalse((c.hosts["gateway"].root_dir / "escape").exists())
        for field in ("git_sha", "mesh_commit"):
            manifest = dict(bundle.manifest)
            manifest[field] = "0" * 40
            bundle.bundle_dir.joinpath("release.json").write_text(json.dumps(manifest))
            rc, result = c.cli("deploy", "--bundle-dir", str(bundle.bundle_dir))
            self.assertEqual(rc, 1, result)
            self.assertIn("Stale release", json.dumps(result))
        self.assertEqual(count, len(c.hosts["gateway"].event_log))
        c.assert_release(self, "gateway", "v1")

    def test_rehashed_installed_release_and_immutable_replay(self):
        c = self.cluster()
        bundle = c.bundle("v1")
        rc, result = c.cli("upload", "--bundle-dir", str(bundle.bundle_dir))
        self.assertEqual(rc, 0, result)
        root = c.hosts["gateway"].root_dir / "releases/v1"
        # A coherent replacement of binary, size, manifest and checksum file
        # must still fail the controller's independent manifest identity.
        p = root / "gateway"
        p.write_bytes(p.read_bytes() + b"\n# altered bytes\n")
        manifest = json.loads((root / "release.json").read_text())
        manifest["artifacts"]["gateway"] = {"sha256": hashlib.sha256(p.read_bytes()).hexdigest(),
                                              "size_bytes": p.stat().st_size}
        (root / "release.json").write_text(json.dumps(manifest))
        (root / "SHA256SUMS").write_text("".join(
            f"{manifest['artifacts'][n]['sha256']}  {n}\n" for n in SERVICES))
        rc, result = c.direct("gateway", "preflight", operation="apply", identity=bundle.identity)
        self.assertEqual(rc, 1, result)
        self.assertIn("identity differs", json.dumps(result))
        rc, result = c.cli("upload", "--bundle-dir", str(bundle.bundle_dir))
        self.assertEqual(rc, 1, result)
        self.assertIn("Immutable release", json.dumps(result))
        for host in c.hosts.values():
            self.assertFalse(host.event_log)

    def test_tampered_prior_or_unexpected_active_set_refused_before_switch(self):
        c = self.cluster()
        self.good(c)
        host = c.hosts["gateway"]
        # An unplaced shard may be running but must never be silently ignored.
        rc, _, _ = host.handle_command("start", "bind-loader@1.service")
        self.assertEqual(rc, 0)
        rc, result = c.deploy("v2")
        self.assertEqual(rc, 1, result)
        self.assertIn("Exact active set mismatch", json.dumps(result))
        host.handle_command("stop", "bind-loader@1.service")
        self.good(c, "v3")
        path = host.root_dir / "releases/v1/gateway"
        path.write_bytes(path.read_bytes() + b"bad")
        rc, result = c.cli("rollback")
        self.assertEqual(rc, 1, result)
        self.assertIn("Artifact verification failed", json.dumps(result))
        c.assert_release(self, "gateway", "v3")
        c.assert_release(self, "api", "v3")

    def test_locks_and_stale_preflight_generation(self):
        c = self.cluster()
        self.good(c)
        bundle = c.bundle("v2")
        rc, result = c.cli("upload", "--bundle-dir", str(bundle.bundle_dir))
        self.assertEqual(rc, 0, result)
        rc, result = c.direct("gateway", "preflight", operation="apply", identity=bundle.identity)
        self.assertEqual(rc, 0, result)
        generation = result["state"]["generation"]
        lock = c.hosts["gateway"].root_dir / "state/deploy.lock"
        with lock.open("r+") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            rc, result = c.direct("gateway", "apply", identity=bundle.identity,
                                  expected_generation=generation, lock_timeout=0)
            self.assertEqual(rc, 75, result)
        rc, result = c.direct("gateway", "apply", identity=bundle.identity, expected_generation=generation)
        self.assertEqual(rc, 0, result)
        rc, result = c.direct("gateway", "apply", identity=bundle.identity, expected_generation=generation)
        self.assertEqual(rc, 1, result)
        self.assertIn("Stale rollout", json.dumps(result))
        # Separate controller process / checkout must also acquire api's reservation.
        api = c.hosts["api"].root_dir
        with subprocess.Popen([sys.executable, "-B", str(DEPLOY / "tests/bind-node-fixture"),
                               "--root-dir", str(api), "hold-rollout", "--lock-timeout", "2"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as held:
            try:
                self.assertEqual(json.loads(held.stdout.readline()), {"ok": True, "reservation": "held"})
                c.raw["lock_timeout_seconds"] = 0
                c.save()
                rc, result = c.cli("rollback", "--host", "gateway")
                self.assertEqual(rc, 75, result)
                self.assertIn("Cluster", json.dumps(result))
            finally:
                held.stdin.close()
                held.wait(timeout=5)
        # Whole-controller lock protects migration and all host switches.
        with (c.base / ".build/deploy-coordinator.lock").open("r+") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            c.raw["lock_timeout_seconds"] = 0
            c.save()
            rc, result = c.cli("rollback", "--host", "gateway")
            self.assertEqual(rc, 75, result)

    def test_failed_migration_before_first_activation(self):
        c = self.cluster([sys.executable, "-c", "raise SystemExit(1)"])
        rc, result = c.deploy("v1")
        self.assertEqual(rc, 1, result)
        self.assertEqual(result["migration"]["exit_code"], 1)
        for host in c.hosts.values():
            self.assertFalse((host.root_dir / "current").exists())
            self.assertFalse(host.event_log)

    def test_mode_and_gitlink_guards_without_live_io(self):
        c = self.cluster()
        bundle = c.bundle("v1")
        sha, pin, _ = source_identity(REPO)
        self.assertEqual((bundle.identity["git_sha"], bundle.identity["mesh_commit"]), (sha, pin))
        with self.assertRaisesRegex(ValueError, "gitlink"):
            build_release(REPO, c.bin, c.out, "wrong-pin", synthetic=True,
                          skip_build=True, mesh_commit="0" * 40)
        # No root or real-systemctl fallback if synthetic flag is missing.
        for arg in ("--root-dir", "--synthetic-test"):
            args = [arg, str(c.hosts["gateway"].root_dir)] if arg == "--root-dir" else [arg]
            proc = subprocess.run([sys.executable, "-B", str(DEPLOY / "bind-node-apply"), *args, "apply"],
                                  input=b"{}", capture_output=True)
            self.assertEqual(proc.returncode, 2)
            self.assertIn(b"error:", proc.stderr)
        c.raw["mode"] = "live"
        c.raw["environment"] = "staging"
        c.raw["fixture"] = True
        c.save()
        rc, result = c.cli("deploy", "--bundle-dir", str(bundle.bundle_dir))
        self.assertEqual(rc, 1, result)
        self.assertIn("Refusing example", json.dumps(result))
        for host in c.hosts.values():
            self.assertFalse(host.event_log)

    def test_independent_live_qualification_contract_with_fixture_documents(self):
        # Exercise the verifier in-process with only temporary documents:
        # no access to /etc, real hooks, services, or credentials.
        from bind_deploy import node
        c = self.cluster()
        bundle = c.bundle("v1")
        identity = {**bundle.identity, "mode": "candidate", "git_dirty": False}
        host = {"host": "gateway", "role": "gateway", "slot": "a",
                "health_bases": {"bind-gateway@a.service": "http://10.42.0.10:19990",
                                 "bind-loader@0.service": "http://10.42.0.10:19991"}}
        trust = self.base / "qualification"
        trust.mkdir()
        (trust / "host.json").write_text(json.dumps(host))
        (trust / "evidence").mkdir()
        def evidence(data):
            raw = json.dumps(data).encode()
            sha = hashlib.sha256(raw).hexdigest()
            (trust / "evidence" / (sha + ".json")).write_bytes(raw)
            return sha
        reference = "ghcr.io/snowdamiz/bind-build@sha256:" + "a" * 64
        run = "https://github.com/snowdamiz/bind/actions/runs/1"
        provenance = evidence({"identity": identity, "image": reference, "image_workflow_run": run,
                               "workflow": ".github/workflows/mesh-build-image.yml",
                               "source_ref": "refs/heads/main", "conclusion": "success",
                               "release_artifacts_verified": True})
        tag_ref = "refs/tags/staging/v1"
        release_run = "https://github.com/snowdamiz/bind/actions/runs/2"
        tag_document = {"repository": "snowdamiz/bind", "identity": identity, "source_ref": tag_ref,
                        "tag_target_sha": identity["git_sha"], "tag_authorized": True,
                        "release_workflow_run": release_run, "conclusion": "success",
                        "built_from_tag": True, "release_artifacts_verified": True,
                        "image": reference, "image_attestation_sha256": provenance}
        tag_sha = evidence(tag_document)
        receipt = {"identity": identity, "host": host,
                   "image": {"reference": reference, "bind_sha": identity["git_sha"],
                             "mesh_commit": identity["mesh_commit"], "workflow_run": run,
                             "artifact_attestation_sha256": provenance},
                   "release_tag": {"ref": tag_ref, "workflow_run": release_run, "attestation_sha256": tag_sha},
                   "native_evidence": {k: evidence({"identity": identity, "host": host,
                                                    "check": k, "result": "pass"})
                                       for k in node.EVIDENCE - {"worker_jobs_drain"}}}
        path = trust / (identity["manifest_sha256"] + ".json")
        hook = trust / "host-gate"
        hook.write_text("not executed")
        hook.chmod(0o700)
        with patch.object(node, "TRUST_ROOT", trust), patch.object(node, "trusted_file", side_effect=lambda p: p):
            with self.assertRaises(FileNotFoundError):
                node.require_qualification(identity, host, False)
            path.write_text(json.dumps(receipt))
            node.require_qualification(identity, host, False)
            hook.chmod(0o600)
            with self.assertRaisesRegex(ValueError, "not executable"):
                node.require_qualification(identity, host, False)
            hook.chmod(0o700)
            with patch.object(node.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "{}", "")):
                with self.assertRaisesRegex(RuntimeError, "did not verify"):
                    node.native_gate(host, identity, "preflight", False)
            for key in ("image", "release_tag", "native_evidence"):
                bad = dict(receipt)
                bad.pop(key)
                path.write_text(json.dumps(bad))
                with self.assertRaises(ValueError):
                    node.require_qualification(identity, host, False)
            for field, value in (("repository", "elsewhere/bind"), ("source_ref", "refs/heads/main"),
                                 ("tag_target_sha", "1" * 40), ("tag_authorized", False), ("tag_authorized", 1),
                                 ("built_from_tag", False), ("conclusion", "failure"), ("release_workflow_run", run),
                                 ("identity", {**identity, "artifacts": {**identity["artifacts"], "api": "0" * 64}}),
                                 ("image_attestation_sha256", "0" * 64)):
                bad = {**receipt, "release_tag": {**receipt["release_tag"],
                       "attestation_sha256": evidence({**tag_document, field: value})}}
                path.write_text(json.dumps(bad))
                with self.subTest(field=field, value=value), self.assertRaisesRegex(ValueError, "Release-tag provenance"):
                    node.require_qualification(identity, host, False)
            for field, value in (("ref", "refs/heads/main"), ("ref", "refs/tags/"),
                                 ("ref", "refs/tags/../v1"), ("workflow_run", run),
                                 ("attestation_sha256", provenance)):
                path.write_text(json.dumps({**receipt, "release_tag": {**receipt["release_tag"], field: value}}))
                with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                    node.require_qualification(identity, host, False)
            path.write_text(json.dumps(receipt))
            with self.assertRaisesRegex(ValueError, "stale"):
                node.require_qualification({**identity, "mesh_commit": "0" * 40}, host, False)
            with self.assertRaisesRegex(ValueError, "mode"):
                node.require_qualification(bundle.identity, host, False)
            (trust / "evidence" / (tag_sha + ".json")).write_text("{}")
            with self.assertRaisesRegex(ValueError, "digest mismatch"):
                node.require_qualification(identity, host, False)
            self.assertEqual(evidence(tag_document), tag_sha)
            (trust / "evidence" / (provenance + ".json")).write_text("{}")
            with self.assertRaisesRegex(ValueError, "digest mismatch"):
                node.require_qualification(identity, host, False)
        with self.assertRaises(ValueError):
            node.trusted_file(path)


class DiagnosticRetentionTests(unittest.TestCase):
    def test_disposable_child_exit_is_retained_in_failure_receipt(self):
        class OrdinaryExit(DeployTests):
            def case(self):
                c = self.cluster()
                host = c.hosts["api"]
                unit = "bind-worker.service"
                path = host.unit_specs[unit]["exec_path"]
                path.parent.mkdir()
                path.write_text(
                    "import sys\n"
                    "print('x' * 8192, flush=True)\n"
                    "print('ordinary fixture exit', file=sys.stderr)\n"
                    "raise SystemExit(7)\n"
                )
                self.assertEqual(host.handle_command("start", unit)[0], 0)
                deadline = time.monotonic() + 5
                while not any(e["event"] == "exit" for e in host.event_log):
                    self.assertLess(time.monotonic(), deadline, "fixture child did not exit")
                    time.sleep(0.01)
                self.port = host.unit_specs[unit]["port"]
                self.fail("intentional receipt probe")

        probe = OrdinaryExit("case")
        result = unittest.TestResult()
        output = io.StringIO()
        with redirect_stderr(output):
            probe.run(result)
        self.assertEqual(len(result.failures), 1)
        self.assertIn("intentional receipt probe", result.failures[0][1])
        self.assertFalse(result.errors)
        self.assertFalse(probe.base.exists())
        receipts = [json.loads(line.removeprefix("synthetic_fixture_failure="))
                    for line in output.getvalue().splitlines()
                    if line.startswith("synthetic_fixture_failure=")]
        self.assertEqual(len(receipts), 1)
        worker = receipts[0]["hosts"]["api"]["units"]["bind-worker.service"]
        self.assertEqual(worker["port"], probe.port)
        exit_event = next(e for e in worker["events"] if e["event"] == "exit")
        self.assertEqual(exit_event["rc"], 7)
        child = next(c for c in worker["children"] if c["pid"] == exit_event["pid"])
        self.assertEqual(child["exit_status"], 7)
        self.assertIn("ordinary fixture exit", child["output_tail"])
        self.assertLessEqual(len(child["output_tail"]), 4096)
        self.assertGreater(child["discarded_bytes"], 0)
        self.assertTrue(child["output_complete"])


if __name__ == "__main__":
    unittest.main()
