#!/usr/bin/env python3
"""Prove the fill metadata, killed-client drain, and cutover on disposable databases."""

from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import time
import uuid


ROOT = Path(__file__).resolve().parents[4]
STORAGE = ROOT / "evals/storage"
QUERY_FIXTURE = ROOT / "lib/query/fixtures/event_visibility"
VISIBILITY = runpy.run_path(str(QUERY_FIXTURE / "verify.py"))
PG = VISIBILITY["PG"]
CHClient = VISIBILITY["CHClient"]
MIGRATION = "20261127001036_event_fill_chunks"
READER = "fixture_dash"
WRITER = "fixture_backfill"
SEEDER = "fixture_seed"
SCOPE = {"SQL_bind_project": 1}
FRONTIER = PG["MAX_SEQ"]
FIRST, SECOND, THIRD = (FRONTIER - offset for offset in (3, 2, 1))


@contextmanager
def clickhouse(runner):
    name = f"bind-event-fill-{uuid.uuid4().hex[:10]}"
    compose = ["docker", "compose", "-p", name, "-f", STORAGE / "docker-compose.yml"]
    try:
        subprocess.run([*compose, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "70"],
                       check=True, timeout=90)
        port = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
        endpoint = f"http://{port}"
        migrations = runner["read_migrations"]("clickhouse", runner["CLICKHOUSE_FILENAME"])
        runner["migrate_clickhouse"](runner["ClickHouse"](endpoint, "bind", "default", ""), migrations)
        ch = CHClient(endpoint, user="default", password="")
        ch.execute(f"CREATE USER {READER} IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
        ch.execute(f"CREATE USER {WRITER} IDENTIFIED WITH no_password DEFAULT ROLE bind_backfill_role")
        ch.execute(f"CREATE USER {SEEDER} IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
        yield ch
    finally:
        subprocess.run([*compose, "down", "--volumes"], check=True, timeout=30)


def call(db, function, *args, error=None, org=None):
    return db.query(PG["scoped"](f"SELECT public.{function}({', '.join(map(str, args))})", org=org),
                    PG["WORKER"], error=error)


def within(day, ts="ts"):
    return f"{ts} >= toDateTime('{day}', 'UTC') AND {ts} < toDateTime('{day}', 'UTC') + INTERVAL 1 DAY"


def snapshot_source(ch, work, day):
    source = ch.query_json(
        "SELECT toString(rec_seq) AS rec_seq, toString(ts, 'UTC') AS ts, env, body "
        "FROM bind.logs AS log WHERE project_id = 1 AND template_id = 1 AND src != 2 "
        f"AND log.rec_seq < {FRONTIER} AND {within(day, 'log.ts')} ORDER BY log.rec_seq",
        user=WRITER, params=SCOPE,
    )["data"]
    data = json.dumps(source, sort_keys=True).encode()
    digest = hashlib.sha256(data).hexdigest()
    artifact = work / digest
    artifact.write_bytes(data)
    return dict(day=str(day), source_ref=artifact.as_uri(), source_sha256=digest), source


def restore_source(work, chunk):
    artifact = work / chunk["source_sha256"]
    assert artifact.as_uri() == chunk["source_ref"]
    data = artifact.read_bytes()
    assert hashlib.sha256(data).hexdigest() == chunk["source_sha256"]
    return json.loads(data)


def event(seq, ts, env, *, generation=0, version=1, project=1, slot="original"):
    return dict(project_id=project, event_id=1, template_id=1, rec_seq=str(seq),
                ts=ts[:23], ingest_ts=ts[:23], env=env, gen=generation,
                parser_version=version, s01=slot, retention_days=396)


def insert(table, rows):
    return f"INSERT INTO bind.{table} FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows))


def replacement(generation, source):
    return event(source["rec_seq"], source["ts"], "new", generation=generation,
                 version=3, slot=source["body"].removeprefix("paid "))


def observed(ch, generation, day=None):
    query = (
        "SELECT project_id, toString(event_id) AS event_id, toString(template_id) AS template_id, "
        "parser_version, gen, edge, toString(rec_seq) AS rec_seq, env, "
        "concat(toString(toStartOfMinute(ts), 'UTC'), '+00') AS minute "
        f"FROM bind.events WHERE project_id = 1 AND gen = {generation}"
    )
    if day is not None:
        query += " AND " + within(day)
    return ch.query_json(query + " ORDER BY toUInt64(rec_seq), ts", user=WRITER, params=SCOPE)["data"]


def publish(db, generation, rows, error=None):
    return call(db, "event_publish_generation", 1, generation, PG["payload"](rows), error=error)


def visible(binary, db, ch, at, *, pending, published, old, new, live):
    lines = VISIBILITY["read_result"](VISIBILITY["run_reader"](
        binary, db, ch, int(at.timestamp()) * 1000, event=1,
        FIXTURE_LABELS="old,new,live", FIXTURE_BUCKETS="no",
    ))
    assert lines == [
        f"pending={pending}", f"published={published}", f"total={old + new + live}",
        f"label|old|{old}", f"label|new|{new}", f"label|live|{live}",
    ], lines


def until(predicate, reason, seconds=20):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.05)
    raise AssertionError(reason)


def write_then_hold(ch, head, tail, query_id):
    # This subprocess owns the two HTTP requests and never has a chance to mark the day.
    delayed = (
        f"INSERT INTO bind.events ({', '.join(tail)}) SELECT "
        + ", ".join(json.dumps(value) if isinstance(value, int) else PG["sql_text"](value)
                    for value in tail.values())
        + " FROM numbers(1) WHERE sleep(12) = 0 "
        "SETTINGS function_sleep_max_microseconds_per_block = 15000000"
    )
    client = """
import sys
from ch_http import CHClient

endpoint, writer, head, tail, query_id = sys.argv[1:]
ch = CHClient(endpoint, user=writer, password="")
settings = {"SQL_bind_project": 1, "async_insert": 0, "insert_deduplicate": 0,
            "wait_end_of_query": 1, "log_queries": 1, "log_queries_probability": 1}
ch.execute(head, params={**settings, "query_id": query_id + ":head"})
ch.execute(tail, params={**settings, "query_id": query_id})
"""
    return subprocess.Popen(
        [sys.executable, "-B", "-c", client, ch.url, WRITER, insert("events", [head]), delayed, query_id],
        env={**os.environ, "PYTHONPATH": str(STORAGE)},
    )


def verify(db, ch, binary, work):
    seed = CHClient(ch.url, user=SEEDER, password="")
    current = datetime.now(timezone.utc).replace(hour=0, minute=1, second=0, microsecond=0)
    earlier = current - timedelta(days=1)
    days = earlier.date(), current.date()
    t0, t1 = (t.strftime("%Y-%m-%d %H:%M:%S") for t in (earlier, current))
    initial = [(FIRST, t0, "paid one"), (SECOND, t0, "paid two"), (THIRD, t1, "paid three")]
    seed.execute(insert("logs", [
        dict(project_id=1, template_id=1, rec_seq=str(seq), ts=ts, env="old", body=body, retention_days=30)
        for seq, ts, body in initial
    ]), params={"async_insert": 0})
    seed.execute(insert("events", [event(seq, ts, "old") for seq, ts, _ in initial]),
                 params={"async_insert": 0})
    originals = observed(ch, 0)
    chunks, members = [], []
    for day in days:
        chunk, source = snapshot_source(ch, work, day)
        chunks.append(chunk)
        members.extend(PG["member"](
            row["rec_seq"], "new", row["ts"][:19] + "+00", (0, 1, "old", row["ts"][:19] + "+00"),
        ) for row in source)

    request = PG["sql_text"](str(uuid.uuid4()))

    def open_fill(manifest=chunks, outputs=members, frontier=FRONTIER, **kwargs):
        return call(db, "event_open_fill", 1, "'tpl_A'", 3, 2, request, frontier,
                    PG["payload"](manifest), PG["payload"](outputs), **kwargs)

    open_fill(chunks[1:], error="22023")
    open_fill(frontier=THIRD, error="22023")
    open_fill(org=2, error="42501")
    generation = int(open_fill())
    assert int(open_fill(chunks[::-1], members[::-1])) == generation
    open_fill([dict(chunks[0], source_sha256="0" * 64), chunks[1]], error="22023")
    open_fill(frontier=FRONTIER - 1, error="22023")
    assert db.query(PG["scoped"]("SELECT count(*) FROM event_fill_chunks", project=2), PG["WORKER"]) == "0"

    target = ch.execute("SELECT toString(serverUUID())")
    first, retry, neighbor = (PG["sql_text"](str(uuid.uuid4())) for _ in range(3))
    d0, d1 = (PG["sql_text"](str(day)) for day in days)

    def begin(day, attempt, error=None):
        return call(db, "event_begin_fill_chunk", 1, generation, day, attempt,
                    PG["sql_text"](target), error=error)

    def complete(day, attempt, evidence, error=None):
        return call(db, "event_complete_fill_chunk", 1, generation, day, attempt,
                    PG["payload"](evidence), error=error)

    def states():
        return db.query(PG["scoped"](
            f"SELECT day, state FROM event_fill_attempts WHERE generation = {generation} ORDER BY day, state"
        ), PG["WORKER"]).splitlines()

    def dirty():
        return db.query(PG["scoped"]("SELECT count(*) FROM rollup_dirty"), PG["API"])

    # Simulate expiration after the source is pinned. A late record comes in
    # at the old timestamp after the exclusive frontier was fixed.
    seed.execute(f"DELETE FROM bind.logs WHERE project_id = 1 AND {within(days[0])} "
                 "SETTINGS lightweight_deletes_sync = 2")
    assert seed.execute(f"SELECT count(*) FROM bind.logs WHERE {within(days[0])}") == "0"
    seed.execute(insert("events", [event(FRONTIER, t0, "live", version=3),
                                   event(FIRST, t0, "other", project=2)]), params={"async_insert": 0})
    old_rows = observed(ch, 0)
    assert len(originals) + 1 == len(old_rows)
    visible(binary, db, ch, earlier, pending=generation, published=0, old=2, new=0, live=1)

    put_settings = {**SCOPE, "async_insert": 0, "insert_deduplicate": 0, "wait_end_of_query": 1}
    source = restore_source(work, chunks[1])
    assert begin(d1, neighbor) == "t"
    ch.execute(insert("events", [replacement(generation, row) for row in source]),
               user=WRITER, params=put_settings)
    neighbor_before = observed(ch, generation, days[1])
    assert complete(d1, neighbor, neighbor_before) == "t"
    assert begin(d1, retry) == "f"

    source = restore_source(work, chunks[0])
    assert begin(d0, first) == "t"
    assert begin(d0, first) == "f"
    query_id = first.strip("'") + ":tail"
    process_sql = f"SELECT count(*) FROM system.processes WHERE query_id = '{query_id}'"
    with write_then_hold(ch, *(replacement(generation, row) for row in source), query_id) as process:
        try:
            until(lambda: ch.execute(process_sql) == "1", "tail insert was never admitted", seconds=8)
            process.kill()
            assert process.wait(timeout=5) == -9
            assert ch.execute(process_sql) == "1", "the admitted insert did not outlive its client"
            assert len(observed(ch, generation, days[0])) == 1
            assert states() == [f"{days[0]}|open", f"{days[1]}|complete"]
            begin(d0, retry, error="55000")
            call(db, "event_reset_fill_chunks", 1, generation, error="55000")
            visible(binary, db, ch, earlier, pending=generation, published=0, old=2, new=0, live=1)
            print("PASS killed client left a physical partial day, an open attempt, and old visible rows only",
                  flush=True)
        finally:
            if process.poll() is None:
                process.kill()

    until(lambda: ch.execute(process_sql) == "0", "orphan insert still active")
    ch.execute("SYSTEM FLUSH LOGS")
    terminal = ch.execute("SELECT count() FROM system.query_log "
                          f"WHERE query_id = '{query_id}' AND type = 'QueryFinish' AND exception_code = 0")
    assert terminal == "1", "missing positive terminal evidence for the orphan insert"
    before_reset = observed(ch, generation)
    assert {row["rec_seq"] for row in before_reset} == {str(FIRST), str(SECOND), str(THIRD)}
    publish(db, generation, before_reset, error="55000")
    assert dirty() == "0"
    assert call(db, "event_drain_fill_chunk", 1, generation, d0, first,
                PG["sql_text"](f"QueryFinish {query_id} on {target}")) == "t"
    assert begin(d0, first) == "f"
    assert begin(d0, retry) == "t"
    complete(d0, first, observed(ch, generation, days[0]), error="55000")

    ch.execute(f"DELETE FROM bind.events WHERE project_id = 1 AND gen = {generation} AND {within(days[0])} "
               "SETTINGS lightweight_deletes_sync = 2", user=WRITER, params=SCOPE)
    assert observed(ch, generation, days[0]) == []
    assert observed(ch, generation, days[1]) == neighbor_before
    assert observed(ch, 0) == old_rows
    assert seed.execute("SELECT count(*) FROM bind.events WHERE project_id = 2") == "1"
    pinned = db.query(PG["scoped"](f"""
        SELECT row_to_json(chunk) FROM event_fill_chunks AS chunk
        WHERE generation = {generation} AND day = {d0}
    """), PG["WORKER"])
    source = restore_source(work, json.loads(pinned))
    ch.execute(insert("events", [replacement(generation, row) for row in source]),
               user=WRITER, params=put_settings)
    repaired = observed(ch, generation, days[0])
    complete(d0, retry, [repaired[0], repaired[0]], error="22023")
    assert complete(d0, retry, repaired) == "t"
    assert complete(d0, retry, repaired) == "f"
    assert observed(ch, generation) == before_reset
    assert seed.execute(f"SELECT arraySort(groupArray(s01)) FROM bind.events WHERE gen = {generation}") == (
        "['one','three','two']"
    )
    print("PASS retry waited for the orphan commit, then rewrote only its hidden day from pinned bytes",
          flush=True)

    reset = PG["scoped"](f"""
        SELECT public.event_reset_fill_chunks(1, {generation});
        SELECT count(*) FROM event_fill_attempts WHERE generation = {generation} AND state = 'reset'
    """)
    assert db.query(f"BEGIN; {reset}; ROLLBACK", PG["WORKER"]) == "2"

    # The final scan covers the whole generation, including an unplanned day.
    rogue_ts = (current + timedelta(days=1)).strftime("%Y-%m-%d %H:%M:%S")
    seed.execute(insert("events", [event(FIRST, rogue_ts, "rogue", generation=generation, version=3)]),
                 params={"async_insert": 0})
    publish(db, generation, observed(ch, generation), error="22023")
    assert dirty() == "0"
    seed.execute(f"DELETE FROM bind.events WHERE project_id=1 AND gen={generation} AND env='rogue' "
                 "SETTINGS lightweight_deletes_sync = 2")
    assert publish(db, generation, observed(ch, generation)) == "t"
    assert dirty() == "4"
    assert publish(db, generation, observed(ch, generation)) == "f"
    visible(binary, db, ch, earlier, pending="", published=3, old=0, new=2, live=1)
    visible(binary, db, ch, current, pending="", published=3, old=0, new=1, live=0)
    call(db, "event_reset_fill_chunks", 1, generation, error="55000")
    print("PASS publish rejected an out-of-day row, then switched exact membership and dirtied four buckets",
          flush=True)


def verify_down(db, runner, pairs):
    down = (PG["MIGRATIONS"] / f"{MIGRATION}.down.sql").read_text()
    db.query(f"BEGIN; {down} DELETE FROM bind_schema_migrations WHERE filename = '{MIGRATION}.up.sql'; COMMIT",
             "bind_migrator")
    assert db.query("SELECT to_regclass('public.event_fill_chunks') IS NULL") == "t"
    assert db.query(PG["scoped"]("SELECT count(*) FROM event_published_members"), PG["API"]) == "3"
    runner["migrate_postgres"](db.url("bind_migrator", "bind_test"), pairs)
    assert db.query(PG["scoped"]("SELECT count(*) FROM event_fill_chunks"), PG["WORKER"]) == "0"
    print("PASS paired down and reapply preserved existing event visibility", flush=True)


def main():
    meshc = os.environ.get("MESHC") or str(ROOT / ".build/toolchain/bin/meshc")
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    with tempfile.TemporaryDirectory(prefix="bind-event-fill-") as temp:
        work = Path(temp)
        binary = work / "reader"
        subprocess.run([meshc, "build", QUERY_FIXTURE / "mesh", "-o", binary], check=True, timeout=120)
        with PG["PinnedPostgres"]() as db, clickhouse(runner) as ch:
            postgres_version = db.query("SHOW server_version", database="postgres")
            clickhouse_version = ch.execute("SELECT version()")
            assert db.query("SHOW server_version_num", database="postgres") == "180007"
            assert clickhouse_version == "26.3.72.6"
            assert ch.execute("SELECT engine FROM system.tables WHERE database='bind' AND name='events'") == (
                "ReplicatedMergeTree"
            )
            print(f"PostgreSQL {postgres_version}, ClickHouse {clickhouse_version}", flush=True)
            runner, pairs = PG["bootstrap"](db, through=MIGRATION)
            verify(db, ch, binary, work)
            verify_down(db, runner, pairs)


if __name__ == "__main__":
    main()
