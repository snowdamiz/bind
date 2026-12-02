"""Core-store behavior with synthetic identities, metadata and byte streams only."""
import importlib.util
import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "core_collector", ROOT / "roles/base/files/bind-collect-core.py")
collector = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(collector)
OWNER = (os.geteuid(), os.getegid())


class CoreCollectorTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="bind-core-fixture-")
        self.addCleanup(scratch.cleanup)
        self.mount = Path(scratch.name) / "volume"
        self.mount.mkdir(mode=0o755)
        self.store = self.mount / "coredumps"
        self.store.mkdir(mode=0o700)
        self.fd = os.open(self.store, collector.DIR_FLAGS)
        self.addCleanup(os.close, self.fd)

    def collect(self, data, pid=12, timestamp=123, **limits):
        return collector.collect(self.fd, io.BytesIO(data), 10, pid, timestamp,
                                 owner=OWNER, max_core=limits.get("max_core", 8),
                                 max_total=limits.get("max_total", 16),
                                 max_files=limits.get("max_files", 3), min_free=limits.get("min_free", 0))

    def test_profile_isolation_exact_service_uid_gid(self):
        manifest = json.loads((ROOT.parent / "secrets/manifest.json").read_text())
        self.assertEqual({profile: list(names) for profile, names in collector.HOST_USERS.items()},
                         manifest["host_profiles"])
        accounts = {name: SimpleNamespace(pw_uid=i + 100, pw_gid=i + 200)
                    for i, name in enumerate(manifest["units"])}

        def lookup(name):
            return accounts[name]

        for profile, names in collector.HOST_USERS.items():
            for name, account in accounts.items():
                self.assertEqual(collector.authorize(profile, account.pw_uid, account.pw_gid, 1, lookup=lookup),
                                 name in names)
                self.assertFalse(collector.authorize(profile, account.pw_uid, account.pw_gid + 1, 1, lookup=lookup))
                self.assertFalse(collector.authorize(profile, account.pw_uid, account.pw_gid, 0, lookup=lookup))
                self.assertFalse(collector.authorize(profile, account.pw_uid, account.pw_gid, 2, lookup=lookup))
            self.assertFalse(collector.authorize(profile, 0, 0, 1, lookup=lookup))
            self.assertFalse(collector.authorize(profile, 999, 998, 1, lookup=lookup))
        self.assertFalse(collector.authorize("other", 100, 200, 1, lookup=lookup))
        self.assertFalse(collector.authorize("gateway", 100, 200, 1, lookup={}.__getitem__))

    def test_bounded_complete_output_and_no_overwrite(self):
        self.assertTrue(self.collect(b"synthetic"[:8]))
        path = self.store / "core.bind.10.12.123"
        self.assertEqual(path.read_bytes(), b"syntheti")
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertEqual((path.stat().st_uid, path.stat().st_gid), OWNER)
        self.assertFalse(self.collect(b"changed"))
        self.assertEqual(path.read_bytes(), b"syntheti")
        self.assertFalse(self.collect(b"more than eight bytes", pid=13))
        self.assertFalse(self.collect(b"", pid=14))
        self.assertFalse(self.collect(b"12345", pid=15, max_total=12))
        self.assertFalse(self.collect(b"x", pid=16, max_files=1))
        free = os.fstatvfs(self.fd)
        self.assertFalse(self.collect(b"x", pid=17, min_free=free.f_bavail * free.f_frsize + 1))
        self.assertEqual([p.name for p in self.store.iterdir()], [path.name])
        self.assertTrue(self.collect(b"12345678", pid=18))
        self.assertFalse(self.collect(b"x", pid=19))  # exact aggregate budget is full

    def test_interrupted_stream_leaves_no_partial_dump(self):
        class Interrupted:
            def read(self, _count):
                raise TimeoutError("synthetic interruption")
        with self.assertRaises(TimeoutError):
            collector.collect(self.fd, Interrupted(), 10, 12, 123, owner=OWNER,
                              max_core=8, max_total=16, min_free=0)
        self.assertEqual(list(self.store.iterdir()), [])

    def test_retention_keeps_recent_and_removes_expired_complete_and_partial(self):
        now = time.time()
        self.assertTrue(self.collect(b"one"))
        recent = self.store / "core.bind.10.12.123"
        self.assertTrue(self.collect(b"two", pid=13))
        expired = self.store / "core.bind.10.13.123"
        partial = self.store / ".partial.bind.10.14.123"
        partial.write_bytes(b"partial")
        partial.chmod(0o600)
        old = now - collector.RETENTION
        os.utime(expired, (old, old))
        os.utime(partial, (old - 1, old - 1))
        os.utime(recent, (old + 1, old + 1))
        collector.expire(self.fd, now, owner=OWNER)
        self.assertEqual(list(self.store.iterdir()), [recent])

    def test_unsafe_entry_fails_closed_without_touching_other_files(self):
        outside = self.mount / "outside-fixture"
        outside.write_bytes(b"unchanged")
        link = self.store / "core.link"
        link.symlink_to(outside)
        with self.assertRaises(ValueError):
            self.collect(b"data")
        with self.assertRaises(ValueError):
            collector.expire(self.fd, time.time() + collector.RETENTION, owner=OWNER)
        self.assertEqual(outside.read_bytes(), b"unchanged")
        self.assertTrue(link.is_symlink())

    @unittest.skipUnless(sys.platform == "linux" and os.geteuid() == 0,
                         "requires an isolated Linux root fixture with UID/GID switching")
    def test_root_store_denies_a_distinct_nonroot_identity(self):
        # All writes and permission changes are inside our disposable
        # directory. A child changes only its own identity, not host users.
        self.mount.parent.chmod(0o755)
        self.assertTrue(self.collect(b"fixture"))
        core = self.store / "core.bind.10.12.123"
        child = os.fork()
        if child == 0:
            try:
                os.setgroups([])
                os.setgid(10001)
                os.setuid(10001)
                # Do not inherit the root collector's directory descriptor.
                os.close(self.fd)
                for operation in (lambda: core.read_bytes(), lambda: list(self.store.iterdir()),
                                  lambda: (self.store / "should-not-write").write_bytes(b"fixture")):
                    try:
                        operation()
                    except PermissionError:
                        continue
                    os._exit(1)
                os._exit(0)
            except Exception:
                os._exit(2)
        _, status = os.waitpid(child, 0)
        self.assertEqual(os.waitstatus_to_exitcode(status), 0)
        self.assertEqual(core.read_bytes(), b"fixture")
        self.assertEqual(list(self.store.iterdir()), [core])

    def test_verified_store_uses_actual_directory_descriptor(self):
        # The LUKS guard and mapper metadata are modeled; actual file
        # descriptors, ownership, modes and symlink refusal are exercised.
        config = {"device": "/dev/disk/by-id/SYNTHETIC", "uuid": "00000000-0000-0000-0000-000000000002"}
        mapper_id = self.mount.stat().st_dev
        mapper = SimpleNamespace(name="bind-data",
                                 stat=lambda: SimpleNamespace(st_mode=stat.S_IFBLK, st_rdev=mapper_id))
        with patch.object(collector, "DATA", self.mount), patch.object(collector, "MAPPER", mapper), \
                patch.object(collector.subprocess, "run") as guard:
            with collector.checked_store(config, owner=OWNER) as fd:
                self.assertEqual(os.fstat(fd).st_ino, self.store.stat().st_ino)
                self.assertTrue(collector.collect(fd, io.BytesIO(b"fixture"), 1, 2, 3, owner=OWNER,
                                                  max_core=8, max_total=16, min_free=0))
                with self.assertRaises(BlockingIOError):
                    with collector.checked_store(config, owner=OWNER):
                        self.fail("second collector acquired the same store lock")
            guard.assert_called_with([collector.GUARD, str(self.mount), "bind-data", config["device"], config["uuid"]],
                                     env=collector.ENV, check=True, timeout=5, stdout=subprocess.DEVNULL,
                                     stderr=subprocess.DEVNULL)

            with patch.object(collector.subprocess, "run", side_effect=subprocess.CalledProcessError(1, "guard")):
                with self.assertRaises(subprocess.CalledProcessError):
                    with collector.checked_store(config, owner=OWNER):
                        self.fail("unverified storage was opened")
            with patch.object(mapper, "stat", return_value=SimpleNamespace(st_mode=stat.S_IFBLK, st_rdev=mapper_id + 1)):
                with self.assertRaises(ValueError):
                    with collector.checked_store(config, owner=OWNER):
                        self.fail("wrong mapper was accepted")
            actual_fstat = os.fstat
            store_inode = self.store.stat().st_ino

            def wrong_store_device(fd):
                metadata = actual_fstat(fd)
                if metadata.st_ino == store_inode:
                    return SimpleNamespace(st_mode=metadata.st_mode, st_uid=metadata.st_uid,
                                           st_gid=metadata.st_gid, st_dev=mapper_id + 1)
                return metadata

            with patch.object(collector.os, "fstat", side_effect=wrong_store_device):
                with self.assertRaises(ValueError):
                    with collector.checked_store(config, owner=OWNER):
                        self.fail("nested store on another device was accepted")
            self.store.chmod(0o755)
            with self.assertRaises(ValueError):
                with collector.checked_store(config, owner=OWNER):
                    self.fail("public store was accepted")
            self.store.chmod(0o700)
            self.store.rename(self.mount / "old-store")
            self.store.symlink_to(self.mount / "old-store")
            with self.assertRaises(OSError):
                with collector.checked_store(config, owner=OWNER):
                    self.fail("symlink store was accepted")
