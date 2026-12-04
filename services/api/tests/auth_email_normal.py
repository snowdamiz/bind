"""One ordinary synthetic magic-link lifecycle through the compiled native API."""
import argparse
import hashlib
import http.client
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parents[3]
MIGRATION = "20261204195606_login_tokens"
SEEDED_USER = "5f1f70ab-ed6f-4ce8-ae5d-ccbde56cf8b5"
KNOWN = "known@example.invalid"
NEW = "new@example.invalid"
RETURN_TO = "/org/project/logs"
PLACEHOLDER = "synthetic-provider-only"
MIN_FREE = 12 * 1024**3
MAX_SCRATCH = 1024**3


def free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def digest(value):
    return hashlib.sha256(bytes.fromhex(value)).hexdigest()


def run(args, env, log, *, check=True, input_text=None, timeout=60):
    result = subprocess.run(args, env=env, input=input_text, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
    with log.open("a") as stream:
        stream.write(result.stdout)
    if check and result.returncode:
        raise RuntimeError(f"{Path(args[0]).name} exited {result.returncode}; see {log}")
    return result


def bindings(pid, port, env, receipt):
    result = run(["/usr/sbin/lsof", "-nP", "-a", "-p", str(pid),
                  "-iTCP", "-sTCP:LISTEN"], env, receipt)
    lines = result.stdout.splitlines()[1:]
    assert lines and all(f"TCP 127.0.0.1:{port} (LISTEN)" in line for line in lines)


def http_request(port, context, method, path, headers=None, body=None):
    con = http.client.HTTPSConnection("127.0.0.1", port, context=context, timeout=10) if context else (
        http.client.HTTPConnection("127.0.0.1", port, timeout=10))
    try:
        con.request(method, path, body=json.dumps(body) if body is not None else None,
                    headers=headers or {})
        response = con.getresponse()
        return response.status, dict(response.getheaders()), json.loads(response.read())
    finally:
        con.close()


def ready(proc, port, context):
    for _ in range(100):
        if proc.poll() is not None:
            raise RuntimeError(f"api exited before health: {proc.returncode}")
        try:
            status, _, body = http_request(port, context, "GET", "/healthz")
            assert status == 200 and body == {"status": "ok", "name": "api"}
            return
        except OSError:
            time.sleep(0.1)
    raise RuntimeError("api health did not become ready")


def cookie(headers, name):
    parsed = SimpleCookie()
    parsed.load(next(value for key, value in headers.items() if key.lower() == "set-cookie"))
    morsel = parsed[name]
    assert morsel["secure"] and morsel["httponly"] and morsel["samesite"].lower() == "lax"
    assert morsel["path"] == "/" and not morsel["domain"]
    return morsel.value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--api", type=Path, required=True)
    parser.add_argument("--pg-bindir", type=Path, required=True)
    parser.add_argument("--receipt", type=Path, required=True)
    parser.add_argument("--openssl", default="/usr/bin/openssl")
    args = parser.parse_args()
    receipt = args.receipt.resolve()
    receipt.mkdir(parents=True, exist_ok=True)
    assert shutil.disk_usage(receipt).free > MIN_FREE
    work = Path(tempfile.mkdtemp(prefix="bind-email-normal-", dir="/tmp"))
    data = work / "pg"
    env = {"PATH": f"{args.pg_bindir}:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
           "HOME": str(work), "TMPDIR": str(work), "LC_ALL": "C"}
    # The fixture never inherits real credentials, provider settings, or proxy configuration.
    os.environ.clear()
    os.environ.update(env)
    pg = lambda name: str(args.pg_bindir / name)
    processes = []
    provider = None
    pg_started = False
    port = free_port()
    db = f"postgresql://fixture_owner@127.0.0.1:{port}/postgres"
    api_db = f"postgresql://bind_api@127.0.0.1:{port}/postgres"
    logs = receipt / "postgres-fixture.log"
    pg_log = receipt / "postgres-server.log"
    captured = []

    def psql(sql):
        result = run([pg("psql"), "-X", "-w", "-v", "ON_ERROR_STOP=1", "-At", "-d", db, "-c", sql],
                     env, logs)
        return result.stdout.strip()

    def spawn_api(api_env, name):
        output = (receipt / name).open("w")
        try:
            proc = subprocess.Popen([str(args.api.resolve())], env=api_env, stdin=subprocess.DEVNULL,
                                    stdout=output, stderr=subprocess.STDOUT)
        finally:
            output.close()
        processes.append(proc)
        return proc

    def stop_api(proc):
        if proc.poll() is None:
            proc.terminate()
            proc.wait(timeout=15)
        assert proc.returncode == 0
        processes.remove(proc)

    try:
        run([pg("postgres"), "--version"], env, logs)
        run([pg("initdb"), "-D", str(data), "-U", "fixture_owner", "-A", "trust",
             "--no-locale", "--encoding=UTF8"], env, receipt / "postgres-initdb.log")
        run([pg("pg_ctl"), "-D", str(data), "-l", str(pg_log), "-o",
             f"-h 127.0.0.1 -p {port} -c unix_socket_directories= -c max_connections=20 -c shared_buffers=16MB",
             "-w", "-t", "30", "start"], env, receipt / "postgres-start.log")
        pg_started = True
        assert psql("SHOW listen_addresses") == "127.0.0.1"
        assert psql("SHOW unix_socket_directories") == ""
        bindings(int((data / "postmaster.pid").read_text().splitlines()[0]), port, env, receipt / "postgres-bindings.log")
        psql("CREATE ROLE bind_api LOGIN NOSUPERUSER NOBYPASSRLS; CREATE ROLE bind_loader NOLOGIN; "
             "CREATE ROLE bind_gateway NOLOGIN; CREATE ROLE bind_worker NOLOGIN; "
             "CREATE ROLE bind_load_dispatcher NOLOGIN; CREATE ROLE bind_worker_sandbox NOLOGIN")
        migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
        pairs = migrate["postgres_pairs"]()
        migrate["migrate_postgres"](db, pairs)
        psql("SELECT to_regclass('public.login_tokens'), to_regclass('public.magic_link_request_attempts')")
        down = ROOT / "db/migrations/postgres" / f"{MIGRATION}.down.sql"
        psql(f"BEGIN; {down.read_text()} DELETE FROM public.bind_schema_migrations "
             f"WHERE filename = '{MIGRATION}.up.sql'; COMMIT;")
        assert psql("SELECT to_regclass('public.login_tokens') IS NULL AND "
                    "to_regclass('public.magic_link_request_attempts') IS NULL") == "t"
        migrate["migrate_postgres"](db, pairs)
        assert psql("SELECT to_regclass('public.login_tokens') IS NOT NULL AND "
                    "to_regclass('public.magic_link_request_attempts') IS NOT NULL") == "t"
        assert psql("SELECT rolsuper=false AND rolbypassrls=false FROM pg_roles WHERE rolname='bind_api'") == "t"
        print("PASS canonical PostgreSQL migration phase, new migration down/up, restricted role and observed loopback binding", flush=True)

        psql(f"INSERT INTO public.users (id, display_name) VALUES ('{SEEDED_USER}', 'Fixture'); "
             f"INSERT INTO public.identities (provider, subject, user_id, email, email_verified) "
             f"VALUES ('github', 'synthetic-github-subject', '{SEEDED_USER}', '{KNOWN}', true)")

        # Preserve the native health-only path and then run the actual authenticated API.
        health_port = free_port()
        health = spawn_api({**env, "HTTP_PORT": str(health_port), "HTTP_BIND_ADDRESS": "127.0.0.1"},
                           "api-health-only.log")
        ready(health, health_port, None)
        bindings(health.pid, health_port, env, receipt / "api-bindings.log")
        stop_api(health)
        print("PASS native health-only startup and shutdown", flush=True)

        class Provider(BaseHTTPRequestHandler):
            def do_POST(self):
                assert self.path == "/email"
                assert self.headers["X-Postmark-Server-Token"] == PLACEHOLDER
                obj = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                captured.append(obj)
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(b'{"ErrorCode":0}')
            def log_message(self, *_args):
                pass

        provider = ThreadingHTTPServer(("127.0.0.1", 0), Provider)
        assert provider.socket.getsockname()[0] == "127.0.0.1"
        (receipt / "provider-binding.log").write_text(
            f"mock bound to 127.0.0.1:{provider.server_port}\n")
        thread = threading.Thread(target=provider.serve_forever, daemon=True)
        thread.start()
        credentials = work / "credentials"
        credentials.mkdir(mode=0o700)
        (credentials / "email_api_key").write_text(PLACEHOLDER)
        (credentials / "auth_database_url").write_text(api_db)
        # Synthetic startup value solely to register unchanged native GitHub routes.
        (credentials / "github_oauth_client_secret").write_text(PLACEHOLDER)
        cert = credentials / "tls_certificate_pem"
        key = credentials / "tls_private_key_pem"
        run([args.openssl, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
             "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1",
             "-keyout", str(key), "-out", str(cert)], env, receipt / "fixture-cert.log")
        api_port, app_port = free_port(), free_port()
        app_origin = f"https://127.0.0.1:{app_port}"
        api_env = {
            **env, "HTTP_PORT": str(api_port), "HTTP_BIND_ADDRESS": "127.0.0.1",
            "BIND_APP_ORIGIN": app_origin, "BIND_API_ORIGIN": f"https://127.0.0.1:{api_port}",
            "CREDENTIALS_DIRECTORY": str(credentials), "BIND_GITHUB_OAUTH_CLIENT_ID": "fixture-oauth-client",
            "BIND_AUTH_CLIENT_IP_HEADER": "X-Fixture-Client-IP",
            "BIND_AUTH_EMAIL_SENDER": "sender@example.invalid", "BIND_AUTH_SUPPORT_EMAIL": "support@example.invalid",
            "BIND_AUTH_EMAIL_TEMPLATE": str(ROOT / "templates/email/magic_link.txt"),
            "BIND_AUTH_POSTMARK_ENDPOINT": f"http://127.0.0.1:{provider.server_port}/email",
        }
        api = spawn_api(api_env, "api-native.log")
        context = ssl.create_default_context(cafile=str(cert))
        ready(api, api_port, context)
        bindings(api.pid, api_port, env, receipt / "api-bindings.log")
        print("PASS combined configured native API TLS health and observed loopback binding", flush=True)
        headers = {"Origin": app_origin, "Content-Type": "application/json",
                   "X-Fixture-Client-IP": "127.0.0.1", "User-Agent": "normal-email-fixture"}

        def post(path, body):
            return http_request(api_port, context, "POST", path, headers, body)

        def request_link(email):
            status, reply_headers, response = post("/v1/auth/email", {"email": email, "return_to": RETURN_TO})
            assert status == 202 and response == {"status": "check_your_inbox"}
            assert next(value for key, value in reply_headers.items() if key.lower() == "access-control-allow-origin") == app_origin
            nonce = cookie(reply_headers, "__Host-bind_magic_nonce")
            assert len(nonce) == 64
            message = captured[-1]
            assert message["To"] == email and message["From"] == "sender@example.invalid"
            assert message["Subject"] == "Sign in to Bind" and message["TrackLinks"] == "None" and not message["TrackOpens"]
            url = urlsplit(next(line for line in message["TextBody"].splitlines() if line.startswith(app_origin)))
            assert url.scheme == "https" and url.hostname == "127.0.0.1" and url.port == app_port
            assert url.path == "/login/confirm"
            token = parse_qs(url.query)["token"][0]
            assert len(token) == 64
            assert psql(f"SELECT count(*) FROM public.login_tokens WHERE token_hash=decode('{digest(token)}','hex') "
                        f"AND nonce_hash=decode('{digest(nonce)}','hex') AND email='{email}' "
                        "AND expires_at=created_at+interval '15 minutes' AND consumed_at IS NULL") == "1"
            headers["Cookie"] = f"__Host-bind_magic_nonce={nonce}"
            return token, nonce

        token, nonce = request_link(KNOWN)
        assert len(captured) == 1
        assert psql("SELECT count(*) FROM public.sessions") == "0"
        status, reply_headers, response = post("/v1/auth/email/confirm", {"token": token})
        assert status == 200 and response == {"return_to": RETURN_TO}
        session = cookie(reply_headers, "__Host-bind_session")
        assert psql(f"SELECT count(*) FROM public.sessions WHERE token_hash=decode('{digest(session)}','hex') "
                    f"AND user_id='{SEEDED_USER}'") == "1"
        assert psql(f"SELECT count(*) FROM public.identities WHERE user_id='{SEEDED_USER}' AND email='{KNOWN}' "
                    "AND email_verified AND provider IN ('github','email')") == "2"
        assert psql("SELECT count(*) FROM public.users") == "1"
        assert psql(f"SELECT count(*) FROM public.login_tokens WHERE token_hash=decode('{digest(token)}','hex') "
                    "AND consumed_at IS NOT NULL") == "1"
        print("PASS delivered canonical template; token and nonce hashes, verified existing identity and real session", flush=True)

        headers["Cookie"] = f"__Host-bind_magic_nonce={nonce}; __Host-bind_session={session}"
        status, reply_headers, response = post("/v1/auth/email/confirm", {"token": token})
        assert status == 400 and response["error"]["code"] == "login_link_expired"
        assert all(key.lower() != "set-cookie" for key in reply_headers)
        assert psql(f"SELECT count(*) FROM public.login_tokens WHERE token_hash=decode('{digest(token)}','hex') "
                    "AND consumed_at IS NOT NULL") == "1"
        print("PASS consumed link refuses a second normal confirmation and retains its consumed state", flush=True)

        expired, expired_nonce = request_link(NEW)
        assert len(captured) == 2
        # Fixture setup models elapsed time on only the second synthetic row.
        psql(f"UPDATE public.login_tokens SET created_at=statement_timestamp()-interval '16 minutes', "
             f"expires_at=statement_timestamp()-interval '1 minute' WHERE token_hash=decode('{digest(expired)}','hex')")
        headers["Cookie"] = f"__Host-bind_magic_nonce={expired_nonce}; __Host-bind_session={session}"
        status, reply_headers, response = post("/v1/auth/email/confirm", {"token": expired})
        assert status == 400 and response["error"]["code"] == "login_link_expired"
        assert all(key.lower() != "set-cookie" for key in reply_headers)
        assert psql(f"SELECT count(*) FROM public.login_tokens WHERE token_hash=decode('{digest(expired)}','hex') "
                    "AND consumed_at IS NULL AND expires_at < statement_timestamp()") == "1"
        assert psql("SELECT count(*) FROM public.sessions") == "1"
        assert psql("SELECT count(*) FROM public.users") == "1"
        print("PASS second ordinary request has same inbox response; elapsed link refused and retained without a session", flush=True)

        assert psql("SELECT string_agg(action, ',' ORDER BY created_at) FROM public.audit_log") == (
            "identity_link,sign_in,failed_sign_in,failed_sign_in")
        assert psql(f"SELECT count(*) FROM public.audit_log WHERE action IN ('identity_link','sign_in') "
                    f"AND actor_id='{SEEDED_USER}' AND metadata->>'provider'='email' "
                    "AND client_address='127.0.0.1'::inet") == "2"
        assert psql("SELECT count(*) FROM public.audit_log WHERE previous_hash IS NULL") == "1"
        assert psql("SELECT count(*) FROM public.audit_log a JOIN public.audit_log b "
                    "ON a.previous_hash=b.hash AND a.scope_id=b.scope_id") == "3"
        assert psql("SELECT cardinality(attempts) FROM public.sign_in_attempts WHERE client_ip='127.0.0.1'") == "3"
        assert psql("SELECT cardinality(attempts) FROM public.magic_link_request_attempts "
                    "WHERE scope='client' AND bucket='127.0.0.1'") == "2"
        assert psql("SELECT count(*) FROM public.magic_link_request_attempts "
                    "WHERE scope='email' AND cardinality(attempts)=1") == "2"
        print("PASS committed platform audit chain, real session and existing confirmation/admission counters", flush=True)
        stop_api(api)
    finally:
        # Stop only resources created by this process. Preserve actual diagnostics first.
        for proc in list(processes):
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=15)
        if provider is not None:
            provider.shutdown()
            provider.server_close()
        stopped = True
        if (data / "PG_VERSION").exists():
            status = run([pg("pg_ctl"), "-D", str(data), "status"], env, receipt / "postgres-stop.log", check=False)
            if pg_started or status.returncode == 0:
                result = run([pg("pg_ctl"), "-D", str(data), "-m", "fast", "-w", "-t", "30", "stop"],
                             env, receipt / "postgres-stop.log", check=False)
                stopped = result.returncode == 0
            status = run([pg("pg_ctl"), "-D", str(data), "status"], env, receipt / "postgres-stop.log", check=False)
            stopped = stopped and status.returncode == 3
        size = sum(path.stat().st_size for path in work.rglob("*") if path.is_file())
        (receipt / "fixture-cleanup.txt").write_text(
            f"owned temporary bytes before cleanup: {size}\nPostgreSQL stopped: {stopped}\n"
            f"available bytes before cleanup: {shutil.disk_usage(work).free}\n")
        if stopped:
            shutil.rmtree(work)
        assert stopped and size <= MAX_SCRATCH and shutil.disk_usage(receipt).free > MIN_FREE


if __name__ == "__main__":
    main()
