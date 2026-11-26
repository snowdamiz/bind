#!/usr/bin/env python3
"""Exercise the assembled API with disposable PostgreSQL and a loopback mail provider."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from http.client import HTTPConnection
import json
import os
from pathlib import Path
from queue import Empty
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT))
from lib.magiclink.tests.verify_http import (  # noqa: E402
    EMAIL, ORIGIN, TEMPLATE, USER_ID, database, digest, mock_email, open_port, wait_for_fixture,
)

EMAIL_ROUTE = "/v1/auth/email"
CONFIRM = EMAIL_ROUTE + "/confirm"
LOGOUT = "/v1/auth/logout"
SESSION = "/v1/session"
ONBOARD = "/v1/onboarding"
CLIENT_HEADER = "X-Bind-Test-Client"
VISIBLE_ORG = "10000000-0000-0000-0000-000000000001"
HIDDEN_ORG = "10000000-0000-0000-0000-000000000002"


def call(port, method, path, body=None, *, cookie=None, csrf=None, origin=ORIGIN,
         content_type="application/json", ip="198.51.100.1", headers=None):
    request_headers = {"Origin": origin, "Content-Type": content_type, CLIENT_HEADER: ip}
    request_headers.update(headers or {})
    if cookie:
        request_headers["Cookie"] = cookie
    if csrf is not None:
        request_headers["X-CSRF-Token"] = csrf
    conn = HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        conn.request(method, path, json.dumps(body) if body is not None else None, request_headers)
        response = conn.getresponse()
        data = response.read()
        try:
            payload = json.loads(data) if data else None
        except json.JSONDecodeError:
            payload = data.decode()
        return response.status, {key.lower(): value for key, value in response.getheaders()}, payload
    finally:
        conn.close()


def status(reply, expected, code=None):
    actual, headers, body = reply
    assert actual == expected, (actual, body)
    if code:
        assert body["error"]["code"] == code, body
        assert body["error"]["message"] and body["error"]["fix"], body
    return headers, body


def cors(headers):
    assert headers["access-control-allow-origin"] == ORIGIN, headers
    assert headers["access-control-allow-credentials"] == "true", headers
    assert headers["vary"] == "Origin" and headers["cache-control"] == "no-store", headers


def mail_token(provider):
    path, headers, message = provider.messages.get(timeout=4)
    assert path == "/email" and headers["X-Postmark-Server-Token"] == "fixture-server-token"
    assert message["To"] == EMAIL
    assert message["TrackLinks"] == "None" and message["TrackOpens"] is False
    link = urlsplit(re.search(r"https://[^\s]+", message["TextBody"]).group())
    assert (link.scheme, link.netloc, link.path) == ("https", "app.bind.example", "/login/confirm")
    token, = parse_qs(link.query)["token"]
    assert re.fullmatch("[0-9a-f]{64}", token)
    return token


def provision(sql):
    migrations = ROOT / "db/migrations/postgres"
    for name in ("projects_and_ingest", "audit_log", "sign_in_attempts", "github_oauth",
                 "membership_discovery", "magic_link_request_limits"):
        migration, = migrations.glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)
    sql("-c", f"""
        CREATE ROLE bind_api LOGIN NOSUPERUSER NOBYPASSRLS;
        GRANT SELECT ON users, identities TO bind_api;
        GRANT UPDATE (email_verified) ON identities TO bind_api;
        GRANT SELECT, INSERT, UPDATE, DELETE ON sessions, login_tokens,
            sign_in_attempts, magic_link_request_limits TO bind_api;
        GRANT SELECT, INSERT ON organizations, memberships, projects TO bind_api;
        GRANT UPDATE (role) ON memberships TO bind_api;
        GRANT SELECT, INSERT, UPDATE, DELETE ON environments, ingest_keys TO bind_api;
        GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO bind_api;
        GRANT SELECT, INSERT ON audit_log TO bind_api;

        INSERT INTO identities (provider, subject, user_id, email, email_verified)
        VALUES ('email', 'fixture-address', '{USER_ID}', '{EMAIL}', true),
               ('github', 'unverified-address', '{USER_ID}', 'unverified@acme.example', false);
        INSERT INTO organizations (id, slug, name)
            VALUES ('{VISIBLE_ORG}', 'acme', 'Acme'), ('{HIDDEN_ORG}', 'other', 'Other');
        INSERT INTO memberships (org_id, user_id, role) VALUES ('{VISIBLE_ORG}', '{USER_ID}', 'member');
        SELECT setval('projects_id_seq', 4294967290, false);
        INSERT INTO projects (org_id, slug, name, access)
            VALUES ('{VISIBLE_ORG}', 'payments', 'Payments API', 'org'),
                   ('{VISIBLE_ORG}', 'restricted', 'Restricted', 'restricted'),
                   ('{HIDDEN_ORG}', 'other-project', 'Other Project', 'org');
    """)
    assert sql("-c", """SELECT NOT rolsuper AND NOT rolbypassrls FROM pg_roles WHERE rolname='bind_api'""") == "t"
    assert sql("-c", """SELECT tableowner <> 'bind_api' FROM pg_tables WHERE tablename='memberships'""") == "t"


@contextmanager
def api_process(binary, env, port):
    with subprocess.Popen([binary], env={**env, "HTTP_PORT": str(port)}) as api:
        try:
            wait_for_fixture(api, port)
            yield
        finally:
            api.terminate()
            try:
                api.wait(timeout=8)
            except subprocess.TimeoutExpired:
                api.kill()
                api.wait()


def verify_auth(port, provider, sql):
    cors(status(call(port, "GET", SESSION), 401, "unauthenticated")[0])
    headers, _ = status(call(port, "OPTIONS", ONBOARD, headers={
        "Access-Control-Request-Method": "POST", "Access-Control-Request-Headers": "Content-Type, X-CSRF-Token",
    }), 204)
    cors(headers)
    assert "x-csrf-token" in headers["access-control-allow-headers"].lower()
    rejected, _ = status(call(port, "OPTIONS", ONBOARD, origin="https://wrong.example"), 403, "origin_mismatch")
    assert "access-control-allow-origin" not in rejected

    path = "/acme/payments/logs?level=warn#latest"
    body = {"email": EMAIL, "return_to": path}
    status(call(port, "POST", EMAIL_ROUTE, body, origin="https://wrong.example"), 403, "origin_mismatch")
    status(call(port, "POST", EMAIL_ROUTE, body, content_type="text/plain"), 415, "json_required")
    status(call(port, "POST", EMAIL_ROUTE, {"email": "missing-at"}), 422, "email_invalid")
    status(call(port, "POST", "/v1/auth/magic-link/request", body), 404, "not_found")
    headers, _ = status(call(port, "POST", EMAIL_ROUTE, body), 202)
    cors(headers)
    nonce = headers["set-cookie"].split(";", 1)[0]
    assert "__Host-bind_magic_nonce=" in nonce and "Secure" in headers["set-cookie"]
    token = mail_token(provider)
    assert sql("-c", f"SELECT return_to FROM login_tokens WHERE token_hash = decode('{digest(token)}', 'hex')") == path
    status(call(port, "GET", CONFIRM + "?token=" + token, cookie=nonce), 404, "not_found")
    status(call(port, "POST", CONFIRM, {"token": token}), 403, "login_link_other_browser")
    status(call(port, "POST", CONFIRM, {"token": token}, cookie=nonce + "; " + nonce),
           403, "login_link_other_browser")
    status(call(port, "POST", CONFIRM, {"token": token}, cookie=nonce, origin="https://wrong.example"),
           403, "origin_mismatch")
    assert sql("-c", "SELECT count(*) FROM sessions") == "0"

    headers, confirmation = status(call(port, "POST", CONFIRM, {"token": token}, cookie=nonce), 200)
    cors(headers)
    assert confirmation == {"return_to": path}
    session_cookie = headers["set-cookie"].split(";", 1)[0]
    assert session_cookie.startswith("__Host-bind_session=") and "HttpOnly" in headers["set-cookie"]
    status(call(port, "POST", CONFIRM, {"token": token}, cookie=nonce), 410, "login_link_expired")
    headers, session = status(call(port, "GET", SESSION, cookie=session_cookie), 200)
    cors(headers)
    assert session["user"] == {"id": USER_ID, "name": None, "email": EMAIL}, session
    assert session["orgs"] == [{
        "id": VISIBLE_ORG, "slug": "acme", "name": "Acme", "role": "member",
        "projects": [{"id": "4294967290", "slug": "payments", "name": "Payments API"}],
    }], session
    csrf = session["csrf_token"]
    assert re.fullmatch("[0-9a-f]{64}", csrf)
    assert csrf != session_cookie.split("=", 1)[1]

    onboarding = {"org": {"slug": "new-org", "name": "New Org"},
                  "project": {"slug": "api", "name": "API"}, "env": "production", "service": "backend"}
    status(call(port, "POST", ONBOARD, onboarding, cookie=session_cookie), 403, "csrf_rejected")
    headers, created = status(call(port, "POST", ONBOARD, onboarding, cookie=session_cookie, csrf=csrf), 201)
    cors(headers)
    assert created["org"]["slug"] == "new-org" and created["project"]["id"] == "4294967293", created
    assert created["env"] == "production"
    assert set(created["keys"]) == {"server", "public"}
    for key in created["keys"].values():
        assert isinstance(key["id"], str) and key["key"] and key["key"] != key["id"]
    headers, duplicate = status(call(port, "POST", ONBOARD, onboarding, cookie=session_cookie, csrf=csrf),
                                409, "slug_taken")
    cors(headers)
    assert set(duplicate) == {"error"} and "keys" not in duplicate["error"]
    _, refreshed = status(call(port, "GET", SESSION, cookie=session_cookie), 200)
    assert [org["id"] for org in refreshed["orgs"] if org["slug"] == "new-org"] == [created["org"]["id"]]

    idle = sql("-c", "SELECT last_seen_at FROM sessions")
    for bad_csrf in (None, "f" * 64):
        status(call(port, "POST", LOGOUT, {}, cookie=session_cookie, csrf=bad_csrf), 403, "csrf_mismatch")
    status(call(port, "POST", LOGOUT, {}, cookie=session_cookie, csrf=csrf, origin="https://wrong.example"),
           403, "origin_mismatch")
    status(call(port, "POST", LOGOUT, {}, cookie=session_cookie, csrf=csrf, content_type="text/plain"),
           415, "json_required")
    assert sql("-c", "SELECT last_seen_at FROM sessions") == idle
    headers, _ = status(call(port, "POST", LOGOUT, {}, cookie=session_cookie, csrf=csrf), 204)
    cors(headers)
    assert "Max-Age=0" in headers["set-cookie"]
    status(call(port, "GET", SESSION, cookie=session_cookie), 401, "unauthenticated")
    assert sql("-c", "SELECT count(*) FROM sessions") == "0"
    print("PASS session wire shape, tenant visibility, CSRF, onboarding assembly, and logout")


def verify_link_limits(port, provider, sql):
    def request(email, path="/", ip="198.51.100.2"):
        return call(port, "POST", EMAIL_ROUTE, {"email": email, "return_to": path}, ip=ip)

    def confirm(token, nonce=None, ip="198.51.100.3"):
        return call(port, "POST", CONFIRM, {"token": token}, cookie=nonce, ip=ip)

    safe_fallbacks = ["https://outside.example", "//outside.example", "/\\outside.example",
                      "/%2foutside.example", "/%2e%2e//outside.example"]
    # One prior request used this email, so clear the disposable request buckets here.
    sql("-c", "TRUNCATE magic_link_request_limits")
    for path in safe_fallbacks:
        headers, known = status(request(EMAIL.upper(), path), 202)
        token = mail_token(provider)
        assert sql("-c", f"SELECT return_to FROM login_tokens WHERE token_hash = decode('{digest(token)}', 'hex')") == "/"
    nonce = headers["set-cookie"].split(";", 1)[0]
    headers, suppressed = status(request(EMAIL), 202)
    _, unknown = status(request("nonexistent@acme.example"), 202)
    assert known == suppressed == unknown
    assert headers["set-cookie"].startswith("__Host-bind_magic_nonce=")
    try:
        provider.messages.get(timeout=0.4)
    except Empty:
        pass
    else:
        raise AssertionError("over-quota or unknown email generated a message")

    sql("-c", f"""UPDATE login_tokens SET created_at = statement_timestamp() - interval '15 minutes',
        expires_at = statement_timestamp() WHERE token_hash = decode('{digest(token)}', 'hex')""")
    status(confirm(token, nonce), 410, "login_link_expired")
    status(confirm(token), 410, "login_link_expired")
    for _ in range(8):
        status(confirm("0" * 64), 410, "login_link_expired")
    status(confirm("0" * 64, ip="::ffff:198.51.100.3"), 429, "rate_limited")

    with ThreadPoolExecutor(max_workers=8) as clients:
        replies = list(clients.map(
            lambda index: request(f"unknown-{index}@acme.example", ip="198.51.100.5"), range(21),
        ))
    assert sorted(reply[0] for reply in replies) == [202] * 20 + [429], replies
    print("PASS safe return targets, expiry, uniform address suppression, and shared IP limits")


def main():
    env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_AUTH_")}
    with TemporaryDirectory(prefix="bind-api-auth-") as directory:
        directory = Path(directory)
        binary = directory / "api"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api", "--output", binary],
                       cwd=ROOT, check=True)
        port = open_port()
        with api_process(binary, env, port):
            status(call(port, "GET", "/healthz"), 200)
            status(call(port, "GET", SESSION), 404)
        with database(directory) as (url, sql), mock_email() as provider:
            provision(sql)
            token_file = directory / "postmark-token"
            token_file.write_text("fixture-server-token\n")
            provider.release.set()
            env.update({
                "BIND_AUTH_DATABASE_URL": url.replace("//postgres@", "//bind_api@"),
                "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE),
                "BIND_AUTH_EMAIL_SENDER": "login@bind.example",
                "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example",
                "BIND_AUTH_POSTMARK_ENDPOINT": f"http://127.0.0.1:{provider.server_port}/email",
                "BIND_AUTH_POSTMARK_TOKEN_FILE": str(token_file),
                "BIND_AUTH_CLIENT_IP_HEADER": CLIENT_HEADER,
                "BIND_APP_ORIGIN": ORIGIN,
                "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576",
            })
            with api_process(binary, env, port):
                try:
                    verify_auth(port, provider, sql)
                    verify_link_limits(port, provider, sql)
                except Exception:
                    print((directory / "postgres.log").read_text())
                    raise


if __name__ == "__main__":
    main()
