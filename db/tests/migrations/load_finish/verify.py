#!/usr/bin/env python3
"""Run the load finish migration and Mesh adapter on disposable PostgreSQL."""
from copy import deepcopy
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
PLAN = runpy.run_path(str(HERE.parent / "load_plan/verify.py"))
ROOT = PLAN["ROOT"]
PG_FIXTURE = PLAN["PG_FIXTURE"]
segment = PLAN["segment"]
sql_json = PLAN["sql_json"]
MIGRATIONS = PLAN["MIGRATIONS"]
MIGRATION = "20261126202202_load_finish"
DAY_NS = PLAN["DAY_NS"]
LIVE_TARGET = "fd40ddb2-0281-4bdd-b800-1113beba220a"
RESTORED_TARGET = "dd99bfb7-396e-42d1-ad40-eb91a168e01d"


def counters(project, accepted, unknown_key=0, quota=0):
    return dict(project_id=project, accepted=accepted, unknown_key=unknown_key,
                rate_limit=0, quota=quota, oversize=0)


def evidence(records, counts):
    return dict(wire_sha256="a" * 64, wire_billable_bytes=sum(row[0] for row in records),
                records=records, counts=counts)


def loader(db, invocation, error=None):
    return db.query(f"SELECT public.loader_{invocation}", "bind_loader", error=error)


def register(db, shard, gateway):
    return int(db.query(f"SELECT loader_register_stream({shard}, '{gateway}', 'boot')", "bind_gateway"))


def prepare(db, shard, specs, batches, rows, drops):
    assert loader(db, f"acquire_lease({shard}, 'first', 120000)") == "1"
    first = int(loader(db, f"pin_unit({shard}, 1, 7, '{{\"1\":30,\"2\":30}}', {sql_json(specs)})"))
    ordinals = [int(row) for row in db.query(f"""
        SELECT ordinal FROM loader_unit_segments WHERE shard_id = {shard} ORDER BY ordinal
    """).splitlines()]
    inventory = [[ordinals[index], *batch] for index, *batch in batches]
    planned = [[ordinals[index], *row] for index, *row in rows]
    loader(db, f"select_unit_batches({shard}, 1, {first}, {sql_json(inventory)})")
    loader(db, f"prepare_unit({shard}, 1, {first}, '{LIVE_TARGET}', {sql_json(planned)}, {sql_json(drops)})")
    return first, ordinals


def request_write(db, shard, epoch, holder):
    return loader(db, f"request_write({shard}, {epoch}, '{holder}')")


def part_membership(db, shard, first, table, size_delta=0):
    return db.query(f"""
        SELECT jsonb_object_agg(partition_day::text, {'rec_seqs' if size_delta == 0 else
            'rec_seqs - 0' if size_delta < 0 else "rec_seqs || jsonb_build_array(rec_seqs->0)"})
        FROM loader_unit_parts
        WHERE (shard_id, first_ordinal, chunk, table_name) = ({shard}, {first}, 0, '{table}')
    """)


def mark(db, shard, first, epoch, target, holder, table, *, size_delta=0, error=None):
    membership = part_membership(db, shard, first, table, size_delta)
    db.query(f"SELECT public.loader_write_mark('{target}', 1, {shard}, {epoch}, '{holder}', "
             f"{first}, 0, '{table}', '{membership}')", "bind_load_dispatcher", error=error)


def finish_sql(shard, epoch, first, target, data):
    payload = "NULL" if data is None else sql_json(data)
    return f"SELECT * FROM public.loader_finish_unit({shard}, {epoch}, {first}, '{target}', {payload})"


def watermark(db, shard):
    return int(db.query(f"SELECT watermark_ns FROM loader_shards WHERE shard_id = {shard}", "bind_loader"))


def snapshot(db, shard):
    return db.query(f"""
        SELECT jsonb_build_object(
            'watermark', watermark_ns,
            'streams', (SELECT jsonb_agg(stream ORDER BY gateway_id) FROM loader_streams stream
                WHERE stream.shard_id = shard.shard_id),
            'claims', (SELECT jsonb_agg(claim ORDER BY ordinal) FROM loader_segments claim
                WHERE claim.shard_id = shard.shard_id),
            'units', (SELECT jsonb_agg(unit ORDER BY first_ordinal) FROM loader_units unit
                WHERE unit.shard_id = shard.shard_id),
            'trailers', (SELECT jsonb_agg(trailer ORDER BY segment_id) FROM loader_segment_trailers trailer
                JOIN loader_unit_segments member ON ordinal = segment_id WHERE member.shard_id = shard.shard_id),
            'ledger', (SELECT jsonb_agg(ledger ORDER BY segment_id, project_id) FROM usage_ledger ledger
                JOIN loader_unit_segments member ON ordinal = segment_id WHERE member.shard_id = shard.shard_id)
        ) FROM loader_shards shard WHERE shard_id = {shard}
    """)


def reset_for_restore(db, shard, first):
    # Restore runs under the owner, retaining the historical R2 stream prefix and charges.
    db.query(f"""
        BEGIN;
        DELETE FROM loader_unit_marks WHERE (shard_id, first_ordinal) = ({shard}, {first});
        UPDATE loader_units SET settled_at = NULL, target_incarnation = '{RESTORED_TARGET}'
        WHERE (shard_id, first_ordinal) = ({shard}, {first});
        UPDATE loader_write_shards SET incarnation = '{RESTORED_TARGET}' WHERE shard_id = {shard};
        COMMIT;
    """, "bind_migrator")


def test_finish(db):
    shard = 1
    register(db, shard, "a")
    register(db, shard, "b")
    slow_floor = register(db, shard, "slow")
    a_flush, b_flush = slow_floor + DAY_NS, slow_floor + 2 * DAY_NS
    specs = [segment("a", 1, a_flush, 4), segment("b", 1, b_flush, 1, closed=True)]
    first, (a, b) = prepare(db, shard, specs,
        [(0, 0, 1, "same", 2), (0, 1, 1, "deleted-before-plan", 1), (0, 2, 2, "other", 1),
         (1, 0, 1, "same", 1)],
        [(0, 0, 0, a_flush, "first", "event-first"), (0, 1, 0, a_flush, "deleted-in-flight", None),
         (0, 3, 2, a_flush, "other", "event-other")], [1, 0, 0, 0, 1])
    data = {
        str(a): evidence([[200, False], [450, True], [600, True], [300, False]],
                         [counters(None, 0, unknown_key=1), counters(1, 2), counters(2, 1)]),
        str(b): evidence([[800, False]], [counters(1, 1, quota=2)]),
    }
    call = finish_sql(shard, 2, first, LIVE_TARGET, data)
    before = snapshot(db, shard)
    db.query(finish_sql(shard, 1, first, LIVE_TARGET, data), "bind_loader", error="55000")
    assert snapshot(db, shard) == before

    db.query("UPDATE loader_shards SET lease_until = clock_timestamp() WHERE shard_id = 1")
    assert loader(db, "acquire_lease(1, 'successor', 120000)") == "2"
    loader(db, f"mark_segment_loaded(1, 2, {a}, {a_flush}, false)", "55000")
    loader(db, f"mark_segment_loaded_internal(1, 2, {a}, {a_flush}, false)", "42501")
    loader(db, f"settle_unit(1, 2, {first}, '{LIVE_TARGET}')", "42501")
    db.query(call, "bind_gateway", error="42501")
    db.query(call, "bind_load_dispatcher", error="42501")
    assert request_write(db, shard, 2, "successor") == "f"
    membership = part_membership(db, shard, first, "logs")
    loader(db, f"mark_unit_chunk(1, 2, {first}, '{LIVE_TARGET}', 0, 'logs', '{membership}')", "42501")
    loader(db, f"write_mark('{LIVE_TARGET}', 1, 1, 2, 'successor', {first}, 0, 'logs', '{membership}')", "42501")
    mark(db, shard, first, 2, LIVE_TARGET, "successor", "logs", size_delta=-1, error="55000")
    mark(db, shard, first, 2, LIVE_TARGET, "successor", "logs", size_delta=1, error="55000")
    assert db.query("SELECT count(*) FROM loader_unit_marks WHERE shard_id = 1") == "0"
    mark(db, shard, first, 2, LIVE_TARGET, "successor", "logs")
    db.query(call, "bind_loader", error="55000")
    mark(db, shard, first, 2, LIVE_TARGET, "successor", "events")
    assert request_write(db, shard, 2, "successor") == "t"
    db.query(finish_sql(shard, 1, first, LIVE_TARGET, data), "bind_loader", error="55000")
    db.query(finish_sql(shard, 2, first, RESTORED_TARGET, data), "bind_loader", error="55000")
    assert snapshot(db, shard) == before

    for delta in [-1, 1]:
        incorrect = deepcopy(data)
        incorrect[str(a)]["counts"][1]["accepted"] += delta
        db.query(finish_sql(shard, 2, first, LIVE_TARGET, incorrect), "bind_loader", error="22023")
        incorrect = deepcopy(data)
        incorrect[str(a)]["records"][1][0] += delta
        db.query(finish_sql(shard, 2, first, LIVE_TARGET, incorrect), "bind_loader", error="22023")
    for invalid in data[str(a)]["records"][:-1], data[str(a)]["records"] + [[200, False]]:
        incorrect = deepcopy(data)
        incorrect[str(a)]["records"] = invalid
        db.query(finish_sql(shard, 2, first, LIVE_TARGET, incorrect), "bind_loader", error="22023")

    # The byte total still fits with this damaged position, but it is in the marked logs.
    # This check fails after the statement has written trailers and attempted the ledger insert.
    incomplete = deepcopy(data)
    incomplete[str(a)]["records"][0] = None
    db.query(finish_sql(shard, 2, first, LIVE_TARGET, incomplete), "bind_loader", error="22023")
    db.query(f"BEGIN; {call}; SELECT 1/0; COMMIT", "bind_loader", error="22012")
    assert snapshot(db, shard) == before
    print("PASS loader/dispatcher authority, exact marks, stale epoch, trailer and ledger counts, and atomic rollback",
          flush=True)

    first_result, retry_result = db.race(call, call)
    assert first_result == ["3|2"] and retry_result == "3|2"
    finished = snapshot(db, shard)
    assert db.query(finish_sql(shard, 2, first, LIVE_TARGET, None), "bind_loader") == "3|2"
    db.query(finish_sql(shard, 1, first, LIVE_TARGET, None), "bind_loader", error="55000")
    assert snapshot(db, shard) == finished
    assert db.query(f"SELECT project_id, record_count, billable_bytes, flush_ns FROM usage_ledger "
                    f"WHERE segment_id IN ({a}, {b}) ORDER BY project_id") == f"1|1|200|{a_flush}\n2|1|300|{a_flush}"
    assert db.query(f"SELECT segment_id, wire_billable_bytes, project_counts->0->>'unknown_key' "
                    f"FROM loader_segment_trailers WHERE segment_id IN ({a}, {b}) ORDER BY segment_id") == (
        f"{a}|1550|1\n{b}|800|0")
    assert db.query(f"SELECT settled_at >= first_finished_at FROM loader_units WHERE first_ordinal = {first}") == "t"
    assert db.query(f"SELECT ordinal, flush_ns, closed FROM loader_segments WHERE shard_id = 1 ORDER BY ordinal") == (
        f"{a}|{a_flush}|f\n{b}|{b_flush}|t")
    assert watermark(db, shard) == slow_floor
    loader(db, "retire_stream(1, 2, 'slow', 'boot', 0, 'terminal', 'test-evidence')")
    assert watermark(db, shard) == a_flush
    for sql in ("UPDATE usage_ledger SET billable_bytes = 200", "DELETE FROM usage_ledger",
                "TRUNCATE usage_ledger", "UPDATE loader_segment_trailers SET project_counts = '[]'"):
        db.query(sql, "bind_loader", error="42501")
    print("PASS concurrent retries, immutable loader ledger, exact trailer counts and safe watermark", flush=True)

    original_ledger = db.query("SELECT * FROM usage_ledger ORDER BY segment_id, project_id")
    original_trailers = db.query("SELECT * FROM loader_segment_trailers ORDER BY segment_id")
    original_timestamp = db.query(f"SELECT first_finished_at FROM loader_units WHERE first_ordinal = {first}")
    reset_for_restore(db, shard, first)
    replay = finish_sql(shard, 2, first, RESTORED_TARGET, None)
    db.query(call, "bind_loader", error="55000")
    db.query(replay, "bind_loader", error="55000")
    assert request_write(db, shard, 2, "successor") == "f"
    mark(db, shard, first, 2, RESTORED_TARGET, "successor", "logs")
    mark(db, shard, first, 2, RESTORED_TARGET, "successor", "events")
    assert db.query(replay, "bind_loader") == "3|2"
    assert db.query("SELECT * FROM usage_ledger ORDER BY segment_id, project_id") == original_ledger
    assert db.query("SELECT * FROM loader_segment_trailers ORDER BY segment_id") == original_trailers
    assert db.query(f"SELECT first_finished_at FROM loader_units WHERE first_ordinal = {first}") == original_timestamp
    assert watermark(db, shard) == a_flush

    # A first finish can legitimately have no ledger rows. Replay must still stay unbilled.
    flush = register(db, 2, "source") + DAY_NS
    first, (ordinal,) = prepare(db, 2, [segment("source", 1, flush, 1)],
        [(0, 0, 1, "zero-charge", 1)], [(0, 0, 0, flush, "hidden", None)], [0] * 5)
    assert request_write(db, 2, 1, "first") == "f"
    mark(db, 2, first, 1, LIVE_TARGET, "first", "logs")
    data = {str(ordinal): evidence([[200, True]], [counters(1, 1)])}
    assert db.query(finish_sql(2, 1, first, LIVE_TARGET, data), "bind_loader") == "1|0"
    reset_for_restore(db, 2, first)
    assert request_write(db, 2, 1, "first") == "f"
    mark(db, 2, first, 1, RESTORED_TARGET, "first", "logs")
    data[str(ordinal)]["records"][0][1] = False
    assert db.query(finish_sql(2, 1, first, RESTORED_TARGET, data), "bind_loader") == "1|0"
    assert db.query(f"SELECT count(*) FROM usage_ledger WHERE segment_id = {ordinal}") == "0"
    print("PASS restored target requires fresh marks and retains original charges, including zero charge", flush=True)


def test_mesh(db):
    env = {**os.environ, "BIND_TEST_GATEWAY_URL": db.url("bind_gateway", "bind_test"),
           "BIND_TEST_LOADER_URL": db.url("bind_loader", "bind_test"),
           "BIND_TEST_DISPATCHER_URL": db.url("bind_load_dispatcher", "bind_test"),
           "BIND_TEST_WRITE_TARGET": LIVE_TARGET}
    subprocess.run([os.environ.get("MESHC_BIN", "meshc"), "test", HERE / "mesh"],
                   env=env, check=True, timeout=120)
    assert db.query("""
        SELECT gateway_id, project_id, record_count, billable_bytes FROM usage_ledger
        JOIN loader_segments ON ordinal = segment_id WHERE shard_id = 20 ORDER BY gateway_id, project_id
    """) == "a|1|1|317\nb|2|1|200"
    assert db.query("""
        SELECT log_rows, event_rows, drop_counts::text FROM loader_units WHERE shard_id = 20
    """) == "3|1|[1, 0, 1, 0, 1]"


def migration_cycle(db):
    for direction in ("down", "up"):
        subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f",
                        MIGRATIONS / f"{MIGRATION}.{direction}.sql"], check=True, timeout=15)
    assert db.query("SELECT count(*) FROM usage_ledger") == "0"
    assert db.query("SELECT count(*) FROM loader_units WHERE settled_at IS NOT NULL") == "3"
    print("PASS paired migration rollback and reapply in the disposable database", flush=True)


def main():
    with tempfile.TemporaryDirectory(prefix="bind-load-finish-") as work, PG_FIXTURE(work) as db:
        print(db.run("postgres", "--version").strip(), flush=True)
        db.query("""
            CREATE ROLE bind_migrator LOGIN;
            CREATE ROLE bind_gateway LOGIN;
            CREATE ROLE bind_loader LOGIN;
            CREATE ROLE bind_load_dispatcher LOGIN;
        """, database="postgres")
        db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
        migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
        os.environ["PATH"] = os.pathsep.join([str(db.bin), os.environ.get("PATH", "")])
        pairs = [pair for pair in migrate["postgres_pairs"]() if pair[0].filename <= f"{MIGRATION}.up.sql"]
        for _ in range(2):
            migrate["migrate_postgres"](db.url("bind_migrator", "bind_test"), pairs)
        db.query(f"""
            INSERT INTO organizations (slug, name) VALUES ('finish', 'Finish');
            INSERT INTO projects (org_id, slug, name)
                SELECT id, item.slug, item.slug FROM organizations
                CROSS JOIN (VALUES ('first'), ('second')) AS item(slug) ORDER BY item.slug;
            SELECT setval('loader_segment_ordinal', 549755813888);
            INSERT INTO loader_shards (shard_id) VALUES (1), (2), (20);
            INSERT INTO loader_write_targets
                (incarnation, endpoint, server_uuid, database_name, replica_name, logs_path, events_path,
                 reader_user, writer_user, qualification, frozen)
            SELECT id, endpoint, id, 'default', 'fixture', '/fixture/logs', '/fixture/events',
                'reader', 'writer', 'disposable PostgreSQL fixture', false
            FROM (VALUES ('{LIVE_TARGET}'::uuid, 'http://127.0.0.1:8123'),
                         ('{RESTORED_TARGET}'::uuid, 'http://127.0.0.1:8124')) AS targets(id, endpoint);
            INSERT INTO loader_write_shards SELECT shard_id, '{LIVE_TARGET}'::uuid FROM loader_shards;
        """)
        assert db.query("""
            SELECT current_user <> tableowner AND NOT rolsuper AND NOT rolbypassrls
            FROM pg_tables JOIN pg_roles ON rolname = current_user
            WHERE schemaname = 'public' AND tablename = 'usage_ledger'
        """, "bind_loader") == "t"
        test_finish(db)
        test_mesh(db)
        ledger = db.query("SELECT * FROM usage_ledger ORDER BY segment_id, project_id")
        db.query("DELETE FROM projects WHERE id = 2")
        assert db.query("SELECT * FROM usage_ledger ORDER BY segment_id, project_id") == ledger
        print("PASS project deletion preserves historical ledger rows", flush=True)
        migration_cycle(db)


if __name__ == "__main__":
    main()
