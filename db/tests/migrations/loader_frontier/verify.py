#!/usr/bin/env python3
"""Check registry frontiers and readiness on disposable PostgreSQL."""
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
FINISH = runpy.run_path(str(HERE.parent / "load_finish/verify.py"))
ROOT = FINISH["ROOT"]
Postgres = FINISH["PG_FIXTURE"]
segment, sql_json = FINISH["segment"], FINISH["sql_json"]
loader, register = FINISH["loader"], FINISH["register"]
evidence, finish_sql = FINISH["evidence"], FINISH["finish_sql"]
MIGRATION = "20261127000433_loader_snapshot_frontier"
TARGET = "00000000-0000-0000-0000-000000000001"


def settle_heartbeat(db, shard, ordinal):
    assert loader(db, f"select_unit_batches({shard}, 1, {ordinal}, '[]')") == "[]"
    loader(db, f"prepare_unit({shard}, 1, {ordinal}, '{TARGET}', '[]', '[0,0,0,0,0]')")
    call = finish_sql(shard, 1, ordinal, TARGET, {str(ordinal): evidence([], [])})
    assert db.query(call, "bind_loader") == "0|0"


def frontier(db, shard, version, ordinal=None, settled=True, role="bind_worker"):
    expected = "" if ordinal is None else f"{ordinal << 24}|{'t' if settled else 'f'}"
    assert db.query(f"SELECT * FROM public.loader_snapshot_frontier({shard}, {version})", role) == expected


def exercise(db, install_frontier):
    db.query(f"""
        INSERT INTO organizations (slug, name) VALUES ('frontier', 'Frontier');
        INSERT INTO projects (org_id, slug, name)
            SELECT id, 'frontier', 'Frontier' FROM organizations WHERE slug = 'frontier';
        INSERT INTO loader_raw_snapshots VALUES (4, '{{}}');
        INSERT INTO loader_write_targets VALUES ('{TARGET}', 'http://example.invalid',
            '00000000-0000-0000-0000-000000000002', 'bind', 'replica', '/logs', '/events',
            'reader', 'writer', 1, 'disposable PostgreSQL test', false);
        SELECT setval('public.loader_segment_ordinal', {2**39}, false);
    """)
    floor = {shard: register(db, shard, "source") for shard in (1, 2)}
    for shard in floor:
        assert loader(db, f"acquire_lease({shard}, 'frontier-test', 120000)") == "1"
        db.query(f"INSERT INTO loader_write_shards VALUES ({shard}, '{TARGET}')")

    def publish(version):
        db.query("SET LOCAL bind.project_id = '1'; "
                 "INSERT INTO registry_project_snapshots (project_id, bundle) VALUES (1, '{}')", "bind_worker")
        assert db.query("SELECT version FROM registry_snapshot_clock", "bind_worker") == str(version)

    def specs(shard, number):
        return sql_json([segment("source", number, floor[shard])])

    def registry_pin(shard, number):
        return f"pin_registry_unit({shard}, 1, '[]', {specs(shard, number)}, '[]')"

    raw = int(loader(db, f"pin_raw_unit(1, 1, '[]', {specs(1, 1)})"))
    settle_heartbeat(db, 1, raw)
    for version in range(2, 5):
        publish(version)
    other = int(loader(db, registry_pin(2, 1)))

    install_frontier()
    frontier(db, 1, 4)
    frontier(db, 2, 2, other)
    db.query("SELECT * FROM public.loader_snapshot_frontier(2, 2)", "bind_gateway", error="42501")
    db.query("SELECT first_ordinal FROM public.loader_units", "bind_worker", error="42501")

    bad = sql_json([segment("source", 2, floor[1] - 1)])
    loader(db, f"pin_registry_unit(1, 1, '[]', {bad}, '[]')", error="55000")
    frontier(db, 1, 2)
    claim = f"SELECT public.loader_{registry_pin(1, 2)}"
    first_result, retry = db.race(claim, claim)
    assert first_result == [retry]
    first = int(retry)
    assert 2**39 <= raw < other < first
    assert db.query(f"SELECT snapshot_kind, snapshot_version, original_rows, settled_at IS NULL "
                    f"FROM loader_units WHERE first_ordinal = {first}") == "registry|4|0|t"
    for version in range(1, 5):
        frontier(db, 1, version, first)
        frontier(db, 2, version, other)
    frontier(db, 1, 0)
    frontier(db, 1, 5)
    settle_heartbeat(db, 1, first)

    same = int(loader(db, registry_pin(1, 3)))
    assert same > first
    settle_heartbeat(db, 1, same)
    publish(5)
    publish(6)
    later = int(loader(db, registry_pin(1, 4)))
    settle_heartbeat(db, 1, later)
    frontier(db, 1, 4, first)
    frontier(db, 1, 5, later)
    frontier(db, 1, 6, later)
    frontier(db, 2, 5)
    print("PASS gap versions, equal-number raw pin, zero-row heartbeat, two shards and concurrent claim retry",
          flush=True)

    # Restore can reopen a settled prefix unit while retaining newer receipts.
    db.query(f"UPDATE loader_units SET settled_at = NULL WHERE (shard_id, first_ordinal) = (1, {raw})")
    frontier(db, 1, 2, first, settled=False, role="bind_loader")
    frontier(db, 1, 5, later, settled=False)
    frontier(db, 2, 4, other)
    env = {**os.environ, "BIND_TEST_WORKER_URL": db.url("bind_worker", "bind_test"),
           "BIND_TEST_FIRST_REC_SEQ": str(first << 24), "BIND_TEST_OTHER_REC_SEQ": str(other << 24)}
    subprocess.run([os.environ.get("MESHC_BIN", "meshc"), "test", HERE / "mesh"],
                   env=env, check=True, timeout=120)
    assert db.query(finish_sql(1, 1, raw, TARGET, None), "bind_loader") == "0|0"
    frontier(db, 1, 2, first)
    frontier(db, 1, 5, later)
    print("PASS reopened lower unit blocks readiness until settlement while the frontier stays fixed", flush=True)

    for direction in ("down", "up"):
        subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f",
                        FINISH["MIGRATIONS"] / f"{MIGRATION}.{direction}.sql"], check=True, timeout=15)
    frontier(db, 1, 2, first)
    frontier(db, 1, 5, later)
    print("PASS paired migration rollback and reapply preserve existing frontiers", flush=True)


def main():
    with tempfile.TemporaryDirectory(prefix="bind-loader-frontier-") as work, Postgres(work) as db:
        print(db.run("postgres", "--version").strip(), flush=True)
        db.query("CREATE ROLE bind_migrator LOGIN; CREATE ROLE bind_gateway LOGIN; CREATE ROLE bind_api LOGIN; "
                 "CREATE ROLE bind_loader LOGIN; CREATE ROLE bind_worker LOGIN", database="postgres")
        db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
        migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
        os.environ["PATH"] = os.pathsep.join([str(db.bin), os.environ.get("PATH", "")])
        pairs = [pair for pair in migrate["postgres_pairs"]() if pair[0].filename <= f"{MIGRATION}.up.sql"]
        url = db.url("bind_migrator", "bind_test")
        migrate["migrate_postgres"](url, pairs[:-1])
        exercise(db, lambda: migrate["migrate_postgres"](url, pairs))


if __name__ == "__main__":
    main()
