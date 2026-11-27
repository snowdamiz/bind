#!/usr/bin/env python3
"""Run the Mesh logical SQL executor against a disposable pinned ClickHouse server."""

from contextlib import contextmanager
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import runpy
import shutil
import socket
import subprocess
import sys
import tempfile
from threading import Thread
import time
from urllib.parse import parse_qs, urlsplit
import xml.etree.ElementTree as ET


HERE = Path(__file__).resolve().parent
QUERY = HERE.parents[1]
ROOT = QUERY.parents[1]
STORAGE = ROOT / "evals/storage"
sys.path.insert(0, str(STORAGE))
from ch_http import CHClient


VERSION = "26.3.72.6"
CHAT_PASSWORD = "logical-sql-fixture"
SCOPE = {"SQL_bind_project": "1", "readonly": "1", "quota_key": "1"}
EVENT_QUERY = "SELECT sum(amount) AS total, arraySort(groupArray(person)) AS people FROM order_paid"


def build(work):
    # The parent revision has two unrelated query kinds with incompatible
    # ColumnType definitions. Stage the executor and its exact dependencies.
    mesh = work / "mesh"
    (mesh / "logical_sql").mkdir(parents=True)
    (mesh / "catalog").mkdir()
    for name in ("logs.mpl", "event_visibility.mpl", "query_relation.mpl",
                 "catalog/query_catalog.mpl", "catalog/storage_history.mpl"):
        shutil.copyfile(QUERY / name, mesh / name)
    for source in HERE.parent.glob("*.mpl"):
        shutil.copyfile(source, mesh / "logical_sql" / source.name)
    for name in ("main.mpl", "mesh.toml"):
        shutil.copyfile(HERE / "mesh" / name, mesh / name)
    binary = work / "fixture"
    meshc = os.environ.get("MESHC", str(ROOT / ".build/toolchain/bin/meshc"))
    subprocess.run([meshc, "build", mesh, "-o", binary], check=True, timeout=120)
    return binary


def port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return str(listener.getsockname()[1])


@contextmanager
def server(binary, work):
    version = subprocess.check_output([binary, "local", "--version"], text=True, timeout=5)
    assert f"version {VERSION} " in version, version
    http, keeper, raft, interserver = (port() for _ in range(4))
    data = str(work / "data") + "/"
    Path(data).mkdir()
    config = ET.parse(STORAGE / "config.d/bind.xml").getroot()
    for node in config.iter():
        if node.text:
            node.text = node.text.replace("/var/lib/clickhouse/", data)
            node.text = {"9181": keeper, "9234": raft}.get(node.text, node.text)
    settings = {
        "http_port": http, "interserver_http_port": interserver, "interserver_http_host": "127.0.0.1",
        "listen_host": "127.0.0.1", "path": data, "tmp_path": data + "tmp/",
        "user_files_path": data + "user_files/", "format_schema_path": data + "format_schemas/",
        "users_config": str(work / "users.xml"), "access_control_path": data + "access/",
        "background_buffer_flush_schedule_pool_size": "4", "background_message_broker_schedule_pool_size": "4",
        "background_schedule_pool_size": "12", "background_distributed_schedule_pool_size": "4",
        "logger/level": "warning", "logger/console": "true",
    }
    for name, value in settings.items():
        parent, _, leaf = name.rpartition("/")
        if parent and config.find(parent) is None:
            ET.SubElement(config, parent)
        ET.SubElement(config.find(parent) if parent else config, leaf).text = value
    ET.ElementTree(config).write(work / "config.xml")
    (work / "users.xml").write_text("""<clickhouse>
      <profiles><default /></profiles>
      <users><default><password></password><networks><ip>127.0.0.1</ip></networks>
        <profile>default</profile><quota>default</quota><access_management>1</access_management>
      </default></users>
      <quotas><default /></quotas>
    </clickhouse>""")
    endpoint = f"http://127.0.0.1:{http}"
    ch = CHClient(endpoint, user="default", password="", timeout=3)
    with (work / "server.log").open("w") as log:
        process = subprocess.Popen([binary, "server", "--config-file", work / "config.xml"],
                                   cwd=work, stdout=log, stderr=log)
        try:
            deadline = time.monotonic() + 25
            while time.monotonic() < deadline and process.poll() is None:
                try:
                    if ch.execute("SELECT version()") == VERSION:
                        break
                except OSError:
                    time.sleep(0.15)
            else:
                raise RuntimeError((work / "server.log").read_text()[-10000:])
            yield ch
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)


def migrate(ch):
    ch.execute("CREATE DATABASE bind")
    migration = runpy.run_path(str(ROOT / "scripts/migrate"))
    migration["migrate_clickhouse"](
        migration["ClickHouse"](ch.url.rstrip("/"), "bind", "default", ""),
        migration["read_migrations"]("clickhouse", migration["CLICKHOUSE_FILENAME"]),
    )
    ch.execute(f"CREATE USER bind_chat IDENTIFIED BY '{CHAT_PASSWORD}' DEFAULT ROLE bind_chat_role")
    ch.execute("GRANT bind_chat_role TO bind_chat")


def seed(ch):
    ch.execute("CREATE USER fixture_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    ch.execute("GRANT bind_admin_role TO fixture_seed")
    base = int(time.time()) * 1000

    def timestamp(offset_ns):
        seconds, nanos = divmod(base * 1_000_000 + offset_ns, 1_000_000_000)
        return f"{datetime.fromtimestamp(seconds, timezone.utc):%Y-%m-%d %H:%M:%S}.{nanos:09d}"

    def event(rec, amount, *, project=1, event_id=21, parser=1, gen=0, offset=1_000_000_000):
        row = dict(project_id=project, event_id=event_id, template_id=71, rec_seq=rec,
                   parser_version=parser, gen=gen, ts=timestamp(offset)[:-6], ingest_ts=timestamp(offset)[:-6],
                   retention_days=396, env="test", service="api", severity=13)
        if parser == 1:
            row.update(i01=amount, actor=f"actor-{rec}")
        else:
            row.update(s01=f"slot-{rec}", actor="must-not-expose", extra={"fld_amount": str(amount)})
        return row

    def log(rec, body, *, project=1, offset=1):
        return dict(project_id=project, template_id=71, rec_seq=rec, ts=timestamp(offset),
                    ingest_ts=timestamp(offset)[:-6], retention_days=396, env="test", service="api",
                    severity=13, body=body)

    events = [
        event(1, 5),
        event(2, 7, parser=2, gen=7),
        event(2, 1000),
        event(3, 1000, parser=2, gen=8),
        event(4, 1000, parser=2, gen=7),
        event(9, 1000),
        event(10, 1000, offset=0),
        event(11, 1000, offset=2_001_000_000),
        event(1, 200, project=2),
        event(13, 1000, event_id=22),
        event(14, 1000, event_id=23),
    ]
    logs = [
        log(1, "left-ns-edge"),
        log(2, "last-ns-in-window", offset=2_000_000_000),
        log(9, "deleted"),
        log(3, "before", offset=0),
        log(4, "after", offset=2_000_000_001),
        log(1, "foreign", project=2),
    ]
    for table, rows in (("events", events), ("logs", logs)):
        ch.execute(f"INSERT INTO bind.{table} FORMAT JSONEachRow\n"
                   + "\n".join(map(json.dumps, rows)), user="fixture_seed", password="")
    return base


@contextmanager
def trace_requests(ch):
    calls = []
    faults = {}

    class Proxy(BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"])).decode()
            params = {k: v[0] for k, v in parse_qs(urlsplit(self.path).query).items()}
            user = self.headers["X-ClickHouse-User"]
            fmt = self.headers["X-ClickHouse-Format"]
            calls.append((body, params, user, fmt))
            status, response, _ = ch.raw(body, params=params, user=user,
                                         password=self.headers["X-ClickHouse-Key"],
                                         headers={"X-ClickHouse-Format": fmt}, timeout=13)
            if len(calls) in faults and status == 200:
                response = faults[len(calls)](response)
            self.send_response(status)
            self.end_headers()
            self.wfile.write(response.encode())

        def log_message(self, *_args):
            pass

    with HTTPServer(("127.0.0.1", 0), Proxy) as proxy:
        thread = Thread(target=proxy.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"http://127.0.0.1:{proxy.server_port}/", calls, faults
        finally:
            proxy.shutdown()
            thread.join(timeout=2)


def verify(binary, ch, base):
    with trace_requests(ch) as (endpoint, calls, faults):
        def run(sql, *, project=1, mode="", error=None, explained=1):
            calls.clear()
            result = subprocess.run([binary], text=True, capture_output=True, timeout=20, env={
                **os.environ, "FIXTURE_CH": endpoint, "FIXTURE_BASE": str(base), "FIXTURE_SQL": sql,
                "FIXTURE_PROJECT": str(project), "FIXTURE_PASSWORD": CHAT_PASSWORD, "FIXTURE_MODE": mode,
            })
            if error:
                assert result.returncode == 1 and error in result.stdout, (sql, result)
                assert len(calls) == explained, (sql, calls, result)
                assert all(body.startswith("EXPLAIN AST\n") for body, *_ in calls), (sql, calls)
            else:
                assert result.returncode == 0, (sql, result, calls)
                assert len(calls) == 3 and calls[1][0] == "EXPLAIN AST\n" + calls[2][0], calls
                assert calls[1][1] == calls[2][1], calls
                assert [fmt for _, _, _, fmt in calls] == ["TabSeparatedRaw", "TabSeparatedRaw", "JSONCompact"]
            for _, params, user, _ in calls:
                assert user == "bind_chat" and params["database"] == "default"
                assert params["readonly"] == "1" and params["SQL_bind_project"] == params["quota_key"] == str(project)
            if error is None:
                return json.loads(result.stdout)

        result = run(EVENT_QUERY)
        assert result["data"] == [[12, ["actor-1", "slot-2"]]], result
        assert [meta["name"] for meta in result["meta"]] == ["total", "people"], result
        assert "bind.events" in calls[2][0] and "bind.logs" not in calls[2][0]
        assert "job_done" not in calls[2][0]
        assert run(EVENT_QUERY, project=2)["data"] == [[200, ["actor-1"]]]
        assert run("SELECT body FROM logs ORDER BY ts")["data"] == [["left-ns-edge"], ["last-ns-in-window"]]
        assert run("SELECT count() FROM order_paid p JOIN logs l ON p.service=l.service")["data"] == [[4]]
        assert run("WITH a AS (SELECT amount FROM order_paid), b AS (SELECT sum(amount) AS x FROM a) "
                   "SELECT x FROM (SELECT x FROM b) UNION ALL SELECT 0")["data"] in (
                       [[12], [0]], [[0], [12]])
        assert run("SELECT count() FROM order_paid WHERE service IN (SELECT service FROM logs)")["data"] == [[2]]
        assert run("SELECT count() FROM `job_done_AAAA`")["data"] == [[1]]
        assert run("SELECT count() FROM `job_done_BBBB`")["data"] == [[1]]
        assert run("SELECT count() FROM order_paid", mode="deleted")["data"] == [[0]]
        assert run("SELECT count() FROM logs", mode="deleted")["data"] == [[0]]
        assert run("select 'select FORMAT; -- café' AS x;")["data"] == [["select FORMAT; -- café"]]
        assert run("SELECT toStartOfDay(ts) AS day, sum(amount) AS total FROM order_paid "
                   "WHERE env IN ('test', 'staging') GROUP BY day ORDER BY day LIMIT 1")["data"][0][1] == 12
        assert run("SELECT count() FROM logs UNION ALL SELECT count() FROM order_paid")["data"] == [[2], [2]]
        assert run("SELECT row_number() OVER (PARTITION BY service ORDER BY ts) AS rn FROM logs ORDER BY ts")["data"] == [[1], [2]]
        projected = run("SELECT * FROM order_paid LIMIT 1")
        assert [meta["name"] for meta in projected["meta"]] == [
            "ts", "env", "service", "release", "severity", "amount", "person",
        ], projected
        print("PASS 15 admitted calls, including two tenant scopes, projected fields, joins, nested SELECT, "
              "CTE chain/UNION, inline window, time precision, collision suffixes and deleted-project reads")

        parsed_denials = [
            ("SELECT * FROM bind.events", "unqualified"),
            ("SELECT * FROM events", "outside the authorized"),
            ("SELECT * FROM 'events'", "outside the authorized"),
            ("SELECT * FROM 'bind.events'", "unqualified"),
            ("SELECT * FROM bind.logs", "unqualified"),
            ("SELECT * FROM template_counts_1m", "outside the authorized"),
            ("SELECT * FROM system.tables", "unqualified"),
            ("SELECT * FROM other_project_event", "outside the authorized"),
            ("SELECT * FROM numbers(10)", "forbids table functions"),
            ("SELECT * FROM file('fixture', 'TSV')", "forbids table functions"),
            ("SELECT * FROM url('http://127.0.0.1:1/', 'CSV')", "forbids table functions"),
            ("SELECT * FROM remote('127.0.0.1:1', 'bind', 'events')", "forbids table functions"),
            ("SELECT * FROM s3('https://example.invalid/fixture', 'CSV')", "forbids table functions"),
            ("SELECT * FROM count(1)", "forbids table functions"),
            ("SELECT * FROM (SELECT * FROM system.tables)", "unqualified"),
            ("SELECT * FROM logs UNION ALL SELECT * FROM bind.logs", "unqualified"),
            ("WITH a AS (SELECT * FROM events) SELECT * FROM a", "outside the authorized"),
            ("WITH a AS (SELECT * FROM b), b AS (SELECT 1) SELECT * FROM a", "outside the authorized"),
            ("WITH a AS (SELECT * FROM a) SELECT * FROM a", "outside the authorized"),
            ("WITH order_paid AS (SELECT 1) SELECT * FROM order_paid", "shadows"),
            ("WITH a AS (SELECT 1), a AS (SELECT 2) SELECT * FROM a", "duplicates"),
            ("SELECT 1 WHERE 1 IN bind.events", "IN requires"),
            ("SELECT 1 WHERE 1 GLOBAL NOT IN events", "IN requires"),
            ("SELECT getSetting('SQL_bind_project')", "function is outside"),
            ("SELECT sleep(1)", "function is outside"),
            ("SELECT hostName()", "function is outside"),
            ("SELECT count() OVER w FROM logs WINDOW w AS (PARTITION BY sleep(1))", "unsupported AST node"),
            ("SELECT count() OVER w FROM logs WINDOW w AS (PARTITION BY (SELECT count() FROM system.tables))",
             "unsupported AST node"),
            ("SELECT 1 SETTINGS readonly=1", "unsupported AST node"),
            ("SELECT 1 SETTINGS SQL_bind_project='2'", "failed: HTTP"),
            ("SELECT 1 FORMAT Null", "FORMAT or INTO OUTFILE"),
            ("SELECT 1 INTO OUTFILE 'fixture'", "FORMAT or INTO OUTFILE"),
            ("SELECT 1 FROM", "failed: HTTP"),
        ]
        early_denials = [
            ("SELECT 1; SELECT 2", "unsupported token"),
            ("INSERT INTO bind.events VALUES (1)", "must start"),
            ("EXPLAIN AST SELECT 1", "must start"),
            ("SELECT `a\\n SelectQuery`", "unsupported token"),
            ("SELECT * FROM 'logs (alias x)'", "reserved AST framing"),
            ("SELECT * FROM 'logs (children 1)'", "reserved AST framing"),
            ("SELECT * FROM 'logs\\n TableExpression'", "unsupported token"),
            ("SELECT * FROM 'logs\n TableExpression'", "unsupported token"),
            ("SELECT * FROM 'logs\\x20(alias\\x20x)'", "unsupported token"),
            ("SELECT 1 FROM {name:Identifier}", "unsupported token"),
            ("WITH RECURSIVE a AS (SELECT 1) SELECT * FROM a", "requires name"),
            ("WITH a AS MATERIALIZED (SELECT 1) SELECT * FROM a", "requires name"),
            ("WITH logs AS (SELECT 1) SELECT * FROM logs", "reserved name"),
            ("WITH events AS (SELECT 1) SELECT * FROM events", "reserved name"),
            ("SELECT * FROM (WITH a AS (SELECT 1) SELECT * FROM a)", "leading WITH"),
            ("SELECT " + "1" * 16384, "exceeds 16 KiB"),
        ]
        for sql, reason in parsed_denials:
            run(sql, error=reason)
        for sql, reason in early_denials:
            run(sql, error=reason, explained=0)
        run(EVENT_QUERY, mode="foreign-journal", error="one authorized project", explained=0)
        faults[2] = lambda ast: ast + "TableIdentifier bind.events\n"
        run(EVENT_QUERY, error="unexpected trailing ClickHouse AST nodes", explained=2)
        faults[2] = lambda ast: ast.replace("TableIdentifier bind.events", "TableIdentifier bind.logs")
        run(EVENT_QUERY, error="prelude source differs", explained=2)
        faults[2] = lambda ast: ast.replace("Function sum (alias total)", "Function min (alias total)")
        run(EVENT_QUERY, error="differs from the admitted model AST", explained=2)
        print(f"PASS {len(parsed_denials)} parser/policy denials after one EXPLAIN, "
              f"{len(early_denials) + 1} early denials, and 3 assembled-AST denials after two EXPLAINs. "
              "The request trace observed zero executions across all denials.")

    raw = ch.execute("SELECT groupUniqArray(project_id) FROM bind.events", params=SCOPE,
                     user="bind_chat", password=CHAT_PASSWORD)
    assert raw == "[1]", raw
    for query, params in (
        ("SELECT * FROM bind.events", {"readonly": "1", "quota_key": "1"}),
        ("SELECT * FROM bind.events SETTINGS SQL_bind_project='2'", SCOPE),
        ("SELECT * FROM system.parts", SCOPE),
    ):
        status, _, _ = ch.raw(query, params=params, user="bind_chat", password=CHAT_PASSWORD)
        assert status != 200, (query, params)
    print("PASS bind_chat role control, missing scope, settings override and denied system read")


def main():
    with tempfile.TemporaryDirectory(prefix="bind-logical-sql-") as tmp:
        work = Path(tmp)
        fixture = build(work)
        with server(Path(os.environ["CLICKHOUSE_BIN"]).resolve(), work) as ch:
            print(f"ClickHouse {ch.execute('SELECT version()')}")
            migrate(ch)
            verify(fixture, ch, seed(ch))


if __name__ == "__main__":
    main()
