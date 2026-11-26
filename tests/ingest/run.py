#!/usr/bin/env python3
"""Run the Mesh /v1/batch fixture against a disposable PostgreSQL cluster."""

import argparse
import concurrent.futures
import gzip
import http.client
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
import uuid

FIXTURE = Path(__file__).resolve().parent
ROOT = FIXTURE.parents[1]
SERVER_KEY = "bsk_server01_fixtureServerIngestSecret000000"
PUBLIC_KEY = "bpk_public01_fixturePublicIngestSecret000000"
TS = 1_794_531_200_123_456_789


def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def until(deadline, action):
    while True:
        if value := action():
            return value
        if time.monotonic() >= deadline:
            raise AssertionError(f"timed out waiting for {action.__name__}")
        time.sleep(0.05)


def payload(**changes):
    return {
        "batch_id": str(uuid.uuid4()),
        "service": "mobile",
        "env": "production",
        "release": "v1.2.3",
        "records": [{"ts": str(TS), "severity": 9, "body": "hello"}],
        **changes,
    }


def request(http_port, batch=None, *, body=None, key=SERVER_KEY, headers=None):
    if body is None:
        body = json.dumps(batch, separators=(",", ":")).encode()
    request_headers = {"Content-Type": "application/json"}
    if key is not None:
        request_headers["Authorization"] = f"Bearer {key}"
    if headers:
        request_headers.update(headers)
    conn = http.client.HTTPConnection("127.0.0.1", http_port, timeout=10)
    try:
        conn.request("POST", "/v1/batch", body, request_headers)
        response = conn.getresponse()
        return response.status, dict(response.getheaders()), response.read()
    finally:
        conn.close()


def assert_status(response, expected):
    assert response[0] == expected, response


def pg_setup(db_dir, pg_port, workspace):
    run("initdb", "-D", db_dir, "-U", "fixture_admin", "-A", "trust", "--no-locale",
        "--encoding=UTF8", stdout=subprocess.DEVNULL)

    def start():
        run("pg_ctl", "start", "-w", "-D", db_dir, "-l", workspace / "postgres.log",
            "-o", f"-h 127.0.0.1 -p {pg_port} -k ''", stdout=subprocess.DEVNULL)

    def stop():
        run("pg_ctl", "stop", "-w", "-D", db_dir, "-m", "fast", stdout=subprocess.DEVNULL)

    def sql(*args):
        run("psql", "-X", "-h", "127.0.0.1", "-p", str(pg_port), "-U", "fixture_admin",
            "-d", "postgres", "-v", "ON_ERROR_STOP=1", *args, stdout=subprocess.DEVNULL)

    return start, stop, sql


def check_http(http_port, sink, stop_pg, start_pg, sql):
    batch = payload()
    assert_status(request(http_port, batch, key=None), 401)
    assert_status(request(http_port, batch, key="unknown"), 401)
    assert_status(request(http_port, batch, key=SERVER_KEY[:-1] + "x"), 401)
    assert_status(request(http_port, payload(service="other"), key=PUBLIC_KEY), 403)
    assert_status(request(http_port, payload(env="other"), key=PUBLIC_KEY), 403)
    assert not list(sink.iterdir())

    detailed = payload(dropped=3, project_id=1)
    detailed["records"] = [
        {
            "ts": str(TS),
            "severity": 24,
            "body": {
                "nested": ["mail fixture@example.com", {"password": {"secret": "hidden"}}],
                "wide": 18_446_744_073_709_551_615,
                "typed": True,
            },
            "tpl": {
                "strings": ["password=unsafe-", " ", ""],
                "args": [{"Authorization": "bearer hidden"}, 4111111111111111],
            },
            "callsite": {"file": "worker.js", "line": 12, "function": "execute"},
            "attrs": {"message": "dev@example.com", "token": "opaque-auth"},
            "trace_id": "4bf92f3577b34da6a3ce929d0e0e4736",
            "span_id": "00f067aa0ba902b7",
            "project_id": 1,
            "service": "attacker supplied",
            "observed_ts": 3,
        },
        {"ts": "-9223372036854775808", "severity": 0, "body": None},
    ]
    body = json.dumps(detailed, separators=(",", ":")).encode()
    started = time.time_ns()
    assert_status(request(http_port, body=body, key=PUBLIC_KEY,
                          headers={"Content-Type": "Application/JSON; charset=UTF-8"}), 200)
    stored = (sink / detailed["batch_id"]).read_text()
    receipt, record, second = map(json.loads, stored.splitlines())
    assert receipt == {
        "batch_id": detailed["batch_id"], "key_id": "public01", "project_id": 2,
        "dropped": 3, "wire_bytes": len(body),
    }, receipt
    assert record["project_id"] == 2
    assert record["service"] == "mobile" and record["env"] == "production"
    assert record["release"] == "v1.2.3" and record["severity"] == 24
    assert record["ts"] == TS
    assert started - 1_000_000 <= record["observed_ts"] <= time.time_ns()
    assert record["observed_ts"] == second["observed_ts"]
    assert record["trace_id"] == detailed["records"][0]["trace_id"]
    assert record["span_id"] == detailed["records"][0]["span_id"]
    assert record["body"] == {
        "nested": ["mail <email>", {"password": "<secret:kv_secret>"}],
        "wide": 18_446_744_073_709_551_615, "typed": True,
    }, record
    assert record["tpl"] == {
        "strings": ["password=<secret:kv_secret>", " ", ""],
        "args": [{"Authorization": "<secret:auth_header>"}, "<card>"],
    }, record
    assert record["callsite"] == detailed["records"][0]["callsite"]
    assert record["attrs"] == {"message": "<email>", "token": "<secret:kv_secret>"}
    assert second["ts"] == -9_223_372_036_854_775_808
    assert second["body"] is None and second["attrs"] == {}
    assert "opaque-auth" not in stored and "unsafe-" not in stored and "hidden" not in stored
    print("PASS scoped keys, tenant identity, exact nanoseconds, SDK defaults and pre-sink scrub")

    before = set(sink.iterdir())
    for candidate in (
        payload(batch_id="not-uuid"),
        payload(dropped=-1),
        payload(dropped=None),
        payload(records=[{"ts": str(TS), "severity": 9}]),
        payload(records=[{"ts": TS, "severity": 9, "body": "x"}]),
        payload(records=[{"ts": " 9", "severity": 9, "body": "x"}]),
        payload(records=[{"ts": "9223372036854775808", "severity": 9, "body": "x"}]),
        payload(records=[{"ts": str(TS), "severity": 25, "body": "x"}]),
        payload(records=[{"ts": str(TS), "severity": 9, "body": "x", "attrs": {"wrong": 5}}]),
        payload(records=[dict(batch["records"][0], edge={
            "template": "another-project", "parser_version": 1, "fields": {},
        })]),
        payload(records=[dict(batch["records"][0], body="bad <email:~" + "a" * 64 + ">")]),
    ):
        assert_status(request(http_port, candidate), 400)
    assert_status(request(http_port, body=body[:-1]), 400)
    assert_status(request(http_port, body=b"\xff"), 400)
    assert_status(request(http_port, batch, headers={"Content-Type": "text/plain"}), 415)
    assert_status(request(http_port, batch, headers={"Content-Encoding": "br"}), 415)
    assert_status(request(http_port, payload(records=batch["records"] * 501)), 413)
    assert_status(request(http_port, payload(records=[dict(batch["records"][0], body="a" * 65_536)])), 413)
    assert set(sink.iterdir()) == before
    print("PASS invalid batches, edge captures and size limits never enter the sink")

    failing = payload()
    failing_path = sink / failing["batch_id"]
    failing_path.with_suffix(".fail").touch()
    response = request(http_port, failing)
    assert_status(response, 503)
    assert response[1]["Retry-After"] == "5", response
    assert not failing_path.exists()

    waiting = payload()
    waiting_path = sink / waiting["batch_id"]
    hold = waiting_path.with_suffix(".hold")
    hold.touch()
    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
        pending = pool.submit(request, http_port, waiting)
        try:
            until(time.monotonic() + 3, waiting_path.with_suffix(".entered").exists)
            try:
                pending.result(timeout=0.2)
            except concurrent.futures.TimeoutError:
                pass
            else:
                raise AssertionError("HTTP completed before the sink receipt")
            assert not waiting_path.exists()
        finally:
            hold.unlink()
        assert_status(pending.result(timeout=3), 200)
    assert waiting_path.is_file()
    print("PASS sink failure returns 503 and a held sink receipt gates HTTP 200")

    stop_pg()
    try:
        # Cross a scheduled refresh while PostgreSQL is unavailable.
        time.sleep(5.2)
        assert_status(request(http_port, payload(), key=PUBLIC_KEY), 200)
    finally:
        start_pg()

    sql("-c", "UPDATE public.ingest_keys SET revoked_at = clock_timestamp() WHERE key_id = 'public01'")
    revoked_at = time.monotonic()
    def revoked():
        response = request(http_port, batch, key=PUBLIC_KEY)
        assert response[0] in (200, 401), response
        return response[0] == 401

    until(revoked_at + 9.8, revoked)
    elapsed = time.monotonic() - revoked_at
    assert elapsed < 10, elapsed
    before = set(sink.iterdir())
    assert_status(request(http_port, payload(), key=PUBLIC_KEY), 401)
    assert set(sink.iterdir()) == before
    assert_status(request(http_port, payload(service="unrestricted", env="staging")), 200)
    print(f"PASS successful snapshot survives PostgreSQL downtime; revocation enforced in {elapsed:.2f}s")


def check_gzip(http_port, sink):
    batch = payload()
    body = json.dumps(batch).encode()
    cut = len(body) // 2
    compressed = gzip.compress(body[:cut]) + gzip.compress(body[cut:])
    headers = {"Content-Encoding": "gzip"}
    assert_status(request(http_port, body=compressed, headers=headers), 200)
    receipt = json.loads((sink / batch["batch_id"]).read_text().splitlines()[0])
    assert receipt["wire_bytes"] == len(compressed)

    before = set(sink.iterdir())
    assert_status(request(http_port, body=compressed[:-4], headers=headers), 400)
    assert_status(request(http_port, body=compressed + b"trailing", headers=headers), 400)
    assert_status(request(http_port, body=b"x" * 262_145, headers=headers), 413)
    assert_status(request(http_port, body=gzip.compress(b"x" * 1_048_577), headers=headers), 413)
    assert set(sink.iterdir()) == before
    print("PASS native gzip, concatenated members, malformed input and decompression caps")


def build_fixture(app, plain):
    project = FIXTURE
    if plain:
        project = app.parent / "plain"
        project.mkdir()
        (project / "mesh.toml").write_text(
            '[package]\nname = "bind-ingest-fixture-plain"\nversion = "0.1.0"\n\n'
            '[dependencies]\nbind-ingest = { path = "../../../lib/ingest" }\n'
        )
        (project / "fixture.mpl").write_text((FIXTURE / "fixture.mpl").read_text())
        (project / "main.mpl").write_text('''from Fixture import serve_fixture

fn unavailable_gzip(_wire :: Bytes, _limit :: Int) -> Bytes!String do
  Err("GZIP_UNAVAILABLE_IN_PLAIN_FIXTURE")
end

fn main() do
  serve_fixture(unavailable_gzip)
end
''')
    else:
        run(ROOT / "native/mesh-codec/build-native.sh")
    meshc = os.environ.get("MESHC", "meshc")
    run(meshc, "build", project, "--output", app)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--plain", action="store_true", help="use the uncompressed-only test adapter")
    args = parser.parse_args()
    build_dir = ROOT / ".build"
    build_dir.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="ingest-", dir=build_dir) as directory:
        workspace = Path(directory)
        sink = workspace / "sink"
        sink.mkdir()
        pg_port, http_port = port(), port()
        while http_port == pg_port:
            http_port = port()
        app = workspace / "ingest-fixture"
        build_fixture(app, args.plain)
        start_pg, stop_pg, sql = pg_setup(workspace / "pg", pg_port, workspace)
        env = {
            **os.environ,
            "HTTP_PORT": str(http_port),
            "BIND_INGEST_FIXTURE_PG_URL": f"postgres://bind_gateway@127.0.0.1:{pg_port}/postgres?sslmode=disable",
            "BIND_INGEST_FIXTURE_SINK": str(sink),
        }
        pg_running = False
        with (workspace / "http.log").open("w+") as log:
            server = subprocess.Popen([app], env=env, stdout=log, stderr=log)
            try:
                def ready():
                    try:
                        return request(http_port, payload(), key=None)
                    except ConnectionRefusedError:
                        assert server.poll() is None, "HTTP fixture exited"
                        return None

                assert_status(until(time.monotonic() + 5, ready), 401)
                assert_status(request(http_port, payload()), 503)
                start_pg()
                pg_running = True
                migrations = ROOT / "db/migrations/postgres"
                sql("-f", migrations / "20261126193942_accounts.up.sql",
                    "-f", migrations / "20261126193943_projects_and_ingest.up.sql",
                    "-f", FIXTURE / "seed.sql")
                def snapshot_loaded():
                    # An unknown key distinguishes loaded from unavailable without writing.
                    return request(http_port, payload(), key="unknown")[0] == 401

                until(time.monotonic() + 10, snapshot_loaded)
                check_http(http_port, sink, stop_pg, start_pg, sql)
                if args.plain:
                    assert_status(request(http_port, body=gzip.compress(b"{}"),
                                          headers={"Content-Encoding": "gzip"}), 503)
                else:
                    check_gzip(http_port, sink)
            except Exception:
                log.seek(0)
                print(log.read(), end="")
                pg_log = workspace / "postgres.log"
                if pg_log.exists():
                    print(pg_log.read_text(), end="")
                raise
            finally:
                server.terminate()
                try:
                    server.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    server.kill()
                    server.wait()
                if pg_running:
                    stop_pg()


if __name__ == "__main__":
    main()
