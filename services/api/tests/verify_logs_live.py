#!/usr/bin/env python3
"""Exercise the opt-in native logs WebSocket against PostgreSQL and ClickHouse."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from datetime import datetime, timezone
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from threading import Event, Lock, Thread
import time
from urllib.parse import parse_qs, urlsplit

from websockets.exceptions import ConnectionClosed
from websockets.sync.client import connect

from verify_auth import HIDDEN_ORG, SESSION, call, digest, status
from verify_logs import (
    EMPTY, FOREIGN, LITERAL, ORIGIN, PROJECT, RESTRICTED, U64_BEFORE_MAX, U64_MAX, USER_ID,
    VISIBLE_ORG, append_deletion, login, logs_api,
)

OTHER_USER = "10000000-0000-0000-0000-000000000003"
DAY_NS = 86_400 * 10**9
SEQ = 9_223_372_036_854_775_810


class ReadBarrier:
    def __init__(self):
        self.lock = Lock()
        self.pending = None

    def hold(self, project):
        arrived, release = Event(), Event()
        with self.lock:
            assert self.pending is None
            self.pending = project, arrived, release
        return arrived, release

    @contextmanager
    def proxy(self, ch):
        target = urlsplit(ch.url)
        barrier = self

        class Forward(BaseHTTPRequestHandler):
            def do_POST(self):
                upstream = HTTPConnection(target.hostname, target.port, timeout=4)
                headers = {name: self.headers[name] for name in ("X-ClickHouse-User", "X-ClickHouse-Key")}
                body = self.rfile.read(int(self.headers["Content-Length"]))
                try:
                    upstream.request("POST", self.path, body, headers)
                    response = upstream.getresponse()
                    payload = response.read()
                finally:
                    upstream.close()
                quota = parse_qs(urlsplit(self.path).query).get("quota_key")
                with barrier.lock:
                    hold = barrier.pending
                    if hold and quota == [hold[0]]:
                        barrier.pending = None
                    else:
                        hold = None
                if hold:
                    _, arrived, release = hold
                    arrived.set()
                    release.wait(timeout=4)
                self.send_response(response.status)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def log_message(self, *_):
                pass

        with ThreadingHTTPServer(("127.0.0.1", 0), Forward) as server:
            thread = Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                yield f"http://127.0.0.1:{server.server_port}"
            finally:
                server.shutdown()
                thread.join()


def socket_at(port, cookie, *, project=PROJECT, origin=ORIGIN, extra_headers=(), suffix=""):
    headers = list(extra_headers)
    if cookie:
        headers.append(("Cookie", cookie))
    if origin is not None:
        headers.append(("Origin", origin))
    return connect(
        f"ws://127.0.0.1:{port}/v1/projects/{project}/logs/live{suffix}",
        additional_headers=headers, proxy=None, open_timeout=4, close_timeout=2,
    )


def assert_closed(ws, code=1008, reason=None, timeout=9):
    try:
        message = ws.recv(timeout=timeout)
    except ConnectionClosed as error:
        assert error.rcvd and error.rcvd.code == code, error
        if reason:
            assert reason in error.rcvd.reason, error.rcvd
    else:
        raise AssertionError(f"expected WebSocket close, received {message!r}")


def subscribe(ws, query):
    ws.send(json.dumps(query))


def rows(ws, expected, timeout=9):
    message = json.loads(ws.recv(timeout=timeout))
    assert set(message) == {"type", "rows"} and message["type"] == "logs", message
    assert [row["rec_seq"] for row in message["rows"]] == [str(seq) for seq in expected], message
    assert all(isinstance(row[key], str) for row in message["rows"]
               for key in ("ts_ns", "rec_seq", "template_id", "event_id")), message
    return message["rows"]


def insert(ch, project, ns, seq, body, *, env="prod", service="live", severity=17):
    second, nanos = divmod(ns, 10**9)
    timestamp = datetime.fromtimestamp(second, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    row = dict(project_id=int(project), ts=f"{timestamp}.{nanos:09}", rec_seq=str(seq),
               template_id=U64_MAX, event_id=U64_BEFORE_MAX, body=body, retention_days=30,
               env=env, service=service, severity=severity, release="v1")
    ch.execute("INSERT INTO bind.logs FORMAT JSONEachRow\n" + json.dumps(row), user="logs_seed")


def reads(ch, project=None):
    where = "" if project is None else f" AND quota_key = '{project}'"
    return int(ch.execute("SELECT coalesce(sum(queries), 0) FROM system.quotas_usage "
                          "WHERE quota_name = 'bind_project_quota'" + where))


def other_session(sql):
    token = os.urandom(32).hex()
    sql("-c", f"""
        INSERT INTO users (id, display_name) VALUES ('{OTHER_USER}', 'Other tenant');
        INSERT INTO identities (provider, subject, user_id, email, email_verified)
          VALUES ('email', 'other-tenant', '{OTHER_USER}', 'other@example.test', true);
        INSERT INTO memberships (org_id, user_id, role) VALUES ('{HIDDEN_ORG}', '{OTHER_USER}', 'viewer');
        INSERT INTO sessions (token_hash, user_id)
          VALUES (decode('{digest(token)}', 'hex'), '{OTHER_USER}');
    """)
    return "__Host-bind_session=" + token


def verify_rejections(ws_port, cookie, ch, base):
    query = {"kind": "logs", "from_ns": str(base), "until_ns": str(2**63 - 1)}
    for kwargs in (
        {"origin": None}, {"origin": "null"}, {"origin": "https://other.example"},
        {"origin": ORIGIN + "/"},
        {"origin": f"{ORIGIN}, {ORIGIN}"},
        {"extra_headers": (("Origin", ORIGIN),)},
        {"extra_headers": (("oRiGiN", ORIGIN),)},
        {"extra_headers": (("Origin", "https://other.example"),)},
        {"extra_headers": (("Cookie", cookie),)},
        {"suffix": "?project_id=" + FOREIGN}, {"suffix": "/"}, {"project": "0" + PROJECT},
        {"project": FOREIGN}, {"project": RESTRICTED},
    ):
        with socket_at(ws_port, cookie, **kwargs) as ws:
            assert_closed(ws)
    for invalid_cookie in (None, cookie + "; " + cookie, "__Host-bind_session=" + "0" * 64):
        with socket_at(ws_port, invalid_cookie) as ws:
            assert_closed(ws)

    malformed = [
        "{", '"not a query"', json.dumps(query | {"kind": "events"}),
        json.dumps(query | {"from_ns": base}), json.dumps(query | {"limit": 201}),
        json.dumps(query | {"until_ns": str(base)}),
        json.dumps(query | {"from_ns": str(base - DAY_NS)}),
        json.dumps(query | {"project_id": FOREIGN}), json.dumps(query | {"scope": "org"}),
        json.dumps(query | {"page_after": {"ts_ns": str(base), "rec_seq": "1"}}),
        json.dumps(query | {"filters": [{"field": "project_id", "op": "eq", "value": FOREIGN}]}),
        json.dumps(query | {"filters": [{"field": "severity", "op": "gte", "value": 256}]}),
        json.dumps(query | {"text": "é" * 129}),
        json.dumps(query | {"text": "x" * 65536}),
    ]
    for raw in malformed:
        with socket_at(ws_port, cookie) as ws:
            ws.send(raw)
            assert_closed(ws)
    with socket_at(ws_port, cookie) as ws:
        ws.send(json.dumps(query).encode())
        assert_closed(ws, 1003, "text subscription")
    with socket_at(ws_port, cookie) as ws:
        ws.send("x" * 262_145)
        assert_closed(ws, 1009)
    with socket_at(ws_port, cookie) as ws:
        assert_closed(ws, reason="Send a logs query")
    assert reads(ch) == 0, reads(ch)
    print("PASS exact single Origin/Cookie, route and tenant scope, text opcode, typed query and message caps")


def verify_rows(http_port, ws_port, cookie, csrf, second_cookie, ch, base):
    historical = {"kind": "logs", "from_ns": str(base + 1), "until_ns": str(base + 3),
                  "text": "TIMEOUT restart",
                  "filters": [{"field": "env", "op": "eq", "value": LITERAL}]}
    path = f"/v1/projects/{PROJECT}/logs/query"
    _, page = status(call(http_port, "POST", path, historical, cookie=cookie, csrf=csrf), 200)
    with socket_at(ws_port, cookie) as ws:
        subscribe(ws, historical)
        assert rows(ws, [U64_MAX]) == page["rows"]
        subscribe(ws, historical)
        assert_closed(ws, reason="one subscription")

    query = {"kind": "logs", "from_ns": str(base + 10), "until_ns": str(2**63 - 1), "limit": 1,
             "text": "ready", "filters": [
                 {"field": "service", "op": "eq", "value": "live"},
                 {"field": "severity", "op": "in", "value": [17, 18]},
             ]}
    insert(ch, PROJECT, base + 20, SEQ, "Ready before socket")
    insert(ch, PROJECT, base + 20, SEQ + 1, "Ready same timestamp")
    insert(ch, PROJECT, base + 21, SEQ + 2, "Ready wrong service", service="hidden")
    insert(ch, FOREIGN, base + 20, SEQ + 3, "Ready other tenant")
    with socket_at(ws_port, cookie) as primary, socket_at(ws_port, second_cookie, project=FOREIGN) as other:
        subscribe(primary, query)
        subscribe(other, query)
        assert rows(other, [SEQ + 3])[0]["body"] == "Ready other tenant"
        rows(primary, [SEQ])
        rows(primary, [SEQ + 1])
        insert(ch, PROJECT, base + 15, SEQ + 4, "Ready late event time on same connection")
        insert(ch, PROJECT, base + 25, SEQ + 5, "Ready post-subscription")
        assert rows(primary, [SEQ + 4])[0]["ts_ns"] == str(base + 15)
        rows(primary, [SEQ + 5])
        with socket_at(ws_port, cookie) as pending:
            with socket_at(ws_port, cookie) as over_cap:
                assert_closed(over_cap)
            subscribe(pending, query)
            rows(pending, [SEQ])

    insert(ch, PROJECT, base + 25, SEQ + 6, "Ready at the inclusive reconnect bound")
    insert(ch, PROJECT, base + 24, SEQ + 7, "Ready older than reconnect bound")
    insert(ch, PROJECT, base + 27, SEQ + 8, "Ready after disconnect")
    with socket_at(ws_port, cookie) as ws:
        subscribe(ws, query | {"from_ns": str(base + 25), "limit": 200})
        rows(ws, [SEQ + 5, SEQ + 6, SEQ + 8])
    print("PASS HTTP/WS DTO parity, bounded catch-up, new and late writes, independent tenant delivery and reconnect overlap")


def verify_dashboard_streams(ws_port, cookie, ch, base):
    insert(ch, PROJECT, base + 30, SEQ + 10, "Orders pane", service="orders")
    insert(ch, PROJECT, base + 30, SEQ + 11, "Payments pane", service="payments")
    query = {"kind": "logs", "from_ns": str(base + 30), "until_ns": str(2**63 - 1)}
    streams = [
        {"id": "itm_Orders", "query": query | {"filters": [{"field": "service", "op": "eq", "value": "orders"}]}},
        {"id": "itm_Payments", "query": query | {"filters": [{"field": "service", "op": "eq", "value": "payments"}]}},
    ]
    envelope = {"type": "dashboard_logs", "streams": streams}
    with socket_at(ws_port, cookie) as ws:
        subscribe(ws, envelope)
        for item, body in (("itm_Orders", "Orders pane"), ("itm_Payments", "Payments pane")):
            message = json.loads(ws.recv(timeout=13))
            assert message["type"] == "logs" and message["item"] == item, message
            assert [row["body"] for row in message["rows"]] == [body], message
        insert(ch, PROJECT, base + 31, SEQ + 12, "Orders continued", service="orders")
        message = json.loads(ws.recv(timeout=13))
        assert message["item"] == "itm_Orders" and [row["body"] for row in message["rows"]] == ["Orders continued"]
    with socket_at(ws_port, cookie) as ws:
        subscribe(ws, envelope | {"streams": [streams[0], streams[0]]})
        assert_closed(ws, reason="IDs must be distinct")
    print("PASS one dashboard socket, isolated stream filters, independent read positions and duplicate ID rejection")


def verify_deletion(http_port, ws_port, cookie, csrf, sql, ch, base, barrier):
    same_tick = {"kind": "logs", "from_ns": str(base + 2), "until_ns": str(base + 3)}

    def history(query, project=PROJECT):
        return call(http_port, "POST", f"/v1/projects/{project}/logs/query", query, cookie=cookie, csrf=csrf)

    with ThreadPoolExecutor(max_workers=1) as executor:
        arrived, release = barrier.hold(PROJECT)
        result = executor.submit(history, same_tick)
        try:
            assert arrived.wait(3), "historical read did not reach the response barrier"
            assert append_deletion(sql, 1, "record_ids", [U64_MAX]) == "1"
        finally:
            release.set()
        status(result.result(timeout=5), 503, "logs_unavailable")
    _, page = status(history(same_tick), 200)
    assert [row["rec_seq"] for row in page["rows"]] == [U64_BEFORE_MAX], page
    assert ch.execute(f"SELECT count() FROM bind.logs WHERE project_id = {PROJECT} AND rec_seq = {U64_MAX}",
                      user="logs_seed") == "1"

    timestamp = base + 28
    live_seq = SEQ + 9
    live_query = same_tick | {"from_ns": str(timestamp), "until_ns": str(timestamp + 1)}
    insert(ch, PROJECT, timestamp, live_seq, "held WebSocket record")
    with socket_at(ws_port, cookie) as ws:
        arrived, release = barrier.hold(PROJECT)
        subscribe(ws, live_query)
        try:
            assert arrived.wait(9), "live read did not reach the response barrier"
            assert append_deletion(sql, 2, "record_ids", [live_seq]) == "2"
        finally:
            release.set()
        assert_closed(ws, reason="Refresh history and reconnect")
    assert status(history(live_query), 200)[1] == {"rows": [], "next_cursor": None}
    print("PASS held HTTP and WebSocket responses are discarded when the deletion epoch advances")

    reads_before = reads(ch, EMPTY)
    assert append_deletion(sql, 3, "actor", project=EMPTY, value_digest="a" * 64) == "1"
    status(history(same_tick, EMPTY), 503, "logs_unavailable")
    assert reads(ch, EMPTY) == reads_before
    print("PASS pending deletion closes history before ClickHouse")


def verify_revocation(ws_port, cookie, second_cookie, sql, ch, base, barrier):
    query = {"kind": "logs", "from_ns": str(base + 2), "until_ns": str(base + 3)}
    membership = f"WHERE org_id = '{VISIBLE_ORG}' AND user_id = '{USER_ID}'"
    sql("-c", "UPDATE memberships SET role = 'admin' " + membership)
    with socket_at(ws_port, cookie, project=RESTRICTED) as ws:
        subscribe(ws, query)
        rows(ws, [4])
        sql("-c", "UPDATE memberships SET role = 'viewer' " + membership)
        assert_closed(ws, reason="access to this project")
    with socket_at(ws_port, cookie) as ws, socket_at(ws_port, second_cookie, project=FOREIGN) as other:
        arrived, release = barrier.hold(PROJECT)
        subscribe(ws, query)
        try:
            assert arrived.wait(9), "ClickHouse read did not reach the response barrier"
            subscribe(other, query)
            rows(other, [5], timeout=2)
            sql("-c", "DELETE FROM memberships " + membership)
        finally:
            release.set()
        assert_closed(ws, reason="access to this project")
    with socket_at(ws_port, second_cookie, project=FOREIGN) as ws:
        subscribe(ws, query)
        rows(ws, [5])
        sql("-c", f"DELETE FROM sessions WHERE user_id = '{OTHER_USER}'")
        assert_closed(ws, reason="session ended")
    reads_after_close = reads(ch)
    time.sleep(5.5)
    assert reads(ch) == reads_after_close, (reads(ch), reads_after_close)
    ch.execute("SYSTEM FLUSH LOGS")
    assert ch.execute("SELECT DISTINCT Settings['readonly'] FROM system.query_log "
                      "WHERE initial_user = 'bind_dash' AND query_kind = 'Select' AND type = 'QueryFinish'") == "1"
    quota_keys = ch.execute("SELECT DISTINCT quota_key FROM system.quotas_usage "
                            "WHERE quota_name = 'bind_project_quota' AND queries > 0")
    assert set(quota_keys.splitlines()) == {PROJECT, RESTRICTED, FOREIGN}, quota_keys
    print("PASS restricted role, membership and session revocation, polling cancellation and read-only project quotas")


def main():
    barrier = ReadBarrier()
    with logs_api(live=True, reader_proxy=barrier.proxy) as (http_port, ws_port, mail, sql, ch, base):
        cookie, csrf = login(http_port, mail)
        second_cookie = other_session(sql)
        status(call(http_port, "GET", SESSION, cookie=second_cookie), 200)
        verify_rejections(ws_port, cookie, ch, base)
        verify_rows(http_port, ws_port, cookie, csrf, second_cookie, ch, base)
        verify_dashboard_streams(ws_port, cookie, ch, base)
        verify_deletion(http_port, ws_port, cookie, csrf, sql, ch, base, barrier)
        verify_revocation(ws_port, cookie, second_cookie, sql, ch, base, barrier)


if __name__ == "__main__":
    main()
