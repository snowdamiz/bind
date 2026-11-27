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
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Event, Thread
import time
from urllib.request import Request, urlopen

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.path[:0] = [str(ROOT / "services/api/dashboard_query/tests"), str(ROOT / "services/api/tests")]
from native_clickhouse import CHClient, config

PG = runpy.run_path(str(ROOT / "db/tests/migrations/event_visibility/verify.py"))
MIGRATION = "20261127020947_field_stats"
WIDE = 9_007_199_254_740_993
PRIVATE = "private-fixture-value@example.invalid"


@contextmanager
def native_clickhouse(directory):
    binary = Path(os.environ["CLICKHOUSE_BIN"]).resolve(strict=True)
    path, endpoint = config(directory)
    log_path = directory / "clickhouse.log"
    with log_path.open("w") as log, subprocess.Popen(
        [binary, "server", "--config-file", path], cwd=directory, stdout=log, stderr=log
    ) as server:
        try:
            client = CHClient(endpoint, "default", "", timeout=3)
            deadline = time.monotonic() + 25
            while server.poll() is None and time.monotonic() < deadline:
                try:
                    client.execute("SELECT 1")
                    break
                except OSError:
                    time.sleep(0.15)
            else:
                raise RuntimeError(log_path.read_text()[-8000:])
            client.execute("CREATE DATABASE bind ENGINE Atomic")
            migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
            migrate["migrate_clickhouse"](migrate["ClickHouse"](endpoint, "bind", "default", ""),
                                          migrate["read_migrations"]("clickhouse", migrate["CLICKHOUSE_FILENAME"]))
            yield client
        finally:
            if server.poll() is None:
                server.terminate()
                try:
                    server.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    server.kill()
                    server.wait(timeout=5)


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
    published = int(db.query("SELECT generation FROM event_generations WHERE published"))
    pending = int(db.query("SELECT generation FROM event_generations WHERE NOT published"))
    ch.execute("CREATE USER fixture_stats IDENTIFIED WITH no_password DEFAULT ROLE bind_field_stats_role")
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
    ]
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)), user="fixture_seed")
    return event


@contextmanager
def proxy(ch, event, *, hold=False, fault=None):
    """Pause the real aggregate after ClickHouse reads, before Mesh can publish."""
    arrived, release = Event(), Event()
    seen, errors = [], []

    class Forward(BaseHTTPRequestHandler):
        def do_POST(self):
            sql = self.rfile.read(int(self.headers["Content-Length"]))
            try:
                headers = {name: self.headers[name] for name in ("X-ClickHouse-User", "X-ClickHouse-Key")
                           if name in self.headers}
                request = Request(ch.url + self.path, sql, headers)
                with urlopen(request, timeout=8) as response:
                    data, status = response.read(), response.status
                seen.append(sql.decode())
                if f"event_id IN ({event})".encode() in sql:
                    arrived.set()
                    if hold and not release.wait(8):
                        raise TimeoutError("test did not release held statistics")
                    if fault == "malformed":
                        payload = json.loads(data)
                        del payload["data"][0]["f34_cardinality"]
                        data = json.dumps(payload).encode()
                    if fault == "http":
                        data, status = b"fixture transport failure", 503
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


def verify(binary, db, ch, second, event):
    cutoff = (second + 2) * 10**9
    later = cutoff + 10**9

    def start(*, until=cutoff, endpoint=ch.url, command="refresh", name="evt_Paid", **extra):
        return subprocess.Popen([binary], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                env=dict(os.environ, STATS_PG=db.url("bind_worker", "bind_test"),
                                         STATS_CH=endpoint, STATS_CUTOFF=str(until), STATS_COMMAND=command,
                                         STATS_EVENT=name, **extra))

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

    def read(name="evt_Paid", **extra):
        return json.loads(finish(start(command="read", name=name, **extra)))

    def refresh(expected, **options):
        output = finish(start(**options))
        assert output.splitlines() == [f"evt_{kind}:{result}" for kind, result in zip(("Paid", "Silent"), expected)], output

    def query_log_count():
        ch.execute("SYSTEM FLUSH LOGS")
        return int(ch.execute("SELECT count() FROM system.query_log WHERE type = 'QueryFinish' "
                              "AND initial_user = 'fixture_stats' AND query_kind = 'Select'"))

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


def main():
    meshc = os.environ.get("MESHC", str(ROOT / ".build/toolchain/bin/meshc"))
    with TemporaryDirectory(prefix="bind-t61-worker-") as scratch:
        work = Path(scratch)
        binary = work / "fixture"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)
        ch_dir = work / "clickhouse"
        ch_dir.mkdir()
        with PG["POSTGRES"](work) as db, native_clickhouse(ch_dir) as ch:
            PG["bootstrap"](db)
            second = int(time.time()) - 60
            event = seed(db, ch, second)
            print(f"PostgreSQL {db.query('SHOW server_version')} · ClickHouse {ch.execute('SELECT version()')}", flush=True)
            verify(binary, db, ch, second, event)
            db.query("DELETE FROM projects WHERE id = 1")
            assert db.query("SELECT count(*) FROM field_stats_heads WHERE project_id = 1") == "0"
            db.query((ROOT / f"db/migrations/postgres/{MIGRATION}.down.sql").read_text(), "bind_migrator")
            db.query((ROOT / f"db/migrations/postgres/{MIGRATION}.up.sql").read_text(), "bind_migrator")
            assert db.query("SELECT count(*) FROM field_stats_heads") == "0"
            print("PASS project cascade and migration down/up")


if __name__ == "__main__":
    main()
