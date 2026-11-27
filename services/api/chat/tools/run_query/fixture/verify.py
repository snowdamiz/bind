#!/usr/bin/env python3
"""Exercise the chat run_query package with disposable pinned engines."""

from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import runpy
import secrets
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread
import time
from urllib.parse import parse_qsl, urlsplit

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[5]
sys.path.insert(0, str(ROOT / "services/api/tests"))
from verify_auth import HIDDEN_ORG
from verify_logs import (
    CHClient, FOREIGN, PROJECT, USER_ID, VISIBLE_ORG, append_deletion, database, provision,
)
from lib.magiclink.tests.verify_http import ACCOUNTS, RETURN_TO, TOKENS

THREAD = "80000000-0000-4000-8000-000000000002"
OTHER_THREAD = "80000000-0000-4000-8000-000000000003"
OTHER_USER = "80000000-0000-4000-8000-000000000004"
PASSWORD = "run-query-local-fixture"
POSTGRES = "postgres@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328"
STORAGE = ROOT / "evals/storage"
DASHBOARD_FIXTURE = ROOT / "services/api/dashboard_query/tests"
sys.path.insert(0, str(DASHBOARD_FIXTURE))
dashboard_fixture = runpy.run_path(str(DASHBOARD_FIXTURE / "verify.py"))
EVENT, PRICE = dashboard_fixture["EVENT"], dashboard_fixture["PRICE"]
prepare_registry, seed_events = dashboard_fixture["prepare_registry"], dashboard_fixture["seed_events"]


def build(work):
    package = work / "fixture"
    package.mkdir()
    shutil.copyfile(HERE / "main.mpl.fixture", package / "main.mpl")
    manifest = (HERE / "mesh.toml").read_text().replace('path = "../.package"', f'path = {json.dumps(str(HERE.parent / ".package"))}')
    (package / "mesh.toml").write_text(manifest)
    binary = work / "run-query"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", binary],
                   cwd=work, check=True, timeout=120)
    return binary


@contextmanager
def postgres(work):
    if os.environ.get("PG_BINDIR"):
        with database(work) as pair:
            assert pair[1]("-c", "SHOW server_version").startswith("17.11")
            yield pair
        return
    name = f"bind-run-query-pg-{secrets.token_hex(5)}"
    run = ["docker", "run", "--detach", "--pull=never", "--name", name, "-p", "127.0.0.1::5432",
           "-e", "POSTGRES_HOST_AUTH_METHOD=trust", POSTGRES]
    try:
        subprocess.run(run, stdout=subprocess.DEVNULL, check=True, timeout=25)
        addr = subprocess.check_output(["docker", "port", name, "5432"], text=True, timeout=5).strip()
        url = f"postgresql://postgres@{addr}/postgres?sslmode=disable"
        pg = ["docker", "exec", "-i", name, "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", url.replace(addr, "127.0.0.1:5432")]
        deadline = time.monotonic() + 20
        while True:
            ready = subprocess.run([*pg, "-c", "SELECT 1"], capture_output=True, timeout=5)
            if ready.returncode == 0:
                break
            assert time.monotonic() < deadline, ready.stderr.decode()
            time.sleep(0.2)

        def sql(*arguments):
            files = [Path(arguments[i + 1]) for i, arg in enumerate(arguments) if arg == "-f"]
            if files:
                assert len(arguments) == 1 + 2 * len(files) and arguments[0] == "-1"
                payload = "BEGIN;\n" + "\n".join(file.read_text() for file in files) + "\nCOMMIT;\n"
                return subprocess.check_output(pg, input=payload, text=True, timeout=10).strip()
            return subprocess.check_output([*pg, *arguments], text=True, timeout=10).strip()

        assert sql("-c", "SHOW server_version").startswith("18.7 ")
        sql("-1", "-f", ACCOUNTS, "-f", TOKENS.with_suffix(".up.sql"), "-f", RETURN_TO.with_suffix(".up.sql"))
        sql("-c", f"INSERT INTO users(id) VALUES ('{USER_ID}')")
        yield url, sql
    finally:
        subprocess.run(["docker", "rm", "--force", "-v", name], stdout=subprocess.DEVNULL, check=True, timeout=25)


@contextmanager
def clickhouse():
    name = f"bind-run-query-ch-{secrets.token_hex(5)}"
    compose = ["docker", "compose", "-p", name, "-f", str(STORAGE / "docker-compose.yml")]
    try:
        subprocess.run([*compose, "up", "--detach", "--pull", "never", "--wait", "--wait-timeout", "55"],
                       check=True, timeout=65)
        address = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True, timeout=5).strip()
        ch = CHClient(f"http://{address}", user="default", password="", timeout=8)
        assert ch.execute("SELECT version()") == "26.3.72.6"
        migrations = runpy.run_path(str(ROOT / "scripts/migrate"))
        migrations["migrate_clickhouse"](
            migrations["ClickHouse"](ch.url.rstrip("/"), "bind", "default", ""),
            migrations["read_migrations"]("clickhouse", migrations["CLICKHOUSE_FILENAME"]),
        )
        yield ch
    finally:
        subprocess.run([*compose, "down", "--volumes", "--timeout", "5"], check=True, timeout=25)


def seed(ch, sql):
    provision(sql)
    now = datetime.now(timezone.utc).replace(second=0, microsecond=0)
    current = now - timedelta(seconds=60)
    ids = prepare_registry(sql, current)
    for migration in ("chat_threads", "dashboard_save_authority"):
        file, = (ROOT / "db/migrations/postgres").glob(f"*_{migration}.up.sql")
        sql("-1", "-f", file)
    sql("-c", f"""
      INSERT INTO users(id) VALUES ('{OTHER_USER}');
      INSERT INTO memberships(org_id,user_id,role) VALUES ('{HIDDEN_ORG}','{OTHER_USER}','viewer');
      INSERT INTO chat_threads(project_id,user_id,id,first_request_id) VALUES
        ({PROJECT},'{USER_ID}','{THREAD}',gen_random_uuid()),
        ({FOREIGN},'{OTHER_USER}','{OTHER_THREAD}',gen_random_uuid());
    """)
    for role, profile in (("bind_chat", "bind_chat_role"), ("bind_chat_long", "bind_chat_long_range_role")):
        ch.execute(f"CREATE USER {role} IDENTIFIED BY '{PASSWORD}' DEFAULT ROLE {profile}")
        ch.execute(f"GRANT {profile} TO {role}")
    ch.execute("CREATE USER logs_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    seed_events(ch, ids, current, current - timedelta(days=2))
    base = int(current.timestamp()) * 10**9
    stamp = current.strftime("%Y-%m-%d %H:%M:%S")

    def log(seq, service, body, ns=1, project=PROJECT):
        offset, nanos = divmod(ns, 10**9)
        second = (current + timedelta(seconds=offset)).strftime("%Y-%m-%d %H:%M:%S")
        return dict(project_id=int(project), rec_seq=seq, retention_days=30, service=service, body=body,
                    ts=f"{second}.{nanos:09}")

    cutoff_offset = 15 * 10**9 + 10
    rows = [log(2, "edge", "visible"), log(3, "edge", "deleted"),
            log(4, "edge", "cutoff", cutoff_offset), log(5, "edge", "foreign", project=FOREIGN),
            log(6, "edge", "last-before-cutoff", cutoff_offset - 1),
            log(7, "wide", "😂" * 500), log(8, "byte_sample", "é" * 600),
            log(9, "byte_sample", "é" * 600)]
    near_cutoff = dict(project_id=int(PROJECT), event_id=ids[0], template_id=ids[1], parser_version=1,
                       retention_days=396, env="production")
    event_rows = [near_cutoff | dict(ts=(current + timedelta(seconds=offset)).isoformat()[:19].replace("T", " "),
                                    rec_seq=seq, i01=amount)
                  for offset, seq, amount in ((10, 900, 6), (16, 901, 999))]
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" +
               "\n".join(map(json.dumps, event_rows)), user="logs_seed")
    ch.execute("INSERT INTO bind.logs FORMAT JSONEachRow\n" +
               "\n".join(json.dumps(row, ensure_ascii=False) for row in rows), user="logs_seed")
    ch.execute(f"""
        INSERT INTO bind.logs (project_id, ts, rec_seq, retention_days, service, body)
        SELECT {PROJECT}, toDateTime64('{stamp}', 9, 'UTC'), number + 100, 30, 'bulk', 'x'
        FROM numbers(5001)
    """, user="logs_seed")
    ch.execute(f"""
        INSERT INTO bind.logs (project_id, ts, rec_seq, retention_days, service, body)
        SELECT {PROJECT}, toDateTime64('{stamp}', 9, 'UTC'), number + 10000, 30, 'body_cap', repeat('z', 24000)
        FROM numbers(400)
    """, user="logs_seed")
    tenant = {"SQL_bind_project": PROJECT, "readonly": "1", "quota_key": PROJECT}
    assert ch.execute("SELECT getSetting('max_rows_to_read'), getSetting('max_result_rows')",
                      params=tenant, user="bind_chat", password=PASSWORD) == "1000000000\t5000"
    assert ch.execute(f"SELECT count() FROM bind.logs WHERE project_id = {FOREIGN}",
                      params=tenant, user="bind_chat", password=PASSWORD) == "0"
    return base + cutoff_offset


@contextmanager
def traced_clickhouse(ch):
    requests = []
    before_reply = {}

    class Relay(BaseHTTPRequestHandler):
        def do_POST(self):
            statement = self.rfile.read(int(self.headers["Content-Length"])).decode()
            params = dict(parse_qsl(urlsplit(self.path).query))
            login = self.headers["X-ClickHouse-User"]
            headers = {key: self.headers[key] for key in ("X-ClickHouse-Format",) if key in self.headers}
            status, body, returned = ch.raw(statement, params=params, user=login,
                                            password=self.headers["X-ClickHouse-Key"], headers=headers)
            requests.append((statement, params, login, status))
            callback = before_reply.pop("select", None) if not statement.startswith("EXPLAIN AST\n") else None
            if callback:
                callback()
            try:
                self.send_response(status)
                for name, value in returned.items():
                    if name.lower() == "x-clickhouse-exception-code":
                        self.send_header(name, value)
                self.end_headers()
                self.wfile.write(body.encode())
            except (BrokenPipeError, ConnectionResetError):
                pass

        def log_message(self, *_):
            pass

    with HTTPServer(("127.0.0.1", 0), Relay) as server:
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}/", requests, before_reply
        finally:
            server.shutdown()
            thread.join(timeout=12)


def verify(binary, url, sql, ch, cutoff):
    with traced_clickhouse(ch) as (endpoint, calls, before_reply):
        env = os.environ | dict(FIXTURE_DATABASE_URL=url.replace("//postgres@", "//bind_api@"),
                                FIXTURE_ORG=VISIBLE_ORG, FIXTURE_USER=USER_ID, FIXTURE_PROJECT=PROJECT,
                                FIXTURE_THREAD=THREAD, FIXTURE_CUTOFF=str(cutoff),
                                FIXTURE_CLICKHOUSE=endpoint, FIXTURE_PASSWORD=PASSWORD)

        def call(arguments, **options):
            calls.clear()
            process = subprocess.run([binary], env=env | options | {"FIXTURE_ARGUMENTS": json.dumps(arguments)},
                                     check=True, text=True, capture_output=True, timeout=18)
            return json.loads(process.stdout)

        def logical(statement, **options):
            return call({"purpose": "fixture", "sql": statement}, **options)

        def assert_error(result, code, path=None):
            assert result["code"] == code and "web" not in result and "model" not in result, result
            if path:
                assert result["path"] == path, result

        def assert_scoped(project=PROJECT):
            for _, params, login, _ in calls:
                assert login == "bind_chat", login
                assert params["SQL_bind_project"] == params["quota_key"] == project
                assert params["readonly"] == "1"

        def executed():
            return [request for request in calls if not request[0].startswith("EXPLAIN AST\n")]

        ir = {"kind": "scalar", "source": {"event": EVENT}, "time": {"range": "1h"},
              "measures": [{"name": "sales", "agg": "sum", "field": PRICE}],
              "filters": [{"field": "env", "op": "eq", "value": "production"}]}
        result = call({"ir": ir, "purpose": "fixture"})
        assert result["model"]["rows"] == [["63"]], result
        assert result["model"]["columns"] == [{"name": "sales", "type": "Nullable(String)"}], result
        assert len(executed()) == 1 and result["unused_scan_rows"] < 10**9
        assert_scoped()
        old = cutoff - (66 * 86400 + 15) * 10**9 - 10
        historical = call({"ir": ir | {"time": {"from_ns": str(old), "until_ns": str(old + 10**9)}},
                           "purpose": "long-range fixture"})
        assert historical["model"]["rows"] == [["77"]], historical
        assert len(executed()) == 1
        _, params, reader, status = calls[0]
        assert reader == "bind_chat_long" and status == 200
        assert params["SQL_bind_project"] == params["quota_key"] == PROJECT and params["readonly"] == "1"
        assert_error(call({"purpose": "fixture", "ir": ir | {
            "time": {"from_ns": str(cutoff - 1), "until_ns": str(cutoff + 1)}}}),
            "invalid_query", "arguments.ir.time")
        assert not calls

        result = logical("SELECT sum(price) AS total FROM order_paid WHERE env = 'production'")
        assert int(result["model"]["rows"][0][0]) == 73, result
        assert len(calls) == 3 and calls[1][0] == "EXPLAIN AST\n" + calls[2][0]
        assert_scoped()
        result = logical("WITH owned AS (SELECT body, ts FROM logs WHERE service = 'edge') "
                         "SELECT body FROM (SELECT body, ts FROM owned) ORDER BY ts")
        assert result["model"]["rows"] == [["visible"], ["last-before-cutoff"]], result
        assert_scoped()
        expression = logical("SELECT count() FROM logs WHERE service = 'edge'")
        assert expression["model"]["columns"][0]["name"] == "column_1", expression
        logs_ir = {"kind": "logs", "source": {"scope": "project"}, "time": {"range": "1h"}, "limit": 2,
                   "filters": [{"field": "service", "op": "eq", "value": "edge"}]}
        from_ir = call({"purpose": "fixture", "ir": logs_ir})
        assert from_ir["web"]["rows"] == 2 and from_ir["model"]["rows"][0][-1] == "last-before-cutoff", from_ir
        assert_scoped()
        for invalid in (logs_ir | {"unknown": True}, {k: v for k, v in logs_ir.items() if k != "source"}):
            assert_error(call({"purpose": "fixture", "ir": invalid}), "invalid_query", "arguments.ir")
            assert not calls
        result = logical("SELECT body FROM logs WHERE service = 'edge' "
                         "UNION ALL SELECT body FROM logs WHERE service = 'edge'")
        assert sorted(result["model"]["rows"]) == [["last-before-cutoff"]] * 2 + [["visible"]] * 2, result

        for options in (dict(FIXTURE_THREAD=OTHER_THREAD), dict(FIXTURE_ORG=HIDDEN_ORG),
                        dict(FIXTURE_PROJECT=FOREIGN, FIXTURE_ORG=HIDDEN_ORG)):
            assert_error(logical("SELECT body FROM logs", **options), "query_scope_denied")
            assert not calls
        other = logical("SELECT body FROM logs WHERE service = 'edge'", FIXTURE_PROJECT=FOREIGN,
                        FIXTURE_ORG=HIDDEN_ORG, FIXTURE_THREAD=OTHER_THREAD, FIXTURE_USER=OTHER_USER)
        assert other["model"]["rows"] == [["foreign"]], other
        assert_scoped(FOREIGN)
        assert_error(logical("SELECT body FROM logs", FIXTURE_READER="default"), "query_unavailable")
        assert not calls
        print("PASS fixed cutoff, two-tenant engine scope, thread ownership, published era selection and actual deletion exclusions")

        for statement in ("SELECT * FROM bind.events", "SELECT * FROM events", "SELECT * FROM missing_event",
                          "SELECT * FROM system.tables", "SELECT * FROM numbers(1)", "SELECT now()",
                          "SELECT body FROM logs SETTINGS SQL_bind_project = 4294967292",
                          "SELECT body FROM logs FORMAT JSON", "DELETE FROM logs",
                          "SELECT body FROM logs; SELECT body FROM logs"):
            assert_error(logical(statement), "invalid_query", "arguments.sql")
            assert not executed(), statement
        assert_error(call({"purpose": "fixture", "ir": ir, "sql": "SELECT 1"}), "exclusive_arguments")
        assert not calls
        assert_error(call({"purpose": "fixture", "ir": ir | {"kind": "unsupported"}}), "invalid_query", "arguments.ir")
        assert not calls
        print("PASS unsupported input and disallowed SQL fail closed before any data SELECT")

        result = logical("SELECT body FROM logs WHERE service = 'bulk' LIMIT 5000")
        model, web = result["model"], result["web"]
        assert web["rows"] == web["row_count"] == model["row_count"] == 5000
        assert len(model["rows"]) == 50 and model["truncated"]
        assert set(model) == {"result_id", "columns", "rows", "row_count", "truncated", "duration_ms"}
        assert "compiled_sql" in web and "read_rows" not in json.dumps(web)
        assert_error(logical("SELECT body FROM logs WHERE service = 'bulk'"), "query_unavailable")
        assert len(executed()) == 1 and executed()[0][3] != 200
        assert_error(logical("SELECT body FROM logs WHERE service = 'body_cap'"), "query_unavailable")
        assert len(executed()) == 1 and executed()[0][3] == 200
        result = logical("SELECT body FROM logs WHERE service = 'wide'")
        assert result["web"]["first"] == ["😂" * 500], result
        assert result["model"]["rows"] == [] and result["model"]["truncated"]
        assert len(json.dumps(result["model"], ensure_ascii=False, separators=(",", ":")).encode()) <= 2000
        result = logical("SELECT body FROM logs WHERE service = 'byte_sample'")
        assert len(result["model"]["rows"]) == 1 and result["model"]["truncated"]
        assert len(json.dumps(result["model"], ensure_ascii=False, separators=(",", ":")).encode()) <= 2000
        columns = ", ".join(f"1 AS field_{i}_{'a' * 45}" for i in range(35))
        metadata = logical(f"SELECT {columns}")
        assert metadata["model"] is None and len(metadata["web"]["first"]) == 35, metadata
        print("PASS native 5,000-row cap, 8 MiB transport cap, 50-model-row cap and UTF-8 byte truncation")

        statement = "SELECT count() AS total FROM logs WHERE service = 'edge'"
        for exhausted in (dict(FIXTURE_QUERIES_LEFT="0"), dict(FIXTURE_SCAN_ROWS_LEFT="999999999")):
            assert_error(logical(statement, **exhausted), "query_budget_exhausted")
            assert not calls
        assert_error(logical(statement, FIXTURE_REPEATS="7"), "query_budget_exhausted")
        assert len(executed()) == 6
        assert_error(logical(statement, FIXTURE_TIMEOUT_MS="0"), "query_timeout")
        assert not calls

        before_reply["select"] = lambda: time.sleep(1)
        assert_error(logical(statement, FIXTURE_TIMEOUT_MS="600"), "query_timeout")
        assert len(executed()) == 1 and executed()[0][3] == 200
        print("PASS six-query admission, scan-row reservations and an in-flight client deadline")

        def delete_visible_record():
            assert append_deletion(sql, 920, "record_ids", [2]) == "2"

        before_reply["select"] = delete_visible_record
        assert_error(logical(statement), "query_scope_denied")
        assert len(executed()) == 1 and executed()[0][3] == 200
        result = logical("SELECT body FROM logs WHERE service = 'edge' ORDER BY ts")
        assert result["model"]["rows"] == [["last-before-cutoff"]], result
        assert append_deletion(sql, 921, "project") == "3"
        assert_error(logical(statement), "query_scope_denied")
        assert not calls
        print("PASS deletion epoch changed during a successful engine read, stale result withheld and tombstone denied")


def main():
    with TemporaryDirectory(prefix="bind-run-query-") as tmp:
        work = Path(tmp)
        executable = build(work)
        with postgres(work) as (url, sql), clickhouse() as ch:
            print(f"PostgreSQL {sql('-c', 'SHOW server_version')} / ClickHouse {ch.execute('SELECT version()')}", flush=True)
            cutoff = seed(ch, sql)
            verify(executable, url, sql, ch, cutoff)


if __name__ == "__main__":
    main()
