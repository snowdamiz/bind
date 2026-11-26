#!/usr/bin/env python3
"""Exercise the assembled install routes with native Mesh and disposable PostgreSQL."""

from hashlib import sha256
import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory
import time

from websockets.exceptions import ConnectionClosed
from websockets.sync.client import connect

from verify_auth import ORIGIN, TEMPLATE, api_process, call, cors, open_port, status

ROOT = Path(__file__).resolve().parents[3]
FINISH = runpy.run_path(str(ROOT / "db/tests/migrations/load_finish/verify.py"))
INGEST = "https://ingest.bind.example"
COOKIES = [f"__Host-bind_session={byte * 64}" for byte in ("1", "2", "3")]
CREDENTIAL = "bsk_Example1_" + "A" * 43
RECEIVED = "2026-11-26T20:50:01.123+05:30"
INCARNATION = "30000000-0000-0000-0000-000000000001"
FIRST = {"received_at": "2026-11-26T15:20:01.123000Z", "service": "api", "env": "dev",
         "release": None, "severity": 9, "body": {"<redacted>": ["Bearer <redacted>", 2, None]},
         "shape": {"kind": "matched", "file": "src/index.ts", "line": 7}}
SECOND = {"received_at": FIRST["received_at"], "service": "worker", "env": "dev",
          "release": "test", "severity": 24, "body": "a second tenant", "shape": {"kind": "no_repo"}}


def path(project, suffix=""):
    return f"/v1/projects/{project}/onboarding/install{suffix}"


def provision(db):
    db.query("CREATE ROLE bind_migrator LOGIN; CREATE ROLE bind_api LOGIN; "
             "CREATE ROLE bind_loader LOGIN; CREATE ROLE bind_gateway LOGIN; "
             "CREATE ROLE bind_load_dispatcher LOGIN", database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    db.query("ALTER ROLE bind_api SET log_statement = 'all'", database="postgres")
    migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
    db_url = db.url("bind_migrator", "bind_test")
    os.environ["PATH"] = os.pathsep.join([str(db.bin), os.environ["PATH"]])
    pairs = migrate["postgres_pairs"]()
    migrate["migrate_postgres"](db_url, pairs)
    up, down = next(pair for pair in pairs if "_install_progress." in pair[0].filename)
    subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f",
                    ROOT / "db/migrations/postgres" / down.filename, "-f",
                    ROOT / "db/migrations/postgres" / up.filename], check=True, timeout=20)
    db.query("""
        GRANT SELECT, UPDATE ON sessions TO bind_api;
        GRANT SELECT ON organizations, memberships, projects TO bind_api;
        INSERT INTO organizations (id, slug, name) VALUES
            ('10000000-0000-0000-0000-000000000001', 'one', 'One'),
            ('10000000-0000-0000-0000-000000000002', 'two', 'Two');
        INSERT INTO users (id)
            SELECT ('20000000-0000-0000-0000-00000000000' || id)::uuid FROM generate_series(1,3) AS t(id);
        INSERT INTO memberships (org_id, user_id, role) VALUES
            ('10000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000001', 'owner'),
            ('10000000-0000-0000-0000-000000000002', '20000000-0000-0000-0000-000000000002', 'viewer'),
            ('10000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000003', 'member');
        INSERT INTO projects (org_id, slug, name, access) VALUES
            ('10000000-0000-0000-0000-000000000001', 'first', 'First', 'restricted'),
            ('10000000-0000-0000-0000-000000000002', 'second', 'Second', 'org');
    """)
    for user, cookie in enumerate(COOKIES, 1):
        digest = sha256(bytes.fromhex(cookie.split("=", 1)[1])).hexdigest()
        db.query(f"""
            INSERT INTO sessions (token_hash, user_id)
            VALUES (decode('{digest}', 'hex'), '20000000-0000-0000-0000-00000000000{user}')
        """)


def observation(project, segment, index, received=RECEIVED, shape=None):
    sample = FIRST if project == 1 else SECOND
    kind = shape or sample["shape"]["kind"]
    release = "NULL" if sample["release"] is None else f"'{sample['release']}'"
    body = {CREDENTIAL: [f"Bearer {CREDENTIAL}", 2, None]} if project == 1 else sample["body"]
    location = "'src/index.ts', 7" if kind == "matched" else "NULL, NULL"
    return (f"SELECT public.loader_observe_install_record({project}, {segment}, {index}, '{received}', "
            f"'{sample['service']}', '{sample['env']}', {release}, {sample['severity']}::smallint, "
            f"{FINISH['sql_json'](body)}, '{kind}', {location});")


def prepare_unit(db):
    flush = FINISH["register"](db, 1, "install-fixture")
    spec = FINISH["segment"]("install-fixture", 1, flush, 2)
    loader = FINISH["loader"]
    sql_json = FINISH["sql_json"]
    assert loader(db, "acquire_lease(1, 'install', 120000)") == "1"
    segment = int(loader(db, f"""pin_unit(1, 1, 7, '{{"1":30,"2":30}}', {sql_json([spec])})"""))
    batches = [[segment, 0, 1, "a", 1], [segment, 1, 2, "b", 1]]
    rows = [[segment, 0, 0, flush, "first", None], [segment, 1, 1, flush, "second", None]]
    loader(db, f"select_unit_batches(1, 1, {segment}, {sql_json(batches)})")
    loader(db, f"prepare_unit(1, 1, {segment}, '{INCARNATION}', {sql_json(rows)}, '[0,0,0,0,0]')")
    db.query(f"""
        INSERT INTO loader_write_targets
            (incarnation, endpoint, server_uuid, database_name, replica_name, logs_path, events_path,
             reader_user, writer_user, qualification, frozen)
        VALUES ('{INCARNATION}', 'http://127.0.0.1:1', gen_random_uuid(), 'bind', 'fixture',
                '/logs', '/events', 'reader', 'writer', 'fixture', false);
        INSERT INTO loader_write_shards VALUES (1, '{INCARNATION}');
    """)
    assert loader(db, "request_write(1, 1, 'install')") == "f"
    # The dispatcher gate covers how ClickHouse supplies the exact observed membership.
    observed = db.query(f"SELECT jsonb_object_agg(partition_day, rec_seqs) FROM loader_unit_parts "
                        f"WHERE first_ordinal = {segment} AND table_name = 'logs'")
    db.query(f"SELECT loader_write_mark('{INCARNATION}', 1, 1, 1, 'install', {segment}, 0, 'logs', '{observed}')",
             "bind_load_dispatcher")
    db.query(observation(1, segment, 0), "bind_loader", error="55000")
    evidence = FINISH["evidence"]([[230, False], [211, False]], [FINISH["counters"](1, 1), FINISH["counters"](2, 1)])
    finish = FINISH["finish_sql"](1, 1, segment, INCARNATION, {str(segment): evidence})
    assert db.query(finish, "bind_loader") == "2|0"
    db.query(observation(1, segment, 1), "bind_loader", error="55000")
    db.query(observation(2, segment, 0), "bind_loader", error="55000")
    db.query(observation(1, segment, 0), "bind_api", error="42501")
    db.query("UPDATE project_install_progress SET body = 'null'", "bind_loader", error="42501")
    for invalid in ("2026-11-26 15:20:01.123+00", "2026-02-30T15:20:01Z",
                    "2026-11-26T24:00:00Z", "2026-11-26T15:20:01+01:70"):
        db.query(observation(1, segment, 0, invalid), "bind_loader", error="22007" if "02-30" not in invalid else "22008")
    db.query(observation(1, segment, 0, shape="invalid"), "bind_loader", error="23514")
    print("PASS committed-loader provenance, row identity, write grants, and timestamp and shape validation", flush=True)
    return segment


def api_environment(work, db, ws_port):
    mail_token = work / "email-token"
    mail_token.write_text("fixture-token")
    return {
        **{key: value for key, value in os.environ.items() if not key.startswith("BIND_")},
        "BIND_APP_ORIGIN": ORIGIN,
        "BIND_AUTH_DATABASE_URL": db.url("bind_api", "bind_test"),
        "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE),
        "BIND_AUTH_EMAIL_SENDER": "login@bind.example",
        "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example",
        "BIND_AUTH_POSTMARK_ENDPOINT": "http://127.0.0.1:1/email",
        "BIND_AUTH_POSTMARK_TOKEN_FILE": str(mail_token),
        "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576",
        "BIND_INGEST_ORIGIN": INGEST,
        "BIND_INSTALL_WS_PORT": str(ws_port),
    }


def socket_at(port, project, cookie, origin=ORIGIN, *, suffix="/live", extra_headers=()):
    headers = list(extra_headers)
    if cookie:
        headers.append(("cOoKiE", f"other=fixture; {cookie}"))
    if origin is not None:
        headers.append(("oRiGiN", origin))
    return connect(f"ws://127.0.0.1:{port}{path(project, suffix)}", additional_headers=headers,
                   proxy=None, open_timeout=5, close_timeout=2)


def expect_rejection(port, project, cookie, *args, **kwargs):
    with socket_at(port, project, cookie, *args, **kwargs) as ws:
        try:
            message = ws.recv(timeout=3)
        except ConnectionClosed as exc:
            assert exc.rcvd and exc.rcvd.code == 1008, exc
        else:
            raise AssertionError(f"refused WebSocket sent data: {message!r}")


def expect_frame(ws, record, timeout=5):
    frame = ws.recv(timeout=timeout)
    assert json.loads(frame) == {"type": "install", "first_record": record}, frame
    assert CREDENTIAL not in frame


def expect_idle(ws, seconds):
    try:
        message = ws.recv(timeout=seconds)
    except TimeoutError:
        return
    raise AssertionError(f"unexpected frame: {message!r}")


def verify(http_port, ws_port, db, log, segment):
    def get(project, cookie, expected, record=None, origin=ORIGIN):
        headers, body = status(call(http_port, "GET", path(project), cookie=cookie, origin=origin), expected)
        if origin == ORIGIN:
            cors(headers)
        else:
            assert "access-control-allow-origin" not in headers
        if expected == 200:
            assert body == {"ingest_origin": INGEST, "first_record": record}, body
            assert headers["content-type"] == "application/json", headers
        else:
            assert set(body) == {"error"} and set(body["error"]) == {"code", "message", "fix"}, body

    get(1, None, 401)
    headers, _ = status(call(http_port, "GET", path(1), headers={"Authorization": f"Bearer {CREDENTIAL}"}), 401)
    cors(headers)
    get(1, COOKIES[1], 404)
    get(1, COOKIES[2], 404)
    get(4294967296, COOKIES[0], 404)
    get(1, COOKIES[0], 200, origin="https://other.bind.example")
    get(2, COOKIES[1], 200)
    get(1, COOKIES[0], 200)

    for project, cookie, origin in [(1, None, ORIGIN), (1, COOKIES[1], ORIGIN), (1, COOKIES[2], ORIGIN),
                                    (1, COOKIES[0], None), (1, COOKIES[0], "null"),
                                    (1, COOKIES[0], ORIGIN + "/"), (1, COOKIES[0], ORIGIN + ".example")]:
        expect_rejection(ws_port, project, cookie, origin)
    expect_rejection(ws_port, "01", COOKIES[0])
    expect_rejection(ws_port, 1, None, extra_headers=[("Authorization", f"Bearer {CREDENTIAL}")])
    expect_rejection(ws_port, 1, COOKIES[0], suffix="/live/")
    expect_rejection(ws_port, 1, COOKIES[0], extra_headers=[("Origin", ORIGIN)])
    print("PASS HTTP auth and CORS, mixed-case WebSocket headers, exact origin and path, and two-tenant authorization",
          flush=True)

    def reads():
        return log.read_text().count("FROM public.project_install_progress WHERE project_id")

    with socket_at(ws_port, 1, COOKIES[0]) as first, socket_at(ws_port, 1, COOKIES[0]) as second:
        expect_frame(first, None)
        expect_frame(second, None)
        before = reads()
        expect_idle(first, 2.5)
        polls = reads() - before
        assert 2 <= polls <= 3, polls
        with socket_at(ws_port, 2, COOKIES[1]) as other:
            expect_frame(other, None)
            with subprocess.Popen(db.psql("bind_loader", "bind_test"), stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, text=True) as writer:
                writer.stdin.write("BEGIN;\n" + observation(1, segment, 0) + "\n\\echo PENDING\n")
                writer.stdin.flush()
                assert writer.stdout.readline().strip() == "t"
                assert writer.stdout.readline().strip() == "PENDING"
                get(1, COOKIES[0], 200)
                expect_idle(first, 1.1)
                deadline = time.monotonic() + 5
                writer.stdin.write("COMMIT;\n\\q\n")
                writer.stdin.flush()
                assert writer.wait(timeout=5) == 0
            expect_frame(first, FIRST, max(0, deadline - time.monotonic()))
            expect_frame(second, FIRST, max(0, deadline - time.monotonic()))
            assert time.monotonic() < deadline
            expect_idle(other, 1.1)
            assert db.query(observation(1, segment, 0), "bind_loader") == "f"
            assert db.query(observation(2, segment, 1), "bind_loader") == "t"
            expect_frame(other, SECOND)
            expect_idle(first, 1.1)
            get(1, COOKIES[0], 200, FIRST)
            get(2, COOKIES[1], 200, SECOND)
            expect_rejection(ws_port, 1, COOKIES[1])
    time.sleep(1.2)
    before = reads()
    time.sleep(1.2)
    assert reads() == before, "polling continued without subscribers"
    # An empty tenant setting gives the real non-owner API login zero rows.
    assert db.query("SELECT count(*) FROM project_install_progress", "bind_api") == "0"
    assert db.query("SELECT count(*) FROM project_install_progress") == "2"
    assert db.query(f"SELECT count(*) FROM project_install_progress WHERE body::text LIKE '%{CREDENTIAL}%'") == "0"
    with socket_at(ws_port, 1, COOKIES[0]) as reconnect:
        expect_frame(reconnect, FIRST)
    print("PASS shared one-second polling, isolation until commit, first-log fan-out, redaction, idle cleanup, and reconnect",
          flush=True)


def main():
    with TemporaryDirectory(prefix="bind-install-progress-") as directory:
        work = Path(directory)
        binary = work / "api"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api", "--output", binary],
                       cwd=ROOT, check=True, timeout=90)
        with FINISH["PG_FIXTURE"](work) as db:
            provision(db)
            segment = prepare_unit(db)
            http_port, ws_port = open_port(), open_port()
            with api_process(binary, api_environment(work, db, ws_port), http_port):
                verify(http_port, ws_port, db, work / "postgres.log", segment)


if __name__ == "__main__":
    main()
