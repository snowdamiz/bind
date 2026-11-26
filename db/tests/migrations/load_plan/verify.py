#!/usr/bin/env python3
"""Exercise the Mesh load planner and lease/CAS transitions on disposable PostgreSQL."""
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
MIGRATIONS = ROOT / "db/migrations/postgres"
MIGRATION = "20261126202000_load_plan"
PG_FIXTURE = runpy.run_path(str(HERE.parent / "loader_metadata/verify.py"))["Postgres"]
TTL_MS = 120_000
DAY_NS = 86_400_000_000_000


def sql_text(value):
    return "'" + value.replace("'", "''") + "'"


def sql_json(value):
    return sql_text(json.dumps(value)) + "::jsonb"


def segment(gateway, number, flush, rows=0, closed=False):
    return dict(gateway_id=gateway, boot_id="boot", segment_no=number,
                wire_sha256="a" * 64, original_rows=rows, flush_ns=flush, closed=closed)


class LoadPlan(unittest.TestCase):
    db: PG_FIXTURE

    def loader(self, invocation, error=None):
        return self.db.query(f"SELECT public.loader_{invocation}", "bind_loader", error=error)

    def register(self, shard, gateway):
        return int(self.db.query(f"SELECT loader_register_stream({shard}, '{gateway}', 'boot')", "bind_gateway"))

    def acquire(self, shard, holder="first"):
        return int(self.loader(f"acquire_lease({shard}, '{holder}', {TTL_MS})"))

    def pin(self, shard, specs, snapshot=7, retention=None, epoch=1, error=None):
        policy = {"1": 365, "2": 30} if retention is None else retention
        result = self.loader(
            f"pin_unit({shard}, {epoch}, {snapshot}, {sql_json(policy)}, {sql_json(specs)})", error)
        return int(result) if error is None else None

    def select(self, shard, first, batches, epoch=1, error=None):
        result = self.loader(f"select_unit_batches({shard}, {epoch}, {first}, {sql_json(batches)})", error)
        return json.loads(result) if error is None else None

    def prepare(self, shard, first, rows, drops, epoch=1, target="live", error=None):
        return self.loader(f"prepare_unit({shard}, {epoch}, {first}, {sql_text(target)}, "
                           f"{sql_json(rows)}, {sql_json(drops)})", error)

    def mark_sql(self, shard, first, chunk, table, observed, epoch=1, target="live"):
        return f"mark_unit_chunk({shard}, {epoch}, {first}, '{target}', {chunk}, '{table}', {sql_json(observed)})"

    def finish(self, shard, epoch, first, specs):
        self.db.query(f"""
            BEGIN;
            SELECT loader_check_unit_finish({shard}, {epoch}, {first}, 'live');
            {" ".join(
                f"SELECT loader_mark_segment_loaded({shard}, {epoch}, {ordinal}, {flush}, {str(closed).lower()});"
                for ordinal, flush, closed in specs
            )}
            SELECT loader_settle_unit({shard}, {epoch}, {first}, 'live');
            COMMIT;
        """, "bind_loader")

    def test_1_pins_pending_prefix_atomically_and_resumes(self):
        shard = 1
        a, b = self.register(shard, "a"), self.register(shard, "b")
        self.assertEqual(self.acquire(shard), 1)
        first_claim = int(self.loader("claim_segment(1, 1, 'a', 'boot', 1)"))
        self.pin(shard, [segment("b", 1, b)], error="55000")
        self.assertEqual(self.db.query("SELECT count(*) FROM loader_segments WHERE shard_id = 1"), "1")
        self.pin(shard, [segment("a", 1, a, 100_001)], error="22023")
        self.pin(shard, [segment("a", 1, a - 1)], error="55000")
        self.pin(shard, [segment("a", 1, a, closed=True), segment("a", 2, a)], error="55000")
        specs = [segment("a", 1, a), segment("b", 1, b)]
        pin_sql = f"SELECT loader_pin_unit(1, 1, 7, {sql_json({'1': 365, '2': 30})}, {sql_json(specs)})"
        results, replay = self.db.race(pin_sql, pin_sql)
        self.assertEqual(results, [replay])
        self.assertEqual(int(replay), first_claim)
        second = int(self.db.query("SELECT max(ordinal) FROM loader_unit_segments WHERE shard_id = 1"))
        self.assertGreater(second, first_claim)
        self.pin(shard, specs, snapshot=8, error="55000")
        self.pin(shard, [segment("a", 1, a)], error="55000")
        self.prepare(shard, first_claim, [], [0] * 5, error="55000")
        self.assertEqual(self.select(shard, first_claim, []), [])
        self.prepare(shard, first_claim, [], [0] * 5)
        self.loader(f"settle_unit(1, 1, {first_claim}, 'live')", "55000")
        self.finish(shard, 1, first_claim, [(first_claim, a, False), (second, b, False)])
        self.loader(f"settle_unit(1, 1, {first_claim}, 'live')")
        self.pin(shard, [segment("a", 2, a)], snapshot=6, error="55000")
        self.assertGreater(self.pin(shard, [segment("a", 2, a)], snapshot=8), second)

    def test_2_original_chunks_exact_membership_and_epoch_takeover(self):
        shard = 2
        start = self.register(shard, "source")
        self.acquire(shard)
        start_day = start // DAY_NS + 3
        flush = (start_day + (4 - start_day) % 7) * DAY_NS
        first = self.pin(shard, [segment("source", 1, flush, 49_999), segment("source", 2, flush, 4)])
        second = int(self.db.query(f"SELECT max(ordinal) FROM loader_unit_segments WHERE shard_id = {shard}"))
        invalid = [[first, 0, 1, "large", 49_999], [second, 0, 4294967295, "unknown-project", 4]]
        self.pin(shard, [segment("source", 3, flush)], error="55000")
        self.select(shard, first, invalid, error="22023")
        self.assertEqual(self.db.query(f"SELECT count(*) FROM batches_seen WHERE ordinal = {first}"), "0")
        batches = [[first, 0, 1, "already-selected", 49_999], [second, 0, 1, "tail", 4]]
        self.assertEqual(self.select(shard, first, batches), [True, True])
        self.assertEqual(self.select(shard, first, batches), [True, True])
        self.select(shard, first, list(reversed(batches)), error="55000")

        prior_day = flush - 1
        rows = [
            [first, 49_998, 0, prior_day, "left", "event-left"],
            [second, 0, 0, flush, "at-49999", None],
            [second, 1, 0, flush, "at-50000", "event-right"],
            [second, 3, 0, flush, "at-50002", None],
        ]
        self.prepare(shard, first, [*rows, rows[-1]], [0, 1, 49_997, 0, 0], error="22023")
        self.prepare(shard, first, [[*rows[0][:3], flush + DAY_NS + 1, *rows[0][4:]], *rows[1:]],
                     [0, 1, 49_998, 0, 0], error="22023")
        self.prepare(shard, first, rows, [0, 1, 49_998, 0, 0])
        self.prepare(shard, first, rows, [0, 1, 49_998, 0, 0])
        self.prepare(shard, first, rows, [0, 1, 49_998, 0, 0], target="restored", error="55000")
        changed = [*rows[:3], [*rows[3][:4], "changed", None]]
        self.prepare(shard, first, changed, [0, 1, 49_998, 0, 0], error="55000")
        self.assertGreater(first, 2**39)
        seq = lambda ordinal, index: str((ordinal << 24) | index)
        day = flush // DAY_NS
        actual = [
            json.loads(line) for line in self.db.query(f"""
                SELECT jsonb_build_array(chunk, table_name, partition_day, rec_seqs, payloads)
                FROM loader_unit_parts WHERE shard_id = {shard} ORDER BY chunk, table_name, partition_day
            """).splitlines()
        ]
        week = lambda epoch_day: epoch_day - (epoch_day + 3) % 7
        self.assertEqual(actual, [
            [0, "events", week(day - 1), [seq(first, 49_998)], [[prior_day, 1, "event-left"]]],
            [0, "logs", day - 1, [seq(first, 49_998)], [[prior_day, 1, "left"]]],
            [0, "logs", day, [seq(second, 0)], [[flush, 1, "at-49999"]]],
            [1, "events", week(day), [seq(second, 1)], [[flush, 1, "event-right"]]],
            [1, "logs", day, [seq(second, 1), seq(second, 3)], [[flush, 1, "at-50000"], [flush, 1, "at-50002"]]],
        ])
        logs = {str(day - 1): [seq(first, 49_998)], str(day): [seq(second, 0)]}
        partial = {str(day): [seq(second, 1)]}
        self.loader(self.mark_sql(shard, first, 1, "logs", partial), "55000")
        echoed = {str(day): [seq(second, 1), seq(second, 1)]}
        self.loader(self.mark_sql(shard, first, 1, "logs", echoed), "55000")
        self.loader(self.mark_sql(shard, first, 0, "logs", logs))
        self.loader(f"check_unit_finish(2, 1, {first}, 'live')", "55000")

        self.db.query("UPDATE loader_shards SET lease_until = clock_timestamp() WHERE shard_id = 2")
        old_mark = self.mark_sql(shard, first, 0, "events", {str(week(day - 1)): [seq(first, 49_998)]})
        result, _ = self.db.race(
            f"SELECT public.loader_acquire_lease(2, 'successor', {TTL_MS})",
            f"SELECT public.loader_{old_mark}", second_error="55000")
        self.assertEqual(result, ["2"])
        self.pin(shard, [segment("source", 1, flush, 49_999), segment("source", 2, flush, 4)], error="55000")
        self.select(shard, first, batches, error="55000")
        self.assertEqual(self.select(shard, first, batches, epoch=2), [True, True])
        self.prepare(shard, first, rows, [0, 1, 49_998, 0, 0], error="55000")
        self.loader(f"check_unit_write(2, 1, {first}, 'live', 0, 'events', {week(day - 1)})", "55000")
        self.loader(f"check_unit_write(2, 2, {first}, 'restored', 0, 'events', {week(day - 1)})", "55000")
        self.loader(f"check_unit_write(2, 2, {first}, 'live', 0, 'events', {week(day - 1)})")
        self.loader(f"check_unit_write(2, 2, {first}, 'live', 0, 'logs', {day})", "55000")
        self.loader(self.mark_sql(shard, first, 0, "events", {str(week(day - 1)): [seq(first, 49_998)]}, epoch=2))
        self.loader(self.mark_sql(shard, first, 1, "events", {str(week(day)): [seq(second, 1)]}, epoch=2))
        self.loader(self.mark_sql(shard, first, 1, "logs", {str(day): [seq(second, 1), seq(second, 3)]}, epoch=2))
        self.finish(shard, 2, first, [(first, flush, False), (second, flush, False)])
        self.loader(f"settle_unit(2, 1, {first}, 'live')", "55000")

    def test_3_project_owner_survives_unit_and_shard_changes(self):
        shard = 3
        flush = self.register(shard, "former-shard")
        self.acquire(shard)
        first = self.pin(shard, [segment("former-shard", 1, flush, 2)])
        self.assertEqual(self.select(shard, first, [[first, 0, 1, "retry", 1], [first, 1, 1, "retry", 1]]),
                         [True, False])
        self.prepare(shard, first, [], [1, 0, 0, 0, 1])
        self.finish(shard, 1, first, [(first, flush, False)])
        self.db.query("SELECT 1 FROM batches_seen", "bind_loader", error="42501")

        moved = 4
        next_flush = self.register(moved, "new-shard") + 9 * DAY_NS
        self.acquire(moved)
        later = self.pin(moved, [segment("new-shard", 1, next_flush, 2)])
        candidates = [[later, 0, 1, "retry", 1], [later, 1, 2, "retry", 1]]
        self.assertEqual(self.select(moved, later, candidates), [False, True])
        self.assertEqual(self.db.query(
            "SELECT ordinal || ':' || batch_position FROM batches_seen WHERE project_id = 1 AND batch_id = 'retry'"),
            f"{first}:0")
        self.prepare(moved, later, [[later, 0, 0, next_flush, "loser", None]], [1, 0, 0, 0, 0], error="22023")
        self.prepare(moved, later, [[later, 1, 1, next_flush, "winner", None]], [1, 0, 0, 0, 0])

    def test_4_account_foreign_key_and_permissions(self):
        flush = self.register(5, "gateway")
        self.acquire(5)
        first = self.pin(5, [segment("gateway", 1, flush, 2)], retention={"1": 30, "3": 30})
        self.select(5, first, [[first, 0, 1, "valid", 1], [first, 1, 3, "missing-project", 1]], error="23503")
        self.assertEqual(self.db.query(f"SELECT count(*) FROM batches_seen WHERE ordinal = {first}"), "0")
        self.db.query(f"UPDATE loader_units SET snapshot_version = 9 WHERE first_ordinal = {first}",
                      "bind_loader", error="42501")
        self.db.query(f"SELECT loader_lock_unit(5, 1, {first})", "bind_loader", error="42501")
        self.db.query(f"SELECT loader_check_unit_finish(5, 1, {first}, 'live')", "bind_gateway", error="42501")

    def test_5_mesh_adapter_on_real_wire_payloads(self):
        env = {**os.environ, "BIND_TEST_GATEWAY_URL": self.db.url("bind_gateway", "bind_test"),
               "BIND_TEST_LOADER_URL": self.db.url("bind_loader", "bind_test")}
        subprocess.run([os.environ.get("MESHC_BIN", "meshc"), "test", ROOT / "lib/loadplan"],
                       env=env, check=True, timeout=120)

    def test_6_rollback_and_reapply(self):
        for direction in ("down", "up"):
            subprocess.run([*self.db.psql("bind_migrator", "bind_test"), "-1", "-f",
                            MIGRATIONS / f"{MIGRATION}.{direction}.sql"], check=True, timeout=15)
        self.assertEqual(self.db.query("SELECT count(*) FROM loader_units"), "0")
        self.assertGreater(int(self.db.query("SELECT count(*) FROM loader_segments")), 0)
        self.assertEqual(self.db.query("SELECT count(*) FROM projects"), "2")


def main():
    with tempfile.TemporaryDirectory(prefix="bind-load-plan-") as work, PG_FIXTURE(work) as db:
        print(db.run("postgres", "--version").strip(), flush=True)
        db.query("CREATE ROLE bind_migrator LOGIN; CREATE ROLE bind_gateway LOGIN; "
                 "CREATE ROLE bind_loader LOGIN", database="postgres")
        db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
        migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
        os.environ["PATH"] = os.pathsep.join([str(db.bin), os.environ.get("PATH", "")])
        pairs = [pair for pair in migrate["postgres_pairs"]() if pair[0].filename <= f"{MIGRATION}.up.sql"]
        for _ in range(2):
            migrate["migrate_postgres"](db.url("bind_migrator", "bind_test"), pairs)
        db.query("""
            INSERT INTO organizations (slug, name) VALUES ('planning', 'Planning');
            INSERT INTO projects (org_id, slug, name)
                SELECT id, item.slug, item.slug FROM organizations
                CROSS JOIN (VALUES ('first'), ('second')) AS item(slug) ORDER BY item.slug;
            SELECT setval('loader_segment_ordinal', 549755813888);
        """)
        LoadPlan.db = db
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(LoadPlan)
        return 0 if unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful() else 1


if __name__ == "__main__":
    raise SystemExit(main())
