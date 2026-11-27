#!/usr/bin/env python3
"""Exercise the normal loader and dispatcher with PostgreSQL, MinIO and a loopback writer."""

import argparse
from contextlib import contextmanager
from datetime import date
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
from tempfile import TemporaryDirectory
from threading import Event, Lock, Thread
from urllib.parse import parse_qs, urlsplit
from uuid import uuid4

from verify import METADATA, STORE, loader_server, wait_for

ROOT = Path(__file__).resolve().parents[3]
JOURNAL = runpy.run_path(str(ROOT / "db/tests/migrations/deletion_journal/verify.py"))
FINISH = runpy.run_path(str(ROOT / "db/tests/migrations/load_finish/verify.py"))
MIGRATION = "20261127022000_loader_deletion_admission"
TARGET = str(uuid4())
SERVER = str(uuid4())
SHARD = 7
DAY_EPOCH = date(1970, 1, 1)


class Writer:
    def __init__(self):
        self.lock = Lock()
        self.writes = []
        self.rows = {}
        self.terminals = set()
        self.lose_next = False
        self.arrived = Event()

    @contextmanager
    def serve(self):
        fixture = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_POST(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                args = parse_qs(urlsplit(self.path).query)
                sql = args["query"][0] if "query" in args else body.decode()
                user = self.headers["X-ClickHouse-User"]
                if sql.startswith("INSERT INTO `default`.logs"):
                    assert user == "writer"
                    query_id, = args["query_id"]
                    token, = re.findall(r"insert_deduplication_token = '([a-f0-9]+)'", sql)
                    rows = [json.loads(line) for line in body.splitlines()]
                    with fixture.lock:
                        for row in rows:
                            seq = row["rec_seq"]
                            assert seq not in fixture.rows, (query_id, seq)
                            fixture.rows[seq] = row
                        fixture.writes.append((query_id, token, body))
                        if fixture.lose_next:
                            fixture.lose_next = False
                            fixture.arrived.set()
                            self.close_connection = True
                            return
                        fixture.terminals.add(query_id)
                    result = ""
                elif "FROM system.replicas" in sql:
                    result = (f"{SERVER}\treader\tevents\tlocal\t/fixture/events\n"
                              f"{SERVER}\treader\tlogs\tlocal\t/fixture/logs\n")
                elif sql.startswith("SELECT toString(serverUUID()), currentUser()"):
                    result = f"{SERVER}\t{user}\n"
                elif sql == "CHECK GRANT INSERT ON `default`.logs":
                    result = "1\n"
                elif sql == "SYSTEM FLUSH LOGS query_log":
                    result = ""
                elif "FROM system.query_log" in sql:
                    query_id, = re.findall(r"query_id = '([^']+)'", sql)
                    with fixture.lock:
                        result = "QueryFinish:1:0\n" if query_id in fixture.terminals else ""
                else:
                    assert "groupArray(rec_seq)" in sql, sql
                    spans = [(int(lo), int(hi)) for lo, hi in
                             re.findall(r"rec_seq BETWEEN (\d+) AND (\d+)", sql)]
                    assert spans, sql
                    grouped = {}
                    with fixture.lock:
                        for seq, row in fixture.rows.items():
                            if any(lo <= seq <= hi for lo, hi in spans):
                                day = (date.fromisoformat(row["ts"][:10]) - DAY_EPOCH).days
                                grouped.setdefault(day, []).append(str(seq))
                    result = f"-1\t{SERVER}\n" + "".join(f"{day}\t{','.join(ids)}\n" for day, ids in grouped.items())
                result = result.encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(result)))
                self.end_headers()
                self.wfile.write(result)

        with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
            thread = Thread(target=server.serve_forever)
            thread.start()
            try:
                yield f"http://127.0.0.1:{server.server_port}"
            finally:
                server.shutdown()
                thread.join()


def put_segment(db, aws, work, slot, batches, *, shard=SHARD):
    flush = int(db.query(f"SELECT loader_register_stream({shard}, 'fixture', 'boot')", "bind_gateway"))
    rows, entries, counts = [], [], []
    for project, size in batches:
        rows.extend(dict(project_id=project, ts=flush, body=f"record-{slot}-{index}", env="prod",
                         service="test", release="r1", observed_ts=flush, severity=3, attrs={})
                    for index in range(size))
        entries.append(dict(project_id=project, batch_id=f"batch-{slot}-{project}", rows=size,
                            billable_bytes=200 * size))
        counts.append(FINISH["counters"](project, 1))
    trailer = dict(version=1, flush_time_ns=flush, closed=False, rows=len(rows),
                   billable_bytes=200 * len(rows), batches=entries, counts=counts)
    payload = "\n".join(map(json.dumps, [*rows, {"_segment": trailer}])) + "\n"
    path = work / "fixture-segment"
    path.write_bytes(subprocess.check_output(["zstd", "--quiet", "--stdout"], input=payload.encode(), timeout=10))
    digest = sha256(path.read_bytes()).hexdigest()
    aws("put-object", "--key", STORE["slot"](f"segments/{shard}/fixture/boot/", slot), "--body", str(path),
        "--metadata", f"bind-slot=data,write-id=fixture-{slot},bind-sha256={digest}")


def delete_sql(project, request, kind, ids=(), **selector):
    return JOURNAL["scoped"](project, JOURNAL["append"](project, request, kind, ids, **selector), org=min(project, 2))


def append(db, project, request, kind, ids=(), **selector):
    return db.query(delete_sql(project, request, kind, ids, **selector), "bind_worker")


def manifest(db, first):
    return db.query(f"""
        SELECT jsonb_build_array(encode(manifest_hash, 'hex'), drop_counts,
            (SELECT jsonb_agg(jsonb_build_array(rec_seqs, payloads) ORDER BY chunk, table_name, partition_day)
             FROM loader_unit_parts AS part WHERE part.first_ordinal = unit.first_ordinal))
        FROM loader_units AS unit WHERE first_ordinal = {first} AND manifest_hash IS NOT NULL
    """)


def prepared(db, first):
    return wait_for(lambda: db.query(f"SELECT holder FROM loader_write_requests WHERE first_ordinal = {first}"))


def finished(db, first):
    return wait_for(lambda: db.query(
        f"SELECT log_rows FROM loader_units WHERE first_ordinal = {first} AND settled_at IS NOT NULL"))


def charge(db, first, count):
    assert db.query(f"SELECT record_count, billable_bytes FROM usage_ledger WHERE segment_id = {first}") == f"{count}|{200 * count}"


def receipt(db, first, query_id):
    return db.query(f"""
        SELECT jsonb_build_array(query_id, missing, token) FROM loader_write_attempts
        WHERE first_ordinal = {first} AND query_id = '{query_id}'
    """)


@contextmanager
def dispatcher_server(binary, db, work):
    env = {"PATH": os.environ["PATH"]}
    env.update(BIND_WRITE_DATABASE_URL=db.url("bind_load_dispatcher", "bind_test"),
               BIND_WRITE_TARGET_INCARNATION=TARGET, BIND_WRITE_INGRESS_GENERATION="1",
               BIND_WRITE_READER_PASSWORD="fixture-reader", BIND_WRITE_WRITER_PASSWORD="fixture-writer",
               MESH_SCHEDULER_MAX_WORKERS="4")
    with (work / "dispatcher.log").open("w+") as log:
        proc = subprocess.Popen([binary], env=env, stdout=log, stderr=log)
        try:
            yield log
            assert proc.poll() is None
        except BaseException:
            log.seek(0)
            print(log.read())
            raise
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=5)


def check(db, writer, store, work, args):
    host, access, secret, aws = store
    env = {"PATH": os.environ["PATH"], "BIND_SHARD_ID": str(SHARD), "BIND_LOADER_REQUEST_WRITES": "true",
           "BIND_LOADER_DATABASE_URL": db.url("bind_loader", "bind_test"),
           "BIND_OBJECT_STORE_HOST": host, "BIND_OBJECT_STORE_BUCKET": STORE["BUCKET"],
           "BIND_OBJECT_STORE_REGION": "us-east-1", "BIND_OBJECT_STORE_ACCESS_KEY": access,
           "BIND_OBJECT_STORE_SECRET_KEY": secret, "BIND_OBJECT_STORE_TLS": "false",
           "MESH_SCHEDULER_MAX_WORKERS": "4"}
    with loader_server(args.loader, work, env):
        exercise(db, writer, aws, work, args.dispatcher)
    with loader_server(args.loader, work, {**env, "BIND_SHARD_ID": str(SHARD + 1)}):
        missing_and_pending_actor(db, writer, aws, work, args.dispatcher)


def exercise(db, writer, aws, work, dispatcher):
    first = 549755813909
    low = first << 24
    # Delete before preparation. Include a journal larger than the query read budget,
    # and a different project's exact request naming the surviving identity.
    assert append(db, 1, 1, "record_ids", [*range(1025), low]) == "1"
    assert append(db, 2, 2, "project") == "3"
    assert append(db, 3, 3, "record_ids", [low + 1]) == "1"
    put_segment(db, aws, work, 1, [(1, 2), (2, 1)])
    with dispatcher_server(dispatcher, db, work):
        assert finished(db, first) == "1"
        assert json.loads(manifest(db, first))[1] == [0, 0, 0, 0, 2]
        assert set(writer.rows) == {low + 1}
        assert db.query("SELECT project_id, record_index FROM project_install_progress") == "1|1"
        charge(db, first, 1)
    print("PASS new prepared unit excludes project and exact journal matches, with UInt64 scope and ledger")
    db.query("DELETE FROM project_install_progress WHERE project_id = 1")

    # Reserve a physical body before deletion, then let deletion own the project
    # row while a real dispatcher-role send transition waits.
    first += 1
    low = first << 24
    put_segment(db, aws, work, 2, [(1, 2)])
    holder = prepared(db, first)
    frozen = manifest(db, first)
    epoch = db.query(f"SELECT lease_epoch FROM loader_shards WHERE shard_id = {SHARD}")
    day = db.query(f"SELECT partition_day FROM loader_unit_parts WHERE first_ordinal = {first}")
    base = f"'{TARGET}', 1, {SHARD}, {epoch}, '{holder}', {first}"
    ids = [str(low), str(low + 1)]
    token = sha256(f'"{TARGET}"/{SHARD}/{first}/0/logs/{day}/{",".join(ids)}'.encode()).hexdigest()
    query_id = db.query(
        f"SELECT loader_write_reserve({base}, 0, 'logs', {day}, '{json.dumps(ids)}', '{token}')",
        "bind_load_dispatcher")
    original = receipt(db, first, query_id)
    db.query("BEGIN ISOLATION LEVEL REPEATABLE READ; " + delete_sql(1, 4, "record_ids", [low]),
             "bind_worker", error="0A000")
    left, right = db.race(delete_sql(1, 4, "record_ids", [low]),
                          f"SELECT loader_write_dispatch({base}, '{query_id}')",
                          "bind_worker", "bind_load_dispatcher")
    assert (left, right) == (["2"], "f")
    assert db.query(f"SELECT count(*) FROM loader_deletion_followups AS followup "
                    f"JOIN loader_write_attempts USING (query_id) WHERE first_ordinal = {first}") == "0"
    with dispatcher_server(dispatcher, db, work):
        assert finished(db, first) == "2"
    assert low not in writer.rows and low + 1 in writer.rows
    assert manifest(db, first) == frozen and receipt(db, first, query_id) == original
    assert db.query(f"SELECT evidence FROM loader_write_attempts WHERE query_id = '{query_id}'") == "unsent"
    assert db.query(f"SELECT segment_id, record_index FROM project_install_progress WHERE project_id = 1") == f"{first}|1"
    charge(db, first, 1)
    print("PASS deletion winning the send lock revokes an immutable reservation and dispatcher repairs only survivors")

    first += 1
    low = first << 24
    put_segment(db, aws, work, 3, [(1, 3)])
    writer.lose_next = True
    with dispatcher_server(dispatcher, db, work):
        assert writer.arrived.wait(15), "no admitted write reached the loopback writer"
        query_id, token, body = writer.writes[-1]
        assert [row["rec_seq"] for row in map(json.loads, body.splitlines())] == list(range(low, low + 3))
        frozen = manifest(db, first)
        sent = receipt(db, first, query_id)
        assert json.loads(sent)[2] == token
        assert append(db, 1, 5, "record_ids", [low]) == "3"
        assert append(db, 1, 5, "record_ids", [low]) == "3"
        cleanup = f"""
            SELECT state, unit_writes_drained, rec_seqs FROM loader_deletion_cleanup
            WHERE first_ordinal = {first} AND query_id = '{query_id}'
        """
        scoped_cleanup = JOURNAL["scoped"](1, cleanup)
        assert db.query(scoped_cleanup, "bind_worker") == f'dispatched|f|["{low}"]'
        assert db.query(JOURNAL["scoped"](1, cleanup, org=2), "bind_worker") == ""
        assert db.query(f"SELECT settled_at IS NULL FROM loader_units WHERE first_ordinal = {first}") == "t"
        charge_count = f"SELECT count(*) FROM usage_ledger WHERE segment_id = {first}"
        assert db.query(charge_count) == "0"
        with writer.lock:
            writer.terminals.add(query_id)
        assert finished(db, first) == "3"
        assert db.query(scoped_cleanup, "bind_worker") == f'terminal|t|["{low}"]'
        assert receipt(db, first, query_id) == sent and manifest(db, first) == frozen
        assert sum(write[0] == query_id for write in writer.writes) == 1
        assert low in writer.rows  # The already-admitted row needs the second pass.
        charge(db, first, 2)
        saved = db.query(f"SELECT first_finished_at FROM loader_units WHERE first_ordinal = {first}")

        # Recover a target missing the original part after the journal is live.
        # This restarts the persisted-unit path with the same ordinals and manifest.
        with writer.lock:
            for seq in range(low, low + 3):
                del writer.rows[seq]
        assert append(db, 1, 6, "record_ids", [low + 1]) == "4"
        db.query(f"""
            DELETE FROM loader_unit_marks WHERE first_ordinal = {first};
            UPDATE loader_units SET settled_at = NULL WHERE first_ordinal = {first};
        """)
        assert finished(db, first) == "3"
        assert {seq for seq in writer.rows if seq >= low} == {low + 2}
        new_id, new_token, new_body = writer.writes[-1]
        assert new_id != query_id and new_token != token
        assert new_body == body.splitlines(keepends=True)[2]
        assert receipt(db, first, query_id) == sent and manifest(db, first) == frozen
        assert db.query(f"SELECT first_finished_at FROM loader_units WHERE first_ordinal = {first}") == saved
        charge(db, first, 2)
    print("PASS lost HTTP acknowledgment, durable second-pass receipt and journal-aware replay with the original charge")

    first += 1
    put_segment(db, aws, work, 4, [(1, 2)])
    prepared(db, first)
    assert append(db, 1, 9, "project") == "5"
    prior_writes = len(writer.writes)
    with dispatcher_server(dispatcher, db, work):
        assert finished(db, first) == "2"
    assert len(writer.writes) == prior_writes
    assert not db.query(f"SELECT record_count FROM usage_ledger WHERE segment_id = {first}")
    assert not db.query("SELECT project_id FROM project_install_progress WHERE project_id = 1")
    print("PASS project deletion settles an already-prepared unit without any send or charge")

    # A pending field selector blocks dispatch of an already-prepared unit.
    first += 1
    low = first << 24
    put_segment(db, aws, work, 5, [(4, 1)])
    prepared(db, first)
    assert append(db, 4, 8, "field", field_id="fld_User", value_digest="b" * 64) == "1"
    with dispatcher_server(dispatcher, db, work) as log:
        wait_for(lambda: "unresolved for project 4" in Path(log.name).read_text())
        assert not db.query(f"SELECT state FROM loader_write_attempts WHERE first_ordinal = {first}")
        assert low not in writer.rows
    print("PASS pending field decision holds an already-prepared unit before dispatch")


def missing_and_pending_actor(db, writer, aws, work, dispatcher):
    shard = SHARD + 1
    first = int(db.query("SELECT last_value + 1 FROM loader_segment_ordinal"))
    low = first << 24
    db.query("DELETE FROM deletion_project_epochs WHERE project_id = 5")
    put_segment(db, aws, work, 1, [(5, 1)], shard=shard)
    with dispatcher_server(dispatcher, db, work):
        wait_for(lambda: db.query(f"SELECT first_ordinal FROM loader_units WHERE first_ordinal = {first}"))
        assert not manifest(db, first)
        epoch = db.query(f"SELECT lease_epoch FROM loader_shards WHERE shard_id = {shard}")
        mask = f"SELECT loader_lock_unit_deletion_mask({shard}, {epoch}, {first})"
        db.query(mask, "bind_loader", error="55000")
        assert db.query("INSERT INTO deletion_project_epochs (project_id, org_id) "
                        "SELECT id, org_id FROM projects WHERE id = 5; SET LOCAL ROLE bind_worker; "
                        + delete_sql(5, 7, "actor", value_digest="a" * 64)) == "1"
        db.query(mask, "bind_loader", error="55000")
        assert not manifest(db, first)
        assert not db.query(f"SELECT state FROM loader_write_attempts WHERE first_ordinal = {first}")
        assert low not in writer.rows
    print("PASS absent authority and pending actor decisions hold the next raw unit")


def migration_and_lock_order(db):
    target = FINISH["LIVE_TARGET"]
    migrations = JOURNAL["MIGRATIONS"]
    up = (migrations / f"{MIGRATION}.up.sql").read_text()
    down = (migrations / f"{MIGRATION}.down.sql").read_text()
    db.query(up, "bind_migrator")
    db.query(down, "bind_migrator")
    db.query(f"""
        INSERT INTO loader_raw_project_states VALUES (1, false), (2, false);
        INSERT INTO loader_shards (shard_id) VALUES (1), (2);
        INSERT INTO loader_write_targets
            (incarnation, endpoint, server_uuid, database_name, replica_name, logs_path, events_path,
            reader_user, writer_user, qualification, frozen)
        VALUES ('{target}', 'http://127.0.0.1:1', '{target}', 'default', 'fixture',
                '/fixture/logs', '/fixture/events', 'reader', 'writer', 'migration fixture', false);
        INSERT INTO loader_write_shards VALUES (1, '{target}'), (2, '{target}');
    """)

    def reserve(shard):
        flush = FINISH["register"](db, shard, "source")
        first, _ = FINISH["prepare"](db, shard, [FINISH["segment"]("source", 1, flush, 1)],
                                     [[0, 0, 2, f"migration-batch-{shard}", 1]],
                                     [[0, 0, 0, flush, "{}", None]], [0, 0, 0, 0, 0])
        assert FINISH["request_write"](db, shard, 1, "first") == "f"
        seq = first << 24
        day = flush // FINISH["DAY_NS"]
        token = sha256(f'"{target}"/{shard}/{first}/0/logs/{day}/{seq}'.encode()).hexdigest()
        base = f"'{target}', 1, {shard}, 1, 'first', {first}"
        query_id = db.query(f"""SELECT loader_write_reserve({base}, 0, 'logs', {day}, '["{seq}"]', '{token}')""",
                            "bind_load_dispatcher")
        return seq, query_id, f"SELECT loader_write_dispatch({base}, '{query_id}')"

    def cleanup(query_id):
        query = f"SELECT state, unit_writes_drained, rec_seqs FROM loader_deletion_cleanup WHERE query_id = '{query_id}'"
        return db.query(JOURNAL["scoped"](2, query), "bind_worker")

    seq, query_id, dispatch = reserve(1)
    assert db.query(dispatch, "bind_load_dispatcher") == "t"
    assert append(db, 2, 90, "record_ids", [seq]) == "1"
    db.query(up, "bind_migrator")
    assert cleanup(query_id) == f'dispatched|f|["{seq}"]'
    print("PASS migration rollback on an empty journal and backfill of a prior admitted attempt")

    seq, query_id, dispatch = reserve(2)
    delete = delete_sql(2, 91, "record_ids", [seq])
    assert db.race(dispatch, delete, "bind_load_dispatcher", "bind_worker") == (["t"], "2")
    assert cleanup(query_id) == f'dispatched|f|["{seq}"]'
    print("PASS append captures a send permit committed while append waits for the project lock")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("loader", type=Path)
    parser.add_argument("dispatcher", type=Path)
    parser.add_argument("--minio-bin", type=Path, required=True)
    args = parser.parse_args()
    with TemporaryDirectory(prefix="bind-loader-deletion-") as scratch:
        work = Path(scratch)
        writer = Writer()
        with METADATA["Postgres"](work / "pg") as db, writer.serve() as endpoint, STORE["minio"](work, args.minio_bin) as store:
            JOURNAL["BOOTSTRAP"](db, through=JOURNAL["MIGRATION"])
            migration_and_lock_order(db)
            db.query(f"""
                INSERT INTO projects (org_id, slug, name)
                VALUES ('{JOURNAL['org_id'](2)}', 'third', 'Third'), ('{JOURNAL['org_id'](2)}', 'fourth', 'Fourth'),
                    ('{JOURNAL['org_id'](2)}', 'fifth', 'Fifth');
                INSERT INTO loader_raw_project_states SELECT project, false FROM generate_series(3, 5) AS project;
                INSERT INTO loader_raw_snapshots SELECT 1, jsonb_object_agg(project,
                    '{{"registry_empty":true,"logs_retention_days":17}}'::jsonb) FROM generate_series(1, 5) AS project;
                INSERT INTO loader_shards (shard_id) VALUES ({SHARD}), ({SHARD + 1});
                INSERT INTO loader_write_targets (incarnation, endpoint, server_uuid, database_name, replica_name,
                    logs_path, events_path, reader_user, writer_user, qualification, frozen)
                VALUES ('{TARGET}', '{endpoint}', '{SERVER}', 'default', 'local', '/fixture/logs', '/fixture/events',
                    'reader', 'writer', 'disposable HTTP fixture', false);
                INSERT INTO loader_write_shards VALUES ({SHARD}, '{TARGET}'), ({SHARD + 1}, '{TARGET}');
                SELECT setval('loader_segment_ordinal', 549755813909, false);
            """)
            check(db, writer, store, work, args)
            down = JOURNAL["MIGRATIONS"] / f"{MIGRATION}.down.sql"
            db.query(down.read_text(), "bind_migrator", error="55000")


if __name__ == "__main__":
    main()
