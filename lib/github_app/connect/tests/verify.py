#!/usr/bin/env python3
"""Verify the compiled GitHub App connect provider using separate loopback origins."""

from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit


TEST_DIR = Path(__file__).resolve().parent
MESHC = os.environ.get("MESHC", "meshc")
INSTALLATION = 9_007_199_254_740_993
MAX_ID = 9_223_372_036_854_775_807
INSTALLATIONS = "/user/installations"
REPOSITORIES = f"{INSTALLATIONS}/{INSTALLATION}/repositories"
TOKEN_PATH = "/login/oauth/access_token"
CLIENT_ID = "disposable-github-app"
CLIENT_SECRET = "disposable-client-secret+&=%"
CODE = "disposable-code+&=%"
ACCESS = "ghu_disposable_access_token"
REFRESH = "ghr_disposable_refresh_token"
TOKEN = {"access_token": ACCESS, "token_type": "bearer", "scope": ""}


def repo(repo_id, name="accessible", branch="main", private=True):
    return {"id": repo_id, "full_name": f"team/{name}", "default_branch": branch, "private": private}


def page(path, page_number=1):
    return f"{path}?per_page=100&page={page_number}"


def payload(key, rows, total=None, **fields):
    return {"total_count": len(rows) if total is None else total, key: rows, **fields}


class Loopback(HTTPServer):
    def __init__(self, role):
        super().__init__(("127.0.0.1", 0), Handler)
        self.origin = f"http://127.0.0.1:{self.server_port}"
        self.role = role
        self.reset({})

    def reset(self, responses):
        self.responses = responses.copy()
        self.requests = []
        self.failed = False

    def handle_error(self, request, client_address):
        self.failed = True


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.server.requests.append(("POST", self.path))
        assert self.server.role == "oauth" and self.path == TOKEN_PATH
        assert self.headers.get("Accept") == "application/json"
        assert self.headers.get("Content-Type") == "application/x-www-form-urlencoded"
        assert self.headers.get("User-Agent") == "Bind"
        assert "Authorization" not in self.headers
        body = self.rfile.read(int(self.headers["Content-Length"])).decode("ascii")
        assert parse_qs(body, strict_parsing=True) == {
            "client_id": [CLIENT_ID], "client_secret": [CLIENT_SECRET], "code": [CODE],
        }
        self.respond()

    def do_GET(self):
        self.server.requests.append(("GET", self.path))
        assert self.server.role == "api"
        assert self.headers.get_all("Authorization") == [f"Bearer {ACCESS}"]
        assert self.headers.get("Accept") == "application/vnd.github+json"
        assert self.headers.get("X-GitHub-Api-Version") == "2026-03-10"
        assert self.headers.get("User-Agent") == "Bind"
        assert urlsplit(self.path).path in {INSTALLATIONS, REPOSITORIES}
        self.respond()

    def respond(self):
        status, body, headers = self.server.responses.pop(self.path)
        wire = body if isinstance(body, bytes) else json.dumps(body).encode()
        delay = headers.get("_delay", 0)
        if delay:
            time.sleep(delay)
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(wire) + headers.get("_cut", 0)))
        for name, value in headers.items():
            if not name.startswith("_"):
                self.send_header(name, value)
        try:
            self.end_headers()
            self.wfile.write(wire)
        except (BrokenPipeError, ConnectionResetError):
            if not delay:
                raise


@contextmanager
def serve(role):
    with Loopback(role) as server:
        worker = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05})
        worker.start()
        try:
            yield server
        finally:
            server.shutdown()
            worker.join()


def check(binary, secret_file, oauth, api, sink):
    count = 0

    def run(name, expected, installs, repos=None, token=(200, TOKEN, {}), **overrides):
        nonlocal count
        oauth.reset({TOKEN_PATH: token} if token is not None else {})
        api.reset(installs | (repos or {}))
        sink.reset({})
        env = {k: v for k, v in os.environ.items() if not k.lower().endswith("_proxy")}
        env.update(TEST_OAUTH_ORIGIN=oauth.origin, TEST_API_ORIGIN=api.origin,
                   TEST_CLIENT_ID=CLIENT_ID, TEST_SECRET_FILE=str(secret_file),
                   TEST_CONNECT_CODE=CODE, TEST_INSTALLATION=str(INSTALLATION))
        env.update(overrides)
        result = subprocess.run([binary], env=env, capture_output=True, text=True, timeout=20)
        transcript = result.stdout + result.stderr
        assert all(secret not in transcript for secret in (ACCESS, REFRESH, CLIENT_SECRET, CODE)), name
        assert result.returncode == 0 and not result.stderr, (name, result.returncode)
        assert result.stdout.splitlines() == expected, (name, result.stdout.splitlines()[:4])
        assert not (oauth.failed or api.failed or sink.failed), name
        assert oauth.requests == ([("POST", TOKEN_PATH)] if token is not None else []), name
        assert api.requests == [("GET", path) for path in installs | (repos or {})], name
        assert not (oauth.responses or api.responses or sink.requests), name
        count += 1

    def installation_list(rows, *, total=None, **fields):
        return {page(INSTALLATIONS): (200, payload("installations", rows, total, **fields), {})}

    def repository_list(body, **headers):
        return {page(REPOSITORIES): (200, body, headers)}

    def paged(path, key, rows):
        responses = {}
        last = max(1, (len(rows) + 99) // 100)
        for number in range(1, last + 1):
            links = []
            for relation, target in (("prev", number - 1), ("next", number + 1),
                                     ("last", last), ("first", 1)):
                if relation in {"prev", "first"} and number == 1:
                    continue
                if relation in {"next", "last"} and number == last:
                    continue
                query = f"?page={target}&per_page=100"
                links.append(f'<{api.origin}{path}{query}>; rel="{relation}"')
            responses[page(path, number)] = (
                200, payload(key, rows[(number - 1) * 100:number * 100], len(rows)),
                {"LiNk": ", ".join(links)} if links else {},
            )
        return responses

    def ok(rows):
        return [f"installation {INSTALLATION}"] + [
            f'{row["id"]}\t{row["full_name"]}\t{row["default_branch"]}\t'
            f'{str(row["private"]).lower()}' for row in rows
        ]

    def err(name):
        return [f"error {name}"]

    install = installation_list([{"id": INSTALLATION}])
    reachable = [repo(INSTALLATION - 1), repo(INSTALLATION, "second", "release/日本語", False),
                 repo(MAX_ID, "third")]
    # Unprojected credentials and URLs must never be returned or fetched.
    reachable[0].update(temp_clone_token=REFRESH, html_url=sink.origin + "/discarded")
    run("metadata projection and bigint neighbors", ok(reachable), install,
        repository_list(payload("repositories", reachable)),
        token=(200, TOKEN | {"expires_in": 28800, "refresh_token": REFRESH,
                            "refresh_token_expires_in": 15897600}, {}))
    run("empty repository set", ok([]), install, repository_list(payload("repositories", [])))
    run("empty installation set", err("installation_not_accessible"), installation_list([]))
    run("adjacent installation ID cannot grant access", err("installation_not_accessible"),
        installation_list([{"id": INSTALLATION - 1}]))

    full_repos = [repo(MAX_ID - i, f"repo-{i}") for i in range(100)]
    run("full terminal page", ok(full_repos), install,
        paged(REPOSITORIES, "repositories", full_repos))
    many_installs = [{"id": i} for i in range(1, 101)] + [{"id": INSTALLATION}]
    many_repos = full_repos + [repo(71, "last")]
    run("both lists paginated", ok(many_repos), paged(INSTALLATIONS, "installations", many_installs),
        paged(REPOSITORIES, "repositories", many_repos))
    rich_repos = [row | {"description": "d" * 5000, "owner": {"login": "team"},
                         "permissions": {"pull": True, "push": False, "admin": False}}
                  for row in (repo(MAX_ID - i, f"repo-{i}") for i in range(1000))]
    run("repository page and byte budget", ok(rich_repos), install,
        paged(REPOSITORIES, "repositories", rich_repos))
    run("pagination limit", err("listing_limit"), installation_list([], total=1001))
    run("repository pagination limit", err("listing_limit"), install,
        repository_list(payload("repositories", [], 1001)))

    def changed_last_page(status, body, headers=None):
        pages = paged(REPOSITORIES, "repositories", many_repos)
        pages[page(REPOSITORIES, 2)] = (status, body, headers or {})
        return pages

    run("matched installation still requires a complete list", err("invalid_response"),
        installation_list([{"id": INSTALLATION}], total=101))
    repeated_install = paged(INSTALLATIONS, "installations", many_installs)
    repeated_install[page(INSTALLATIONS, 2)] = (200, payload("installations", [{"id": 1}], 101), {})
    run("repeated installation ID across pages", err("invalid_response"), repeated_install)
    run("repeated repository ID across pages", err("invalid_response"), install,
        changed_last_page(200, payload("repositories", full_repos[:1], 101)))
    run("count changed after first page", err("invalid_response"), install,
        changed_last_page(200, payload("repositories", [repo(71)], 100)))
    run("short terminal page", err("invalid_response"), install,
        changed_last_page(200, payload("repositories", [], 101)))
    run("last-page failure returns no partial list", err("repository_lookup_failed"), install,
        changed_last_page(403, {"message": ACCESS}))
    run("successful-looking truncated body", err("repository_lookup_failed"), install,
        changed_last_page(200, payload("repositories", [repo(71)], 101), {"_cut": 17}))
    run("oversized repository response", err("repository_lookup_failed"), install,
        repository_list(payload("repositories", [], padding="x" * 1_048_576)))

    partial = payload("repositories", full_repos, 101)
    next_link = f'<{api.origin}{page(REPOSITORIES, 2)}>; rel="next"'
    for name, headers in (
        ("missing next", {}),
        ("duplicated next", {"link": f"{next_link}, {next_link}"}),
        ("off-origin next", {"link": next_link.replace(api.origin, sink.origin)}),
        ("same-origin wrong endpoint", {"link": next_link.replace(REPOSITORIES, INSTALLATIONS)}),
        ("skipped page", {"link": next_link.replace("page=2", "page=3")}),
        ("malformed next", {"link": next_link.replace('"next"', "next")}),
    ):
        run(name, err("invalid_response"), install, repository_list(partial, **headers))
    run("next link contradicts the final count", err("invalid_response"), install,
        repository_list(payload("repositories", full_repos), link=next_link))

    for name, body in (
        ("wrong list shape", {"total_count": 0, "repositories": {}}),
        ("missing count", {"repositories": []}),
        ("duplicate count", b'{"repositories":[],"total_count":0,"total_count":0}'),
        ("negative count", payload("repositories", [], -1)),
        ("fractional count", payload("repositories", [], 0.0)),
        ("incomplete flag", payload("repositories", [], incomplete_results=True)),
        ("error mixed with a complete list", payload("repositories", [], message=ACCESS)),
        ("unparseable rows", payload("repositories", [None])),
        ("noninteger ID", payload("repositories", [repo(float(INSTALLATION))])),
        ("string ID", payload("repositories", [repo(str(INSTALLATION))])),
        ("bigint overflow", payload("repositories", [repo(MAX_ID + 1)])),
        ("zero ID", payload("repositories", [repo(0)])),
        ("negative ID", payload("repositories", [repo(-1)])),
        ("ambiguous ID", b'{"total_count":1,"repositories":[{"id":1,"i\\u0064":2}]}'),
        ("malformed metadata", payload("repositories", [repo(1, branch="main\nsecondary")])),
        ("invalid JSON", b'{"total_count":0,"repositories":[}'),
        ("trailing JSON", b'{"total_count":0,"repositories":[]}null'),
        ("non-UTF8", b'{"total_count":0,"repositories":[],"extra":"\xff"}'),
    ):
        run(name, err("invalid_response"), install, repository_list(body))

    for name, token, error in (
        ("OAuth error in 200", (200, TOKEN | {"error": ACCESS}, {}), "token_exchange_failed"),
        ("scoped OAuth token", (200, TOKEN | {"scope": "repo"}, {}), "invalid_response"),
        ("wrong token type", (200, TOKEN | {"token_type": "basic"}, {}), "invalid_response"),
        ("installation token", (200, TOKEN | {"access_token": "ghs_disposable"}, {}), "invalid_response"),
        ("duplicate token", (200, b'{"scope":"","token_type":"bearer","access_token":"ghu_a",'
                             b'"access_token":"ghu_b"}', {}), "invalid_response"),
        ("oversized token response", (200, TOKEN | {"padding": "x" * 16_384}, {}), "token_exchange_failed"),
        ("redirected exchange", (307, {}, {"Location": sink.origin + "/trap"}), "token_exchange_failed"),
    ):
        run(name, err(error), {}, token=token)
    run("redirected installation request", err("installation_lookup_failed"),
        {page(INSTALLATIONS): (302, {}, {"Location": sink.origin + "/trap"})})
    run("redirected repository request", err("repository_lookup_failed"), install,
        {page(REPOSITORIES): (308, {}, {"Location": sink.origin + "/trap"})})

    for name, overrides in (
        ("API origin with userinfo", {"TEST_API_ORIGIN": api.origin.replace("//", "//user@")}),
        ("API origin with path", {"TEST_API_ORIGIN": api.origin + "/prefix"}),
        ("OAuth nonliteral loopback", {"TEST_OAUTH_ORIGIN": oauth.origin.replace("127.0.0.1", "localhost")}),
        ("OAuth port out of range", {"TEST_OAUTH_ORIGIN": "http://127.0.0.1:65536"}),
        ("invalid installation", {"TEST_INSTALLATION": "0"}),
        ("invalid client ID", {"TEST_CLIENT_ID": "bad&key"}),
        ("invalid OAuth code", {"TEST_CONNECT_CODE": "bad\ncode"}),
    ):
        run(name, err("invalid_request"), {}, token=None, **overrides)
    run("missing credential", err("credential_unavailable"), {}, token=None,
        TEST_SECRET_FILE=str(secret_file) + ".missing")

    def delayed(responses):
        return {path: (status, body, headers | {"_delay": 4})
                for path, (status, body, headers) in responses.items()}

    run("aggregate deadline across individually timely requests", err("timed_out"), delayed(install),
        delayed(paged(REPOSITORIES, "repositories", many_repos)), token=(200, TOKEN, {"_delay": 4}))
    print(f"PASS GitHub App connect provider ({count} loopback cases)")


def main():
    with tempfile.TemporaryDirectory(prefix="bind-github-app-connect-") as directory:
        directory = Path(directory)
        binary = directory / "provider"
        secret_file = directory / "client-secret"
        secret_file.touch(mode=0o600)
        secret_file.write_text(CLIENT_SECRET + "\n", encoding="ascii")
        subprocess.run([MESHC, "build", TEST_DIR / "driver", "--output", binary], check=True)
        with serve("oauth") as oauth, serve("api") as api, serve("sink") as sink:
            check(binary, secret_file, oauth, api, sink)


if __name__ == "__main__":
    main()
