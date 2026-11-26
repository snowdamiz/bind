#!/usr/bin/env python3
"""Run the loader metadata migration and Mesh adapter against a disposable PostgreSQL."""
import os
from pathlib import Path
import runpy
import socket
import subprocess
import tempfile
import time
import unittest

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
MIGRATIONS = ROOT / "db/migrations/postgres"
MIGRATION = "20261126200502_loader_metadata"
TTL = 120000


class Postgres:
    def __init__(self, work):
        self.work = Path(work)
        self.data = self.work / "data"
        pg_bin = os.environ.get("PG_BINDIR") or subprocess.check_output(
            ["pg_config", "--bindir"], text=True).strip()
        self.bin = Path(pg_bin)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            self.port = sock.getsockname()[1]

    def __enter__(self):
        self.run("initdb", "-D", self.data, "-U", "bind_test_admin", "-A", "trust",
                 "--no-locale", "--encoding=UTF8")
        log = self.work / "postgres.log"
        try:
            self.run("pg_ctl", "-D", self.data, "-l", log, "-w", "-t", "15", "-o",
                     f"-p {self.port} -h 127.0.0.1 -k '' -c statement_timeout=15000", "start")
        except subprocess.CalledProcessError:
            if log.exists():
                print(log.read_text(), flush=True)
            raise
        return self

    def __exit__(self, *_):
        self.run("pg_ctl", "-D", self.data, "-w", "-m", "immediate", "stop")

    def run(self, command, *args):
        return subprocess.check_output([self.bin / command, *args], text=True, timeout=30)

    def url(self, role, database="postgres"):
        return f"postgresql://{role}@127.0.0.1:{self.port}/{database}?sslmode=disable"

    def psql(self, role, database):
        return [self.bin / "psql", "-XAtqw", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=verbose",
                self.url(role, database)]

    def query(self, sql, role="bind_test_admin", database="bind_test", error=None):
        proc = subprocess.run([*self.psql(role, database), "-c", sql], capture_output=True,
                              text=True, timeout=20)
        if error:
            if proc.returncode == 0 or f"ERROR:  {error}:" not in proc.stderr:
                raise AssertionError(f"Expected SQLSTATE {error} for {sql}: {proc}")
        elif proc.returncode:
            raise AssertionError(f"{sql}\n{proc.stderr}")
        return proc.stdout.strip()

    def race(self, first, second, first_role="bind_loader", second_role="bind_loader",
             second_error=None):
        with subprocess.Popen(self.psql(first_role, "bind_test"), stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as owner:
            owner.stdin.write(f"BEGIN;\n{first};\n\\echo LOCKED\n")
            owner.stdin.flush()
            results = []
            for line in owner.stdout:
                if line == "LOCKED\n":
                    break
                results.append(line.strip())
            else:
                raise AssertionError(f"first session did not acquire lock: {first}")

            with subprocess.Popen([*self.psql(second_role, "bind_test"), "-c", second],
                                  env={**os.environ, "PGAPPNAME": "bind-test-blocked"},
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as waiter:
                try:
                    deadline = time.monotonic() + 5
                    while time.monotonic() < deadline:
                        if self.query("SELECT EXISTS (SELECT 1 FROM pg_stat_activity "
                                      "WHERE application_name = 'bind-test-blocked' "
                                      "AND cardinality(pg_blocking_pids(pid)) > 0)") == "t":
                            break
                        if waiter.poll() is not None:
                            raise AssertionError(f"second session finished without waiting: {second}")
                        time.sleep(0.01)
                    else:
                        raise AssertionError(f"second session did not wait for the first: {second}")

                    owner.stdin.write("COMMIT;\n\\q\n")
                    owner.stdin.flush()
                    if owner.wait(timeout=5):
                        raise AssertionError(f"first session failed to commit: {first}")
                    output, stderr = waiter.communicate(timeout=5)
                    if second_error:
                        if not waiter.returncode or f"ERROR:  {second_error}:" not in stderr:
                            raise AssertionError(f"Expected waiting request to fail with {second_error}: {stderr}")
                    elif waiter.returncode:
                        raise AssertionError(stderr)
                    return results, output.strip()
                finally:
                    if waiter.poll() is None:
                        waiter.kill()
                    if owner.poll() is None:
                        owner.kill()

class LoaderMetadata(unittest.TestCase):
    db: Postgres

    def loader(self, expression, error=None):
        return self.db.query(f"SELECT public.loader_{expression}", "bind_loader", error=error)

    def register(self, shard, stream):
        return int(self.db.query(f"SELECT public.loader_register_stream({shard}, '{stream}', 'boot')",
                                 "bind_gateway"))

    def watermark(self, shard):
        return int(self.db.query(f"SELECT watermark_ns FROM loader_shards WHERE shard_id = {shard}",
                                 "bind_loader"))

    def test_1_mesh_two_streams_delayed_put(self):
        env = {**os.environ, "BIND_TEST_GATEWAY_URL": self.db.url("bind_gateway", "bind_test"),
               "BIND_TEST_LOADER_URL": self.db.url("bind_loader", "bind_test")}
        subprocess.run([os.environ.get("MESHC_BIN", "meshc"), "test", HERE / "mesh"],
                       env=env, check=True, timeout=120)

    def test_2_registration_and_claim_serialization(self):
        prior_bound = self.register(1, "fast")
        self.assertEqual(self.loader(f"acquire_lease(1, 'first', {TTL})"), "1")
        first_claim, retry = self.db.race(
            "SELECT public.loader_claim_segment(1, 1, 'fast', 'boot', 1)",
            "SELECT public.loader_claim_segment(1, 1, 'fast', 'boot', 1)")
        self.assertEqual(first_claim, [retry])
        self.assertEqual(self.db.query("SELECT count(*) FROM loader_segments WHERE shard_id = 1"), "1")

        # The load publishes ahead of the current clock. A concurrent registration must read that
        # publication under the shard lock, and its first load must respect the returned floor.
        published = prior_bound + 3600 * 1_000_000_000
        _, new_bound = self.db.race(
            f"SELECT public.loader_mark_segment_loaded(1, 1, {retry}, {published}, false)",
            "SELECT public.loader_register_stream(1, 'slow', 'boot')", second_role="bind_gateway")
        self.assertEqual(int(new_bound), published)
        slow = int(self.loader("claim_segment(1, 1, 'slow', 'boot', 1)"))
        self.loader(f"mark_segment_loaded(1, 1, {slow}, {published - 1}, false)", "22023")
        self.assertEqual(self.watermark(1), published)
        self.loader(f"mark_segment_loaded(1, 1, {slow}, {published}, false)")
        self.assertEqual(self.watermark(1), published)

    def test_3_takeover_fences_waiting_and_expired_writes(self):
        bound = self.register(2, "stream")
        self.assertEqual(self.loader("acquire_lease(2, 'old', 20)"), "1")
        self.db.query("SELECT pg_sleep(0.04)")
        self.loader("claim_segment(2, 1, 'stream', 'boot', 1)", "55000")
        takeover, _ = self.db.race(
            f"SELECT public.loader_acquire_lease(2, 'new', {TTL})",
            "SELECT public.loader_claim_segment(2, 1, 'stream', 'boot', 1)", second_error="55000")
        self.assertEqual(takeover, ["2"])
        self.assertEqual(self.db.query("SELECT count(*) FROM loader_segments WHERE shard_id = 2"), "0")
        self.assertEqual(self.loader(f"acquire_lease(2, 'new', {TTL})"), "2")
        self.assertEqual(self.loader(f"acquire_lease(2, 'rival', {TTL})"), "")
        self.loader(f"renew_lease(2, 1, 'old', {TTL})", "55000")
        self.loader(f"renew_lease(2, 2, 'old', {TTL})", "55000")
        self.loader(f"renew_lease(2, 2, 'new', {TTL})")
        ordinal = int(self.loader("claim_segment(2, 2, 'stream', 'boot', 1)"))
        self.loader(f"mark_segment_loaded(2, 1, {ordinal}, {bound + 1}, true)", "55000")
        self.loader("retire_stream(2, 1, 'stream', 'boot', 0, 'terminal', 'fixture')", "55000")
        self.assertEqual(self.watermark(2), bound)
        self.loader(f"mark_segment_loaded(2, 2, {ordinal}, {bound + 1}, true)")
        self.loader("retire_stream(2, 2, 'stream', 'boot', 1, 'clean', NULL)")

    def test_4_load_prefix_retirement_and_permissions(self):
        bound = self.register(3, "stream")
        self.assertEqual(self.loader(f"acquire_lease(3, 'first', {TTL})"), "1")
        self.loader("retire_stream(3, 1, 'stream', 'boot', 0, 'timeout', NULL)", "22023")
        self.loader("retire_stream(3, 1, 'stream', 'boot', 0, 'terminal', ' ')", "22023")
        self.loader("claim_segment(3, 1, 'stream', 'boot', 2)", "55000")
        discarded = int(self.db.query(
            "BEGIN; SELECT loader_claim_segment(3, 1, 'stream', 'boot', 1); ROLLBACK", "bind_loader"))
        self.assertEqual(self.db.query("SELECT claimed_through FROM loader_streams WHERE shard_id = 3"), "0")
        first = int(self.loader("claim_segment(3, 1, 'stream', 'boot', 1)"))
        self.assertGreater(first, discarded)
        second = int(self.loader("claim_segment(3, 1, 'stream', 'boot', 2)"))
        self.loader(f"mark_segment_loaded(3, 1, {second}, {bound + 2}, false)", "55000")
        self.loader(f"mark_segment_loaded(3, 1, {first}, {bound + 1}, true)", "55000")
        self.loader("retire_stream(3, 1, 'stream', 'boot', 2, 'terminal', 'fixture')", "55000")
        self.loader("retire_stream(3, 1, 'stream', 'boot', 0, 'terminal', 'fixture')", "55000")
        self.assertEqual(self.watermark(3), bound)
        self.loader(f"mark_segment_loaded(3, 1, {first}, {bound + 1}, false)")
        self.loader(f"mark_segment_loaded(3, 1, {first}, {bound + 1}, false)")
        self.loader(f"mark_segment_loaded(3, 1, {first}, {bound + 2}, false)", "55000")
        self.loader(f"mark_segment_loaded(3, 1, {second}, {bound}, false)", "22023")
        self.assertEqual(self.watermark(3), bound + 1)
        self.loader(f"mark_segment_loaded(3, 1, {second}, {bound + 1}, false)")
        self.loader("retire_stream(3, 1, 'stream', 'boot', 2, 'clean', NULL)", "55000")
        self.loader("retire_stream(3, 1, 'stream', 'boot', 2, 'terminal', 'fixture')")
        self.loader("retire_stream(3, 1, 'stream', 'boot', 2, 'terminal', 'fixture')")
        self.loader("retire_stream(3, 1, 'stream', 'boot', 2, 'terminal', 'changed')", "55000")
        self.loader("claim_segment(3, 1, 'stream', 'boot', 3)", "55000")
        self.db.query("SELECT loader_register_stream(3, 'stream', 'boot')", "bind_gateway", error="55000")
        self.assertEqual(self.watermark(3), bound + 1)
        self.db.query("SELECT loader_register_stream(3, 'stream', 'new-boot')", "bind_gateway")
        self.loader("retire_stream(3, 1, 'stream', 'new-boot', 0, 'terminal', 'fixture:empty-prefix')")
        self.assertEqual(self.loader("claim_segment(3, 1, 'stream', 'boot', 2)"), str(second))

        self.register(4, "stream")
        self.assertEqual(self.loader(f"acquire_lease(4, 'second', {TTL})"), "1")
        other_shard = int(self.loader("claim_segment(4, 1, 'stream', 'boot', 1)"))
        self.assertGreater(other_shard, second)
        self.loader(f"mark_segment_loaded(4, 1, {second}, {bound + 1}, false)", "P0002")
        self.loader("publish_watermark(4)", "42501")
        self.db.query("UPDATE loader_segments SET ordinal = 9 WHERE shard_id = 4", "bind_loader", error="42501")
        self.db.query("SELECT nextval('loader_segment_ordinal')", "bind_loader", error="42501")
        self.db.query("SELECT loader_acquire_lease(4, 'gateway', 10000)", "bind_gateway", error="42501")
        self.db.query("SELECT loader_register_stream(4, 'other', 'boot')", "bind_loader", error="42501")

    def test_5_ordinal_exhaustion_is_atomic(self):
        self.register(5, "stream")
        self.assertEqual(self.loader(f"acquire_lease(5, 'first', {TTL})"), "1")
        maximum = (1 << 40) - 1
        self.db.query(f"SELECT setval('loader_segment_ordinal', {maximum}, false)")
        self.assertEqual(int(self.loader("claim_segment(5, 1, 'stream', 'boot', 1)")), maximum)
        self.loader("claim_segment(5, 1, 'stream', 'boot', 2)", "2200H")
        self.assertEqual(int(self.loader("claim_segment(5, 1, 'stream', 'boot', 1)")), maximum)
        self.assertEqual(self.db.query("SELECT claimed_through FROM loader_streams WHERE shard_id = 5"), "1")
        self.assertEqual(self.db.query("SELECT count(*) FROM loader_segments WHERE shard_id = 5"), "1")

    def test_6_down_and_reapply(self):
        owner_sql = self.db.psql("bind_migrator", "bind_test")
        for direction in ("down", "up", "down"):
            subprocess.run([*owner_sql, "-1", "-f", MIGRATIONS / f"{MIGRATION}.{direction}.sql"],
                           check=True, timeout=15)
        self.assertEqual(self.db.query("SELECT count(*) FROM pg_class "
                                       "WHERE relnamespace = 'public'::regnamespace AND relname LIKE 'loader_%'"), "0")
        self.assertEqual(self.db.query("SELECT count(*) FROM pg_proc "
                                       "WHERE pronamespace = 'public'::regnamespace AND proname LIKE 'loader_%'"), "0")


def main():
    with tempfile.TemporaryDirectory(prefix="bind-loader-meta-") as work, Postgres(work) as db:
        print(db.run("postgres", "--version").strip(), flush=True)
        db.query("CREATE ROLE bind_migrator LOGIN; CREATE ROLE bind_gateway LOGIN; "
                 "CREATE ROLE bind_loader LOGIN", database="postgres")
        db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
        migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
        os.environ["PATH"] = os.pathsep.join([str(db.bin), os.environ.get("PATH", "")])
        # The rollback check exercises this schema independently of later consumers.
        pairs = [pair for pair in migrate["postgres_pairs"]() if pair[0].filename <= f"{MIGRATION}.up.sql"]
        for _ in range(2):
            migrate["migrate_postgres"](db.url("bind_migrator", "bind_test"), pairs)
        LoaderMetadata.db = db
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(LoaderMetadata)
        return 0 if unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful() else 1


if __name__ == "__main__":
    raise SystemExit(main())
