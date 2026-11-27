#!/usr/bin/env python3
"""Verify the rollup worker on the pinned PostgreSQL and ClickHouse fixture images."""

from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import threading
import time
import uuid
from urllib.parse import parse_qs, urlsplit

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
QUERY = runpy.run_path(str(ROOT / "lib/query/fixtures/event_visibility/verify.py"))
PG = QUERY["PG"]
WORKER = QUERY["WORKER"]
EVENT = QUERY["EVENT"]
SEQ = QUERY["SEQ"]
OLD = "prod'\\\n🧪"
NEW = "corrected"
EMPTY = "deleted"
MIGRATION = ROOT / "db/migrations/postgres/20261127000438_event_rollup_worker.down.sql"


class WriteWitness:
    """Forward each request once and control delivery of the insert response."""

    def __init__(self, ch):
        self.ch = ch
        self.calls = []
        self.mode = "pass"
        self.arrived = threading.Event()
        self.release = threading.Event()

    @contextmanager
    def serve(self):
        witness = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                params = {key: values[0] for key, values in
                          parse_qs(urlsplit(self.path).query, keep_blank_values=True).items()}
                query_id = params.get("query_id", "")
                text = self.rfile.read(int(self.headers["Content-Length"])).decode()
                witness.calls.append(query_id.rsplit("-", 1)[-1] if query_id else "read")
                status, body, headers = witness.ch.raw(
                    text, params=params, user=self.headers["X-ClickHouse-User"],
                    password=self.headers.get("X-ClickHouse-Key"),
                )
                if status != 200:
                    print(f"ClickHouse fixture response {status}: {body}", flush=True)
                if status == 200 and query_id.endswith("-insert") and witness.mode in ("hold", "drop"):
                    witness.arrived.set()
                    if witness.mode == "drop":
                        self.close_connection = True
                        return
                    if not witness.release.wait(8):
                        raise TimeoutError("fixture did not release the ClickHouse response")
                data = body.encode()
                self.send_response(status)
                for name, value in headers.items():
                    if name.lower().startswith("x-clickhouse-"):
                        self.send_header(name, value)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, *_):
                pass

        with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
            thread = threading.Thread(target=server.serve_forever)
            thread.start()
            try:
                yield f"http://127.0.0.1:{server.server_port}"
            finally:
                self.release.set()
                server.shutdown()
                thread.join(timeout=5)


@contextmanager
def worker(binary, db, endpoint, minute, mode, **overrides):
    env = {
        **os.environ,
        "FIXTURE_WORKER_DATABASE": db.url(WORKER, "bind_test"),
        "FIXTURE_CLICKHOUSE": endpoint,
        "FIXTURE_MINUTE": str(minute),
        "FIXTURE_MODE": mode,
        "FIXTURE_ENV": OLD,
        **overrides,
    }
    with subprocess.Popen([binary], env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        try:
            yield process
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate()


def result(process, error=None):
    stdout, stderr = process.communicate(timeout=30)
    if error:
        assert process.returncode != 0 and error in stderr, (stdout, stderr)
    else:
        assert process.returncode == 0, (stdout, stderr)
    return stdout.splitlines()


def dirty(db, env):
    return db.query(f"SELECT revision FROM rollup_dirty WHERE project_id = 1 AND env = {PG['sql_text'](env)}")


def mark_dirty(db, env, minute):
    return db.query(f"""
        INSERT INTO rollup_dirty(project_id, event_id, env, minute)
        VALUES (1, {EVENT}, {PG['sql_text'](env)}, '{QUERY['utc'](minute)}')
        ON CONFLICT (project_id, event_id, env, minute) DO UPDATE SET revision = EXCLUDED.revision
        RETURNING revision
    """)


def deletion_request(number, kind, records=(), *, project=1, **selector):
    request = f"a0000000-0000-0000-0000-{number:012d}"
    payload = PG["sql_text"](json.dumps(dict(kind=kind, **selector)))
    sequences = ",".join(map(str, records))
    return PG["scoped"](f"SELECT public.deletion_append_request({project}, '{request}', "
                        f"{payload}::jsonb, ARRAY[{sequences}]::public.event_rec_seq[])", project=project)


def verified_epoch(db, env, minute, *, project=1, scope=1):
    sql = (f"SELECT public.event_rollup_verified_epoch({project}, {EVENT}, {PG['sql_text'](env)}, "
           f"'{QUERY['utc'](minute)}')")
    return db.query(PG["scoped"](sql, project=scope), role="bind_api")


def buckets(ch, minute, generation=None, *, rollup=False, exclude=None, project=1):
    if rollup:
        sql = f"""
            SELECT toString(event_id) AS event_id, env, toUnixTimestamp(minute) AS minute_s,
                   sum(event_count) AS events, uniqHLL12Merge(actors_hll) AS actors
            FROM bind.event_counts_1m
            WHERE project_id = {project} AND minute >= toDateTime({minute // 1000}, 'UTC')
            GROUP BY event_id, env, minute
        """
    else:
        visibility = f"(gen = 0 AND rec_seq != {SEQ} OR gen = {generation} AND rec_seq = {SEQ})" if generation else "gen = 0"
        deletion = f"AND rec_seq != {exclude}" if exclude else ""
        sql = f"""
            SELECT toString(event_id) AS event_id, env, toUnixTimestamp(toStartOfMinute(ts)) AS minute_s,
                   count() AS events, uniqHLL12(actor) AS actors
            FROM bind.events WHERE project_id = {project} AND {visibility} {deletion}
                AND ts >= fromUnixTimestamp64Milli({minute}, 'UTC')
            GROUP BY event_id, env, minute_s
        """
    rows = ch.query_json(sql)["data"]
    return {(row["event_id"], row["env"], row["minute_s"]):
            (int(row["events"]), int(row["actors"])) for row in rows}


def await_blocked_statement(db, process, function):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        assert process.poll() is None, f"worker returned before {function} blocked"
        if db.query(
            "SELECT EXISTS (SELECT FROM pg_stat_activity WHERE usename = 'bind_worker' "
            f"AND query LIKE '%public.{function}%' "
            "AND cardinality(pg_blocking_pids(pid)) > 0)"
        ) == "t":
            return
        time.sleep(0.02)
    raise AssertionError(f"{function} did not block")


def fixture(binary, db, ch):
    PG["bootstrap"](db)
    print(f"PostgreSQL {db.query('SHOW server_version')}, ClickHouse {ch.execute('SELECT version()')}", flush=True)
    ch.execute("CREATE USER fixture_worker IDENTIFIED WITH no_password DEFAULT ROLE bind_backfill_role")
    ch.execute("CREATE USER fixture_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    seed = QUERY["CHClient"](ch.url, user="fixture_seed", password="")
    minute = int(ch.execute("SELECT toUnixTimestamp(toStartOfMinute(now())) - 600")) * 1000
    db.query(f"""
        ALTER TABLE registry_event_types ALTER COLUMN storage_id RESTART WITH {EVENT};
        UPDATE registry_event_types SET storage_id = DEFAULT WHERE project_id = 1;
        ALTER SEQUENCE public.rollup_dirty_revision RESTART WITH 9007199254740993;
        INSERT INTO loader_shards (shard_id, watermark_ns) VALUES (7, {(minute + 240000) * 1000000 - 1});
    """)
    db.query("SELECT lease_epoch FROM loader_shards", role=WORKER, error="42501")
    row = QUERY["row"]
    QUERY["insert"](seed, minute, [
        dict(row(OLD, template=1), actor="a"),
        dict(row(OLD, template=1, version=2, seq=SEQ - 1, offset=59000), actor="b"),
        dict(row(OLD, template=2, seq=SEQ - 2), actor="b"),
        dict(row(OLD, template=1, seq=SEQ - 3, edge=1), actor="c"),
        dict(row(EMPTY, template=1, seq=SEQ - 4), actor="d"),
        dict(row(OLD, template=1, project=2), actor="foreign"),
        dict(row(OLD, template=1, offset=-1000), actor="before"),
        dict(row(OLD, template=1, offset=60000, generation=4294967295), actor="orphan"),
    ])
    seed.execute(
        "INSERT INTO bind.event_counts_1m SELECT toUInt32(2), "
        f"toUInt64({EVENT}), {PG['sql_text']('tenant-control')}, toDateTime({minute // 1000}, 'UTC'), "
        "toUInt64(99), uniqHLL12State('foreign')"
    )
    foreign = buckets(seed, minute, rollup=True, project=2)
    generation = QUERY["opened"](db, 1, [
        PG["member"](SEQ, NEW, QUERY["utc"](minute + 60000),
                     (0, 1, OLD, QUERY["utc"](minute))),
    ])
    QUERY["insert"](seed, minute, [dict(row(NEW, template=1, version=3, generation=generation,
                                               offset=60000), actor="a")])
    publish = PG["publish_sql"](generation, QUERY["observed"](seed, 1, generation))
    witness = WriteWitness(ch)
    with witness.serve() as endpoint:
        def run(mode, error=None, destination=endpoint, **overrides):
            with worker(binary, db, destination, minute, mode, **overrides) as process:
                return result(process, error)

        assert run("stage", error="waiting for the watermark") == []
        assert witness.calls == []
        db.query("UPDATE loader_shards SET watermark_ns = watermark_ns + 1 WHERE shard_id = 7")
        assert run("stage", error="matching project and organization scopes",
                   FIXTURE_ORG="00000000-0000-0000-0000-000000000002") == []
        pending = deletion_request(1, "actor", project=2, value_digest="a" * 64)
        assert db.query(pending, role=WORKER) == "1"
        second_project = {"FIXTURE_PROJECT": "2", "FIXTURE_ORG": "00000000-0000-0000-0000-000000000002"}
        assert run("stage", error="deletion resolution is pending", **second_project) == []
        assert run("drain", error="deletion resolution is pending", **second_project) == []
        assert witness.calls == []
        assert db.query("SELECT count(*) FROM rollup_dirty") == "0"
        db.query(f"""
            INSERT INTO rollup_dirty(project_id, event_id, env, minute)
            SELECT 1, {EVENT}, 'backlog-' || n, '{QUERY['utc'](minute)}'
            FROM generate_series(1, 1023) AS backlog(n)
        """)
        assert run("stage", error="drain dirty rollups before staging") == []
        assert not dirty(db, OLD) and not dirty(db, EMPTY)
        db.query("DELETE FROM rollup_dirty WHERE project_id = 1 AND env LIKE 'backlog-%'")
        assert run("stage") == ["staged 2"]
        revision = dirty(db, OLD)
        assert int(revision) > 2**53
        assert run("stage") == ["staged 0"]
        assert dirty(db, OLD) == revision
        assert witness.calls == ["read", "read", "read"]
        outcomes = run("drain", destination=ch.url)
        assert outcomes == ["refreshed", "refreshed"], outcomes
        initial = buckets(seed, minute, rollup=True)
        assert initial == buckets(seed, minute) and len(initial) == 2, initial
        assert initial[(str(EVENT), OLD, minute // 1000)] == (4, 3)
        assert verified_epoch(db, OLD, minute) == "0" and verified_epoch(db, EMPTY, minute) == "0"
        assert verified_epoch(db, OLD, minute, scope=2) == ""
        db.query("SELECT * FROM public.event_rollup_verified_epochs", role=WORKER, error="42501")
        print("Initial fill matches visible counts and merged HLL states at the exact watermark boundary", flush=True)

        revision = mark_dirty(db, OLD, minute)
        witness.calls.clear()
        with subprocess.Popen(db.psql("bind_test_admin", "bind_test"), text=True,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as publisher:
            publisher.stdin.write(f"BEGIN; SET LOCAL ROLE {WORKER};\n{PG['scoped'](publish)};\n\\echo published\n")
            publisher.stdin.flush()
            try:
                assert publisher.stdout.readline().strip() == "t"
                assert publisher.stdout.readline().strip() == "published"
                with worker(binary, db, endpoint, minute, "one") as process:
                    await_blocked_statement(db, process, "event_claim_rollup_refresh")
                    publisher.stdin.write("COMMIT;\n\\q\n")
                    publisher.stdin.flush()
                    publisher.communicate(timeout=5)
                    assert publisher.returncode == 0
                    assert result(process) == ["stale"]
            finally:
                if publisher.poll() is None:
                    publisher.kill()
                    publisher.communicate()
        assert dirty(db, OLD) != revision
        assert witness.calls == []
        assert buckets(seed, minute, rollup=True) == initial
        print("A competing publication changed the exact revision while the claim waited. The worker sent no writes",
              flush=True)

        assert run("one", FIXTURE_ENV=NEW) == ["waiting"]
        assert witness.calls == []
        db.query("UPDATE loader_shards SET watermark_ns = watermark_ns + 60000000000 WHERE shard_id = 7")
        revision = dirty(db, OLD)
        witness.mode = "hold"
        first_delete = deletion_request(1, "record_ids", [SEQ - 4])
        with worker(binary, db, endpoint, minute, "one") as process:
            assert witness.arrived.wait(10), process.poll()
            assert dirty(db, OLD) == revision
            assert witness.calls == ["delete", "insert"]
            db.query(f"""
                BEGIN; SET LOCAL lock_timeout = '150ms';
                UPDATE rollup_dirty SET revision = revision
                WHERE project_id = 1 AND env = {PG['sql_text'](OLD)};
                COMMIT
            """, error="55P03")
            db.query(f"BEGIN; SET LOCAL lock_timeout = '150ms'; {first_delete}; COMMIT",
                     role=WORKER, error="55P03")
            witness.release.set()
            assert result(process) == ["refreshed"]
        witness.mode = "pass"
        assert not dirty(db, OLD)
        assert verified_epoch(db, EMPTY, minute) == "0"
        assert db.query(first_delete, role=WORKER) == "1"
        assert verified_epoch(db, OLD, minute) == "" and verified_epoch(db, EMPTY, minute) == ""
        assert (str(EVENT), EMPTY, minute // 1000) in buckets(seed, minute, rollup=True)
        assert run("stage") == ["staged 2"]
        assert run("drain") == ["refreshed", "refreshed", "refreshed"]
        corrected = buckets(seed, minute, rollup=True)
        assert corrected == buckets(seed, minute, generation, exclude=SEQ - 4), corrected
        assert corrected == {(str(EVENT), OLD, minute // 1000): (3, 2),
                             (str(EVENT), NEW, minute // 1000 + 60): (1, 1)}, corrected
        assert foreign == buckets(seed, minute, rollup=True, project=2)
        assert db.query("SELECT count(*) FROM rollup_dirty") == "0"
        assert db.query("SELECT count(*) FROM event_rollup_write_attempts") == "0"
        assert verified_epoch(db, OLD, minute) == "1" and verified_epoch(db, EMPTY, minute) == "1"
        print("The journal commit invalidated existing certificates. A rebuild certified the new epoch, "
              "including the bucket emptied by deletion", flush=True)

        revision = mark_dirty(db, OLD, minute)
        assert verified_epoch(db, OLD, minute) == ""
        witness.calls.clear()
        with subprocess.Popen(db.psql("bind_test_admin", "bind_test"), text=True,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as blocker:
            blocker.stdin.write(f"""BEGIN;
                INSERT INTO event_rollup_write_attempts(project_id, event_id, env, minute, endpoint)
                VALUES (1, {EVENT}, {PG['sql_text'](OLD)}, '{QUERY['utc'](minute)}', 'fixture');
                \\echo reserved
            """)
            blocker.stdin.flush()
            try:
                assert blocker.stdout.readline().strip() == "reserved"
                with worker(binary, db, endpoint, minute, "one") as process:
                    await_blocked_statement(db, process, "event_reserve_rollup_write")
                    assert db.query(deletion_request(2, "record_ids", [SEQ - 10]), role=WORKER) == "2"
                    blocker.stdin.write("ROLLBACK;\n\\q\n")
                    blocker.stdin.flush()
                    assert blocker.wait(timeout=5) == 0
                    assert result(process) == ["stale deletion"]
            finally:
                if blocker.poll() is None:
                    blocker.kill()
                    blocker.communicate()
        assert witness.calls == [] and dirty(db, OLD) == revision
        assert db.query("SELECT count(*) FROM event_rollup_write_attempts") == "0"
        print("A stale deletion snapshot sent no writes and released its reservation", flush=True)

        revision = mark_dirty(db, OLD, minute)
        witness.calls.clear()
        witness.mode = "drop"
        assert run("one") == ["error ClickHouse rollup transport failed"]
        assert dirty(db, OLD) == revision
        assert witness.calls == ["delete", "insert"]
        assert buckets(seed, minute, rollup=True) == corrected
        mark_dirty(db, OLD, minute)
        assert run("one") == ["reserved"]
        assert witness.calls == ["delete", "insert"]
        assert db.query("SELECT count(*) FROM event_rollup_write_attempts") == "1"
        assert verified_epoch(db, OLD, minute) == ""
        db.query("SELECT * FROM event_rollup_write_attempts", role=WORKER, error="42501")
        db.query(f"BEGIN;\n{MIGRATION.read_text()}\nCOMMIT;", error="P0001")
        print("Losing a real insert response left the dirty bucket fenced across worker restart and a newer revision",
              flush=True)

        witness.mode = "pass"
        assert db.query(deletion_request(2, "project", project=2), role=WORKER) == "2"
        assert run("stage", **second_project) == ["staged 1"]
        assert run("drain", **second_project) == ["refreshed"]
        assert buckets(seed, minute, rollup=True, project=2) == {}
        assert buckets(seed, minute, project=2)
        assert verified_epoch(db, "tenant-control", minute, project=2, scope=2) == ""
        print("A project tombstone removed a preexisting rollup while preserving its source rows", flush=True)


def main():
    meshc = os.environ.get("MESHC") or str(ROOT / ".build/toolchain/bin/meshc")
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    migrations = runner["read_migrations"]("clickhouse", runner["CLICKHOUSE_FILENAME"])
    compose_file = QUERY["STORAGE"] / "docker-compose.yml"
    compose = ["docker", "compose", "-p", f"bind-rollup-{uuid.uuid4().hex[:10]}", "-f", compose_file]
    with tempfile.TemporaryDirectory(prefix="bind-rollup-") as tmp:
        binary = Path(tmp) / "fixture"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)
        try:
            subprocess.run([*compose, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "70"],
                           check=True, timeout=90)
            address = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
            endpoint = f"http://{address}"
            runner["migrate_clickhouse"](runner["ClickHouse"](endpoint, "bind", "default", ""), migrations)
            with PG["PinnedPostgres"]() as db:
                fixture(binary, db, QUERY["CHClient"](endpoint, user="default", password=""))
        finally:
            subprocess.run([*compose, "down", "--volumes"], check=True, timeout=30)


if __name__ == "__main__":
    main()
