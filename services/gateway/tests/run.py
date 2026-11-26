#!/usr/bin/env python3
"""Drive the real gateway against disposable PostgreSQL and private MinIO."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import gzip
import importlib.util
from hashlib import sha256
from http.client import HTTPConnection, RemoteDisconnected
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import select
import shutil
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


def check_pending_cap(port, actions, attempted, stored, *, retry_batch=None):
    release = Event()
    actions[0] = [release]
    actions[1] = [release]
    start_put, start_stored = len(attempted), len(stored)
    requests = {}
    try:
        for index in range(360):
            conn = HTTPConnection("127.0.0.1", port, timeout=10)
            key = ingest.SERVER_KEY if index % 2 else ingest.PUBLIC_KEY
            batch = ingest.payload() if retry_batch is None else retry_batch
            conn.request("POST", "/v1/batch", json.dumps(batch).encode(),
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
        if retry_batch is not None:
            ingest.until(time.monotonic() + 3, lambda: len(attempted) == start_put + 2)
            # Leave both writes held while a retrying client disconnects.
            _, disconnected = requests.popitem()
            disconnected.close()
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

    if retry_batch is not None:
        assert len(attempted) == start_put + 2
        for shard, project in ((0, 2), (1, 1)):
            [(_, rows, trailer)] = groups(stored, start_stored, shard)
            [row] = rows
            [batch] = trailer["batches"]
            assert row["project_id"] == project
            assert batch["project_id"] == project and batch["batch_id"] == retry_batch["batch_id"]
            assert trailer["rows"] == 1
            assert trailer["counts"] == [{"project_id": project, "accepted": 1, "unknown_key": 0,
                                          "rate_limit": 0, "quota": 0, "oversize": 0}]
        print("PASS concurrent SDK retries share one durable batch and one trailer acceptance per project")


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

    before_retry = len(attempted)
    ingest.assert_status(ingest.request(port, first), 200)
    assert len(attempted) == before_retry
    print("PASS production gateway re-acknowledges the confirmed SDK batch without another PUT")

    actions[1] = ["lose"]
    previous = len(attempted)
    reconciled = ingest.payload()
    ingest.assert_status(ingest.request(port, reconciled), 200)
    ingest.assert_status(ingest.request(port, reconciled), 200)
    assert len(attempted[previous:]) == 2
    assert attempted[previous] == attempted[previous + 1]
    assert attempted[previous][0] == key.replace("0000000000000000001.slot", "0000000000000000002.slot")
    print("PASS lost response reconciled from the exact immutable MinIO object")

    actions[1] = ["drop", "drop"]
    previous = len(attempted)
    before_stored = len(stored)
    candidate = ingest.payload()
    failed = ingest.request(port, candidate)
    ingest.assert_status(failed, 503)
    assert {name.lower(): value for name, value in failed[1].items()}["retry-after"] == "5"
    failed_first, failed_second = attempted[previous:]
    assert failed_first == failed_second
    old_stream = failed_first[0].rsplit("/", 1)[0]
    assert not any(key == failed_first[0] for key, *_ in stored)
    ingest.assert_status(ingest.request(port, candidate), 200)
    before_retry = len(attempted)
    ingest.assert_status(ingest.request(port, candidate), 200)
    assert len(attempted) == before_retry
    [(new_key, rows, trailer)] = groups(stored, before_stored, 1)
    assert len(rows) == 1 and trailer["batches"][0]["batch_id"] == candidate["batch_id"]
    new_stream = new_key.rsplit("/", 1)[0]
    assert new_stream != old_stream and new_stream in registered
    assert all(key <= failed_first[0] for key, *_ in attempted if key.startswith(old_stream + "/"))
    print("PASS repeated storage loss returns 503, leaves the ambiguous slot with the loader and rotates")

    check_pending_cap(port, actions, attempted, stored)
    check_size_cap(port, stored)

    sql("-c", "UPDATE public.ingest_keys SET revoked_at = now() WHERE key_id = 'server01'")
    # An invalid authorized payload never persists while the real snapshot refreshes.
    ingest.until(time.monotonic() + 8, lambda: ingest.request(port, {}, key=ingest.SERVER_KEY)[0] == 401)
    ingest.assert_status(ingest.request(port, first), 401)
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


def check_sdk_retries(port, clock, actions, attempted, stored):
    ingest.until(time.monotonic() + 10, lambda: ingest.request(port, {}, key="unknown")[0] == 401)
    batch = ingest.payload(batch_id="abcdefab-cdef-4abc-8def-abcdefabcdef", project_id=99)
    check_pending_cap(port, actions, attempted, stored, retry_batch=batch)

    before = len(attempted)
    uppercase = {**batch, "batch_id": batch["batch_id"].upper()}
    ingest.assert_status(ingest.request(port, uppercase), 200)
    ingest.assert_status(ingest.request(port, uppercase, key=ingest.PUBLIC_KEY), 200)
    ingest.assert_status(ingest.request(port, batch, key="unknown"), 401)
    ingest.assert_status(ingest.request(port, {**batch, "service": "other"}, key=ingest.PUBLIC_KEY), 403)
    assert len(attempted) == before
    print("PASS cache hits normalize the SDK UUID and still enforce authentication and key scope")

    window = 600_000_000_000
    clock.write_text(str(window - 1))
    ingest.assert_status(ingest.request(port, batch), 200)
    assert len(attempted) == before
    clock.write_text(str(window))
    before_stored = len(stored)
    ingest.assert_status(ingest.request(port, batch), 200)
    assert len(attempted) == before + 1
    [(_, rows, trailer)] = groups(stored, before_stored, 1)
    assert len(rows) == 1 and trailer["batches"][0]["batch_id"] == batch["batch_id"]
    ingest.assert_status(ingest.request(port, batch), 200)
    assert len(attempted) == before + 1
    print("PASS SDK retry hits at 10 minutes minus 1 ns, rewrites at 10 minutes and caches the new receipt")


def check_otlp(port, actions, attempted, stored, sql, args):
    url = f"http://127.0.0.1:{port}/otlp/v1/logs"
    protobuf = "application/x-protobuf"
    fixtures = ROOT / "native/mesh-codec/tests/fixtures"

    def send(body, expected, *, key=ingest.SERVER_KEY, media="application/json", encoding=None):
        headers = {"Content-Type": media}
        if key is not None:
            headers["Authorization"] = f"Bearer {key}"
        if encoding:
            headers["Content-Encoding"] = encoding
        if isinstance(body, dict):
            body = json.dumps(body, separators=(",", ":")).encode()
        reply = exchange(f"127.0.0.1:{port}", "POST", "/otlp/v1/logs", body, headers)
        status, headers, content = reply
        headers = {name.lower(): value for name, value in headers}
        assert status == expected, reply
        assert headers["content-type"] == (protobuf if protobuf in media else "application/json"), reply
        return headers, content

    def attribute(key, value):
        return {"key": key, "value": {"stringValue": value}}

    def resource(records, service="mobile", release="1.2.3"):
        return {
            "resource": {"attributes": [
                attribute("service.name", service),
                attribute("deployment.environment.name", "production"),
                attribute("service.version", release),
                attribute("password", "opaque-resource-secret"),
            ]},
            "scopeLogs": [{"scope": {"attributes": [attribute("cookie", "opaque-scope-cookie")]},
                           "logRecords": records}],
        }

    ingest.until(time.monotonic() + 10, lambda: ingest.request(port, {}, key="unknown")[0] == 401)
    headers, body = send(b"\x0a", 401, key="unknown", media=protobuf)
    assert headers["www-authenticate"] == "Bearer" and body == b"\x12\x0cunauthorized"
    send(b"\x0a", 401, key=None, media=protobuf)
    assert send(b"", 200, media=protobuf)[1] == b""
    assert json.loads(send({}, 200)[1]) == {}
    assert not attempted

    send(b"\x0a\x02\x0a", 400, media=protobuf)
    send(b'{"resourceLogs":[{"scopeLogs":[{"logRecords":[false]}]}]}', 400)
    send(b'{"resourceLogs":{}}', 400)
    send(b"\xff", 400)
    send(b"not gzip", 400, encoding="gzip", media=protobuf)
    send(b"{}", 415, encoding="br")
    send(b"{}", 415, media="text/plain")
    # Mesh 61f423a8 closes oversized HTTP frames before it can route them.
    oversized = HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        oversized.request("POST", "/otlp/v1/logs", headers={"Content-Length": "1048577"})
        try:
            oversized.getresponse()
        except RemoteDisconnected:
            pass
        else:
            raise AssertionError("the pinned HTTP reader accepted an oversized frame")
    finally:
        oversized.close()
    send(b"x" * 262_145, 413, encoding="gzip", media=protobuf)
    send(gzip.compress(b" " * 1_048_577), 413, encoding="gzip")
    send({"resourceLogs": [{}] * 4097}, 413)
    send({"resourceLogs": [resource([{}] * 4097)]}, 413)
    large_resource = resource([{}] * 200)
    large_resource["resource"]["attributes"].append(attribute("data", "a" * 48_000))
    send({"resourceLogs": [large_resource]}, 413)
    send({"resourceLogs": [resource([{}], service="other")]}, 400, key=ingest.PUBLIC_KEY)
    assert not attempted
    print("PASS OTLP authentication, empty exports, malformed inputs and all ingress limits")

    send((fixtures / "otlp-logs.pb").read_bytes(), 200, media=protobuf)
    send(gzip.compress((fixtures / "otlp-events.pb").read_bytes()), 200, media=protobuf, encoding="gzip")
    partial = bytes.fromhex("0a081206120210191200")
    _, response = send(partial, 200, media=protobuf)
    assert response[0] == 10 and response[1] == len(response) - 2
    assert response[2:5] == bytes([8, 1, 18])
    assert len(response[6:]) == response[5] and response[6:].startswith(b"Some log records")

    record = {
        "projectId": 1,
        "timeUnixNano": "1544712660300000123",
        "traceId": "5B8EFFF798038103D269B633813FC60C",
        "spanId": "EEE19B7EC3C1B174",
        "body": {"kvlistValue": {"values": [
            attribute("message", "json fixture@example.com"),
            attribute("token", "opaque-body-token"),
        ]}},
        "attributes": [attribute("code.file.path", "sample.js"),
                       {"key": "code.line.number", "value": {"intValue": "42"}},
                       {"key": "details", "value": {"kvlistValue": {"values": [
                           attribute("secret", "opaque-attribute-secret"),
                       ]}}}],
    }
    mixed = {"resourceLogs": [
        resource([record, {"severityNumber": 25}, {"timeUnixNano": "18446744073709551615"},
                  {"body": {"stringValue": "a" * 66_000}}]),
        resource([{}], service="other"),
        resource([{}], release="fixture@example.com"),
    ]}
    release = Event()
    actions[0] = [release]
    first = len(attempted)
    before = len(stored)
    compressed = gzip.compress(json.dumps(mixed).encode())
    with ThreadPoolExecutor(max_workers=1) as worker:
        pending = worker.submit(send, compressed, 200, key=ingest.PUBLIC_KEY, encoding="gzip",
                                media="Application/JSON; charset=UTF-8")
        try:
            ingest.until(time.monotonic() + 5, lambda: len(attempted) > first or pending.done())
            if pending.done():
                pending.result()
            assert len(stored) == before and not pending.done(), "OTLP replied before its PUT"
        finally:
            release.set()
        _, response = pending.result()
    assert json.loads(response)["partialSuccess"]["rejectedLogRecords"] == "5"
    [(_, rows, trailer)] = groups(stored, before, 0)
    [row] = rows
    assert row["project_id"] == 2 and row["service"] == "mobile" and row["env"] == "production"
    assert row["release"] == "1.2.3" and row["ts"] == 1544712660300000123
    assert row["trace_id"] == "5b8efff798038103d269b633813fc60c" and row["span_id"] == "eee19b7ec3c1b174"
    assert row["callsite"] == {"file": "sample.js", "line": 42}
    assert row["body"] == {"message": "json <email>", "token": "<secret:kv_secret>"}
    rendered = json.dumps(row)
    for secret in ("opaque-resource-secret", "opaque-scope-cookie", "opaque-attribute-secret"):
        assert secret not in rendered, row
    assert trailer["rows"] == 1 and trailer["batches"][0]["project_id"] == 2
    canonical = [row for _, rows, _ in groups(stored, 0, 1) for row in rows]
    assert len(canonical) == 3 and canonical[0]["body"] == "Example log record"
    assert canonical[0]["trace_id"] == "5b8efff798038103d269b633813fc60c"
    assert all(row["project_id"] == 1 for row in canonical)
    print("PASS OTLP native canonical protobuf, binary and JSON partial success, tenant scope and redaction before PUT")

    first_otlp_id = groups(stored, 0, 1)[0][2]["batches"][0]["batch_id"]
    before = len(stored)
    send((fixtures / "otlp-logs.pb").read_bytes(), 200, media=protobuf)
    [(_, rows, trailer)] = groups(stored, before, 1)
    assert len(rows) == 1 and rows[0] == {**canonical[0], "observed_ts": rows[0]["observed_ts"]}
    assert trailer["batches"][0]["batch_id"] != first_otlp_id
    print("PASS identical OTLP exports retain independent durable batch identities")

    actions[1] = ["drop", "drop"]
    first = len(stored)
    headers, detail = send(partial, 503, media=protobuf)
    assert headers["retry-after"] == "5" and detail == b"\x12\x0bunavailable"
    assert len(stored) == first
    print("PASS OTLP storage outage returns retryable Status without partial success")

    def check_exporter(command, endpoint, expected):
        first = len(stored)
        env = {**os.environ, "BIND_OTLP_URL": endpoint, "BIND_OTLP_TEST_KEY": ingest.SERVER_KEY}
        if args.node_modules:
            env["NODE_PATH"] = str(args.node_modules.resolve())
        subprocess.run(command, check=True, env=env, timeout=25)
        rows = [row for _, rows, _ in groups(stored, first, 1) for row in rows]
        assert [(row["service"], row["body"], row["callsite"]["file"], row["callsite"]["line"])
                for row in rows] == expected, rows
        assert all(row["project_id"] == 1 and row["env"] == "integration" for row in rows), rows

    if args.node_modules:
        check_exporter(["node", GATEWAY / "tests/otlp-node/export.cjs"], url, [
            ("otlp-node", "node json exporter <email>", "fixture.cjs", 22),
            ("otlp-node", "node protobuf exporter <email>", "fixture.cjs", 22),
        ])
        print("PASS official Node gzip JSON and protobuf exporters persisted logs through a buffered HTTP hop")
    if args.swift_exporter:
        check_exporter([args.swift_exporter.resolve()], url, [
            ("otlp-swift", "swift exporter <email>", "fixture.swift", 12),
        ])
        print("PASS official Swift gzip protobuf exporter persisted a log directly to the gateway")

    sql("-c", "UPDATE public.ingest_keys SET revoked_at = now() WHERE key_id = 'server01'")

    def revoked():
        status, _, _ = exchange(f"127.0.0.1:{port}", "POST", "/otlp/v1/logs", b"{}", {
            "Authorization": f"Bearer {ingest.SERVER_KEY}", "Content-Type": "application/json",
        })
        return status == 401

    ingest.until(time.monotonic() + 8, revoked)
    print("PASS OTLP rejects the revoked key after the production snapshot refresh")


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


def build_clock_gateway(directory):
    build = ROOT / ".build"
    build.mkdir(exist_ok=True)
    binary = directory / "gateway-clock"
    with tempfile.TemporaryDirectory(prefix="gateway-clock-", dir=build) as tmp:
        project = Path(tmp)
        for source in ("mesh.toml", "gateway.mpl", "stream_registrar.mpl"):
            shutil.copyfile(GATEWAY / source, project / source)
        (project / "main.mpl").write_text('''from Gateway import serve_gateway

fn read_clock(path :: String) -> Int!String do
  let text = File.read(path)?
  case String.to_int(String.trim(text)) do
    Some(now) -> Ok(now)
    None -> Err("invalid fixture clock")
  end
end

fn main() do
  let path = Env.get("BIND_FIXTURE_RETRY_CLOCK", "")
  serve_gateway(fn -> case read_clock(path) do
    Ok(now) -> now
    Err(error) -> panic(error)
  end end)
end
''')
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", project, "--output", binary],
                       check=True)
    return binary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("gateway", type=Path, help="path to a built services/gateway executable")
    parser.add_argument("--minio", type=Path, help="use a local MinIO binary instead of Docker")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--otlp", action="store_true", help="exercise the OTLP HTTP routes")
    mode.add_argument("--sdk-retries", action="store_true",
                      help="compile the same gateway with a deterministic SDK retry clock")
    parser.add_argument("--node-modules", type=Path, help="OpenTelemetry Node exporter dependency directory")
    parser.add_argument("--swift-exporter", type=Path, help="path to the built Swift ExportLogs executable")
    parser.add_argument("--loader", type=Path, help="also check the real loader registration binary")
    args = parser.parse_args()
    if not args.otlp and (args.node_modules or args.swift_exporter):
        parser.error("exporter options require --otlp")
    binary = args.gateway.resolve()
    with tempfile.TemporaryDirectory(prefix="bind-gateway-") as tmp:
        directory = Path(tmp)
        gateway_port, pg_port = ingest.port(), ingest.port()
        env = {"PATH": os.environ["PATH"], "HTTP_PORT": str(gateway_port)}
        with launch(binary, env, directory):
            ingest.assert_status(ingest.request(gateway_port, ingest.payload()), 404)
            assert exchange(f"127.0.0.1:{gateway_port}", "POST", "/otlp/v1/logs", b"{}")[0] == 404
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
                        gateway = binary
                        if args.sdk_retries:
                            gateway = build_clock_gateway(directory)
                            clock = directory / "retry-clock"
                            clock.write_text("0")
                            env["BIND_FIXTURE_RETRY_CLOCK"] = str(clock)
                        with launch(gateway, env, directory) as app:
                            if args.sdk_retries:
                                allow.set()
                                check_sdk_retries(gateway_port, clock, actions, attempted, stored)
                            elif args.otlp:
                                allow.set()
                                check_otlp(gateway_port, actions, attempted, stored, sql, args)
                            else:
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
