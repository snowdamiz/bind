#!/usr/bin/env python3
"""Drive the Mesh worker with real registry, visibility, and statistics roles."""
from contextlib import contextmanager
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from math import isclose
import os
from pathlib import Path
import runpy
import signal
import socket
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Event, Thread
import time
from urllib.parse import parse_qsl, urlsplit
from urllib.request import urlopen

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.path[:0] = [str(ROOT / "services/api/dashboard_query/tests"), str(ROOT / "services/api/tests")]
from native_clickhouse import native_clickhouse
from verify_logs import clickhouse

PG = runpy.run_path(str(ROOT / "db/tests/migrations/event_visibility/verify.py"))
JOURNAL = runpy.run_path(str(ROOT / "db/tests/migrations/deletion_journal/verify.py"))
MIGRATION = "20261127020947_field_stats"
AUTHORITY_MIGRATION = "20261127064500_field_stats_worker_authority"
WORKER = "bind_worker"
QUEUE_DB = "bind_stats_jobs"
NAMESPACE = "bind-dashboard-field-stats"
FIELD_STATS_PASSWORD = "synthetic-field-statistics"
WIDE = 9_007_199_254_740_993
MAX_SEQ = 2**64 - 1
PRIVATE = "private-fixture-value@example.invalid"


def seed(db, ch, second):
    # Use two immutable Storage v1 eras and a new live field with no parser binding.
    db.query("""
      DELETE FROM registry_parser_specs WHERE project_id = 1;
      DELETE FROM registry_project_snapshots WHERE project_id = 1;
      INSERT INTO registry_event_types (project_id, id, name) VALUES (1, 'evt_Silent', 'Silent');
      INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot, pii_class, retired_at)
      VALUES (1, 'fld_Amount', 'evt_Paid', 'amount', 'int', 'i01', 'none', NULL),
             (1, 'fld_Channel', 'evt_Paid', 'channel', 'string', 's01', 'none', NULL),
             (1, 'fld_Margin', 'evt_Paid', 'margin', 'float', 'f01', 'none', NULL),
             (1, 'fld_Private', 'evt_Paid', 'private', 'string', 's02', 'email', NULL),
             (1, 'fld_Retired', 'evt_Paid', 'retired', 'int', 'i03', 'none', now()),
             (1, 'fld_Unbound', 'evt_Paid', 'unbound', 'int', 'i04', 'none', NULL);
      INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot)
      SELECT 1, 'fld_Extra' || n, 'evt_Paid', 'extra_' || n, 'string', 'extra'
      FROM generate_series(10, 39) AS n;

      INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
      SELECT 1, 'tpl_A', 'evt_Paid', version, jsonb_build_object(
        'template', 'tpl_A', 'version', version, 'origin', 'user', 'status', 'active',
        'match', '{"kind":"text"}'::jsonb, 'tests', '[]'::jsonb,
        'fields', (SELECT jsonb_agg(jsonb_build_object('id', id, 'type', field_type) ORDER BY id)
                   FROM registry_fields WHERE project_id = 1 AND id <> 'fld_Unbound'))
      FROM generate_series(1, 2) AS version;

      INSERT INTO registry_project_snapshots (project_id, bundle)
      SELECT 1, jsonb_build_object('specs', jsonb_agg(p.spec::text ORDER BY version), 'storage',
        jsonb_build_object('version', 1, 'parsers', jsonb_agg(jsonb_build_object(
          'template_id', t.id, 'parser_version', p.version, 'event_type_id', e.id,
          'template_storage_id', t.storage_id::text, 'event_type_storage_id', e.storage_id::text,
          'fields', (SELECT jsonb_agg(jsonb_build_object(
            'field_id', id, 'type', field_type, 'pii', pii_class,
            'slot', CASE WHEN version = 2 AND id = 'fld_Amount' THEN 'i02' ELSE slot END
          ) ORDER BY id) FROM registry_fields WHERE project_id = 1 AND id <> 'fld_Unbound')
        ) ORDER BY version)))
      FROM registry_parser_specs p JOIN registry_templates t ON (t.project_id, t.id) = (p.project_id, p.template_id)
        JOIN registry_event_types e ON (e.project_id, e.id) = (p.project_id, p.event_type_id)
      WHERE p.project_id = 1;

      INSERT INTO registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
      SELECT p.project_id, p.template_id, p.version, s.snapshot_version
      FROM registry_parser_specs p JOIN registry_project_snapshots s USING (project_id) WHERE p.project_id = 1;

      CREATE TABLE fixture_deletion_authority (project_id bigint PRIMARY KEY, epoch bigint, deleted boolean);
      CREATE TABLE fixture_deletion_records (project_id bigint, epoch bigint, rec_seq event_rec_seq);
      INSERT INTO fixture_deletion_authority VALUES (1, 10, false);
      INSERT INTO fixture_deletion_records VALUES (1, 10, 4);
      GRANT SELECT, UPDATE ON fixture_deletion_authority TO bind_worker;
      GRANT SELECT ON fixture_deletion_records TO bind_worker;
    """)
    at = datetime.fromtimestamp(second, timezone.utc)
    minute = at.replace(second=0)
    db.query(f"""
      INSERT INTO event_generations (project_id, request_id, template_id, parser_version, snapshot_version, published)
      SELECT project_id, gen_random_uuid(), 'tpl_A', 2, snapshot_version, published
      FROM registry_project_snapshots CROSS JOIN (VALUES (true), (false)) AS states(published)
      WHERE project_id = 1;
      INSERT INTO event_generation_members
      SELECT 1, generation, 1, 0, 1, 'production', '{minute}', 'production', '{minute}'
      FROM event_generations WHERE published;
    """)
    event = int(db.query("SELECT storage_id FROM registry_event_types WHERE project_id = 1 AND id = 'evt_Paid'"))
    template = int(db.query("SELECT storage_id FROM registry_templates WHERE project_id = 1 AND id = 'tpl_A'"))
    other_event = int(db.query("SELECT storage_id FROM registry_event_types WHERE project_id = 2 AND id = 'evt_Paid'"))
    other_template = int(db.query("SELECT storage_id FROM registry_templates WHERE project_id = 2 AND id = 'tpl_A'"))
    published = int(db.query("SELECT generation FROM event_generations WHERE published"))
    pending = int(db.query("SELECT generation FROM event_generations WHERE NOT published"))
    ch.execute("CREATE USER fixture_stats IDENTIFIED WITH no_password DEFAULT ROLE bind_field_stats_role")
    ch.execute(f"CREATE USER bind_field_stats IDENTIFIED WITH sha256_password BY '{FIELD_STATS_PASSWORD}' "
               "DEFAULT ROLE bind_field_stats_role")
    ch.execute("CREATE USER fixture_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")

    def row(seq, amount, *, offset=0, **changes):
        timestamp = datetime.fromtimestamp(second + offset, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
        return dict(project_id=1, event_id=event, template_id=template, parser_version=1,
                    ts=timestamp, ingest_ts=timestamp, retention_days=30, rec_seq=seq,
                    env="production", i01=amount, s01="browser", s02=PRIVATE) | changes

    rows = [
        row(1, 5), row(1, -99, parser_version=2, gen=published, i02=WIDE + 42, f01=3.5),
        row(2, WIDE, f01=2.5), row(3, None, offset=1, s01="mobile", extra={"fld_Extra10": "seen"}),
        row(4, 3, s01="erased"), row(5, 3, parser_version=2, gen=pending),
        row(6, 4, parser_version=2, gen=999), row(7, 3, project_id=2),
        row(8, 8, offset=-8 * 86400), row(9, 9, offset=2, s01="later"),
        row(20, 123, project_id=2, event_id=other_event, template_id=other_template),
    ]
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)), user="fixture_seed")
    return event


@contextmanager
def proxy(ch, event, *, hold=False, fault=None, fail_other_once=False, scoped_requests=None):
    """Pause the real aggregate after ClickHouse reads, before Mesh can publish."""
    arrived, release = Event(), Event()
    seen, errors = [], []

    class Forward(BaseHTTPRequestHandler):
        def do_POST(self):
            sql = self.rfile.read(int(self.headers["Content-Length"]))
            try:
                text = sql.decode()
                params = dict(parse_qsl(urlsplit(self.path).query))
                if scoped_requests is not None:
                    scoped_requests.append((params["SQL_bind_project"], self.headers["X-ClickHouse-User"], text))
                status, body, _ = ch.raw(text, params=params,
                                         user=self.headers.get("X-ClickHouse-User"),
                                         password=self.headers.get("X-ClickHouse-Key"), timeout=8)
                if status != 200:
                    raise RuntimeError(f"ClickHouse fixture query returned HTTP {status}: {body.strip()}")
                data = body.encode()
                seen.append(text)
                project = params["SQL_bind_project"]
                if project == "1" and f"event_id IN ({event})".encode() in sql:
                    arrived.set()
                    if hold and not release.wait(8):
                        raise TimeoutError("test did not release held statistics")
                    if fault == "malformed":
                        payload = json.loads(data)
                        del payload["data"][0]["f34_cardinality"]
                        data = json.dumps(payload).encode()
                    if fault == "http":
                        data, status = b"fixture transport failure", 503
                elif fail_other_once and project == "1" and seen.count(text) == 1:
                    data, status = b"fixture retry after partial publication", 503
                self.send_response(status)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
            except Exception as error:
                errors.append(error)

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Forward) as server:
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}", arrived, release, seen
        finally:
            release.set()
            server.shutdown()
            thread.join(timeout=5)
            assert not errors, errors


class Fixture:
    def __init__(self, binary, db, ch, second):
        self.binary, self.db, self.ch = binary, db, ch
        self.cutoff = (second + 2) * 10**9

    def start(self, *, until=None, endpoint=None, command="refresh", name="evt_Paid", **extra):
        return subprocess.Popen(
            [self.binary], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            env=dict(os.environ, STATS_PG=self.db.url(WORKER, "bind_test"),
                     STATS_QUEUE_PG=self.db.url(WORKER, QUEUE_DB),
                     STATS_CH=endpoint or self.ch.url, STATS_CUTOFF=str(until or self.cutoff),
                     STATS_COMMAND=command, STATS_EVENT=name, **extra),
        )

    def read(self, name="evt_Paid", **extra):
        return json.loads(finish(self.start(command="read", name=name, **extra)))

    def refresh(self, expected, **options):
        output = finish(self.start(**options))
        assert output.splitlines() == [
            f"evt_{kind}:{result}" for kind, result in zip(("Paid", "Silent"), expected)
        ], output

    def query_log_count(self):
        self.ch.execute("SYSTEM FLUSH LOGS")
        return int(self.ch.execute("SELECT count() FROM system.query_log WHERE type = 'QueryFinish' "
                                   "AND initial_user = 'fixture_stats' AND query_kind = 'Select'"))


def finish(process, error=None):
    try:
        output, stderr = process.communicate(timeout=15)
        if error:
            assert process.returncode != 0 and error in output, (output, stderr)
        else:
            assert process.returncode == 0, (output, stderr)
        return output.strip()
    finally:
        if process.poll() is None:
            process.kill()
            process.communicate()


def verify(fixture, second, event):
    db, ch, cutoff = fixture.db, fixture.ch, fixture.cutoff
    start, read, refresh = fixture.start, fixture.read, fixture.refresh
    query_log_count = fixture.query_log_count
    later = cutoff + 10**9

    baseline = query_log_count()
    finish(start(STATS_AUTHORITY="missing"), "deletion authority is unavailable")
    finish(start(command="read", STATS_AUTHORITY="missing"), "deletion authority is unavailable")
    finish(start(STATS_PROJECT="2"), "matching project and organization")
    finish(start(STATS_PROJECT="2", STATS_ORG="00000000-0000-0000-0000-000000000002"), "no unique project head")
    assert query_log_count() == baseline
    assert read() is None

    with proxy(ch, event) as (url, _, _, seen):
        refresh(("published", "published"), endpoint=url)
        assert len(seen) == 2 and all(sql.count("FROM bind.events") == 1 for sql in seen), seen
        assert "f33_top" not in seen[0], seen[0]
    assert query_log_count() == baseline + 2

    paid = read()
    assert paid["event_count"] == 3 and paid["last_seen_ms"] == (second + 1) * 1000, paid
    assert paid["cutoff_ns"] == str(cutoff)
    fields = paid["fields"]
    assert set(fields) == {"fld_Amount", "fld_Channel", "fld_Margin", "fld_Private", "fld_Unbound"} | {
        f"fld_Extra{n}" for n in range(10, 40)
    }, fields.keys()
    amount = fields["fld_Amount"]
    assert abs(amount["null_rate"] - 1 / 3) < 1e-15 and amount["distinct_count"] == 2, amount
    assert (amount["minimum"], amount["maximum"]) == (str(WIDE), str(WIDE + 42)), amount
    assert amount["p50"] <= amount["p95"] and isclose(amount["p50"], WIDE, rel_tol=1e-6), amount
    assert fields["fld_Margin"]["minimum"] == "2.5" and fields["fld_Margin"]["maximum"] == "3.5", fields
    assert 2.5 <= fields["fld_Margin"]["p50"] <= fields["fld_Margin"]["p95"] <= 3.5, fields
    assert [(value, int(count)) for value, count in fields["fld_Channel"]["top_values"]] == [
        ("browser", 2), ("mobile", 1),
    ], fields["fld_Channel"]
    assert fields["fld_Private"]["top_values"] is None and fields["fld_Private"]["distinct_count"] == 1
    assert fields["fld_Unbound"]["null_rate"] == 1 and fields["fld_Unbound"]["minimum"] is None
    assert fields["fld_Extra10"]["distinct_count"] == 1 and fields["fld_Extra39"]["null_rate"] == 1
    assert PRIVATE not in json.dumps(paid)
    assert read("evt_Silent") == dict(cutoff_ns=str(cutoff), event_count=0, last_seen_ms=None, fields={})
    db.query("SELECT top_values FROM public.field_stats", "bind_worker", error="42501")
    print("PASS full 35-field inventory, empty event, exact extrema, visibility, deletion and one role-scoped scan per event")

    refresh(("current", "current"))
    assert query_log_count() == baseline + 2
    with proxy(ch, event, fault="http") as (url, _, _, _):
        finish(start(until=later, endpoint=url), "statistics query failed: HTTP 503")
    assert read() == paid
    with proxy(ch, event, fault="malformed") as (url, _, _, _):
        finish(start(until=later, endpoint=url), "missing or invalid field metrics")
    assert read() == paid and read("evt_Silent")["cutoff_ns"] == str(cutoff)
    print("PASS duplicate retry, HTTP failure and late field validation roll back publication")

    with proxy(ch, event, hold=True) as (url, arrived, release, _):
        with start(endpoint=url, until=later) as stale:
            try:
                assert arrived.wait(5)
                refresh(("published", "published"), until=later + 1)
            finally:
                release.set()
            assert finish(stale).splitlines() == ["evt_Paid:superseded", "evt_Silent:superseded"]
    assert read()["event_count"] == 4 and read()["cutoff_ns"] == str(later + 1)
    print("PASS a newer concurrent cutoff wins; delayed compute cannot roll the event head back")

    with proxy(ch, event, hold=True) as (url, arrived, release, seen):
        with start(endpoint=url, until=later + 2) as stale:
            try:
                assert arrived.wait(5)
                db.query(PG["scoped"]("UPDATE registry_fields SET pii_class = 'secret' WHERE id = 'fld_Channel'"),
                         "bind_api")
                assert read() is None
                assert db.query("SELECT top_values IS NULL FROM field_stats WHERE field_id = 'fld_Channel'") == "t"
            finally:
                release.set()
            assert finish(stale).splitlines() == ["evt_Paid:superseded", "evt_Silent:superseded"]
        assert "f1_top" in seen[0]
    with proxy(ch, event) as (url, _, _, seen):
        refresh(("published", "published"), until=later + 2, endpoint=url)
        assert "f1_top" not in seen[0]
    assert read()["fields"]["fld_Channel"]["top_values"] is None
    print("PASS privacy edit invalidates cached reads, purges stored top values and fences a held aggregate")

    with proxy(ch, event, hold=True) as (url, arrived, release, _):
        with start(endpoint=url, until=later + 3) as stale:
            try:
                assert arrived.wait(5)
                db.query("""
                  UPDATE fixture_deletion_authority SET epoch = 11 WHERE project_id = 1;
                  INSERT INTO fixture_deletion_records VALUES (1, 11, 2), (1, 11, 4);
                """)
                assert read() is None
            finally:
                release.set()
            assert finish(stale).splitlines() == ["evt_Paid:superseded", "evt_Silent:published"]
    refresh(("published", "current"), until=later + 3)
    deletion_refresh = read()
    assert deletion_refresh["event_count"] == 3
    assert deletion_refresh["fields"]["fld_Amount"]["minimum"] == "9"
    assert deletion_refresh["fields"]["fld_Amount"]["distinct_count"] == 2

    with proxy(ch, event, hold=True) as (url, arrived, release, _):
        with start(endpoint=url, until=later + 4) as stale:
            try:
                assert arrived.wait(5)
                db.query(f"""
                  INSERT INTO event_generation_members
                  SELECT 1, generation, 5, NULL, NULL, NULL, NULL,
                    'production', date_trunc('minute', to_timestamp({second}))
                  FROM event_generations WHERE NOT published;
                  UPDATE event_generations SET published = true WHERE NOT published;
                """)
                assert read() is None
            finally:
                release.set()
            assert finish(stale).splitlines() == ["evt_Paid:superseded", "evt_Silent:superseded"]
    refresh(("published", "published"), until=later + 4)
    assert read()["event_count"] == 4
    print("PASS a generation publication invalidates the held visibility snapshot and the retry sees the new member")

    db.query("UPDATE fixture_deletion_authority SET epoch = 12, deleted = true WHERE project_id = 1")
    finish(start(command="read"), "project is deleted")
    finish(start(), "project is deleted")
    print("PASS deletion epoch change fences a held result and prevents old-cache reads; project deletion denies both entries")


def await_value(read, ready=bool, seconds=8):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = read()
        if ready(value):
            return value
        time.sleep(0.02)
    raise AssertionError(f"wait timed out, last result: {value!r}")


@contextmanager
def held_transaction(db, sql, role="bind_test_admin"):
    with subprocess.Popen(db.psql(role, "bind_test"), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as session:
        def commit():
            session.stdin.write("COMMIT;\n\\q\n")
            session.stdin.flush()
            finish(session)

        try:
            session.stdin.write(f"BEGIN;\n{sql};\n\\echo HELD\n")
            session.stdin.flush()
            for line in session.stdout:
                if line.strip() == "HELD":
                    break
            else:
                raise AssertionError(session.stderr.read())
            yield commit
        finally:
            if session.poll() is None:
                session.kill()
                session.communicate()


def await_blocked(db, function, blocker=None):
    condition = "cardinality(pg_blocking_pids(pid)) > 0" if blocker is None else (
        f"{blocker} = ANY(pg_blocking_pids(pid))"
    )
    pid = await_value(lambda: db.query(
        "SELECT pid FROM pg_stat_activity WHERE usename = 'bind_worker' "
        f"AND query LIKE '%public.{function}(%' AND {condition}"
    ))
    return int(pid)


def journal_sql(project, request, kind, records=(), **selector):
    return JOURNAL["scoped"](project, JOURNAL["append"](project, request, kind, records, **selector))


def journal_writer(db, request, records):
    return subprocess.Popen(
        [*db.psql(WORKER, "bind_test"), "-c", journal_sql(1, request, "record_ids", records)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )


@contextmanager
def production_worker(binary, env):
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    with subprocess.Popen([binary], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                          env={**env, "HTTP_PORT": str(port)}, start_new_session=True) as worker:
        try:
            def ready():
                if worker.poll() is not None:
                    raise AssertionError(worker.communicate())
                try:
                    with urlopen(f"http://127.0.0.1:{port}/healthz", timeout=0.5) as response:
                        return json.load(response) == {"status": "ok", "name": "worker"}
                except OSError:
                    return False

            await_value(ready, seconds=12)
            yield worker
        finally:
            if worker.poll() is None:
                worker.terminate()
                try:
                    worker.communicate(timeout=8)
                except subprocess.TimeoutExpired:
                    os.killpg(worker.pid, signal.SIGKILL)
                    worker.communicate(timeout=5)
                    raise
                assert worker.returncode == 0, worker.returncode


@contextmanager
def verify_daily(fixture, event, worker_binary, work):
    db = fixture.db
    db.query(f"CREATE DATABASE {QUEUE_DB} OWNER {WORKER}", database="postgres")
    finish(fixture.start(command="migrate"))

    def queue(sql):
        return db.query(sql, WORKER, database=QUEUE_DB)

    def schedules():
        return queue(f"""
            SELECT name, expression, timezone, misfire, lookback_minutes, job->>'version', job->'args'->>'org_id'
            FROM mesh_jobs.cron_schedules WHERE namespace = '{NAMESPACE}' ORDER BY name
        """).splitlines()

    def schedule(project):
        return f"dashboard.field_stats.{project}|@daily|Etc/UTC|coalesce|1440|1|{JOURNAL['org_id'](project)}"

    def enqueue(project, org, key):
        finish(fixture.start(command="enqueue", STATS_PROJECT=str(project), STATS_ORG=JOURNAL["org_id"](org),
                             STATS_REQUEST_KEY=key))
        expected = "discarded|project is outside active field statistics placement"
        await_value(lambda: queue(f"""
            SELECT jobs.state, jobs.errors->0->>'reason' FROM mesh_jobs.jobs AS jobs
            JOIN mesh_jobs.receipts AS receipts ON receipts.namespace = jobs.namespace
              AND (receipts.receipt->>'id')::uuid = jobs.id
            WHERE jobs.namespace = '{NAMESPACE}' AND receipts.request_key = '{key}'
        """), lambda state: state == expected, seconds=12)

    credentials = work / "credentials"
    credentials.mkdir()
    for name, value in {
        "field_stats_queue_database_url": db.url(WORKER, QUEUE_DB),
        "field_stats_database_url": db.url(WORKER, "bind_test"),
        "clickhouse_field_stats_password": FIELD_STATS_PASSWORD,
    }.items():
        (credentials / name).write_text(value + "\n")
    placements = work / "field-stats-projects.json"

    def place(project, org):
        return {"project_id": project, "org_id": JOURNAL["org_id"](org)}

    env = {**os.environ, "CREDENTIALS_DIRECTORY": str(credentials), "BIND_WORKER_ROLE": "trusted",
           "BIND_APP_PROFILE_DATABASE_URL_FILE": "", "BIND_FIELD_STATS_PROJECTS_FILE": str(placements),
           "BIND_FIELD_STATS_CLICKHOUSE_URL": ""}
    with production_worker(worker_binary, {**env, "BIND_WORKER_ROLE": "sandbox"}):
        assert schedules() == []  # The missing manifest and credential config cannot activate the sandbox.

    scoped_requests = []
    with proxy(fixture.ch, event, hold=True, fail_other_once=True, scoped_requests=scoped_requests) as (
        url, arrived, release, seen
    ):
        env["BIND_FIELD_STATS_CLICKHOUSE_URL"] = url
        placements.write_text(json.dumps([place(1, 1), place(2, 1)]))
        with production_worker(worker_binary, env):
            assert schedules() == [schedule(1)]
            enqueue(2, 1, "mismatched-placement-owner")
            assert not scoped_requests
        first_schedule = f"WHERE namespace = '{NAMESPACE}' AND name = 'dashboard.field_stats.1'"
        first_cursor = queue("UPDATE mesh_jobs.cron_schedules SET cursor_minute = mesh_jobs.now_ms() / 60000 + 2 "
                             f"{first_schedule} RETURNING cursor_minute")

        placements.write_text(json.dumps([place(1, 1), place(2, 2)]))
        with production_worker(worker_binary, env) as worker:
            assert schedules() == [schedule(1), schedule(2)]
            assert queue(f"SELECT cursor_minute FROM mesh_jobs.cron_schedules {first_schedule}") == first_cursor
            # Make both occurrences due without waiting until midnight.
            queue(f"UPDATE mesh_jobs.cron_schedules SET cursor_minute = mesh_jobs.now_ms() / 86400000 * 1440 - 1 "
                  f"WHERE namespace = '{NAMESPACE}'")
            try:
                assert arrived.wait(8), seen
                children = subprocess.check_output(["pgrep", "-P", str(worker.pid)], text=True).split()
                commands = subprocess.check_output(["ps", "-ww", "-p", ",".join(children), "-o", "command="],
                                                   text=True)
                assert "--mesh-internal-job-attempt-v1" in commands
            finally:
                release.set()
            jobs = await_value(lambda: queue(f"""
                SELECT args->>'project_id', state, attempt, inserted_at_ms, scheduled_at_ms
                FROM mesh_jobs.jobs WHERE namespace = '{NAMESPACE}' AND state = 'completed' ORDER BY 1
            """).splitlines(), lambda rows: len(rows) == 2, seconds=15)
            for job, expected in zip(jobs, [("1", "2"), ("2", "1")]):
                project, state, attempt, admitted, scheduled = job.split("|")
                assert (project, attempt) == expected and state == "completed", job
                midnight_ms = int(admitted) // 86400000 * 86400000
                if project == "1":
                    assert int(scheduled) >= int(admitted), job
                else:
                    assert int(scheduled) == midnight_ms, job
                scope = dict(STATS_AUTHORITY="real", STATS_PROJECT=project, STATS_ORG=JOURNAL["org_id"](int(project)))
                paid = fixture.read(**scope)
                cutoff_ns = str(midnight_ms * 1000000)
                assert (paid["cutoff_ns"], paid["event_count"]) == (cutoff_ns, {"1": 4, "2": 1}[project]), paid
                if project == "1":
                    assert fixture.read("evt_Silent", **scope)["cutoff_ns"] == cutoff_ns
            first = [query for project, user, query in scoped_requests if project == "1" and user == "bind_field_stats"]
            second = [query for project, user, query in scoped_requests if project == "2" and user == "bind_field_stats"]
            assert len(scoped_requests) == 4 and len(first) == 3 and len(second) == 1
            assert sum(f"event_id IN ({event})" in sql for sql in first) == 1
            print("PASS production worker recovered two UTC schedules and ran scoped fresh-process attempts; "
                  "retry reused the first published event at the original cutoff", flush=True)

            def verify_retirement():
                enqueue(1, 1, "already-retired-project")
                await_value(schedules, lambda rows: rows == [schedule(2)], seconds=38)
                assert len(scoped_requests) == 4
                print("PASS owner-authorized tombstone discarded queued work and unscheduled only the retired project", flush=True)

            yield verify_retirement


def verify_real(fixture, event, worker_binary, work):
    db, ch, cutoff = fixture.db, fixture.ch, fixture.cutoff
    real = {"STATS_AUTHORITY": "real"}
    foreign = dict(real, STATS_PROJECT="2", STATS_ORG=JOURNAL["org_id"](2))
    db.query("DELETE FROM field_stats_heads")
    baseline = fixture.query_log_count()
    assert fixture.read(**real) is None
    finish(fixture.start(STATS_AUTHORITY="real", STATS_PROJECT="2"), "matching project and organization")
    lock_snapshot = "SELECT * FROM public.field_stats_lock_deletion_snapshot(1)"
    db.query(lock_snapshot, "bind_api", error="42501")
    assert db.query(lock_snapshot, WORKER) == ""
    assert db.query(JOURNAL["scoped"](2, lock_snapshot), WORKER) == ""
    db.query("SELECT * FROM public.deletion_project_epochs", WORKER, error="42501")
    db.query("DELETE FROM public.deletion_project_epochs WHERE project_id = 2")
    for command in ("read", "first"):
        finish(fixture.start(command=command, **foreign), "deletion journal is unavailable for the authorized project")
    db.query("INSERT INTO public.deletion_project_epochs (project_id, org_id) SELECT id, org_id FROM projects WHERE id = 2")
    assert fixture.query_log_count() == baseline

    assert db.query(journal_sql(1, 1, "record_ids", [4, MAX_SEQ]), WORKER) == "1"
    with proxy(ch, event) as (url, _, _, seen):
        fixture.refresh(("published", "published"), command="first", endpoint=url)
        assert len(seen) == 2 and f"rec_seq NOT IN (4,{MAX_SEQ})" in seen[0], seen
        fixture.refresh(("current", "current"), command="first", endpoint=url)
        assert len(seen) == 2, seen
    assert fixture.read(**real)["event_count"] == 4
    print("PASS scoped inline first run used the real journal's exact UInt64 exclusions and reused the published heads")

    with proxy(ch, event, hold=True) as (url, arrived, release, _):
        with fixture.start(command="first", endpoint=url, until=cutoff + 1) as stale:
            try:
                assert arrived.wait(5)
                assert db.query(journal_sql(1, 2, "record_ids", [2]), WORKER) == "2"
                assert fixture.read(**real) is None
            finally:
                release.set()
            finish(stale, "field statistics authority changed during refresh")
    assert fixture.read(**real) is None
    fixture.refresh(("published", "current"), until=cutoff + 1, command="first")
    paid = fixture.read(**real)
    assert paid["event_count"] == 4
    amount = paid["fields"]["fld_Amount"]
    assert (amount["minimum"], amount["maximum"], amount["distinct_count"]) == ("9", str(WIDE + 42), 2)

    with held_transaction(db, "SELECT revision FROM public.field_stats_sources WHERE project_id = 1 FOR UPDATE") as commit:
        with fixture.start(until=cutoff + 2, **real) as publishing:
            publisher = await_blocked(db, "publish_field_stats")
            with journal_writer(db, 3, [2000]) as writer:
                await_blocked(db, "deletion_append_request", blocker=publisher)
                commit()
                assert finish(publishing).splitlines()[0] == "evt_Paid:published"
                assert finish(writer) == "3"
    assert fixture.read(**real) is None
    finish(fixture.start(until=cutoff + 2, command="first"))

    paid = fixture.read(**real)
    with held_transaction(db, "LOCK TABLE public.field_stats IN ACCESS EXCLUSIVE MODE") as commit:
        with fixture.start(command="read", **real) as reading:
            reader = await_blocked(db, "read_field_stats")
            with journal_writer(db, 4, [2001]) as writer:
                await_blocked(db, "deletion_append_request", blocker=reader)
                commit()
                assert json.loads(finish(reading)) == paid
                assert finish(writer) == "4"
    assert fixture.read(**real) is None
    print("PASS real journal append fences a held aggregate and waits behind both PostgreSQL publication and cached read")

    with verify_daily(fixture, event, worker_binary, work) as verify_retirement:
        verify_pending(fixture, foreign, real)
        verify_retirement()


def verify_pending(fixture, foreign, real):
    db = fixture.db
    cutoff = int(fixture.read(**foreign)["cutoff_ns"]) + 1
    assert db.query(journal_sql(2, 10, "record_ids", [*range(1023), MAX_SEQ]), WORKER) == "1"
    assert finish(fixture.start(command="first", until=cutoff, **foreign)) == "evt_Paid:published"
    assert fixture.read(**foreign)["event_count"] == 0
    assert db.query(journal_sql(2, 11, "record_ids", [1023]), WORKER) == "2"
    baseline = fixture.query_log_count()
    for command in ("read", "first"):
        finish(fixture.start(command=command, until=cutoff, **foreign), "exceeds 1024 record identities")
    pending = journal_sql(1, 5, "actor", value_digest="a" * 64)
    with held_transaction(db, pending, WORKER) as commit:
        with fixture.start(command="read", **real) as reading:
            await_blocked(db, "field_stats_lock_deletion_snapshot")
            commit()
            finish(reading, "deletion resolution is pending")
    finish(fixture.start(command="first"), "deletion resolution is pending")
    assert db.query(journal_sql(2, 12, "field", field_id="fld_Amount", value_digest="b" * 64), WORKER) == "3"
    finish(fixture.start(command="read", **foreign), "deletion resolution is pending")
    owner = "00000000-0000-0000-0001-000000000001"
    db.query(f"INSERT INTO public.users(id) VALUES ('{owner}'); INSERT INTO public.memberships VALUES "
             f"('{JOURNAL['org_id'](1)}', '{owner}', 'owner', CURRENT_TIMESTAMP)")
    tombstone = JOURNAL["scoped"](1, f"""
        SELECT outcome, deletion_epoch FROM public.deletion_submit_project(
          1, '{owner}', floor(extract(epoch FROM now()))::bigint,
          '{{"request_id":"00000000-0000-0000-0002-000000000001"}}', NULL, NULL)
    """)
    assert db.query(tombstone, "bind_api") == "accepted|6"
    for command in ("read", "first"):
        finish(fixture.start(command=command, **real), "project is deleted")
    assert fixture.query_log_count() == baseline
    print("PASS absent, oversized, pending actor/field, and deleted decisions fail closed under the worker role")


def main():
    meshc = os.environ.get("MESHC", str(ROOT / ".build/toolchain/bin/meshc"))
    with TemporaryDirectory(prefix="bind-t61-worker-") as scratch:
        work = Path(scratch)
        binary = work / "fixture"
        worker_binary = work / "worker"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)
        subprocess.run([meshc, "build", ROOT / "services/worker", "-o", worker_binary], check=True, timeout=120)
        ch_dir = work / "clickhouse"
        ch_dir.mkdir()
        engine = native_clickhouse(ch_dir) if os.environ.get("CLICKHOUSE_BIN") else clickhouse()
        with PG["POSTGRES"](work) as db, engine as ch:
            PG["bootstrap"](db)
            second = int(time.time()) // 86400 * 86400 - 60
            event = seed(db, ch, second)
            print(f"PostgreSQL {db.query('SHOW server_version')} · ClickHouse {ch.execute('SELECT version()')}", flush=True)
            fixture = Fixture(binary, db, ch, second)
            verify(fixture, second, event)
            verify_real(fixture, event, worker_binary, work)
            db.query("DELETE FROM projects WHERE id = 1")
            assert db.query("SELECT count(*) FROM field_stats_heads WHERE project_id = 1") == "0"
            for migration in (AUTHORITY_MIGRATION, MIGRATION):
                db.query((ROOT / f"db/migrations/postgres/{migration}.down.sql").read_text(), "bind_migrator")
            for migration in (MIGRATION, AUTHORITY_MIGRATION):
                db.query((ROOT / f"db/migrations/postgres/{migration}.up.sql").read_text(), "bind_migrator")
            assert db.query("SELECT count(*) FROM field_stats_heads") == "0"
            assert db.query(JOURNAL["scoped"](2, "SELECT decision FROM public.field_stats_lock_deletion_snapshot(2)"),
                            WORKER) == "pending"
            print("PASS project cascade and migration down/up")


if __name__ == "__main__":
    main()
