#!/usr/bin/env python3
"""Exercise the normal GitHub App start and callback with a loopback provider."""

import argparse
from hashlib import sha256
from hmac import new as hmac
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory
from urllib.parse import parse_qs, urlencode, urlsplit

from verify_auth import ORIGIN, api_process, call, cors, open_port, status
from verify_github_webhook import AUTHORITY, WEBHOOK, environment, rejects_startup

ROOT = Path(__file__).resolve().parents[3]
PROVIDER = runpy.run_path(str(ROOT / "lib/github_app/connect/tests/verify.py"))
INSTALLATION = PROVIDER["INSTALLATION"]
OWNER, VIEWER = AUTHORITY["OWNER"], AUTHORITY["VIEWER"]
TOKEN, OTHER_TOKEN, VIEWER_TOKEN = ("51" * 32, "52" * 32, "53" * 32)
START = "/v1/projects/1/github/connect"
CALLBACK = "/v1/github/connect/callback"
CURRENT = "20261127163353_github_repository_choice.up.sql"


def build(work, oauth, github):
    for directory in ("lib", "services/api", "services/worker"):
        shutil.copytree(ROOT / directory, work / directory,
                        ignore=shutil.ignore_patterns(".mesh", "build", "__pycache__"))
    provider = work / "lib/github_app/connect/github_app_connect.mpl"
    original = provider.read_text()
    live = 'verify("https://github.com", "https://api.github.com", client_id'
    assert original.count(live) == 1
    provider.write_text(original.replace(live, f'verify("{oauth.origin}", "{github.origin}", client_id'))
    binary = work / "api"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", work / "services/api", "-o", binary],
                   check=True, timeout=120)
    return binary


def setup(db, jobs_driver):
    runner, _ = AUTHORITY["bootstrap"](db)
    migrations = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= CURRENT]
    runner["migrate_postgres"](db.url("bind_migrator", "bind_test"), migrations)
    WEBHOOK["setup_jobs"](db, jobs_driver)
    values = []
    for token, user in ((TOKEN, OWNER), (OTHER_TOKEN, OWNER), (VIEWER_TOKEN, VIEWER)):
        token_hash = sha256(bytes.fromhex(token)).hexdigest()
        values.append(f"(decode('{token_hash}', 'hex'), '{user}')")
    db.query(f"""
        GRANT SELECT, UPDATE (last_seen_at) ON public.sessions TO bind_api;
        GRANT SELECT ON public.projects, public.memberships, public.organizations TO bind_api;
        GRANT SELECT ON public.users, public.identities TO bind_api;
        INSERT INTO public.sessions (token_hash, user_id) VALUES {", ".join(values)};
        INSERT INTO public.identities (provider, subject, user_id, email, email_verified)
            VALUES ('email', 'fixture-owner', '{OWNER}', 'owner@repo.example', true);
    """)


def cookie(token):
    return f"__Host-bind_session={token}"


def csrf(token):
    return hmac(bytes.fromhex(token), b"bind:session:csrf:v1", sha256).hexdigest()


def callback(port, state, expected, *, token=TOKEN, installation=INSTALLATION, **override):
    args = {"state": state, "code": PROVIDER["CODE"], "installation_id": installation, **override}
    connection = HTTPConnection("127.0.0.1", port, timeout=20)
    try:
        connection.request("GET", CALLBACK + "?" + urlencode(args), headers={"Cookie": cookie(token)})
        with connection.getresponse() as response:
            headers = {name.lower(): value for name, value in response.getheaders()}
            assert response.status == expected, (response.status, response.read())
            assert headers["cache-control"] == "no-store"
            return headers, response.read()
    finally:
        connection.close()


def reachable_repositories(oauth, github, verified):
    oauth.reset({PROVIDER["TOKEN_PATH"]: (200, PROVIDER["TOKEN"], {})})
    github.reset({
        PROVIDER["page"](PROVIDER["INSTALLATIONS"]): (
            200, PROVIDER["payload"]("installations", [{"id": INSTALLATION}]), {},
        ),
        PROVIDER["page"](PROVIDER["REPOSITORIES"]): (
            200, PROVIDER["payload"]("repositories", verified), {},
        ),
    })


def verify(port, db, oauth, github):
    def start(expected=201, *, token=TOKEN, key=None, body=None, route=START, origin=ORIGIN):
        headers, result = status(call(port, "POST", route, {} if body is None else body,
                                      cookie=cookie(token), csrf=csrf(token) if key is None else key,
                                      origin=origin), expected)
        if expected != 201:
            return result
        cors(headers)
        parsed = urlsplit(result["url"])
        assert (parsed.scheme, parsed.netloc, parsed.path, parsed.fragment) == (
            "https", "github.com", "/apps/bind-disposable/installations/new", "",
        )
        query = parse_qs(parsed.query)
        assert set(query) == {"state"}
        state, = query["state"]
        assert len(bytes.fromhex(state)) == 32
        return state

    start(403, origin="https://untrusted.example")
    start(403, key="wrong")
    start(403, token=VIEWER_TOKEN)
    start(404, route="/v1/projects/2/github/connect")
    start(400, body={"project": "2"})
    assert db.query("SELECT count(*) FROM public.github_pending_connects") == "0"

    state = start()
    callback(port, state, 400, installation="099")
    callback(port, state, 409, token=OTHER_TOKEN)
    assert oauth.requests == github.requests == []

    oauth.reset({PROVIDER["TOKEN_PATH"]: (200, PROVIDER["TOKEN"], {})})
    github.reset({
        PROVIDER["page"](PROVIDER["INSTALLATIONS"]): (
            200, PROVIDER["payload"]("installations", [{"id": INSTALLATION}]), {},
        ),
    })
    callback(port, state, 403, installation=INSTALLATION + 1)
    assert github.requests == [("GET", PROVIDER["page"](PROVIDER["INSTALLATIONS"]))]
    assert db.query("SELECT count(*) FROM public.github_installations") == "0"
    callback(port, state, 409)

    repos = [PROVIDER["repo"](PROVIDER["MAX_ID"]), PROVIDER["repo"](INSTALLATION, "docs", "release", False)]

    state = start()
    reachable_repositories(oauth, github, repos)
    db.query("REVOKE SELECT ON public.organizations FROM bind_api; "
             "GRANT SELECT (id) ON public.organizations TO bind_api")
    callback(port, state, 503)
    assert len(github.requests) == 2
    assert db.query("SELECT count(*) FROM public.github_installations") == "0"
    assert db.query("SELECT count(*) FROM public.github_pending_connects WHERE claimed") == "1"
    db.query("GRANT SELECT ON public.organizations TO bind_api")

    state = start()
    reachable_repositories(oauth, github, repos)
    headers, body = callback(port, state, 303)
    assert headers["location"] == f"{ORIGIN}/first/alpha/onboarding/repo?installation_id={INSTALLATION}"
    assert headers["referrer-policy"] == "no-referrer" and body == b""
    callback(port, state, 409)
    assert oauth.requests == [("POST", PROVIDER["TOKEN_PATH"])]
    assert len(github.requests) == 2 and not oauth.failed and not github.failed
    query = f"SELECT repo_id, default_ref FROM public.github_verified_repositories(1, {INSTALLATION})"
    assert db.query(AUTHORITY["scope"](query), "bind_api") == (
        f"{INSTALLATION}|refs/heads/release\n{PROVIDER['MAX_ID']}|refs/heads/main"
    )
    assert db.query("SELECT count(*) FROM public.github_pending_connects") == "0"
    assert db.query("SELECT count(*) FROM public.github_project_repositories") == "0"
    print("PASS assembled GitHub start/callback, exact scope and IDs, checked subset, and one-time response")

    picker = "/v1/projects/1/github/repositories"
    _, options = status(call(port, "GET", f"{picker}?installation_id={INSTALLATION}", cookie=cookie(TOKEN)), 200)
    assert options == {"installation_id": str(INSTALLATION), "repositories": [
        dict(repo_id=str(INSTALLATION), default_ref="refs/heads/release", full_name="team/docs",
             private=False, linked=False),
        dict(repo_id=str(PROVIDER["MAX_ID"]), default_ref="refs/heads/main", full_name="team/accessible",
             private=True, linked=False),
    ]}
    selection = {"installation_id": str(INSTALLATION), "repo_ids": [str(INSTALLATION)]}
    for _ in range(2):
        assert status(call(port, "POST", picker, selection, cookie=cookie(TOKEN), csrf=csrf(TOKEN)), 200)[1] == {
            "linked_repo_ids": [str(INSTALLATION)]
        }
    assert db.query("SELECT count(*) FROM mesh_jobs.jobs WHERE worker = 'repo.sync'") == "1"
    assert db.query("SELECT count(*) FROM public.audit_log WHERE action = 'repo.connect'") == "1"
    print("PASS assembled picker exposes verified metadata and replays selection without duplicates")

    singleton = "/v1/projects/3/github/connect"
    state = start(route=singleton)
    reachable_repositories(oauth, github, repos[:1])
    db.query("""
        CREATE FUNCTION public.fixture_reject_singleton_sync() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            RAISE EXCEPTION 'fixture rejected singleton enqueue';
        END;
        $$;
        CREATE CONSTRAINT TRIGGER fixture_reject_singleton_sync AFTER INSERT ON mesh_jobs.jobs
            DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
            WHEN (NEW.worker = 'repo.sync' AND NEW.args->>'project_id' = '3')
            EXECUTE FUNCTION public.fixture_reject_singleton_sync();
    """)
    callback(port, state, 503)
    assert db.query("SELECT count(*) FROM public.github_installation_repositories WHERE project_id = 3") == "0"
    assert db.query("SELECT count(*) FROM public.github_project_repositories WHERE project_id = 3") == "0"
    assert db.query("SELECT count(*) FROM public.audit_log WHERE project_id = 3") == "0"
    db.query("DROP TRIGGER fixture_reject_singleton_sync ON mesh_jobs.jobs")
    state = start(route=singleton)
    reachable_repositories(oauth, github, repos[:1])
    headers, _ = callback(port, state, 303)
    assert headers["location"] == f"{ORIGIN}/first/gamma/onboarding/install"
    callback(port, state, 409)
    assert oauth.requests == [("POST", PROVIDER["TOKEN_PATH"])]
    assert db.query("SELECT count(*) FROM public.github_project_repositories WHERE project_id = 3") == "1"
    assert db.query("SELECT count(*) FROM public.audit_log WHERE project_id = 3 AND action = 'repo.connect'") == "1"
    jobs = json.loads(db.query("""
        SELECT jsonb_agg(args) FROM mesh_jobs.jobs
        WHERE namespace = 'bind-github' AND worker = 'repo.sync' AND args->>'project_id' = '3'
    """))
    assert jobs == [dict(project_id=3, repository_id=PROVIDER["MAX_ID"], installation_id=INSTALLATION,
                         ref="refs/heads/main")]
    assert db.query("SELECT count(*) FROM mesh_jobs.receipts WHERE namespace = 'bind-github'") == "2"
    print("PASS singleton links and queues once, with full rollback on a deferred enqueue failure")


def verify_browser(work, db, binary, env, oauth, github, engine, project, slug):
    work = work / engine
    work.mkdir()
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1",
        "-keyout", work / "browser.key", "-out", work / "browser.crt",
    ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)

    unselected = 9007199254741100 + 2 * project
    selected = unselected + 1
    reachable_repositories(oauth, github, [
        PROVIDER["repo"](unselected, "orders", "main", False),
        PROVIDER["repo"](selected, "private-sales", "release", True),
    ])
    origin = f"https://127.0.0.1:{open_port()}"
    port = open_port()
    fixture = dict(
        work=str(work), origin=origin, http=f"http://127.0.0.1:{port}", token=TOKEN,
        project=str(project), slug=slug, installation=str(INSTALLATION),
        code=PROVIDER["CODE"], selected=str(selected), unselected=str(unselected),
    )
    web = ROOT / "web"
    with api_process(binary, {**env, "BIND_APP_ORIGIN": origin}, port):
        subprocess.run([
            web / "node_modules/.bin/playwright", "test", "--config", "fixture/github-connection.playwright.config.ts",
            "--project", engine, "--workers", "1", "--output", work / "browser-results",
        ], cwd=web, env={
            **os.environ, "BIND_API_PROXY": "", "VITE_BIND_API_ORIGIN": "",
            "BIND_GITHUB_CONNECT_BROWSER": json.dumps(fixture),
        }, check=True, timeout=90)

    assert oauth.requests == [("POST", PROVIDER["TOKEN_PATH"])]
    assert len(github.requests) == 2 and not oauth.failed and not github.failed
    links = db.query(f"""
        SELECT link.repo_id, proof.default_ref
        FROM public.github_project_repositories AS link
        JOIN public.github_installation_repositories AS proof
            USING (installation_id, project_id, actor_id, repo_id)
        WHERE link.project_id = {project} AND link.repo_id IN ({unselected}, {selected})
    """)
    assert links == f"{selected}|refs/heads/release", links
    jobs = json.loads(db.query(f"""
        SELECT jsonb_agg(args) FROM mesh_jobs.jobs
        WHERE namespace = 'bind-github' AND worker = 'repo.sync'
            AND args->>'repository_id' IN ('{unselected}', '{selected}')
    """))
    assert jobs == [dict(project_id=project, repository_id=selected, installation_id=INSTALLATION,
                         ref="refs/heads/release")]
    print(f"PASS {engine} native callback and keyboard picker persist one exact selected repository and sync job")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--browser", action="store_true", help="also test the production UI in Chromium and WebKit")
    options = parser.parse_args()
    with (TemporaryDirectory(prefix="bind-api-github-connect-") as scratch,
          PROVIDER["serve"]("oauth") as oauth, PROVIDER["serve"]("api") as github):
        work = Path(scratch)
        binary = build(work, oauth, github)
        jobs_driver = work / "jobs-driver"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", WEBHOOK["HERE"] / "driver",
                        "-o", jobs_driver], check=True, timeout=120)
        with AUTHORITY["POSTGRES"](work) as db:
            setup(db, jobs_driver)
            credentials = work / "credentials"
            credentials.mkdir(mode=0o700)
            (credentials / "email_api_key").write_text("disposable-postmark-key")
            env = {**environment(db, credentials), "BIND_GITHUB_WEBHOOK": "0",
                   "BIND_GITHUB_APP_SLUG": "bind-disposable", "BIND_GITHUB_APP_CLIENT_ID": PROVIDER["CLIENT_ID"]}
            port = open_port()
            with api_process(binary, {**env, "BIND_GITHUB_APP_SLUG": ""}, port):
                status(call(port, "POST", START, {}, cookie=cookie(TOKEN), csrf=csrf(TOKEN)), 404)
            rejects_startup(binary, env, "GitHub App client credential is unavailable")
            secret_file = credentials / "github_app_client_secret"
            secret_file.touch(mode=0o600)
            rejects_startup(binary, env, "GitHub App client credential is empty")
            secret_file.write_text(PROVIDER["CLIENT_SECRET"] + "\n")
            with api_process(binary, env, port):
                verify(port, db, oauth, github)
            if options.browser:
                verify_browser(work, db, binary, env, oauth, github, "chromium", 1, "alpha")
                verify_browser(work, db, binary, env, oauth, github, "webkit", 3, "gamma")


if __name__ == "__main__":
    main()
