#!/usr/bin/env python3
"""Exercise the native scoped query executor using Bind's ClickHouse roles and tables."""

from collections import Counter
from contextlib import contextmanager
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import time
from threading import Event, Lock, Thread
from urllib.parse import parse_qs, urlsplit
import uuid


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
STORAGE = ROOT / "evals/storage"
sys.path.insert(0, str(STORAGE))
from ch_http import CHClient


def seed(ch):
    version = ch.execute("SELECT version()")
    assert version == "26.3.72.6", version
    ch.execute("CREATE USER fixture_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    ch.execute(
        "CREATE USER fixture_dash IDENTIFIED WITH no_password "
        "DEFAULT ROLE bind_dash_role SETTINGS log_query_settings = 1"
    )
    ch.execute(
        "CREATE USER fixture_dash_long IDENTIFIED WITH no_password "
        "DEFAULT ROLE bind_dash_long_range_role SETTINGS log_query_settings = 1"
    )
    hot = int(ch.execute("SELECT toUnixTimestamp(now()) - 60"))
    cold = hot - 61 * 86_400

    rows = [
        (101, hot, 1, "a-delete", "api"),
        (101, hot, 2, "a-keep", "api"),
        (101, hot, 3, "a-alternate", "worker"),
        (202, hot, 1, "b-secret", "api"),
        (101, cold, 4, "a-cold", "api"),
    ]
    values = [
        dict(project_id=project, ts=datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%d %H:%M:%S"),
             rec_seq=str(seq), env=label, service=service, retention_days=396)
        for project, ts, seq, label, service in rows
    ]
    CHClient(ch.url, user="fixture_seed", password="").execute(
        "INSERT INTO bind.logs FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, values))
    )
    print(f"ClickHouse {version}, committed schema and dashboard read roles", flush=True)
    return hot * 10**9, cold * 10**9


def verify_requests(ch):
    ch.execute("SYSTEM FLUSH LOGS")
    rows = ch.query_json("""
SELECT extract(query, 't513_([a-z]+)') AS label, initial_user,
       Settings['readonly'] AS readonly, count() AS requests
FROM system.query_log
WHERE initial_user IN ('fixture_dash', 'fixture_dash_long')
  AND type IN ('QueryFinish', 'ExceptionBeforeStart', 'ExceptionWhileProcessing')
GROUP BY label, initial_user, readonly
""")["data"]
    counts = {(row["label"], row["initial_user"], row["readonly"]): int(row["requests"]) for row in rows}
    assert counts == {
        ("repeat", "fixture_dash", "1"): 5,
        ("deleted", "fixture_dash", "1"): 1,
        ("boundary", "fixture_dash", "1"): 2,
        ("cold", "fixture_dash_long", "1"): 1,
        ("failed", "fixture_dash", "1"): 2,
        ("rowcap", "fixture_dash", "1"): 1,
    }, rows
    quarantined = ch.execute(
        "SELECT count() FROM bind.logs WHERE project_id = 101 AND rec_seq = 1",
        user="fixture_seed", password="",
    )
    assert quarantined == "1", quarantined
    quotas = ch.execute(
        "SELECT DISTINCT quota_key FROM system.quotas_usage "
        "WHERE quota_name = 'bind_project_quota' AND queries > 0 ORDER BY quota_key"
    )
    assert quotas == "101\n202", quotas
    print("PASS ClickHouse logged 5 identity misses, 1 journal read, 2 bucket reads, 1 cold read, "
          "2 failed reads, and 1 result-row limit rejection; scoped quota keys = 101, 202; journal-hidden row remains on disk")


@contextmanager
def hold_transport(signal):
    release = Event()
    stop = Event()
    lock = Lock()
    counts = Counter()
    failures = []

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            statement = self.rfile.read(int(self.headers["Content-Length"]))
            params = parse_qs(urlsplit(self.path).query)
            project = params["SQL_bind_project"][0]
            if b"AS t513_deadline" in statement:
                with lock:
                    counts["deadline"] += 1
                    attempt = counts["deadline"]
                if attempt == 1:
                    stop.wait(timeout=10)
                    return
            else:
                self.await_release(project)
            body = b'{"data":[],"rows":0,"statistics":{"rows_read":0}}'
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            try:
                self.wfile.write(body)
            except BrokenPipeError:
                failures.append("fixture reader disconnected before the held response")

        def await_release(self, project):
            with lock:
                counts[project] += 1
                if counts["101"] == 6 and project == "101":
                    signal.touch()
            if project == "202":
                release.set()
            if not release.wait(timeout=4):
                failures.append("the second project did not run while the first was capped")

        def log_message(self, *args):
            pass

    class Server(ThreadingHTTPServer):
        request_queue_size = 16

    with Server(("127.0.0.1", 0), Handler) as server:
        runner = Thread(target=server.serve_forever, daemon=True)
        runner.start()
        try:
            try:
                yield f"http://127.0.0.1:{server.server_port}"
            except subprocess.CalledProcessError as exc:
                raise AssertionError(f"transport request counts: {counts}") from exc
            assert not failures and counts == {"101": 7, "202": 1, "deadline": 2}, (failures, counts)
        finally:
            release.set()
            stop.set()
            server.shutdown()
            runner.join()


def main():
    meshc = os.environ.get("MESHC") or str(ROOT / ".build/toolchain/bin/meshc")
    migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
    migrations = migrate["read_migrations"]("clickhouse", migrate["CLICKHOUSE_FILENAME"])
    compose = [
        "docker", "compose", "-p", f"bind-query-cache-{uuid.uuid4().hex[:10]}",
        "-f", str(STORAGE / "docker-compose.yml"),
    ]
    with tempfile.TemporaryDirectory(prefix="bind-query-cache-") as temp:
        binary = Path(temp) / "fixture"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)
        signal = Path(temp) / "in-flight"
        with hold_transport(signal) as holds:
            env = dict(os.environ, FIXTURE_HOLD_ENDPOINT=holds, FIXTURE_HOLD_READY=str(signal),
                       FIXTURE_HOT_NS=str(time.time_ns()))
            subprocess.run([binary], env=env, check=True, timeout=20)
        if sys.argv[1:] == ["--transport-only"]:
            return
        try:
            subprocess.run([*compose, "up", "-d", "--wait", "--wait-timeout", "70"], check=True, timeout=90)
            address = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
            endpoint = f"http://{address}"
            migrate["migrate_clickhouse"](migrate["ClickHouse"](endpoint, "bind", "default", ""), migrations)
            ch = CHClient(endpoint, user="default", password="")
            hot, cold = seed(ch)
            env = dict(os.environ, FIXTURE_CLICKHOUSE=endpoint, FIXTURE_HOT_NS=str(hot), FIXTURE_COLD_NS=str(cold))
            subprocess.run([binary], env=env, check=True, timeout=30)
            verify_requests(ch)
        finally:
            subprocess.run([*compose, "down", "--volumes"], check=True, timeout=35)


if __name__ == "__main__":
    main()
