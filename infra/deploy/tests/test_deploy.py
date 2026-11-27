"""End-to-end & unit tests for Bind deploy command (`infra/deploy`, T0.4.5, section 15)."""

from __future__ import annotations

import fcntl
import hashlib
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from pathlib import Path
from typing import Any

DEPLOY_ROOT = Path(__file__).resolve().parent.parent
BIND_DEPLOY = DEPLOY_ROOT / "bind-deploy"
BIND_NODE_APPLY = DEPLOY_ROOT / "bind-node-apply"
sys.path.insert(0, str(DEPLOY_ROOT))

from bind_deploy.release import build_release
from tests.fake_systemd import FakeSystemdHost, allocate_free_ports, write_fake_service_binaries


class DisposableCluster:
    """Spins up N fake systemd hosts in a temporary directory and writes a matching inventory JSON."""

    def __init__(
        self,
        base_dir: Path,
        host_names: list[str],
        transport: str = "local",
        ssh_mock_bin: Path | None = None,
        watch_seconds: float = 0.8,
        watch_interval: float = 0.15,
        keep_releases: int = 5,
        migrations: dict[str, Any] | None = None,
    ) -> None:
        self.base_dir = base_dir
        self.bin_dir = base_dir / ".build" / "bin"
        self.out_dir = base_dir / ".build" / "releases"
        self.hosts: dict[str, FakeSystemdHost] = {}
        self.ports: dict[str, dict[str, int]] = {}
        self.inventory_path = base_dir / "inventory.json"

        inv_hosts: list[dict[str, Any]] = []
        for hname in host_names:
            root = base_dir / "hosts" / hname / "opt" / "bind"
            ports = allocate_free_ports(7)
            p_map = {
                "gateway_a": ports[0],
                "gateway_b": ports[1],
                "api_a": ports[2],
                "api_b": ports[3],
                "loader_0": ports[4],
                "worker": ports[5],
                "worker_sandbox": ports[6],
            }
            self.ports[hname] = p_map
            unit_specs = {
                "bind-gateway@a.service": {"exec_path": root / "slots" / "gateway-a" / "gateway", "port": p_map["gateway_a"]},
                "bind-gateway@b.service": {"exec_path": root / "slots" / "gateway-b" / "gateway", "port": p_map["gateway_b"]},
                "bind-api@a.service": {"exec_path": root / "slots" / "api-a" / "api", "port": p_map["api_a"]},
                "bind-api@b.service": {"exec_path": root / "slots" / "api-b" / "api", "port": p_map["api_b"]},
                "bind-loader@0.service": {"exec_path": root / "slots" / "loader-0" / "loader", "port": p_map["loader_0"]},
                "bind-worker.service": {"exec_path": root / "slots" / "worker" / "worker", "port": p_map["worker"]},
                "bind-worker-sandbox.service": {
                    "exec_path": root / "slots" / "worker-sandbox" / "worker",
                    "port": p_map["worker_sandbox"],
                },
            }
            fhost = FakeSystemdHost(name=hname, root_dir=root, unit_specs=unit_specs)
            fhost.start()
            self.hosts[hname] = fhost

            host_entry: dict[str, Any] = {
                "name": hname,
                "transport": transport,
                "root_dir": str(root),
                "systemctl_bin": str(fhost.systemctl_path),
                "services": [
                    {
                        "name": "gateway",
                        "binary": "gateway",
                        "strategy": "dual_slot",
                        "unit_template": "bind-gateway@{slot}.service",
                        "slots": {
                            "a": {
                                "health_url": f"http://127.0.0.1:{p_map['gateway_a']}/healthz",
                                "ready_url": f"http://127.0.0.1:{p_map['gateway_a']}/readyz",
                                "metrics_url": f"http://127.0.0.1:{p_map['gateway_a']}/metrics",
                            },
                            "b": {
                                "health_url": f"http://127.0.0.1:{p_map['gateway_b']}/healthz",
                                "ready_url": f"http://127.0.0.1:{p_map['gateway_b']}/readyz",
                                "metrics_url": f"http://127.0.0.1:{p_map['gateway_b']}/metrics",
                            },
                        },
                    },
                    {
                        "name": "api",
                        "binary": "api",
                        "strategy": "dual_slot",
                        "unit_template": "bind-api@{slot}.service",
                        "slots": {
                            "a": {
                                "health_url": f"http://127.0.0.1:{p_map['api_a']}/healthz",
                                "ready_url": f"http://127.0.0.1:{p_map['api_a']}/readyz",
                                "metrics_url": f"http://127.0.0.1:{p_map['api_a']}/metrics",
                            },
                            "b": {
                                "health_url": f"http://127.0.0.1:{p_map['api_b']}/healthz",
                                "ready_url": f"http://127.0.0.1:{p_map['api_b']}/readyz",
                                "metrics_url": f"http://127.0.0.1:{p_map['api_b']}/metrics",
                            },
                        },
                    },
                    {
                        "name": "loader-0",
                        "binary": "loader",
                        "strategy": "stop_start",
                        "unit": "bind-loader@0.service",
                        "health_url": f"http://127.0.0.1:{p_map['loader_0']}/healthz",
                        "ready_url": f"http://127.0.0.1:{p_map['loader_0']}/readyz",
                        "metrics_url": f"http://127.0.0.1:{p_map['loader_0']}/metrics",
                    },
                    {
                        "name": "worker",
                        "binary": "worker",
                        "strategy": "stop_start",
                        "unit": "bind-worker.service",
                        "health_url": f"http://127.0.0.1:{p_map['worker']}/healthz",
                        "ready_url": f"http://127.0.0.1:{p_map['worker']}/readyz",
                        "metrics_url": f"http://127.0.0.1:{p_map['worker']}/metrics",
                    },
                    {
                        "name": "worker-sandbox",
                        "binary": "worker",
                        "strategy": "stop_start",
                        "unit": "bind-worker-sandbox.service",
                        "health_url": f"http://127.0.0.1:{p_map['worker_sandbox']}/healthz",
                        "ready_url": f"http://127.0.0.1:{p_map['worker_sandbox']}/readyz",
                    },
                ],
            }
            if transport == "ssh":
                assert ssh_mock_bin is not None
                host_entry["ssh"] = {
                    "host": f"{hname}.test.invalid",
                    "user": "deploy",
                    "port": 22,
                    "ssh_bin": str(ssh_mock_bin),
                    "use_sudo": False,
                    "python_bin": sys.executable,
                }
            inv_hosts.append(host_entry)

        inventory = {
            "environment": "disposable-test",
            "build": {
                "bin_dir": str(self.bin_dir),
                "out_dir": str(self.out_dir),
                "services": ["gateway", "loader", "api", "worker"],
                "target": "x86_64-unknown-linux-gnu",
            },
            "migrations": migrations or {"mode": "none"},
            "watch": {
                "seconds": watch_seconds,
                "interval_seconds": watch_interval,
                "max_restarts": 0,
                "max_error_rate": 0.05,
                "min_error_rate_samples": 10,
                "max_p99_latency_seconds": 1.0,
                "min_latency_samples": 10,
            },
            "startup_timeout_seconds": 3.0,
            "readiness_poll_interval_seconds": 0.1,
            "readiness_consecutive_successes": 2,
            "http_timeout_seconds": 1.5,
            "drain_timeout_seconds": 3.0,
            "keep_releases": keep_releases,
            "lock_timeout_seconds": 15.0,
            "hosts": inv_hosts,
        }
        self.inventory_path.write_text(json.dumps(inventory, indent=2), encoding="utf-8")

    def run_cli(self, *args: str) -> tuple[int, dict[str, Any]]:
        cmd = [sys.executable, str(BIND_DEPLOY), "--repo-root", str(self.base_dir), "--json", *args]
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=60, check=False)
        data = json.loads(proc.stdout) if proc.stdout.strip() else {"stderr": proc.stderr}
        return proc.returncode, data

    def close(self) -> None:
        for host in self.hosts.values():
            host.shutdown()


class BindDeployTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="bind-deploy-test-")
        self.tmp_dir = Path(self._tmp.name)
        self.clusters: list[DisposableCluster] = []

    def tearDown(self) -> None:
        for c in self.clusters:
            c.close()
        self._tmp.cleanup()

    def _make_cluster(self, host_names: list[str], **kwargs: Any) -> DisposableCluster:
        c = DisposableCluster(self.tmp_dir, host_names, **kwargs)
        self.clusters.append(c)
        return c

    def _deploy_release(
        self,
        cluster: DisposableCluster,
        release_id: str,
        behaviors: dict[str, dict[str, Any]] | None = None,
        extra_args: list[str] | None = None,
    ) -> tuple[int, dict[str, Any]]:
        write_fake_service_binaries(cluster.bin_dir, release_id=release_id, behaviors=behaviors)
        args = [
            "deploy",
            "--inventory",
            str(cluster.inventory_path),
            "--release-id",
            release_id,
            "--mesh-commit",
            "deadbeef0123456789abcdef0123456789abcdef",
            "--skip-build",
            *(extra_args or []),
        ]
        return cluster.run_cli(*args)

    def test_01_cold_start_upgrade_dual_slot_drain_and_canary_ordering(self) -> None:
        mig_log = self.tmp_dir / "migrations.log"
        cluster = self._make_cluster(
            ["staging-1", "staging-2"],
            watch_seconds=0.5,
            migrations={
                "mode": "local",
                "command": [
                    sys.executable,
                    "-c",
                    f"import os; open({str(mig_log)!r}, 'a').write(os.environ['BIND_RELEASE_ID'] + '\\n')",
                ],
            },
        )

        # Build v1 via --build-cmd to exercise the build stage directly
        build_script = self.tmp_dir / "build_v1.py"
        build_script.write_text(
            f"import os, sys\n"
            f"sys.path.insert(0, {str(DEPLOY_ROOT)!r})\n"
            f"from pathlib import Path\n"
            f"from tests.fake_systemd import write_fake_service_binaries\n"
            f"write_fake_service_binaries(Path(os.environ['BIND_BIN_DIR']), os.environ['BIND_RELEASE_ID'])\n",
            encoding="utf-8",
        )
        rc, res = cluster.run_cli(
            "deploy",
            "--inventory",
            str(cluster.inventory_path),
            "--release-id",
            "v1.0.0",
            "--mesh-commit",
            "1111111111111111111111111111111111111111",
            "--build-cmd",
            f"{sys.executable} {build_script}",
        )
        self.assertEqual(rc, 0, res)
        self.assertTrue(res["ok"])
        self.assertEqual(mig_log.read_text().splitlines(), ["v1.0.0"])

        # Verify both hosts are healthy on v1.0.0, slot 'a' for dual_slot services
        rc_ver, ver = cluster.run_cli("verify", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc_ver, 0, ver)
        for hname in ("staging-1", "staging-2"):
            hres = ver["hosts"][hname]["result"]
            self.assertEqual(hres["current_release"], "v1.0.0")
            gw = next(s for s in hres["services"] if s["name"] == "gateway")
            self.assertEqual(gw["active_slots"], ["a"])

        # Rolling upgrade to v2.0.0: dual_slot flips a -> b, drains a via SIGTERM, host 1 finishes before host 2 starts
        rc2, res2 = self._deploy_release(cluster, "v2.0.0")
        self.assertEqual(rc2, 0, res2)
        self.assertEqual(mig_log.read_text().splitlines(), ["v1.0.0", "v2.0.0"])

        # Check verify on v2.0.0
        rc_ver2, ver2 = cluster.run_cli("verify", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc_ver2, 0, ver2)
        for hname in ("staging-1", "staging-2"):
            hres = ver2["hosts"][hname]["result"]
            self.assertEqual(hres["current_release"], "v2.0.0")
            self.assertEqual(hres["previous_release"], "v1.0.0")
            gw = next(s for s in hres["services"] if s["name"] == "gateway")
            self.assertEqual(gw["active_slots"], ["b"])

            # Verify SIGTERM drain happened cleanly for old gateway@a and loader@0
            drain_events = [
                json.loads(line)
                for line in cluster.hosts[hname].drain_log.read_text(encoding="utf-8").splitlines()
            ]
            drained_units = {e["unit"] for e in drain_events}
            self.assertIn("bind-gateway@a.service", drained_units)
            self.assertIn("bind-loader@0.service", drained_units)

            # Verify gateway@b started BEFORE gateway@a received stop_sigterm
            ev = cluster.hosts[hname].event_log
            idx_b_start = next(i for i, e in enumerate(ev) if e["event"] == "start" and e["unit"] == "bind-gateway@b.service")
            idx_a_stop = next(i for i, e in enumerate(ev) if e["event"] == "stop_sigterm" and e["unit"] == "bind-gateway@a.service")
            self.assertLess(idx_b_start, idx_a_stop)

        # Verify canary-first ordering: staging-1 finished v2.0.0 BEFORE staging-2 started gateway@b
        h1_ts = res2["hosts"]["staging-1"]["result"]["timestamp"]
        h2_ts = res2["hosts"]["staging-2"]["result"]["timestamp"]
        self.assertLess(h1_ts, h2_ts)

    def test_02_broken_build_boot_crash_auto_rolls_back_and_stops_rollout(self) -> None:
        cluster = self._make_cluster(["staging-1", "staging-2"], watch_seconds=0.4)
        rc1, _ = self._deploy_release(cluster, "v1-good")
        self.assertEqual(rc1, 0)

        # Deliberately broken build: gateway crashes immediately on boot
        rc2, res2 = self._deploy_release(cluster, "v2-boot-crash", behaviors={"gateway": {"mode": "crash_on_boot"}})
        self.assertEqual(rc2, 2, res2)  # EXIT_ROLLED_BACK
        self.assertFalse(res2["ok"])
        self.assertEqual(res2["hosts"]["staging-1"]["result"]["outcome"], "rolled_back")
        self.assertTrue(res2["hosts"]["staging-1"]["result"]["rollback_verified"])
        self.assertTrue(res2["hosts"]["staging-2"]["skipped"])

        # Verify both hosts still healthy on v1-good
        rc_ver, ver = cluster.run_cli("verify", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc_ver, 0, ver)
        for hname in ("staging-1", "staging-2"):
            self.assertEqual(ver["hosts"][hname]["result"]["current_release"], "v1-good")

    def test_03_broken_build_unready_second_service_rolls_back_all_switched_services_on_host(self) -> None:
        cluster = self._make_cluster(["staging-1", "staging-2"], watch_seconds=0.4)
        rc1, _ = self._deploy_release(cluster, "v1-good")
        self.assertEqual(rc1, 0)

        # gateway succeeds (flips a->b and drains a), then api fails /readyz -> BOTH api AND gateway roll back!
        rc2, res2 = self._deploy_release(cluster, "v2-api-unready", behaviors={"api": {"mode": "unready"}})
        self.assertEqual(rc2, 2, res2)
        self.assertEqual(res2["hosts"]["staging-1"]["result"]["outcome"], "rolled_back")
        self.assertTrue(res2["hosts"]["staging-1"]["result"]["rollback_verified"])
        self.assertTrue(res2["hosts"]["staging-2"]["skipped"])

        rc_ver, ver = cluster.run_cli("verify", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc_ver, 0, ver)
        h1 = ver["hosts"]["staging-1"]["result"]
        self.assertEqual(h1["current_release"], "v1-good")
        gw = next(s for s in h1["services"] if s["name"] == "gateway")
        self.assertEqual(gw["active_slots"], ["a"])
        self.assertEqual(gw["slots"]["a"]["release_id"], "v1-good")

    def test_04_broken_build_delayed_crash_during_watch_window_auto_rolls_back(self) -> None:
        cluster = self._make_cluster(["staging-1", "staging-2"], watch_seconds=1.5, watch_interval=0.15)
        rc1, _ = self._deploy_release(cluster, "v1-good")
        self.assertEqual(rc1, 0)

        # Passes readiness, drains old slot, then crashes right after watch baseline scrape
        rc2, res2 = self._deploy_release(
            cluster,
            "v2-watch-crash",
            behaviors={"gateway": {"mode": "watch_crash"}},
        )
        self.assertEqual(rc2, 2, res2)
        h1_res = res2["hosts"]["staging-1"]["result"]
        self.assertEqual(h1_res["outcome"], "rolled_back")
        self.assertTrue(h1_res["rollback_verified"])
        self.assertIn("Watch window failed", h1_res["reason"])
        self.assertTrue(res2["hosts"]["staging-2"]["skipped"])

        rc_ver, ver = cluster.run_cli("verify", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc_ver, 0, ver)
        self.assertEqual(ver["hosts"]["staging-1"]["result"]["current_release"], "v1-good")
        self.assertEqual(ver["hosts"]["staging-2"]["result"]["current_release"], "v1-good")

    def test_05_broken_build_high_5xx_metrics_during_watch_auto_rolls_back(self) -> None:
        cluster = self._make_cluster(["staging-1", "staging-2"], watch_seconds=1.0, watch_interval=0.15)
        rc1, _ = self._deploy_release(cluster, "v1-good")
        self.assertEqual(rc1, 0)

        rc2, res2 = self._deploy_release(cluster, "v2-5xx", behaviors={"gateway": {"mode": "high_5xx"}})
        self.assertEqual(rc2, 2, res2)
        h1_res = res2["hosts"]["staging-1"]["result"]
        self.assertEqual(h1_res["outcome"], "rolled_back")
        self.assertTrue(h1_res["rollback_verified"])
        self.assertIn("5xx error rate", h1_res["reason"])
        self.assertTrue(res2["hosts"]["staging-2"]["skipped"])

        rc_ver, ver = cluster.run_cli("verify", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc_ver, 0, ver)
        self.assertEqual(ver["hosts"]["staging-1"]["result"]["current_release"], "v1-good")

    def test_06_broken_build_high_latency_p99_during_watch_auto_rolls_back(self) -> None:
        cluster = self._make_cluster(["staging-1"], watch_seconds=1.0, watch_interval=0.15)
        rc1, _ = self._deploy_release(cluster, "v1-good")
        self.assertEqual(rc1, 0)

        rc2, res2 = self._deploy_release(cluster, "v2-slow", behaviors={"gateway": {"mode": "high_latency"}})
        self.assertEqual(rc2, 2, res2)
        h1_res = res2["hosts"]["staging-1"]["result"]
        self.assertEqual(h1_res["outcome"], "rolled_back")
        self.assertTrue(h1_res["rollback_verified"])
        self.assertIn("accept latency P99", h1_res["reason"])

        rc_ver, ver = cluster.run_cli("verify", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc_ver, 0, ver)
        self.assertEqual(ver["hosts"]["staging-1"]["result"]["current_release"], "v1-good")

    def test_07_manual_rollback_subcommand_no_down_migrations(self) -> None:
        mig_log = self.tmp_dir / "mig_count.log"
        cluster = self._make_cluster(
            ["staging-1", "staging-2"],
            watch_seconds=0.3,
            migrations={
                "mode": "local",
                "command": [
                    sys.executable,
                    "-c",
                    f"open({str(mig_log)!r}, 'a').write('1\\n')",
                ],
            },
        )
        self.assertEqual(self._deploy_release(cluster, "v1")[0], 0)
        self.assertEqual(self._deploy_release(cluster, "v2")[0], 0)
        self.assertEqual(len(mig_log.read_text().splitlines()), 2)

        rc_rb, rb = cluster.run_cli("rollback", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc_rb, 0, rb)
        self.assertTrue(rb["ok"])
        # Confirm rollback NEVER ran migrations again (§15)
        self.assertEqual(len(mig_log.read_text().splitlines()), 2)

        rc_ver, ver = cluster.run_cli("verify", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc_ver, 0, ver)
        for hname in ("staging-1", "staging-2"):
            self.assertEqual(ver["hosts"][hname]["result"]["current_release"], "v1")

    def test_tarball_extractor_follows_verified_sandbox_release(self) -> None:
        cluster = self._make_cluster(["staging-1"], watch_seconds=0.2)
        inventory = json.loads(cluster.inventory_path.read_text())
        artifact = "github-tarball-extractor"
        inventory["build"]["services"].append(artifact)
        cluster.inventory_path.write_text(json.dumps(inventory))
        root = cluster.hosts["staging-1"].root_dir
        slot = root / "slots" / "worker-sandbox"

        rc, missing = self._deploy_release(cluster, "missing-extractor")
        self.assertEqual(rc, 1, missing)
        self.assertIn(artifact, json.dumps(missing))
        self.assertFalse(slot.is_symlink())

        def assert_active(release_id: str) -> None:
            release = root / "releases" / release_id
            installed_extractor = slot / artifact
            self.assertEqual(slot.resolve(), release.resolve())
            self.assertEqual(subprocess.check_output([installed_extractor], text=True).strip(), release_id)
            manifest = json.loads((release / "release.json").read_text())
            digest = hashlib.sha256(installed_extractor.read_bytes()).hexdigest()
            self.assertEqual(manifest["artifacts"][artifact]["sha256"], digest)

        for release_id in ("v1", "v2"):
            extractor = cluster.bin_dir / artifact
            extractor.write_text(f"#!/bin/sh\nprintf '%s\\n' {release_id}\n")
            extractor.chmod(0o755)
            rc, deployed = self._deploy_release(cluster, release_id)
            self.assertEqual(rc, 0, deployed)
            assert_active(release_id)

        rc, rolled_back = cluster.run_cli("rollback", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc, 0, rolled_back)
        assert_active("v1")

    def test_08_node_local_serialization_blocks_and_times_out_cleanly(self) -> None:
        cluster = self._make_cluster(["staging-1"], watch_seconds=0.8, watch_interval=0.15)
        self.assertEqual(self._deploy_release(cluster, "v1")[0], 0)

        # Prepare two distinct pre-built release bundles
        write_fake_service_binaries(cluster.bin_dir, "v2-conc")
        b2 = build_release(self.tmp_dir, cluster.bin_dir, cluster.out_dir, ["gateway", "loader", "api", "worker"], release_id="v2-conc", skip_build=True)
        write_fake_service_binaries(cluster.bin_dir, "v3-conc")
        b3 = build_release(self.tmp_dir, cluster.bin_dir, cluster.out_dir, ["gateway", "loader", "api", "worker"], release_id="v3-conc", skip_build=True)

        # Part A: Two concurrent deploys serialize cleanly via node-local flock
        results: dict[str, tuple[int, dict[str, Any]]] = {}

        def worker_deploy(key: str, bundle_dir: Path, delay: float) -> None:
            if delay:
                time.sleep(delay)
            results[key] = cluster.run_cli(
                "deploy",
                "--inventory",
                str(cluster.inventory_path),
                "--bundle-dir",
                str(bundle_dir),
                "--watch-seconds",
                "0.6",
                "--lock-timeout",
                "20",
            )

        t1 = threading.Thread(target=worker_deploy, args=("d1", b2.bundle_dir, 0.0))
        t2 = threading.Thread(target=worker_deploy, args=("d2", b3.bundle_dir, 0.15))
        t1.start()
        t2.start()
        t1.join(timeout=30)
        t2.join(timeout=30)

        self.assertEqual(results["d1"][0], 0, results["d1"])
        self.assertEqual(results["d2"][0], 0, results["d2"])
        # Verify final host state is completely consistent
        rc_ver, ver = cluster.run_cli("verify", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc_ver, 0, ver)
        self.assertIn(ver["hosts"]["staging-1"]["result"]["current_release"], ("v2-conc", "v3-conc"))

        # Part B: Explicit external holder of deploy.lock causes second deploy to fail with EXIT_LOCK_BUSY (75)
        lock_file = cluster.hosts["staging-1"].root_dir / "state" / "deploy.lock"
        fd = os.open(str(lock_file), os.O_CREAT | os.O_RDWR, 0o644)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            rc_busy, busy = cluster.run_cli(
                "deploy",
                "--inventory",
                str(cluster.inventory_path),
                "--bundle-dir",
                str(b2.bundle_dir),
                "--lock-timeout",
                "0.25",
            )
            self.assertEqual(rc_busy, 75, busy)
            self.assertEqual(busy["upload"]["hosts"]["staging-1"]["result"]["error_code"], "LOCK_BUSY")
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)

    def test_09_tampered_tarball_and_path_traversal_rejected_before_switch(self) -> None:
        cluster = self._make_cluster(["staging-1"], watch_seconds=0.3)
        self.assertEqual(self._deploy_release(cluster, "v1-clean")[0], 0)

        # Build a valid bundle, then tamper with the gateway binary inside the tarball
        write_fake_service_binaries(cluster.bin_dir, "v2-tampered")
        bundle = build_release(
            self.tmp_dir,
            cluster.bin_dir,
            cluster.out_dir,
            ["gateway", "loader", "api", "worker"],
            release_id="v2-tampered",
            skip_build=True,
        )
        tampered_tar = bundle.bundle_dir / "v2-tampered.tar.gz"
        with tarfile.open(tampered_tar, "w:gz") as tf:
            for fname in ("gateway", "loader", "api", "worker"):
                p = cluster.bin_dir / fname
                if fname == "gateway":
                    p.write_text("#!/bin/sh\necho tampered\n", encoding="utf-8")
                tf.add(p, arcname=fname)
            tf.add(bundle.sums_path, arcname="SHA256SUMS")
            tf.add(bundle.manifest_path, arcname="release.json")

        rc, res = cluster.run_cli(
            "deploy", "--inventory", str(cluster.inventory_path), "--bundle-dir", str(bundle.bundle_dir)
        )
        self.assertEqual(rc, 1, res)
        self.assertIn("SHA-256 verification failed", json.dumps(res))

        # Also test path traversal archive directly against bind-node-apply install
        evil_tar = self.tmp_dir / "evil.tar.gz"
        evil_src = self.tmp_dir / "evil.txt"
        evil_src.write_text("boom", encoding="utf-8")
        with tarfile.open(evil_tar, "w:gz") as tf:
            tf.add(evil_src, arcname="../escape")
        proc = subprocess.run(
            [
                sys.executable,
                str(BIND_NODE_APPLY),
                "--root-dir",
                str(cluster.hosts["staging-1"].root_dir),
                "install",
                "--release-id",
                "v-evil",
                "--tarball",
                str(evil_tar),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 1)
        self.assertIn("Unsafe or nested path", proc.stdout)

        # Original v1-clean must remain completely untouched and verified
        rc_ver, ver = cluster.run_cli("verify", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc_ver, 0, ver)
        self.assertEqual(ver["hosts"]["staging-1"]["result"]["current_release"], "v1-clean")

        # Tampering with an installed binary on disk is caught by `verify`
        gw_installed = cluster.hosts["staging-1"].root_dir / "releases" / "v1-clean" / "gateway"
        gw_installed.write_text("#!/bin/sh\necho modified-on-disk\n", encoding="utf-8")
        rc_ver_bad, ver_bad = cluster.run_cli("verify", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc_ver_bad, 1, ver_bad)
        self.assertIn("SHA-256 verification failed", json.dumps(ver_bad))

    def test_10_failed_migration_aborts_before_switching_any_host(self) -> None:
        cluster = self._make_cluster(
            ["staging-1"],
            watch_seconds=0.3,
            migrations={"mode": "local", "command": f"{sys.executable} -c 'import sys; sys.exit(17)'"},
        )
        rc, res = self._deploy_release(cluster, "v1-mig-fail")
        self.assertEqual(rc, 1, res)
        self.assertIn("migrations failed", res["error"].lower())
        self.assertEqual(res["hosts"], {})

    def test_11_rollback_failure_returns_critical_exit_code_3(self) -> None:
        cluster = self._make_cluster(["staging-1"], watch_seconds=0.4)
        self.assertEqual(self._deploy_release(cluster, "v1-good")[0], 0)

        # Corrupt v1-good on disk so automatic rollback's hash check refuses to activate it
        (cluster.hosts["staging-1"].root_dir / "releases" / "v1-good" / "gateway").write_text("corrupted", encoding="utf-8")

        rc2, res2 = self._deploy_release(cluster, "v2-bad", behaviors={"gateway": {"mode": "crash_on_boot"}})
        self.assertEqual(rc2, 3, res2)  # EXIT_ROLLBACK_FAILED
        self.assertEqual(res2["hosts"]["staging-1"]["result"]["outcome"], "rollback_failed")
        self.assertFalse(res2["hosts"]["staging-1"]["result"]["rollback_verified"])

    def test_12_ssh_transport_end_to_end_via_mock_ssh(self) -> None:
        # Mock SSH executable: strips standard ssh flags and runs the remote shell command locally
        mock_ssh = self.tmp_dir / "mock-ssh"
        mock_ssh.write_text(
            "#!/usr/bin/env python3\n"
            "import subprocess, sys\n"
            "args = sys.argv[1:]\n"
            "i = 0\n"
            "while i < len(args):\n"
            "    if args[i] in ('-o', '-p', '-i'):\n"
            "        i += 2\n"
            "    elif args[i].startswith('-'):\n"
            "        i += 1\n"
            "    else:\n"
            "        break\n"
            "# args[i] is user@host, args[i+1:] is remote command\n"
            "remote_cmd = ' '.join(args[i+1:])\n"
            "proc = subprocess.run(['/bin/sh', '-c', remote_cmd], stdin=sys.stdin.buffer)\n"
            "sys.exit(proc.returncode)\n",
            encoding="utf-8",
        )
        os.chmod(mock_ssh, 0o755)

        cluster = self._make_cluster(
            ["ssh-host-1"],
            transport="ssh",
            ssh_mock_bin=mock_ssh,
            watch_seconds=0.4,
        )
        rc1, res1 = self._deploy_release(cluster, "v1-ssh")
        self.assertEqual(rc1, 0, res1)
        # Confirm bind-node-apply was synced into host's /opt/bind/bin/bind-node-apply
        self.assertTrue((cluster.hosts["ssh-host-1"].root_dir / "bin" / "bind-node-apply").is_file())

        # Broken v2 over SSH transport auto-rolls back cleanly
        rc2, res2 = self._deploy_release(cluster, "v2-ssh-bad", behaviors={"loader": {"mode": "crash_on_boot"}})
        self.assertEqual(rc2, 2, res2)
        self.assertTrue(res2["hosts"]["ssh-host-1"]["result"]["rollback_verified"])

        rc_ver, ver = cluster.run_cli("verify", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc_ver, 0, ver)
        self.assertEqual(ver["hosts"]["ssh-host-1"]["result"]["current_release"], "v1-ssh")

    def test_13_release_retention_prunes_only_unreferenced_old_releases(self) -> None:
        cluster = self._make_cluster(["staging-1"], watch_seconds=0.2, keep_releases=2)
        for rel in ("r1", "r2", "r3", "r4"):
            rc, res = self._deploy_release(cluster, rel)
            self.assertEqual(rc, 0, res)
            time.sleep(0.05)

        rc_st, st = cluster.run_cli("status", "--inventory", str(cluster.inventory_path))
        self.assertEqual(rc_st, 0, st)
        avail = st["hosts"]["staging-1"]["result"]["available_releases"]
        self.assertIn("r4", avail)
        self.assertIn("r3", avail)
        self.assertNotIn("r1", avail)
        self.assertEqual(len(avail), 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
