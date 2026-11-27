"""Install progress assertions for the disposable native pipeline in process.py."""

from datetime import datetime, timezone
from hashlib import sha256
import json
from pathlib import Path
import secrets
import sys
import time
from types import SimpleNamespace
from uuid import uuid4

from psycopg.types.json import Jsonb

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "services/api/tests"))
from verify_install import (  # noqa: E402
    api_environment, api_process, call, expect_frame, expect_idle, expect_rejection, path, socket_at, status,
)


def provision(fixture):
    migration, = (ROOT / "db/migrations/postgres").glob("*_membership_discovery.up.sql")
    fixture.execute(migration.read_text())
    fixture.execute("""
        GRANT SELECT, UPDATE ON sessions TO bind_api;
        GRANT SELECT ON organizations, memberships, projects TO bind_api;
        INSERT INTO organizations (slug, name) VALUES ('other', 'Other');
        INSERT INTO projects (org_id, slug, name)
            SELECT id, 'second', 'Second' FROM organizations WHERE slug = 'other';
        INSERT INTO projects (org_id, slug, name)
            SELECT id, 'deleted', 'Deleted' FROM organizations WHERE slug = 'other';
        INSERT INTO loader_raw_project_states VALUES (2, false), (3, false);
    """)
    fixture.execute("INSERT INTO loader_raw_snapshots VALUES (44, %s)", (Jsonb({
        str(project): {"registry_empty": True, "logs_retention_days": 17} for project in (1, 2, 3)
    }),))
    keys, cookies = [], []
    for project, key_id in ((2, "server02"), (3, "server03")):
        key = f"bsk_{key_id}_{secrets.token_hex(22)}"
        fixture.execute("""
            INSERT INTO ingest_keys (key_id, key_hash, project_id, key_type, slot)
            VALUES (%s, %s, %s, 'server', 1)
        """, (key_id, sha256(key.encode()).digest(), project))
        keys.append(key)
    for org in ("fixture", "other"):
        user, = fixture.select("INSERT INTO users DEFAULT VALUES RETURNING id")[0]
        token = secrets.token_bytes(32)
        fixture.execute("""
            INSERT INTO memberships (org_id, user_id, role) SELECT id, %s, 'owner' FROM organizations WHERE slug = %s
        """, (user, org))
        fixture.execute("INSERT INTO sessions (token_hash, user_id) VALUES (%s, %s)", (sha256(token).digest(), user))
        cookies.append(f"__Host-bind_session={token.hex()}")
    return keys, cookies


def verify_install_progress(args, fixture, gateway_port, retry_gateway, aws, gateway, write):
    ingest = gateway["ingest"]
    eventually = write["eventually"]
    (second_key, deleted_key), (first_cookie, second_cookie) = provision(fixture)
    for key in (second_key, deleted_key):
        eventually("tenant ingest key snapshot", lambda: ingest.request(gateway_port, {}, key=key)[0] == 400)
    fixture.open_target()
    api_port, ws_port = ingest.port(), ingest.port()
    db = SimpleNamespace(url=lambda role, _: f"postgres://{role}:{fixture.password}@127.0.0.1:{fixture.pg_port}/postgres")

    def first_record(project, cookie, expected=200):
        _, body = status(call(api_port, "GET", path(project), cookie=cookie), expected)
        return body["first_record"] if expected == 200 else None

    def unit_for_batch(batch_id):
        return fixture.select("""
            SELECT unit.first_ordinal, batch.ordinal, unit.settled_at IS NOT NULL
            FROM batches_seen AS batch JOIN loader_unit_segments AS segment ON segment.ordinal = batch.ordinal
            JOIN loader_units AS unit USING (shard_id, first_ordinal)
            JOIN loader_write_requests USING (shard_id, first_ordinal)
            WHERE batch_id = %s
        """, (batch_id,))

    now = time.time_ns()
    credential = "bsk_Example1_" + secrets.token_hex(22)
    batch = ingest.payload(records=[
        {"ts": str(now - 40 * 86_400_000_000_000), "severity": 9, "body": "expired"},
        {"ts": str(now - 60_000_000_000), "severity": 9,
         "body": {"message": ["ready", credential], "session": first_cookie},
         "shape": {"kind": "matched", "file": "untrusted.ts", "line": 9},
         "callsite": {"file": "untrusted.ts", "line": 9}},
        {"ts": str(now), "severity": 9, "body": "later eligible"},
    ])
    with api_process(args.api, api_environment(fixture.scratch, db, ws_port), api_port), \
         socket_at(ws_port, 1, first_cookie) as first, socket_at(ws_port, 2, second_cookie) as second, \
         socket_at(ws_port, 3, second_cookie) as deleted:
        for ws in (first, second, deleted):
            expect_frame(ws, None)
        expect_rejection(ws_port, 1, second_cookie)
        expect_rejection(ws_port, 2, first_cookie)
        first_record(1, second_cookie, 404)
        first_record(2, first_cookie, 404)
        with fixture.dispatcher(args.dispatcher):
            ingest.assert_status(ingest.request(gateway_port, batch), 200)
            accepted = time.monotonic()
            try:
                wire = first.recv(timeout=5)
            except TimeoutError as error:
                units = fixture.select("SELECT first_ordinal, settled_at IS NOT NULL FROM loader_units")
                requests = fixture.select("SELECT first_ordinal FROM loader_write_requests")
                attempts = fixture.select("SELECT first_ordinal, state FROM loader_write_attempts")
                marks = fixture.select("SELECT first_ordinal, table_name FROM loader_unit_marks")
                raise AssertionError(f"No install frame in 5 seconds. Units {units}, requests {requests}, "
                                     f"attempts {attempts}, marks {marks}") from error
            delay = time.monotonic() - accepted
            assert delay < 5, delay
            assert credential not in wire and first_cookie not in wire, "install frame leaked a credential"
            frame = json.loads(wire)
            (segment, index, number, boot), = fixture.select("""
                SELECT p.segment_id, p.record_index, s.segment_no, s.boot_id
                FROM project_install_progress AS p JOIN loader_segments AS s ON s.ordinal = p.segment_id
                WHERE p.project_id = 1
            """)
            assert index == 1
            slot = fixture.scratch / "install.slot"
            key = gateway["fence"].slot(f"segments/0/loader-process-check/{boot}/", number)
            aws("get-object", "--key", key, str(slot))
            rows, _ = gateway["decoded"](slot.read_bytes())
            source = rows[index]
            assert credential not in json.dumps(source), "gateway slot leaked a credential"
            seconds, nanos = divmod(int(source["observed_ts"]), 1_000_000_000)
            received = datetime.fromtimestamp(seconds, timezone.utc).replace(microsecond=nanos // 1000)
            body = source["body"]
            body["session"] = body["session"].replace(first_cookie, "<redacted>")
            sample = {"received_at": received.isoformat(timespec="microseconds").replace("+00:00", "Z"),
                      "service": "mobile", "env": "production", "release": "v1.2.3", "severity": 9,
                      "body": body, "shape": {"kind": "unmatched"}}
            assert frame == {"type": "install", "first_record": sample}
            assert first_record(1, first_cookie) == sample
            assert first_record(2, second_cookie) is None
            expect_idle(second, 0.2)
            assert fixture.writer.sql("SELECT rec_seq FROM logs WHERE project_id = 1 ORDER BY rec_seq") == (
                f"{(segment << 24) + 1}\n{(segment << 24) + 2}"
            )
            assert fixture.select("SELECT table_name FROM loader_unit_marks") == [("logs",)]
            assert fixture.select("SELECT record_count FROM usage_ledger WHERE project_id = 1") == [(2,)]
            print(f"PASS exact prepared membership, scrubbed JSON and gateway receive time, WebSocket in {delay:.3f}s", flush=True)

            fixture.execute("""
                CREATE FUNCTION block_install_fixture() RETURNS trigger LANGUAGE plpgsql AS $$
                BEGIN RAISE EXCEPTION 'install fixture blocked publication'; END;
                $$;
                CREATE TRIGGER block_install_fixture BEFORE INSERT ON project_install_progress
                    FOR EACH ROW WHEN (NEW.project_id = 2) EXECUTE FUNCTION block_install_fixture();
            """)
            oversized = ingest.payload(service="worker", release="", records=[
                {"ts": str(time.time_ns()), "severity": 13, "body": "🙂" * 1100},
                {"ts": str(time.time_ns()), "severity": 13, "body": "small but later"},
            ])
            ingest.assert_status(ingest.request(gateway_port, oversized, key=second_key), 200)
            loader_log = fixture.scratch / f"{args.loader.name}.log"
            eventually("publication failure after ClickHouse acknowledgement", lambda:
                       "install fixture blocked publication" in loader_log.read_text())
            (first_ordinal, _, settled), = unit_for_batch(oversized["batch_id"])
            assert not settled
            assert fixture.select("SELECT first_finished_at FROM loader_units WHERE first_ordinal = %s",
                                  (first_ordinal,)) == [(None,)]
            assert fixture.select("SELECT record_count FROM usage_ledger WHERE project_id = 2") == []
            assert first_record(2, second_cookie) is None
            assert fixture.writer.sql("SELECT count() FROM logs WHERE project_id = 2") == "2"
            expect_idle(second, 0.2)
            fixture.execute("DROP TRIGGER block_install_fixture ON project_install_progress")
            record = json.loads(second.recv(timeout=5))["first_record"]
            assert record["body"] == "<omitted>" and record["release"] is None
            assert record["service"] == "worker" and record["severity"] == 13
            assert record["shape"] == {"kind": "unmatched"}
            assert first_record(2, second_cookie) == record
            assert fixture.writer.sql("SELECT count() FROM logs WHERE project_id = 2") == "2"
            assert fixture.select("SELECT record_index FROM project_install_progress WHERE project_id = 2") == [(0,)]
            expect_idle(first, 0.2)
            with retry_gateway() as retry_port:
                ingest.assert_status(ingest.request(retry_port, batch), 200)
            eventually("batch replay is settled as a duplicate", lambda: fixture.select("""
                SELECT 1 FROM loader_units WHERE settled_at IS NOT NULL AND drop_counts = '[3,0,0,0,0]'
            """))
            assert first_record(1, first_cookie) == sample
            print("PASS two tenant-specific WebSockets, bounded first winner, rollback and replay without duplicate writes", flush=True)

        to_delete = ingest.payload(records=[{"ts": str(time.time_ns()), "severity": 9, "body": "deleted"}])
        ingest.assert_status(ingest.request(gateway_port, to_delete, key=deleted_key), 200)
        (_, _, settled), = eventually("prepared log for pending deletion", lambda: unit_for_batch(to_delete["batch_id"]))
        assert not settled
        org, = fixture.select("SELECT id FROM organizations WHERE slug = 'other'")[0]
        for project in (2, 3):
            with fixture.connection("bind_worker") as conn:
                conn.execute("SELECT set_config('bind.org_id', %s, true), set_config('bind.project_id', %s, true)",
                             (str(org), str(project)))
                conn.execute("SELECT deletion_append_request(%s, %s, '{\"kind\":\"project\"}'::jsonb)", (project, uuid4()))
        expect_frame(second, None)
        assert first_record(2, second_cookie) is None
        with fixture.dispatcher(args.dispatcher):
            eventually("settlement after the project was deleted", lambda: unit_for_batch(to_delete["batch_id"])[0][2])
            assert fixture.writer.sql("SELECT count() FROM logs WHERE project_id = 3") == "0"
            assert fixture.select("SELECT record_count FROM usage_ledger WHERE project_id = 3") == []
            assert fixture.select("SELECT project_id FROM project_install_progress") == [(1,)]
            assert first_record(3, second_cookie) is None
            expect_idle(deleted, 0.2)
            assert first_record(1, first_cookie) == sample
            print("PASS deletion between manifest and finish suppresses the sample, and deletion clears an existing sample", flush=True)
