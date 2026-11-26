#!/usr/bin/env python3
"""Drive the real gateway against disposable PostgreSQL and private MinIO."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import gzip
import importlib.util
from hashlib import sha256
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import select
import subprocess
import sys
import tempfile
from threading import Event, Lock, Thread
import time

GATEWAY = Path(__file__).resolve().parents[1]
ROOT = GATEWAY.parents[1]
sys.path.insert(0, str(ROOT / "tests/ingest"))
import run as ingest

sys.path.insert(0, str(ROOT / "evals/gates/stream-fence"))
# The two existing fixtures use the same filename.
spec = importlib.util.spec_from_file_location("fence_fixture", sys.path[0] + "/run.py")
fence = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fence)

FLOOR = 4_000_000_000_000_000_000


class QuietHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass


@contextmanager
def server(handler):
    with ThreadingHTTPServer(("127.0.0.1", 0), handler) as http:
        thread = Thread(target=http.serve_forever, daemon=True)
        thread.start()
        try:
            yield http.server_port
        finally:
            http.shutdown()
            thread.join()


@contextmanager
def registrar(token):
    registered = set()
    seen = Event()
    allow = Event()

    class Handler(QuietHandler):
        def do_POST(self):
            assert self.path == "/internal/streams/register"
            assert self.headers["Authorization"] == f"Bearer {token}"
            data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            stream = f"segments/{data['shard']}/{data['gateway_id']}/{data['boot_id']}"
            accepted = allow.is_set()
            if accepted:
                registered.add(stream)
            seen.set()
            reply = json.dumps({"flush_floor_ns": str(FLOOR)}).encode()
            self.send_response(200 if accepted else 503)
            self.send_header("Content-Length", str(len(reply)))
            self.end_headers()
            self.wfile.write(reply)

    with server(Handler) as port:
        yield port, seen, allow, registered


def exchange(host, method, path, body=None, headers=None, *, timeout=10):
    conn = HTTPConnection(host, timeout=timeout)
    try:
        conn.request(method, path, body=body, headers=headers or {})
        response = conn.getresponse()
        return response.status, response.getheaders(), response.read()
    finally:
        conn.close()


@contextmanager
def storage_proxy(target, registered):
    actions = {}
    attempted = []
    stored = []
    lock = Lock()

    class Handler(QuietHandler):
        def do_PUT(self):
            key = self.path.removeprefix(f"/{fence.BUCKET}/")
            stream, slot = key.rsplit("/", 1)
            assert stream in registered, f"PUT before registration for {stream}"
            shard = int(stream.split("/")[1])
            body = self.rfile.read(int(self.headers["Content-Length"]))
            assert self.headers["If-None-Match"] == "*"
            digest = self.headers["x-amz-meta-bind-sha256"]
            assert sha256(body).hexdigest() == digest
            with lock:
                attempted.append((key, self.headers["x-amz-meta-write-id"], body))
                steps = actions.get(shard, [])
                action = steps.pop(0) if steps else "forward"

            if isinstance(action, Event):
                assert action.wait(timeout=7), "PUT test hold timed out"
            if action == "drop":
                # Close the connection before any response or durable write.
                return
            status, headers, reply = exchange(target, "PUT", self.path, body, dict(self.headers))
            if status == 200:
                with lock:
                    stored.append((key, body, time.monotonic()))
            if action == "lose":
                assert status == 200
                return
            self.respond(status, headers, reply)

        def do_GET(self):
            self.respond(*exchange(target, "GET", self.path, headers=dict(self.headers)))

        def respond(self, status, headers, reply):
            self.send_response(status)
            for name, value in headers:
                if name.lower() not in {"connection", "transfer-encoding", "content-length"}:
                    self.send_header(name, value)
            self.send_header("Content-Length", str(len(reply)))
            self.end_headers()
            self.wfile.write(reply)

    with server(Handler) as port:
        yield port, actions, attempted, stored


def decoded(body):
    rows = subprocess.check_output(["zstd", "-dcq"], input=body).splitlines()
    return [json.loads(row) for row in rows[:-1]], json.loads(rows[-1])["_segment"]


def assert_in_store(aws, directory, stored):
    for key, body, _ in stored:
        downloaded = directory / "downloaded.zst"
        aws("get-object", "--key", key, str(downloaded))
        assert downloaded.read_bytes() == body, key


@contextmanager
def launch(binary, env, directory):
    with (directory / f"{binary.name}.log").open("w+") as log:
        app = subprocess.Popen([binary], env=env, stdout=log, stderr=log)
        try:
            def ready():
                assert app.poll() is None, "gateway exited before startup"
                try:
                    return exchange("127.0.0.1:" + env["HTTP_PORT"], "GET", "/healthz")[0] == 200
                except OSError:
                    return False

            ingest.until(time.monotonic() + 5, ready)
            yield app
        except BaseException:
            log.seek(0)
            print(log.read(), file=sys.stderr, end="")
            raise
        finally:
            if app.poll() is None:
                app.terminate()
            try:
                assert app.wait(timeout=10) == 0
            except subprocess.TimeoutExpired:
                app.kill()
                app.wait()
                raise


def groups(stored, first, shard):
    return [(key, *decoded(body)) for key, body, _ in stored[first:] if key.startswith(f"segments/{shard}/")]


def check_pending_cap(port, actions, attempted, stored):
    release = Event()
    actions[0] = [release]
    actions[1] = [release]
    start_put, start_stored = len(attempted), len(stored)
    requests = {}
    try:
        for index in range(360):
            conn = HTTPConnection("127.0.0.1", port, timeout=10)
            key = ingest.SERVER_KEY if index % 2 else ingest.PUBLIC_KEY
            conn.request("POST", "/v1/batch", json.dumps(ingest.payload()).encode(),
                         {"Content-Type": "application/json", "Authorization": f"Bearer {key}"})
            requests[conn.sock] = conn

        refused = 0
        deadline = time.monotonic() + 5
        while refused < 10:
            ready, _, _ = select.select(list(requests), [], [], max(0, deadline - time.monotonic()))
            assert ready, f"only {refused} requests refused at the node-wide cap"
            for sock in ready:
                conn = requests.pop(sock)
                try:
                    response = conn.getresponse()
                    assert response.status == 503
                    response.read()
                    refused += 1
                finally:
                    conn.close()
        assert refused == 10
        assert len(stored) == start_stored, "write landed with both streams held"
        assert len(attempted) <= start_put + 2, "another PUT started while its stream was in flight"
        release.set()
        for conn in requests.values():
            response = conn.getresponse()
            assert response.status == 200
            response.read()
    finally:
        release.set()
        for conn in requests.values():
            conn.close()
    print("PASS exactly 350 pending requests across two shards, with the excess refused")


def check_size_cap(port, stored):
    record = {"ts": str(ingest.TS), "severity": 9, "body": "log " * 14_000}
    batches = [ingest.payload(records=[record] * 16) for _ in range(10)]
    before = len(stored)

    def post(batch):
        return exchange(f"127.0.0.1:{port}", "POST", "/v1/batch", json.dumps(batch).encode(),
                        {"Authorization": f"Bearer {ingest.SERVER_KEY}", "Content-Type": "application/json"},
                        timeout=45)

    with ThreadPoolExecutor(max_workers=len(batches)) as workers:
        replies = list(workers.map(post, batches))
        assert all(reply[0] == 200 for reply in replies), replies
    transfers = [body for key, body, _ in stored[before:] if key.startswith("segments/1/")]
    expected = {batch["batch_id"] for batch in batches}
    seen = set()
    for body in transfers:
        raw = subprocess.check_output(["zstd", "-dcq"], input=body)
        assert len(raw) <= 8_000_000
        trailer = json.loads(raw.splitlines()[-1])["_segment"]
        seen.update(batch["batch_id"] for batch in trailer["batches"])
    assert seen == expected and len(transfers) >= 2
    print("PASS grouped segment bodies respect the 8 MB cap")


def check_gateway(port, app, seen, allow, registered, actions, attempted, stored, sql):
    ingest.until(time.monotonic() + 10, lambda: ingest.request(port, ingest.payload(), key="unknown")[0] == 401)
    assert seen.wait(timeout=5), "gateway did not attempt stream registration"
    ingest.assert_status(ingest.request(port, ingest.payload()), 503)
    assert not attempted, "gateway tried object storage with registration unavailable"
    allow.set()

    first = ingest.payload(records=[{"ts": str(ingest.TS), "severity": 9, "body": "hello fixture@example.com"}])
    second = ingest.payload()
    encoded = gzip.compress(json.dumps(second).encode())
    release = Event()
    actions[1] = [release]
    started = time.monotonic()
    with ThreadPoolExecutor(max_workers=2) as workers:
        one = workers.submit(ingest.request, port, first)
        two = workers.submit(ingest.request, port, body=encoded, headers={"Content-Encoding": "gzip"})
        try:
            ingest.until(time.monotonic() + 4, lambda: [put for put in attempted if put[0].startswith("segments/1/")])
            assert time.monotonic() - started >= 0.45
            assert not one.done() and not two.done()
            assert not [key for key, *_ in stored if key.startswith("segments/1/")]
            ingest.assert_status(ingest.request(port, ingest.payload(), key=ingest.PUBLIC_KEY), 200)
        finally:
            release.set()
        ingest.assert_status(one.result(), 200)
        ingest.assert_status(two.result(), 200)
    [(key, rows, trailer)] = groups(stored, 0, 1)
    assert key.endswith("/0000000000000000001.slot")
    assert {batch["batch_id"] for batch in trailer["batches"]} == {first["batch_id"], second["batch_id"]}
    assert trailer["counts"] == [{"project_id": 1, "accepted": 2,
                                  "unknown_key": 0, "rate_limit": 0, "quota": 0, "oversize": 0}]
    assert trailer["flush_time_ns"] == FLOOR and not trailer["closed"]
    assert all(row["project_id"] == 1 for row in rows)
    assert "hello <email>" in [row["body"] for row in rows]
    print("PASS registered before PUT, grouped timer flush, held acknowledgement, real PG grant, scrub and gzip")

    actions[1] = ["lose"]
    previous = len(attempted)
    ingest.assert_status(ingest.request(port, ingest.payload()), 200)
    assert len(attempted[previous:]) == 2
    assert attempted[previous] == attempted[previous + 1]
    assert attempted[previous][0] == key.replace("0000000000000000001.slot", "0000000000000000002.slot")
    print("PASS lost response reconciled from the exact immutable MinIO object")

    actions[1] = ["drop", "drop"]
    previous = len(attempted)
    candidate = ingest.payload()
    failed = ingest.request(port, candidate)
    ingest.assert_status(failed, 503)
    assert {name.lower(): value for name, value in failed[1].items()}["retry-after"] == "5"
    failed_first, failed_second = attempted[previous:]
    assert failed_first == failed_second
    old_stream = failed_first[0].rsplit("/", 1)[0]
    assert not any(key == failed_first[0] for key, *_ in stored)
    ingest.assert_status(ingest.request(port, candidate), 200)
    new_key = [key for key, *_ in stored if key.startswith("segments/1/")][-1]
    new_stream = new_key.rsplit("/", 1)[0]
    assert new_stream != old_stream and new_stream in registered
    assert all(key <= failed_first[0] for key, *_ in attempted if key.startswith(old_stream + "/"))
    print("PASS repeated storage loss returns 503, leaves the ambiguous slot with the loader and rotates")

    check_pending_cap(port, actions, attempted, stored)
    check_size_cap(port, stored)

    sql("-c", "UPDATE public.ingest_keys SET revoked_at = now() WHERE key_id = 'server01'")
    # An invalid authorized payload never persists while the real snapshot refreshes.
    ingest.until(time.monotonic() + 8, lambda: ingest.request(port, {}, key=ingest.SERVER_KEY)[0] == 401)
    ingest.assert_status(ingest.request(port, ingest.payload()), 401)
    print("PASS revoked key rejected by the refreshed production snapshot")

    heartbeat_start = len(stored)
    last_append = max(when for key, _, when in stored if key.startswith(new_stream + "/"))

    def heartbeat():
        for key, body, when in stored[heartbeat_start:]:
            if key.startswith(new_stream + "/"):
                rows, trailer = decoded(body)
                if not rows and not trailer["closed"]:
                    assert when - last_append >= 29.9, "heartbeat fired before its idle interval"
                    return trailer["flush_time_ns"] >= FLOOR
        return False

    ingest.until(time.monotonic() + 34, heartbeat)
    release = Event()
    actions[0] = [release]
    before_shutdown = len(attempted)
    with ThreadPoolExecutor(max_workers=1) as worker:
        inflight = worker.submit(ingest.request, port, ingest.payload(), key=ingest.PUBLIC_KEY)
        try:
            ingest.until(time.monotonic() + 4,
                         lambda: any(key.startswith("segments/0/") for key, *_ in attempted[before_shutdown:]))
            app.terminate()
            assert not inflight.done()
        finally:
            release.set()
        ingest.assert_status(inflight.result(), 200)
    assert app.wait(timeout=10) == 0
    trailers = [(key, decoded(body)[1]) for key, body, _ in stored]
    closes = [(key, trailer) for key, trailer in trailers if trailer["closed"]]
    assert {key.split("/")[1] for key, _ in closes} == {"0", "1"}
    assert all(trailer["rows"] == 0 and trailer["flush_time_ns"] == FLOOR for _, trailer in closes)
    for stream in {key.rsplit("/", 1)[0] for key, *_ in stored}:
        slots = sorted(key.rsplit("/", 1)[1] for key, *_ in stored if key.startswith(stream + "/"))
        assert slots == [f"{index:019}.slot" for index in range(1, len(slots) + 1)]
    print("PASS 30-second heartbeat, SIGTERM drain and close trailers, contiguous immutable slots")


def check_real_registrar(binary, loader, env, directory, target, sql):
    migrations = ROOT / "db/migrations/postgres"
    sql("-f", migrations / "20261126200502_loader_metadata.up.sql")
    loader_port = ingest.port()
    loader_env = {
        "PATH": env["PATH"],
        "HTTP_PORT": str(loader_port),
        "BIND_STREAM_REGISTER_DATABASE_URL": env["BIND_GATEWAY_PG_URL"],
        "BIND_STREAM_REGISTER_TOKEN": env["BIND_STREAM_REGISTER_TOKEN"],
    }
    gateway_env = {
        **env,
        "BIND_SHARD_COUNT": "1",
        "BIND_GATEWAY_ID": "loader-contract",
        "BIND_R2_ENDPOINT": f"http://{target}",
        "BIND_LOADER_REGISTER_ORIGIN": f"http://127.0.0.1:{loader_port}",
    }
    with launch(loader, loader_env, directory), launch(binary, gateway_env, directory):
        ingest.until(time.monotonic() + 10,
                     lambda: ingest.request(int(env["HTTP_PORT"]), {}, key="unknown")[0] == 401)
        ingest.assert_status(ingest.request(int(env["HTTP_PORT"]), ingest.payload(),
                                            key=ingest.PUBLIC_KEY), 200)
    sql("-c", """DO $$ BEGIN
        IF (SELECT count(*) FROM public.loader_streams
            WHERE shard_id = 0 AND gateway_id = 'loader-contract' AND initial_flush_ns > 0) <> 1 THEN
            RAISE EXCEPTION 'loader did not persist gateway registration';
        END IF;
    END $$""")
    print("PASS production gateway and loader interoperate over the registration route and persist its floor")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("gateway", type=Path, help="path to a built services/gateway executable")
    parser.add_argument("--loader", type=Path, help="also check the real loader registration binary")
    parser.add_argument("--minio", type=Path, help="local MinIO executable instead of the pinned Docker image")
    args = parser.parse_args()
    binary = args.gateway.resolve()
    with tempfile.TemporaryDirectory(prefix="bind-gateway-") as tmp:
        directory = Path(tmp)
        gateway_port, pg_port = ingest.port(), ingest.port()
        env = {"PATH": os.environ["PATH"], "HTTP_PORT": str(gateway_port)}
        with launch(binary, env, directory):
            ingest.assert_status(ingest.request(gateway_port, ingest.payload()), 404)
        print("PASS health-only default")

        start_pg, stop_pg, sql = ingest.pg_setup(directory / "pg", pg_port, directory)
        start_pg()
        try:
            migrations = ROOT / "db/migrations/postgres"
            sql("-f", migrations / "20261126193942_accounts.up.sql",
                "-f", migrations / "20261126193943_projects_and_ingest.up.sql",
                "-f", ROOT / "tests/ingest/seed.sql")
            token = secrets.token_hex(24)
            with fence.minio(directory, args.minio) as (target, access_key, secret, aws):
                with registrar(token) as (loader_port, seen, allow, registered):
                    with storage_proxy(target, registered) as (s3_port, actions, attempted, stored):
                        env.update({
                            "BIND_GATEWAY_PG_URL": f"postgres://bind_gateway@127.0.0.1:{pg_port}/postgres?sslmode=disable",
                            "BIND_GATEWAY_ID": "fixture",
                            "BIND_SHARD_COUNT": "2",
                            "BIND_LOADER_REGISTER_ORIGIN": f"http://127.0.0.1:{loader_port}",
                            "BIND_STREAM_REGISTER_TOKEN": token,
                            "BIND_R2_ENDPOINT": f"http://127.0.0.1:{s3_port}",
                            "BIND_R2_SEGMENTS_BUCKET": fence.BUCKET,
                            "BIND_R2_REGION": "us-east-1",
                            "BIND_R2_ACCESS_KEY_ID": access_key,
                            "BIND_R2_SECRET_ACCESS_KEY": secret,
                        })
                        with launch(binary, env, directory) as app:
                            check_gateway(gateway_port, app, seen, allow, registered, actions, attempted, stored, sql)
                        assert_in_store(aws, directory, stored)
                        assert exchange(target, "GET", f"/{fence.BUCKET}/{stored[0][0]}")[0] == 403
                        failed_keys = {key for key, *_ in attempted} - {key for key, *_ in stored}
                        for key in failed_keys:
                            process = subprocess.run(
                                ["aws", "--endpoint-url", f"http://{target}", "--region", "us-east-1",
                                 "s3api", "head-object", "--bucket", fence.BUCKET, "--key", key],
                                env={**env, "AWS_ACCESS_KEY_ID": access_key, "AWS_SECRET_ACCESS_KEY": secret,
                                     "AWS_CONFIG_FILE": os.devnull, "AWS_SHARED_CREDENTIALS_FILE": os.devnull},
                                capture_output=True,
                            )
                            assert process.returncode and b"404" in process.stderr
                        print("PASS authenticated MinIO reads match the confirmed bytes and failed slots are absent")
                if args.loader is not None:
                    check_real_registrar(binary, args.loader.resolve(), env, directory, target, sql)
        finally:
            stop_pg()


if __name__ == "__main__":
    main()
