#!/usr/bin/env python3
"""End-to-end local Envoy Compose + real assembled Mesh API test for T1.8.2.

Exercises the real assembled services/api binary (HTTP + separate private Mesh WS
listener) behind the loopback Docker Compose Envoy harness (infra/local/compose.yml),
verifying:
- HTTP /v1/projects/{id}/onboarding/install routes to bind_api.
- Exact /v1/projects/{positive_id}/onboarding/install/live HTTP/1.1 WS upgrades
  with single exact configured app Origin route to the private Mesh WS listener.
- Repeated Origin (same and mixed casing), null/missing/foreign Origin, and
  non-matching paths are rejected before 101 by Envoy (never reaching Mesh).
- A valid authorized WebSocket upgrade through Envoy receives real install
  messages from the assembled Mesh API (initial state + live committed push
  within 5 seconds, with credential redaction).
- An unauthorized session with valid Origin is closed by Mesh with code 1008
  before any install data is sent.

Uses Python stdlib only (no third-party packages). Requires Docker, pg_config
(or PG_BINDIR), and pinned MESHC / MESH_RT_LIB_PATH.
"""

import base64
from hashlib import sha1, sha256
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import runpy
import socket
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

ROOT = Path(__file__).resolve().parents[3]
COMPOSE_FILE = ROOT / "infra/local/compose.yml"
TEMPLATE = ROOT / "templates/email/magic_link.txt"
FINISH = runpy.run_path(str(ROOT / "db/tests/migrations/load_finish/verify.py"))

ORIGIN = "https://app.bind.example"
INGEST = "https://ingest.bind.example"
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
COOKIES = [f"__Host-bind_session={byte * 64}" for byte in ("1", "2")]
CREDENTIAL = "bsk_Example1_" + "A" * 43
RECEIVED = "2026-11-26T20:50:01.123+05:30"
INCARNATION = "30000000-0000-0000-0000-000000000001"
FIRST = {
    "received_at": "2026-11-26T15:20:01.123000Z",
    "service": "api",
    "env": "dev",
    "release": None,
    "severity": 9,
    "body": {"<redacted>": ["Bearer <redacted>", 2, None]},
    "shape": {"kind": "matched", "file": "src/index.ts", "line": 7},
}


def open_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def compose_env(project_name, **overrides):
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith("BIND_")
        and k not in ("GATEWAY_PORT", "API_PORT", "COMPOSE_PROJECT_NAME")
    }
    env["COMPOSE_PROJECT_NAME"] = project_name
    env.update({k: str(v) for k, v in overrides.items()})
    return env


def provision_and_prepare(db):
    db.query(
        "CREATE ROLE bind_migrator LOGIN; CREATE ROLE bind_api LOGIN; "
        "CREATE ROLE bind_loader LOGIN; CREATE ROLE bind_gateway LOGIN; "
        "CREATE ROLE bind_load_dispatcher LOGIN",
        database="postgres",
    )
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
    db_url = db.url("bind_migrator", "bind_test")
    os.environ["PATH"] = os.pathsep.join([str(db.bin), os.environ["PATH"]])
    migrate["migrate_postgres"](db_url, migrate["postgres_pairs"]())
    db.query(
        """
        GRANT SELECT, UPDATE ON sessions TO bind_api;
        GRANT SELECT ON organizations, memberships, projects TO bind_api;
        INSERT INTO organizations (id, slug, name) VALUES
            ('10000000-0000-0000-0000-000000000001', 'one', 'One'),
            ('10000000-0000-0000-0000-000000000002', 'two', 'Two');
        INSERT INTO users (id)
            SELECT ('20000000-0000-0000-0000-00000000000' || id)::uuid
            FROM generate_series(1, 2) AS t(id);
        INSERT INTO memberships (org_id, user_id, role) VALUES
            ('10000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000001', 'owner'),
            ('10000000-0000-0000-0000-000000000002', '20000000-0000-0000-0000-000000000002', 'viewer');
        INSERT INTO projects (org_id, slug, name, access) VALUES
            ('10000000-0000-0000-0000-000000000001', 'first', 'First', 'restricted'),
            ('10000000-0000-0000-0000-000000000002', 'second', 'Second', 'org');
        """
    )
    for user, cookie in enumerate(COOKIES, 1):
        digest = sha256(bytes.fromhex(cookie.split("=", 1)[1])).hexdigest()
        db.query(
            f"""
            INSERT INTO sessions (token_hash, user_id)
            VALUES (decode('{digest}', 'hex'), '20000000-0000-0000-0000-00000000000{user}')
            """
        )

    flush = FINISH["register"](db, 1, "install-envoy-fixture")
    spec = FINISH["segment"]("install-envoy-fixture", 1, flush, 1)
    loader = FINISH["loader"]
    sql_json = FINISH["sql_json"]
    assert loader(db, "acquire_lease(1, 'install', 120000)") == "1"
    segment = int(loader(db, f"""pin_unit(1, 1, 7, '{{"1":30}}', {sql_json([spec])})"""))
    loader(db, f"select_unit_batches(1, 1, {segment}, {sql_json([[segment, 0, 1, 'a', 1]])})")
    loader(
        db,
        f"prepare_unit(1, 1, {segment}, '{INCARNATION}', {sql_json([[segment, 0, 0, flush, 'first', None]])}, '[0,0,0,0,0]')",
    )
    db.query(
        f"""
        INSERT INTO loader_write_targets
            (incarnation, endpoint, server_uuid, database_name, replica_name, logs_path, events_path,
             reader_user, writer_user, qualification, frozen)
        VALUES ('{INCARNATION}', 'http://127.0.0.1:1', gen_random_uuid(), 'bind', 'fixture',
                '/logs', '/events', 'reader', 'writer', 'fixture', false);
        INSERT INTO loader_write_shards VALUES (1, '{INCARNATION}');
        """
    )
    assert loader(db, "request_write(1, 1, 'install')") == "f"
    observed = db.query(
        f"SELECT jsonb_object_agg(partition_day, rec_seqs) FROM loader_unit_parts "
        f"WHERE first_ordinal = {segment} AND table_name = 'logs'"
    )
    db.query(
        f"SELECT loader_write_mark('{INCARNATION}', 1, 1, 1, 'install', {segment}, 0, 'logs', '{observed}')",
        "bind_load_dispatcher",
    )
    evidence = FINISH["evidence"]([[230, False]], [FINISH["counters"](1, 1)])
    finish = FINISH["finish_sql"](1, 1, segment, INCARNATION, {str(segment): evidence})
    assert db.query(finish, "bind_loader") == "1|0"
    return segment


def wait_for_health(proc, port):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"api exited early with code {proc.returncode}")
        try:
            conn = HTTPConnection("127.0.0.1", port, timeout=1)
            conn.request("GET", "/healthz")
            resp = conn.getresponse()
            body = resp.read()
            conn.close()
            if resp.status == 200 and b'"ok"' in body:
                return
        except OSError:
            pass
        time.sleep(0.1)
    raise TimeoutError(f"api did not become ready on :{port}")


class RawWsClient:
    """Minimal RFC 6455 client over stdlib TCP sockets for exact wire-level assertions."""

    def __init__(self, port, req_path, header_lines, timeout=5.0):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=timeout)
        self.sock.settimeout(timeout)
        self.buf = bytearray()
        lines = [f"GET {req_path} HTTP/1.1", "Host: 127.0.0.1"]
        for k, v in header_lines:
            lines.append(f"{k}: {v}")
        self.sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode("ascii"))
        head = self._read_until(b"\r\n\r\n").decode("latin1")
        head_lines = head.split("\r\n")
        self.status_line = head_lines[0]
        parts = self.status_line.split(" ")
        self.status = int(parts[1]) if len(parts) > 1 and parts[1].isdigit() else 0
        self.headers = {}
        for line in head_lines[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                self.headers[k.strip().lower()] = v.strip()

    def _read_exact(self, n, timeout=None):
        if timeout is not None:
            self.sock.settimeout(timeout)
        while len(self.buf) < n:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise EOFError("socket closed")
            self.buf.extend(chunk)
        out = bytes(self.buf[:n])
        del self.buf[:n]
        return out

    def _read_until(self, marker):
        while marker not in self.buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                break
            self.buf.extend(chunk)
        idx = self.buf.find(marker)
        if idx < 0:
            out = bytes(self.buf)
            self.buf.clear()
            return out
        out = bytes(self.buf[:idx])
        del self.buf[: idx + len(marker)]
        return out

    def recv_frame(self, timeout=5.0):
        header = self._read_exact(2, timeout=timeout)
        opcode = header[0] & 0x0F
        masked = (header[1] & 0x80) != 0
        length = header[1] & 0x7F
        if length == 126:
            length = struct.unpack("!H", self._read_exact(2, timeout=timeout))[0]
        elif length == 127:
            length = struct.unpack("!Q", self._read_exact(8, timeout=timeout))[0]
        mask = self._read_exact(4, timeout=timeout) if masked else b""
        payload = bytearray(self._read_exact(length, timeout=timeout))
        if masked:
            for i in range(length):
                payload[i] ^= mask[i % 4]
        return opcode, bytes(payload)

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass

    def __enter__(self):
        return self

    def __exit__(self, *_exc):
        self.close()


def ws_headers(origin_pairs, *, cookie=None, connection="Upgrade", upgrade="websocket"):
    key = base64.b64encode(os.urandom(16)).decode("ascii")
    hdrs = list(origin_pairs)
    if cookie:
        hdrs.append(("Cookie", cookie))
    hdrs.extend(
        [
            ("Upgrade", upgrade),
            ("Connection", connection),
            ("Sec-WebSocket-Key", key),
            ("Sec-WebSocket-Version", "13"),
        ]
    )
    return key, hdrs


def main():
    meshc = os.environ.get("MESHC", "meshc")
    with TemporaryDirectory(prefix="bind-t182-envoy-api-") as directory:
        work = Path(directory)
        binary = work / "api"
        subprocess.run(
            [meshc, "build", str(ROOT / "services/api"), "--output", str(binary)],
            cwd=ROOT,
            check=True,
            timeout=120,
        )
        print("PASS  1. Built real assembled services/api binary", flush=True)

        with FINISH["PG_FIXTURE"](work) as db:
            segment = provision_and_prepare(db)
            api_port = open_port()
            ws_port = open_port()
            gw_port = open_port()
            envoy_port = open_port()
            admin_port = open_port()

            mail_token = work / "email-token"
            mail_token.write_text("fixture-token")
            api_env = {
                **{k: v for k, v in os.environ.items() if not k.startswith("BIND_")},
                "HTTP_PORT": str(api_port),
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

            proj = f"bind-t182-api-{os.getpid()}-{int(time.time())}"
            env = compose_env(
                proj,
                BIND_ENVOY_PORT=envoy_port,
                BIND_ENVOY_ADMIN_PORT=admin_port,
                GATEWAY_PORT=gw_port,
                API_PORT=api_port,
                BIND_INSTALL_WS_PORT=ws_port,
                BIND_APP_ORIGIN=ORIGIN,
            )

            api_proc = subprocess.Popen([str(binary)], env=api_env)
            try:
                wait_for_health(api_proc, api_port)
                subprocess.run(
                    [
                        "docker",
                        "compose",
                        "--progress",
                        "plain",
                        "-f",
                        str(COMPOSE_FILE),
                        "up",
                        "-d",
                        "--wait",
                        "--wait-timeout",
                        "60",
                        "envoy",
                    ],
                    env=env,
                    check=True,
                )
                print(
                    f"PASS  2. Real assembled API (http={api_port}, private ws={ws_port}) ready behind Compose Envoy (127.0.0.1:{envoy_port})",
                    flush=True,
                )

                # 3. HTTP install status through Envoy -> bind_api
                conn = HTTPConnection("127.0.0.1", envoy_port, timeout=5)
                conn.request(
                    "GET",
                    "/v1/projects/1/onboarding/install",
                    headers={"Origin": ORIGIN, "Cookie": COOKIES[0]},
                )
                resp = conn.getresponse()
                body = json.loads(resp.read().decode("utf8"))
                hdrs = {k.lower(): v for k, v in resp.getheaders()}
                conn.close()
                assert resp.status == 200, (resp.status, body)
                assert body == {"ingest_origin": INGEST, "first_record": None}, body
                assert hdrs.get("access-control-allow-origin") == ORIGIN, hdrs
                print("PASS  3. HTTP GET /v1/projects/1/onboarding/install routed through Envoy to real API", flush=True)

                # 4. Pre-101 Envoy rejections against real Mesh API
                negative_cases = [
                    ("repeated same-case valid", "/v1/projects/1/onboarding/install/live", [("Origin", ORIGIN), ("Origin", ORIGIN)]),
                    ("repeated same-case foreign+valid", "/v1/projects/1/onboarding/install/live", [("Origin", "https://evil.example"), ("Origin", ORIGIN)]),
                    ("repeated mixed-case valid", "/v1/projects/1/onboarding/install/live", [("Origin", ORIGIN), ("oRiGiN", ORIGIN)]),
                    ("repeated mixed-case foreign+valid", "/v1/projects/1/onboarding/install/live", [("oRiGiN", "https://evil.example"), ("Origin", ORIGIN)]),
                    ("null origin", "/v1/projects/1/onboarding/install/live", [("Origin", "null")]),
                    ("missing origin", "/v1/projects/1/onboarding/install/live", []),
                    ("foreign origin", "/v1/projects/1/onboarding/install/live", [("Origin", "https://other.bind.example")]),
                    ("project 0", "/v1/projects/0/onboarding/install/live", [("Origin", ORIGIN)]),
                    ("project 01", "/v1/projects/01/onboarding/install/live", [("Origin", ORIGIN)]),
                    ("trailing slash", "/v1/projects/1/onboarding/install/live/", [("Origin", ORIGIN)]),
                    ("query string", "/v1/projects/1/onboarding/install/live?x=1", [("Origin", ORIGIN)]),
                ]
                for label, req_path, origin_pairs in negative_cases:
                    _, req_hdrs = ws_headers(origin_pairs, cookie=COOKIES[0])
                    with RawWsClient(envoy_port, req_path, req_hdrs) as ws:
                        assert ws.status == 403, f"{label}: expected 403 before 101, got {ws.status_line}"
                print(
                    f"PASS  4. All {len(negative_cases)} repeated/invalid Origin & non-matching path attempts rejected with 403 before 101",
                    flush=True,
                )

                # 5. Valid authorized upgrade through Envoy -> real Mesh WS initial frame + live committed push
                key, req_hdrs = ws_headers([("Origin", ORIGIN)], cookie=COOKIES[0])
                expected_accept = base64.b64encode(sha1((key + WS_GUID).encode("ascii")).digest()).decode("ascii")
                with RawWsClient(envoy_port, "/v1/projects/1/onboarding/install/live", req_hdrs) as ws:
                    assert ws.status == 101, ws.status_line
                    assert ws.headers.get("sec-websocket-accept") == expected_accept, ws.headers
                    opcode, payload = ws.recv_frame(timeout=5.0)
                    assert opcode == 1, opcode
                    assert json.loads(payload.decode("utf8")) == {"type": "install", "first_record": None}

                    # Commit a real loader observation as bind_loader and expect live push within 5s.
                    obs_sql = (
                        f"SELECT public.loader_observe_install_record(1, {segment}, 0, '{RECEIVED}', "
                        f"'api', 'dev', NULL, 9::smallint, "
                        f"{FINISH['sql_json']({CREDENTIAL: [f'Bearer {CREDENTIAL}', 2, None]})}, "
                        f"'matched', 'src/index.ts', 7);"
                    )
                    start = time.monotonic()
                    assert db.query(obs_sql, "bind_loader") == "t"
                    opcode2, payload2 = ws.recv_frame(timeout=5.0)
                    elapsed = time.monotonic() - start
                    assert opcode2 == 1, opcode2
                    text2 = payload2.decode("utf8")
                    assert CREDENTIAL not in text2, "Credential leaked in WS frame"
                    assert json.loads(text2) == {"type": "install", "first_record": FIRST}, text2
                    assert elapsed < 5.0, f"Push exceeded 5s budget: {elapsed:.2f}s"
                print(
                    f"PASS  5. Authorized WS upgrade through Envoy received initial + live committed install message in {elapsed:.2f}s",
                    flush=True,
                )

                # 6. Reconnect with single mixed-case oRiGiN + keep-alive, Upgrade receives stored FIRST record.
                _, req_hdrs2 = ws_headers(
                    [("oRiGiN", ORIGIN)],
                    cookie=COOKIES[0],
                    connection="keep-alive, Upgrade",
                    upgrade="WebSocket",
                )
                with RawWsClient(envoy_port, "/v1/projects/1/onboarding/install/live", req_hdrs2) as ws:
                    assert ws.status == 101, ws.status_line
                    opcode, payload = ws.recv_frame(timeout=5.0)
                    assert opcode == 1 and json.loads(payload.decode("utf8")) == {
                        "type": "install",
                        "first_record": FIRST,
                    }

                # 7. Valid Origin + wrong tenant cookie passes Envoy (101) and is closed by Mesh with 1008.
                _, req_hdrs3 = ws_headers([("Origin", ORIGIN)], cookie=COOKIES[1])
                with RawWsClient(envoy_port, "/v1/projects/1/onboarding/install/live", req_hdrs3) as ws:
                    assert ws.status == 101, ws.status_line
                    opcode, payload = ws.recv_frame(timeout=5.0)
                    assert opcode == 8, f"Expected close frame (opcode 8), got opcode={opcode} payload={payload!r}"
                    close_code = struct.unpack("!H", payload[:2])[0]
                    assert close_code == 1008, f"Expected close code 1008, got {close_code}"
                print(
                    "PASS  6. Reconnect received stored state; wrong-tenant socket closed with 1008 and zero data",
                    flush=True,
                )

                print("\nALL 6 REAL-API + LOCAL ENVOY COMPOSE CHECKS PASSED", flush=True)
            finally:
                subprocess.run(
                    [
                        "docker",
                        "compose",
                        "-f",
                        str(COMPOSE_FILE),
                        "down",
                        "--remove-orphans",
                        "-t",
                        "2",
                    ],
                    env=env,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
                api_proc.terminate()
                try:
                    api_proc.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    api_proc.kill()
                    api_proc.wait()


if __name__ == "__main__":
    main()
