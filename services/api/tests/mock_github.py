"""Loopback GitHub endpoints for the assembled API fixture."""

import base64
from contextlib import contextmanager
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import threading
from urllib.parse import parse_qs, urlencode, urlsplit

CLIENT_ID = "fixture-github-client"
CLIENT_SECRET = "fixture+github&credential"


class MockGithub(BaseHTTPRequestHandler):
    def write_json(self, body):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())

    def do_GET(self):
        request = urlsplit(self.path)
        if request.path == "/login/oauth/authorize":
            query = parse_qs(request.query)
            assert query["client_id"] == [CLIENT_ID]
            assert query["scope"] == ["user:email"] and query["code_challenge_method"] == ["S256"]
            code = f"fixture+code/&={len(self.server.approvals)}"
            self.server.approvals[code] = (query, self.server.identity.copy())
            callback, = query["redirect_uri"]
            state, = query["state"]
            self.send_response(303)
            self.send_header("Location", callback + "?" + urlencode({"code": code, "state": state}))
            self.end_headers()
            return

        scheme, _, token = self.headers.get("Authorization", "").partition(" ")
        identity = self.server.tokens.get(token) if scheme == "Bearer" else None
        if identity is None:
            self.send_error(401)
        elif request.path == "/user/emails":
            self.write_json([{"email": identity["email"], "primary": True, "verified": True}])
        elif request.path == "/user":
            self.write_json({"id": identity["id"], "name": identity["name"]})
        else:
            self.send_error(404)

    def do_POST(self):
        assert self.path == "/login/oauth/access_token"
        params = parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
        code, = params["code"]
        self.server.exchanges.append(code)
        authorization, identity = self.server.approvals[code]
        assert params["client_id"] == [CLIENT_ID] and params["client_secret"] == [CLIENT_SECRET]
        assert params["redirect_uri"] == authorization["redirect_uri"]
        verifier, = params["code_verifier"]
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
        assert [challenge] == authorization["code_challenge"]
        token = f"fixture-token-{len(self.server.exchanges)}"
        self.server.tokens[token] = identity
        self.write_json({"access_token": token, "token_type": "bearer", "scope": "user:email"})

    def log_message(self, *_args):
        pass


@contextmanager
def mock_github(identity):
    with HTTPServer(("127.0.0.1", 0), MockGithub) as server:
        server.identity = identity
        server.approvals = {}
        server.exchanges = []
        server.tokens = {}
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join()
