"""Exercise the compiled Mesh routes with disposable PostgreSQL and loopback email."""

import concurrent.futures
import contextlib
import hashlib
import http.client
import http.server
import json
import os
from pathlib import Path
import queue
import re
import secrets
import socket
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit


ROOT = Path(__file__).resolve().parents[3]
TESTS = Path(__file__).resolve().parent
MIGRATIONS = ROOT / "db/migrations/postgres"
ACCOUNTS = MIGRATIONS / "20261126193942_accounts.up.sql"
TOKENS = MIGRATIONS / "20261126200429_login_tokens"
RETURN_TO = MIGRATIONS / "20261126202057_login_token_return_to"
TEMPLATE = ROOT / "templates/email/magic_link.txt"
ORIGIN = "https://app.bind.example"
REQUEST = "/v1/auth/email"
CONFIRM = "/v1/auth/email/confirm"
USER_ID = "6ba5b60d-1a9b-43ca-b452-f0cd45d9ccdd"
EMAIL = "alex@acme.example"


def open_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


@contextlib.contextmanager
def database(directory):
    pg = Path(os.environ.get("PG_BINDIR") or subprocess.check_output(
        ["pg_config", "--bindir"], text=True
    ).strip())
    port = open_port()
    data = directory / "pgdata"
    control = [pg / "pg_ctl", "-D", data, "-w", "-t", "15"]
    subprocess.run(
        [pg / "initdb", "-D", data, "-U", "postgres", "-A", "trust", "--no-locale", "-E", "UTF8"],
        stdout=subprocess.DEVNULL, check=True,
    )
    subprocess.run(
        [*control, "start", "-l", directory / "postgres.log",
         "-o", f"-p {port} -h 127.0.0.1 -c unix_socket_directories='' -c statement_timeout=5000"],
        stdout=subprocess.DEVNULL, check=True,
    )
    url = f"postgresql://postgres@127.0.0.1:{port}/postgres?sslmode=disable"

    def sql(*arguments):
        return subprocess.check_output(
            [pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", url, *arguments],
            text=True, timeout=10,
        ).strip()

    try:
        sql("-1", "-f", ACCOUNTS, "-f", TOKENS.with_suffix(".up.sql"), "-f", RETURN_TO.with_suffix(".up.sql"))
        sql("-c", f"""
            CREATE TABLE fixture_identities (
                email text PRIMARY KEY,
                user_id uuid NOT NULL REFERENCES users,
                verified boolean NOT NULL
            );
            CREATE TABLE fixture_session_failure (fail boolean NOT NULL);
            INSERT INTO fixture_session_failure VALUES (false);
            INSERT INTO users (id) VALUES ('{USER_ID}');
            INSERT INTO fixture_identities VALUES
                ('{EMAIL}', '{USER_ID}', true),
                ('unverified@acme.example', '{USER_ID}', false);
        """)
        yield url, sql
    finally:
        subprocess.run([*control, "stop", "-m", "immediate"], stdout=subprocess.DEVNULL, check=True)


class MockEmail(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.messages.put((self.path, self.headers, payload))
        self.server.release.wait(timeout=8)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        try:
            self.wfile.write(b'{"ErrorCode":0}')
        except BrokenPipeError:
            pass

    def log_message(self, *_args):
        pass


@contextlib.contextmanager
def mock_email():
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockEmail) as server:
        server.messages = queue.Queue()
        server.release = threading.Event()
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            yield server
        finally:
            server.release.set()
            server.shutdown()
            thread.join()


def call_api(port, method, path, body=None, cookie=None, origin=ORIGIN, content_type="application/json"):
    headers = {"Origin": origin, "Content-Type": content_type}
    if cookie:
        headers["Cookie"] = cookie
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
    try:
        conn.request(method, path, json.dumps(body) if body is not None else None, headers)
        response = conn.getresponse()
        return response.status, {k.lower(): v for k, v in response.getheaders()}, response.read()
    finally:
        conn.close()


def wait_for_fixture(process, port):
    for _ in range(100):
        if process.poll() is not None:
            break
        try:
            if call_api(port, "GET", "/healthz")[0] == 200:
                return
        except OSError:
            time.sleep(0.03)
    raise RuntimeError("Mesh HTTP fixture did not start")


def digest(hex_credential):
    return hashlib.sha256(bytes.fromhex(hex_credential)).hexdigest()


def verify(port, provider, sql):
    def request(email=EMAIL, cookie=None, return_to="/acme/payments/logs?level=warn#latest"):
        return call_api(port, "POST", REQUEST, {"email": email, "return_to": return_to}, cookie)

    def confirm(token, cookie=None):
        return call_api(port, "POST", CONFIRM, {"token": token}, cookie)

    def email_token():
        path, headers, message = provider.messages.get(timeout=3)
        assert path == "/email"
        assert headers["X-Postmark-Server-Token"] == "fixture-server-token"
        assert headers["Content-Type"] == "application/json"
        assert message["From"] == "login@bind.example"
        assert message["To"] == EMAIL
        assert message["TrackLinks"] == "None" and message["TrackOpens"] is False
        url = urlsplit(re.search(r"https://[^\s]+", message["TextBody"]).group())
        assert (url.scheme, url.netloc, url.path) == ("https", "app.bind.example", "/login/confirm")
        token, = parse_qs(url.query)["token"]
        assert re.fullmatch("[0-9a-f]{64}", token)
        snapshot = (ROOT / "templates/snapshots/email/magic_link.txt").read_text()
        rendered = f'Subject: {message["Subject"]}\n\n{message["TextBody"]}'
        assert rendered == snapshot.replace("/login/magic?", "/login/confirm?").replace("example-magic-link-token-0001", token)
        return token

    assert call_api(port, "POST", REQUEST, {"email": EMAIL}, origin="https://elsewhere.example")[0] == 403
    assert call_api(port, "POST", REQUEST, {"email": EMAIL}, content_type="text/plain")[0] == 415

    status, headers, body = request("  Alex@acme.example  ")
    assert status == 202, (status, body)
    assert json.loads(body) == {"status": "check_your_inbox"}
    assert headers["cache-control"] == "no-store" and headers["referrer-policy"] == "no-referrer"
    cookie, *flags = headers["set-cookie"].split("; ")
    cookie_name, nonce = cookie.split("=", 1)
    assert cookie_name == "__Host-bind_magic_nonce"
    assert re.fullmatch("[0-9a-f]{64}", nonce)
    assert set(flags) == {"Path=/", "Secure", "HttpOnly", "SameSite=Lax", "Max-Age=1800"}
    token = email_token()
    assert token != nonce

    # The provider still waits on the test's gate while both response paths complete.
    assert request(f"{EMAIL},other@acme.example", cookie)[0] == 422
    for email in (EMAIL, "missing@acme.example", "unverified@acme.example"):
        other_status, other_headers, other_body = request(email, cookie)
        assert (other_status, other_headers["set-cookie"], other_body) == (status, headers["set-cookie"], body)
    second_token = email_token()
    assert token != second_token
    provider.release.set()
    try:
        provider.messages.get(timeout=0.5)
    except queue.Empty:
        pass
    else:
        raise AssertionError("unexpected email for an ineligible address")
    stored = sql("-c", """
        SELECT encode(token_hash, 'hex'), encode(nonce_hash, 'hex'),
               extract(epoch FROM expires_at - created_at)::int
        FROM login_tokens ORDER BY token_hash
    """).splitlines()
    assert stored == sorted(f"{digest(value)}|{digest(nonce)}|900" for value in (token, second_token))
    print("PASS identical request responses, deferred delivery, provider contract, and hashed 15-minute records")

    assert call_api(port, "GET", f"{CONFIRM}?token={token}", cookie=cookie)[0] == 404
    status, _, body = confirm(token)
    assert status == 403 and json.loads(body)["error"]["code"] == "login_link_other_browser"
    status, _, wrong_browser = confirm(token, f"{cookie_name}={secrets.token_hex(32)}")
    assert status == 403 and wrong_browser == body
    assert confirm(token, f"{cookie}; {cookie}")[0] == 403
    assert call_api(port, "POST", CONFIRM, {"token": token}, cookie, origin="https://elsewhere.example")[0] == 403
    assert sql("-c", "SELECT count(*) FROM sessions") == "0"
    assert sql("-c", "SELECT count(*) FROM login_tokens") == "2"

    start = threading.Barrier(8)

    def concurrent_confirm(_):
        start.wait(timeout=3)
        return confirm(token, cookie)

    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as executor:
        replies = sorted(executor.map(concurrent_confirm, range(8)), key=lambda reply: reply[0])
    assert [reply[0] for reply in replies] == [200] + [410] * 7, replies
    assert json.loads(replies[0][2]) == {"return_to": "/acme/payments/logs?level=warn#latest"}
    session_cookie = replies[0][1]["set-cookie"].split(";", 1)[0]
    session_name, session_token = session_cookie.split("=", 1)
    assert session_name == "__Host-bind_session"
    assert sql("-c", "SELECT encode(token_hash, 'hex'), user_id FROM sessions") == f"{digest(session_token)}|{USER_ID}"
    assert confirm(token, cookie)[0] == 410
    print("PASS scanner GET, missing/wrong/duplicate nonce, cross-origin POST, one concurrent winner, and replay")

    sql("-c", "UPDATE fixture_session_failure SET fail = true")
    assert confirm(second_token, cookie)[0] == 503
    assert sql("-c", "SELECT count(*) FROM sessions") == "1"
    assert sql("-c", "SELECT count(*) FROM login_tokens") == "1"
    sql("-c", "UPDATE fixture_session_failure SET fail = false")
    assert confirm(second_token, cookie)[0] == 200
    assert sql("-c", "SELECT count(*) FROM sessions") == "2"
    print("PASS session issuance failure rolls back both writes and permits a retry")

    assert request(cookie=cookie)[0] == 202
    expired = email_token()
    sql("-c", """UPDATE login_tokens
        SET created_at = statement_timestamp() - interval '15 minutes',
            expires_at = statement_timestamp()""")
    assert confirm(expired, cookie)[0] == 410
    assert sql("-c", "SELECT count(*) FROM sessions") == "2"
    status, _, body = call_api(port, "POST", "/prune")
    assert status == 200 and json.loads(body) == {"deleted": 1}
    assert sql("-c", "SELECT count(*) FROM login_tokens") == "0"
    print("PASS expiry and expired-token pruning")

    assert request(cookie=cookie)[0] == 202
    revoked = email_token()
    sql("-c", "UPDATE fixture_identities SET verified = false")
    assert confirm(revoked, cookie)[0] == 410
    assert sql("-c", "SELECT count(*) FROM sessions") == "2"
    print("PASS identity revalidation prevents issuance after address verification is revoked")


def main():
    build = ROOT / ".build"
    build.mkdir(exist_ok=True)
    meshc = os.environ.get("MESHC") or str(build / "toolchain/bin/meshc")
    with tempfile.TemporaryDirectory(prefix="magiclink-", dir=build) as directory:
        directory = Path(directory)
        executable = directory / "fixture"
        subprocess.run([meshc, "build", TESTS / "http", "--output", executable], check=True)
        with database(directory) as (url, sql), mock_email() as provider:
            port = open_port()
            env = dict(
                os.environ,
                MAGICLINK_TEST_DATABASE_URL=url,
                MAGICLINK_TEST_PROVIDER=f"http://127.0.0.1:{provider.server_port}/email",
                MAGICLINK_TEST_PORT=str(port),
                MAGICLINK_TEST_TEMPLATE=str(TEMPLATE),
            )
            log = directory / "http.log"
            with log.open("w") as output, subprocess.Popen([executable], env=env, stderr=output) as process:
                try:
                    wait_for_fixture(process, port)
                    verify(port, provider, sql)
                except BaseException:
                    print(log.read_text())
                    raise
                finally:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()
            sql("-1", "-f", RETURN_TO.with_suffix(".down.sql"))
            assert sql("-c", """
                SELECT count(*) FROM information_schema.columns WHERE table_name = 'login_tokens' AND column_name = 'return_to'
            """) == "0"
            sql("-1", "-f", RETURN_TO.with_suffix(".up.sql"))
            print("PASS return target migration down and up")
            sql("-1", "-f", TOKENS.with_suffix(".down.sql"))
            assert sql("-c", "SELECT to_regclass('public.login_tokens') IS NULL") == "t"
            sql("-1", "-f", TOKENS.with_suffix(".up.sql"))
            print("PASS login-token migration down and up")


if __name__ == "__main__":
    main()
