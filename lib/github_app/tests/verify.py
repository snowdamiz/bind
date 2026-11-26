#!/usr/bin/env python3
"""Build and exercise the native-backed GitHub App exchange over loopback."""

import base64
from contextlib import contextmanager
from datetime import datetime, timezone
import hashlib
import hmac
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile
import threading
import time


TEST_DIR = Path(__file__).resolve().parent
ROOT = TEST_DIR.parents[2]
OPENSSL = os.environ.get("OPENSSL", "openssl")
MESHC = os.environ.get("MESHC", "meshc")
CHALLENGE = b"disposable-bind-scope-proof"
REPOSITORIES = {456, 789, 790}
RESPONSE_ERROR = "invalid GitHub installation token response"


def b64url_decode(text):
    return base64.b64decode(text + "=" * (-len(text) % 4), altchars=b"-_", validate=True)


def iso_time(seconds):
    return datetime.fromtimestamp(seconds, timezone.utc).isoformat().replace("+00:00", "Z")


class Provider(HTTPServer):
    def __init__(self, directory):
        super().__init__(("127.0.0.1", 0), ProviderHandler)
        self.directory = directory
        self.origin = f"http://127.0.0.1:{self.server_port}"
        self.grants = {}
        self.posts = 0
        self.redirects = 0
        self.verified_jwts = 0
        self.clock_offset = 0
        self.mode = "normal"
        self.expected_permissions = {"contents": "read"}

    def verify_jwt(self, token):
        try:
            header, claims, signature = token.split(".")
            if json.loads(b64url_decode(header)) != {"alg": "RS256", "typ": "JWT"}:
                return False
            fields = json.loads(b64url_decode(claims))
            if set(fields) != {"iat", "exp", "iss"} or fields["iss"] != "disposable-app-client":
                return False
            iat, exp = fields["iat"], fields["exp"]
            now = int(time.time())
            if type(iat) is not int or type(exp) is not int:
                return False
            if not now - 65 <= iat <= now - 60 or exp != iat + 600:
                return False
            with tempfile.NamedTemporaryFile(dir=self.directory) as sig_file:
                sig_file.write(b64url_decode(signature))
                sig_file.flush()
                verified = subprocess.run(
                    [OPENSSL, "dgst", "-sha256", "-verify", self.directory / "public.pem",
                     "-signature", sig_file.name],
                    input=f"{header}.{claims}".encode("ascii"), capture_output=True, timeout=5,
                ).returncode == 0
            if not verified:
                return False
            self.verified_jwts += 1
            return iat <= now + self.clock_offset < exp <= now + self.clock_offset + 600
        except (ValueError, TypeError):
            return False

    def handle_error(self, request, client_address):
        # Keep the test transcript free of request or response material.
        self.failed = True


class ProviderHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def bearer(self):
        scheme, _, token = self.headers.get("Authorization", "").partition(" ")
        return token if scheme == "Bearer" else ""

    def reply(self, status, body=None, **headers):
        payload = json.dumps(body).encode() if body is not None else b""
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        for key, value in headers.items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(payload)

    def do_POST(self):
        provider = self.server
        provider.posts += 1
        if self.path != "/app/installations/123/access_tokens":
            return self.reply(404)
        if not provider.verify_jwt(self.bearer()):
            return self.reply(401, {"message": "authorization rejected", "token": self.bearer()})
        if (self.headers.get("Accept") != "application/vnd.github+json"
                or self.headers.get("Content-Type") != "application/json"
                or self.headers.get("X-GitHub-Api-Version") != "2026-03-10"
                or self.headers.get("User-Agent") != "Bind"):
            return self.reply(422)
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        ids = request.get("repository_ids")
        if (set(request) != {"repository_ids", "permissions"}
                or not isinstance(ids, list) or len(ids) != 1 or type(ids[0]) is not int
                or ids[0] not in REPOSITORIES
                or request.get("permissions") != provider.expected_permissions):
            return self.reply(422)
        if provider.mode == "redirect":
            return self.reply(307, Location=provider.origin + "/unexpected-redirect")
        if provider.mode == "disconnect":
            self.connection.shutdown(socket.SHUT_RDWR)
            return

        repo_id = ids[0]
        issued = int(time.time())
        expires = issued + 3600
        grant = dict(request["permissions"], metadata="read")
        token = "ghs_disposable." + secrets.token_urlsafe(48)
        body = {"token": token, "expires_at": iso_time(expires),
                "repositories": [{"id": repo_id}], "permissions": grant}
        if isinstance(provider.mode, int):
            return self.reply(provider.mode, body)
        if provider.mode == "normal":
            provider.grants[token] = (repo_id, expires, grant)
        elif provider.mode == "stale":
            body["expires_at"] = iso_time(issued - 1)
        elif provider.mode == "too_long":
            body["expires_at"] = iso_time(expires + 60)
        elif provider.mode == "bad_expiry":
            body["expires_at"] = "disposable-invalid-timestamp"
        elif provider.mode == "wrong_repository":
            body["repositories"] = [{"id": 789}]
        elif provider.mode == "multiple_repositories":
            body["repositories"].append({"id": 789})
        elif provider.mode == "missing_repositories":
            del body["repositories"]
        elif provider.mode == "write_permission":
            grant["contents"] = "write"
        elif provider.mode == "extra_permission":
            grant["deployments"] = "read"
        elif provider.mode == "missing_permission":
            del grant["contents"]
        elif provider.mode == "empty_token":
            body["token"] = ""
        else:
            raise AssertionError("unknown provider control")
        return self.reply(201, body)

    def do_GET(self):
        if self.path == "/unexpected-redirect":
            self.server.redirects += 1
            return self.reply(200)
        grant = self.server.grants.get(self.bearer())
        now = int(time.time()) + self.server.clock_offset
        if grant is None or grant[1] <= now:
            return self.reply(401)
        repo_id, _, permissions = grant
        if self.path != f"/repositories/{repo_id}" or permissions["contents"] != "read":
            return self.reply(404)
        return self.reply(200, {"id": repo_id})


@contextmanager
def loopback_provider(directory):
    with Provider(directory) as provider:
        thread = threading.Thread(target=provider.serve_forever, daemon=True)
        thread.start()
        try:
            yield provider
        finally:
            provider.shutdown()
            thread.join()


def build_driver(directory):
    subprocess.run([ROOT / "native/mesh-rs256/build-native.sh"], check=True,
                   env=dict(os.environ, CARGO_NET_OFFLINE="true"))
    binary = directory / "driver"
    subprocess.run([MESHC, "build", TEST_DIR / "driver", "--output", binary], check=True)
    for key in ("app", "wrong"):
        subprocess.run(
            [OPENSSL, "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048",
             "-out", directory / f"{key}.pem"], check=True, capture_output=True,
        )
    subprocess.run([OPENSSL, "pkey", "-in", directory / "app.pem", "-pubout", "-out",
                    directory / "public.pem"], check=True, capture_output=True)
    (directory / "invalid.pem").write_text("disposable-invalid-private-key\n")
    return binary


def run_driver(binary, provider, **settings):
    env = {key: value for key, value in os.environ.items()
           if not key.startswith("GITHUB_APP_GATE_") and not key.lower().endswith("_proxy")}
    options = {"ORIGIN": provider.origin, "KEY": binary.parent / "app.pem", **settings}
    env.update({"GITHUB_APP_GATE_" + key: str(value) for key, value in options.items()})
    result = subprocess.run([binary], env=env, capture_output=True, text=True, timeout=10)
    for marker in ("ghs_disposable", "PRIVATE KEY", "disposable-invalid-private-key", "eyJ",
                   "disposable authority failure", "disposable-invalid-timestamp"):
        assert marker not in result.stdout and marker not in result.stderr, "credential or provider text leaked"
    assert result.returncode == 0 and not result.stderr, "Mesh gate driver failed"
    assert not getattr(provider, "failed", False), "loopback provider failed"
    return result.stdout.strip()


def read_status(provider, token, repo_id):
    connection = HTTPConnection("127.0.0.1", provider.server_port, timeout=5)
    try:
        connection.request("GET", f"/repositories/{repo_id}", headers={"Authorization": "Bearer " + token})
        with connection.getresponse() as response:
            return response.status
    finally:
        connection.close()


def check_scope(binary, provider):
    def mint(repo_id, job, permissions):
        provider.expected_permissions = permissions
        previous = set(provider.grants)
        output = run_driver(binary, provider, REPOSITORY=repo_id, PERMISSIONS=job).split()
        assert len(output) == 3 and output[0] == "minted", "expected a successful exchange"
        token, = provider.grants.keys() - previous
        assert int(output[1]) == provider.grants[token][1] * 1000, "token expiry changed"
        expected_proof = hmac.new(token.encode(), CHALLENGE, hashlib.sha256).hexdigest()
        assert hmac.compare_digest(output[2], expected_proof), "Mesh protected a different credential"
        return token

    token_a = mint(456, "sync", {"contents": "read"})
    token_b = mint(789, "drift", {"contents": "read", "pull_requests": "read"})
    mint(456, "sync", {"contents": "read"})
    assert provider.verified_jwts == 3, "each attempt must sign its exchange"
    assert read_status(provider, token_a, 456) == 200
    assert read_status(provider, token_a, 789) == 404
    assert read_status(provider, token_b, 789) == 200
    assert read_status(provider, token_b, 456) == 404
    provider.clock_offset = 3601
    assert read_status(provider, token_a, 456) == 401
    provider.clock_offset = 0
    print("PASS native RS256 JWT, exact claims, read grants, fresh tokens and bidirectional repo isolation")


def check_rejections(binary, provider):
    def reject(expected, **settings):
        assert run_driver(binary, provider, **settings) == expected, "incorrect exchange result"

    previous = provider.posts
    invalid = "invalid GitHub App token request"
    reject(invalid, REPOSITORY=0)
    reject(invalid, INSTALLATION=-1)
    reject(invalid, PERMISSIONS="none")
    reject(invalid, CLIENT_ID="invalid client id")
    reject(invalid, ORIGIN=provider.origin + "/unexpected-redirect")
    denied = "GitHub App repository is unauthorized"
    reject(denied, CLIENT_ID="different-app-client")
    reject(denied, REPOSITORY=790)
    reject(denied, INSTALLATION=124)
    reject("GitHub App repository authorization failed", AUTHORITY="error")
    reject("GitHub App JWT signing failed", KEY=binary.parent / "invalid.pem")
    assert provider.posts == previous, "invalid or unauthorized input reached the provider"
    print("PASS invalid input, caller app mapping, authority failure and signing failure stop before HTTP")

    reject("GitHub installation token HTTP 401", KEY=binary.parent / "wrong.pem")
    provider.clock_offset = 600
    reject("GitHub installation token HTTP 401")
    provider.clock_offset = 0
    for code in (200, 401, 403, 404, 422, 429, 500):
        provider.mode = code
        reject(f"GitHub installation token HTTP {code}")
    provider.mode = "redirect"
    reject("GitHub installation token HTTP 307")
    assert provider.redirects == 0, "the token exchange followed a redirect"
    provider.mode = "disconnect"
    reject("GitHub installation token transport failed")
    for mode in ("stale", "too_long", "bad_expiry", "wrong_repository", "multiple_repositories",
                 "missing_repositories", "write_permission", "extra_permission", "missing_permission", "empty_token"):
        provider.mode = mode
        reject(RESPONSE_ERROR)
    print("PASS stale JWT and token, invalid grants and expiry, redirects, provider status and transport errors")


def main():
    with tempfile.TemporaryDirectory(prefix="bind-github-app-") as temporary:
        directory = Path(temporary)
        binary = build_driver(directory)
        with loopback_provider(directory) as provider:
            check_scope(binary, provider)
            check_rejections(binary, provider)


if __name__ == "__main__":
    main()
