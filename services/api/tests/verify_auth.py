#!/usr/bin/env python3
"""Exercise the assembled API with disposable PostgreSQL and loopback sign-in providers."""

import argparse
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
from urllib.parse import parse_qs, parse_qsl, urlsplit

from mock_github import CLIENT_ID, CLIENT_SECRET, mock_github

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
GITHUB_START = "/v1/auth/github/start"
GITHUB_CALLBACK = "/v1/auth/github/callback"
GITHUB_CONFIRM = "/v1/auth/github/confirm"
API_HOST = "api.bind.example"
LINKED_GITHUB = {"id": 427, "email": EMAIL.upper(), "name": "GitHub account"}


def call(port, method, path, body=None, *, cookie=None, csrf=None, origin=ORIGIN,
         content_type="application/json", ip="198.51.100.1", headers=None):
    request_headers = {"Origin": origin, "Content-Type": content_type}
    if ip is not None:
        request_headers[CLIENT_HEADER] = ip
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
    sql("-c", "CREATE ROLE bind_api LOGIN NOSUPERUSER NOBYPASSRLS")
    for name in ("projects_and_ingest", "audit_log", "sign_in_attempts", "github_oauth",
                 "membership_discovery", "magic_link_request_limits"):
        migration, = migrations.glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)
    grants, = migrations.glob("*_github_oauth_api_grants.up.sql")
    rollback, = migrations.glob("*_github_oauth_api_grants.down.sql")
    sql("-1", "-f", grants, "-f", rollback)
    assert sql("-c", "SELECT has_column_privilege('bind_api', 'identities', 'email', 'update')") == "f"
    sql("-1", "-f", grants)
    sql("-c", f"""
        GRANT SELECT ON users, identities TO bind_api;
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

        CREATE FUNCTION reject_fixture_session() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            IF EXISTS (SELECT 1 FROM users WHERE id = NEW.user_id AND display_name = 'Rollback GitHub') THEN
                RAISE EXCEPTION 'fixture session rejected at commit';
            END IF;
            RETURN NULL;
        END;
        $$;
        CREATE CONSTRAINT TRIGGER reject_fixture_session AFTER INSERT ON sessions
            DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION reject_fixture_session();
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


def verify_github(port, github, mail, sql):
    path = "/acme/payments/logs?query=a%2Bb#latest"
    wrong_origin = "https://wrong.example"
    ip = "198.51.100.42"

    def start():
        headers, payload = status(call(port, "POST", GITHUB_START, {"return_to": path}), 200)
        cors(headers)
        cookie, *flags = headers["set-cookie"].split("; ")
        assert re.fullmatch(r"__Host-bind_github_oauth=[0-9a-f]{64}", cookie)
        assert set(flags) == {"Path=/", "Secure", "HttpOnly", "SameSite=Lax", "Max-Age=600"}
        authorize = urlsplit(payload["authorization_url"])
        assert authorize.netloc == f"127.0.0.1:{github.server_port}"
        headers, _ = status(call(github.server_port, "GET", f"{authorize.path}?{authorize.query}"), 303)
        callback = urlsplit(headers["location"])
        assert (callback.scheme, callback.netloc, callback.path) == ("https", API_HOST, GITHUB_CALLBACK)
        return cookie, f"{callback.path}?{callback.query}"

    def confirm(body, cookie=None, ip="198.51.100.41", **options):
        return call(port, "POST", GITHUB_CONFIRM, body, cookie=cookie, ip=ip, **options)

    def callback_payload(callback, cookie):
        headers, _ = status(call(port, "GET", callback, cookie=cookie), 303)
        assert headers["referrer-policy"] == "no-referrer" and headers["cache-control"] == "no-store"
        assert "set-cookie" not in headers
        destination = urlsplit(headers["location"])
        assert destination._replace(fragment="").geturl() == ORIGIN + "/login/github/confirm"
        assert parse_qs(destination.fragment) == parse_qs(urlsplit(callback).query)
        return dict(parse_qsl(destination.fragment))

    def snapshot():
        return sql("-c", """SELECT json_build_array(
            (SELECT array_agg(s::text ORDER BY state_hash) FROM github_oauth_states s),
            (SELECT array_agg(u::text ORDER BY id) FROM users u),
            (SELECT array_agg(i::text ORDER BY provider, subject) FROM identities i),
            (SELECT array_agg(s::text ORDER BY token_hash) FROM sessions s),
            (SELECT array_agg(a::text ORDER BY client_ip) FROM sign_in_attempts a))"""), list(github.exchanges)

    for route in (GITHUB_START, GITHUB_CONFIRM):
        status(call(port, "GET", route), 404, "not_found")
        headers, _ = status(call(port, "OPTIONS", route, headers={
            "Access-Control-Request-Method": "POST", "Access-Control-Request-Headers": "Content-Type",
        }), 204)
        cors(headers)
        assert "POST" in headers["access-control-allow-methods"]
        assert "Content-Type" in headers["access-control-allow-headers"]
        denied, _ = status(call(port, "OPTIONS", route, origin=wrong_origin), 403, "origin_mismatch")
        assert "access-control-allow-origin" not in denied

    before = snapshot()
    rejected, _ = status(call(port, "POST", GITHUB_START, {"return_to": path}, origin=wrong_origin),
                         403, "request_rejected")
    assert rejected["vary"] == "Origin" and rejected["cache-control"] == "no-store"
    assert not {"access-control-allow-origin", "access-control-allow-credentials", "set-cookie"} & rejected.keys()
    cors(status(call(port, "POST", GITHUB_START, {}), 400, "invalid_request")[0])
    assert snapshot() == before

    browser, callback = start()
    before = snapshot()
    body = callback_payload(callback, browser)
    assert callback_payload(callback, browser) == body
    invalid, _ = status(call(port, "GET", GITHUB_CALLBACK), 400, "github_oauth_invalid")
    assert invalid["referrer-policy"] == "no-referrer" and invalid["cache-control"] == "no-store"
    rejected, _ = status(confirm(body, browser, origin=wrong_origin), 403, "request_rejected")
    assert rejected["vary"] == "Origin" and rejected["cache-control"] == "no-store"
    assert not {"access-control-allow-origin", "access-control-allow-credentials", "set-cookie"} & rejected.keys()
    cors(status(confirm(body, browser, content_type="text/plain"), 403, "request_rejected")[0])
    cors(status(confirm(body, browser, ip=None, headers={"X-Forwarded-For": ip}),
                503, "sign_in_unavailable")[0])
    assert snapshot() == before

    cors(status(confirm(body), 400, "github_oauth_invalid")[0])
    assert github.exchanges == []
    assert sql("-c", "SELECT count(*) FROM github_oauth_states") == "1"

    # Start with a real email session in this browser and check that OAuth rotates it.
    sql("-c", "TRUNCATE magic_link_request_limits")
    headers, _ = status(call(port, "POST", EMAIL_ROUTE, {"email": EMAIL}), 202)
    nonce = headers["set-cookie"].split(";", 1)[0]
    headers, _ = status(call(port, "POST", CONFIRM, {"token": mail_token(mail)}, cookie=nonce), 200)
    previous = headers["set-cookie"].split(";", 1)[0]
    headers, payload = status(confirm(body, f"{browser}; {previous}"), 200)
    cors(headers)
    assert payload == {"return_to": path}
    session, *flags = headers["set-cookie"].split("; ")
    assert re.fullmatch(r"__Host-bind_session=[0-9a-f]{64}", session) and session != previous
    assert set(flags) == {"Path=/", "Secure", "HttpOnly", "SameSite=Lax", "Max-Age=5184000"}
    assert sql("-c", "SELECT encode(token_hash, 'hex'), user_id FROM sessions") == (
        f"{digest(session.split('=', 1)[1])}|{USER_ID}"
    )
    assert sql("-c", "SELECT user_id, email, email_verified FROM identities WHERE provider = 'github' AND subject = '427'") == (
        f"{USER_ID}|{EMAIL.upper()}|t"
    )
    status(call(port, "GET", SESSION, cookie=previous), 401, "unauthenticated")
    _, persisted = status(call(port, "GET", SESSION, cookie=session), 200)
    assert persisted["user"]["id"] == USER_ID
    cors(status(confirm(body, browser), 400, "github_oauth_invalid")[0])
    assert github.exchanges == [body["code"]]

    github.identity = {"id": 428, "email": "rollback@acme.example", "name": "Rollback GitHub"}
    browser, callback = start()
    rollback = callback_payload(callback, browser)
    headers, _ = status(confirm(rollback, f"{browser}; {session}"), 503, "sign_in_unavailable")
    cors(headers)
    assert "set-cookie" not in headers
    assert sql("-c", "SELECT count(*) FROM users") == "1"
    assert sql("-c", "SELECT count(*) FROM identities WHERE provider = 'github' AND subject = '428'") == "0"
    assert sql("-c", "SELECT encode(token_hash, 'hex'), user_id FROM sessions") == (
        f"{digest(session.split('=', 1)[1])}|{USER_ID}"
    )
    status(call(port, "GET", SESSION, cookie=session), 200)
    cors(status(confirm(rollback, browser), 400, "github_oauth_invalid")[0])
    assert github.exchanges == [body["code"], rollback["code"]]
    print("PASS GitHub OAuth browser binding, read-only callback, verified identity and session rotation, rollback, and replay")

    github.identity = LINKED_GITHUB
    browser, callback = start()
    limited = callback_payload(callback, browser)
    for _ in range(9):
        status(call(port, "POST", CONFIRM, {"token": "0" * 64}, ip=ip), 410, "login_link_expired")
    status(confirm(limited, ip=ip), 400, "github_oauth_invalid")
    before = snapshot()
    headers, _ = status(confirm(limited, browser, ip=f"::ffff:{ip}",
                                headers={"X-Forwarded-For": "198.51.100.43"}), 429, "sign_in_rate_limited")
    cors(headers)
    assert "set-cookie" not in headers and snapshot() == before
    status(call(port, "POST", CONFIRM, {"token": "0" * 64}, ip=ip), 429, "rate_limited")
    cors(status(confirm(limited, browser, ip="198.51.100.43"), 200)[0])
    print("PASS GitHub and email share the trusted-ingress confirmation limit")


def verify_browser(binary, directory, env, port):
    edge_port = open_port()
    key, cert = directory / "edge.key", directory / "edge.crt"
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                    "-subj", "/CN=bind.example", "-keyout", key, "-out", cert], check=True,
                   stderr=subprocess.DEVNULL)
    browser_env = {
        **env,
        "BIND_APP_ORIGIN": f"https://app.bind.example:{edge_port}",
        "BIND_API_ORIGIN": f"https://api.bind.example:{edge_port}",
    }
    with api_process(binary, browser_env, port):
        script = Path(__file__).with_name("verify_github_browser.mjs")
        subprocess.run(["node", script, str(port), str(edge_port), key, cert, CLIENT_HEADER, USER_ID],
                       env=browser_env, check=True, timeout=60)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--browser", action="store_true", help="also run the cross-origin flow in Chromium")
    args = parser.parse_args()
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(("BIND_AUTH_", "BIND_GITHUB_OAUTH_", "BIND_API_"))}
    with TemporaryDirectory(prefix="bind-api-auth-") as directory:
        directory = Path(directory)
        binary = directory / "api"
        oauth_fixture = directory / "api-oauth-fixture"
        build = [os.environ.get("MESHC", "meshc"), "build"]
        subprocess.run([*build, ROOT / "services/api", "--output", binary], cwd=ROOT, check=True)
        subprocess.run([*build, ROOT / "services/api/tests/oauth", "--output", oauth_fixture], cwd=ROOT, check=True)
        port = open_port()
        with api_process(binary, {**env, "BIND_GITHUB_OAUTH_CLIENT_ID": CLIENT_ID}, port):
            status(call(port, "GET", "/healthz"), 200)
            status(call(port, "GET", SESSION), 404)
            status(call(port, "POST", GITHUB_START, {"return_to": "/"}), 404)
        with database(directory) as (url, sql), mock_email() as mail, mock_github(LINKED_GITHUB) as github:
            provision(sql)
            token_file = directory / "postmark-token"
            token_file.write_text("fixture-server-token\n")
            mail.release.set()
            env.update({
                "BIND_AUTH_DATABASE_URL": url.replace("//postgres@", "//bind_api@"),
                "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE),
                "BIND_AUTH_EMAIL_SENDER": "login@bind.example",
                "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example",
                "BIND_AUTH_POSTMARK_ENDPOINT": f"http://127.0.0.1:{mail.server_port}/email",
                "BIND_AUTH_POSTMARK_TOKEN_FILE": str(token_file),
                "BIND_AUTH_CLIENT_IP_HEADER": CLIENT_HEADER,
                "BIND_APP_ORIGIN": ORIGIN,
                "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576",
            })
            try:
                with api_process(binary, env, port):
                    status(call(port, "POST", GITHUB_START, {"return_to": "/"}), 404, "not_found")
                    verify_auth(port, mail, sql)
                    verify_link_limits(port, mail, sql)

                secret_file = directory / "github_oauth_client_secret"
                secret_file.write_text(CLIENT_SECRET + "\n")
                env.update({
                    "BIND_API_HOST": API_HOST,
                    "BIND_GITHUB_OAUTH_CLIENT_ID": CLIENT_ID,
                    "BIND_GITHUB_OAUTH_CLIENT_SECRET_FILE": str(secret_file),
                    "BIND_FIXTURE_GITHUB_PROVIDER": f"http://127.0.0.1:{github.server_port}",
                })
                missing_file = subprocess.run([binary], env={
                    **env, "BIND_GITHUB_OAUTH_CLIENT_SECRET_FILE": str(directory / "missing"),
                }, capture_output=True, text=True, timeout=5)
                assert missing_file.returncode == 1 and "GitHub OAuth credential is unavailable" in missing_file.stderr
                systemd_env = {key: value for key, value in env.items()
                               if key != "BIND_GITHUB_OAUTH_CLIENT_SECRET_FILE"}
                with api_process(binary, {**systemd_env, "CREDENTIALS_DIRECTORY": str(directory)}, port):
                    headers, payload = status(call(port, "POST", GITHUB_START, {"return_to": "/"}), 200)
                    cors(headers)
                    authorize = urlsplit(payload["authorization_url"])
                    assert (authorize.scheme, authorize.netloc, authorize.path) == (
                        "https", "github.com", "/login/oauth/authorize",
                    )
                    assert parse_qs(authorize.query)["redirect_uri"] == [f"https://{API_HOST}{GITHUB_CALLBACK}"]
                sql("-c", "DELETE FROM github_oauth_states")
                with api_process(oauth_fixture, env, port):
                    verify_github(port, github, mail, sql)
                if args.browser:
                    verify_browser(oauth_fixture, directory, env, port)
            except Exception:
                print((directory / "postgres.log").read_text())
                raise


if __name__ == "__main__":
    main()
