#!/usr/bin/env python3
"""Exercise the production picker handlers with Mesh, PostgreSQL, and Jobs."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
from hashlib import sha256
import hmac
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import runpy
from select import select
import shutil
import subprocess
from tempfile import TemporaryDirectory
from threading import Barrier

from verify_auth import CLIENT_HEADER, ORIGIN, call, cors, open_port, status, wait_for_fixture

ROOT = Path(__file__).resolve().parents[3]
PENDING = runpy.run_path(str(ROOT / "lib/github_app/connect_state/tests/verify.py"))
AUTHORITY = PENDING["AUTHORITY"]
WEBHOOK = runpy.run_path(str(ROOT / "lib/github_app/webhook/tests/verify.py"))
MIGRATION = "20261127163353_github_repository_choice"
PATH = "/v1/projects/1/github/repositories"
INSTALL = str(AUTHORITY["INSTALL_A"])
LEGACY = str(AUTHORITY["LEGACY"])
FIRST, SECOND = (str(AUTHORITY[key]) for key in ("OVERLAP", "ADJACENT"))
ADMIN_ONLY, OTHER_PROJECT, OTHER_INSTALL = "123456", "123457", str(AUTHORITY["INSTALL_B"])
DENIED = "github_repository_access_denied"
INVALID = "invalid_github_repository_request"
OWNER_TOKEN, OWNER_TWO, ADMIN_TOKEN, VIEWER_TOKEN = (
    PENDING[key] for key in ("SESSION", "SESSION_TWO", "ADMIN_SESSION", "VIEWER_SESSION")
)


def build(work):
    package = work / "http"
    (package / "github").mkdir(parents=True)
    shutil.copy2(ROOT / "services/api/logs_access.mpl", package)
    shutil.copy2(ROOT / "services/api/github/repositories_route.mpl", package / "github")
    (package / "mesh.toml").write_text(f"""
[package]
name = "bind-github-repositories-gate"
version = "0.1.0"

[dependencies]
bind-session = {{ path = "{ROOT}/lib/session" }}
bind-magiclink = {{ path = "{ROOT}/lib/magiclink" }}
bind-record = {{ path = "{ROOT}/lib/record" }}
""")
    (package / "main.mpl").write_text("""
from Github.RepositoriesRoute import register_github_repository_routes

fn main() do
  case Pool.open(Env.get("TEST_DATABASE", ""), 1, 8, 1500) do
    Ok(pool) ->
      Process.install_shutdown_signals()
      HTTP.router()
        |> HTTP.on_get("/healthz", fn(_request :: Request) -> HTTP.response(200, "ready") end)
        |> register_github_repository_routes(pool, Env.get("TEST_ORIGIN", ""))
        |> HTTP.serve(Env.get_int("HTTP_PORT", 0))
      Pool.close(pool)
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
""")
    binaries = work / "repositories", work / "connect-state", work / "jobs"
    compiler = os.environ.get("MESHC", "meshc")
    packages = package, PENDING["HERE"] / "driver", WEBHOOK["HERE"] / "driver"
    for source, binary in zip(packages, binaries, strict=True):
        subprocess.run([compiler, "build", source, "-o", binary], check=True, timeout=120)
    return binaries


@contextmanager
def listener(db, binary):
    port = open_port()
    with subprocess.Popen([binary], env={
        **os.environ,
        "BIND_AUTH_CLIENT_IP_HEADER": CLIENT_HEADER,
        "TEST_DATABASE": db.url("bind_api", "bind_test"),
        "TEST_ORIGIN": ORIGIN,
        "HTTP_PORT": str(port),
    }) as process:
        try:
            wait_for_fixture(process, port)
            yield port
        finally:
            process.terminate()
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)


def credentials(token):
    return {
        "cookie": f"__Host-bind_session={token}",
        "csrf": hmac.new(bytes.fromhex(token), b"bind:session:csrf:v1", sha256).hexdigest(),
    }


def verified_repositories(db, binary, token, project, org, installation, repositories):
    env = {**os.environ, "BIND_CONNECT_TEST_DB": db.url("bind_api", "bind_test"),
           "BIND_CONNECT_TEST_SESSION": token}

    def pending(*args):
        return subprocess.check_output([binary, *args], env=env, text=True, timeout=10).strip()

    state = pending("begin", str(project), org)
    assert pending("claim", state) == f"claimed {project} {org}"
    assert pending("finish", state, installation, json.dumps(repositories)) == "recorded"


def repository(repo_id, ref, name=None, private=None, linked=False):
    return dict(repo_id=repo_id, default_ref=ref, full_name=name, private=private, linked=linked)


def counts(db):
    return db.query("""
        SELECT (SELECT count(*) FROM public.github_project_repositories WHERE project_id = 1),
               (SELECT count(*) FROM public.audit_log WHERE action = 'repo.connect'),
               (SELECT count(*) FROM mesh_jobs.jobs WHERE namespace = 'bind-github'),
               (SELECT count(*) FROM mesh_jobs.receipts WHERE namespace = 'bind-github')
    """)


def verify(db, port, connect):
    def get(token=OWNER_TOKEN, *, path=PATH, installation=INSTALL, **options):
        auth = credentials(token) if token else {}
        return call(port, "GET", f"{path}?installation_id={installation}", **{**auth, **options})

    def post(ids, token=OWNER_TOKEN, *, installation=INSTALL, path=PATH, **options):
        auth = {**credentials(token), "headers": {"User-Agent": "picker-gate"}, **options}
        return call(port, "POST", path, dict(installation_id=installation, repo_ids=ids), **auth)

    def pick(repositories, token=OWNER_TOKEN):
        headers, body = status(get(token), 200)
        cors(headers)
        assert headers["content-type"] == "application/json", headers
        assert body == {"installation_id": INSTALL, "repositories": repositories}, body

    def linked(reply, ids):
        headers, body = status(reply, 200)
        cors(headers)
        assert body == {"linked_repo_ids": ids}, body

    def api(sql, **scope):
        return db.query(AUTHORITY["scope"](sql, **scope), "bind_api")

    ref_first, ref_second, ref_legacy = "refs/heads/main", "refs/heads/second", "refs/heads/legacy"
    first = repository(FIRST, ref_first, "owner/private", True)
    second = repository(SECOND, ref_second, "owner/public", False)
    legacy = repository(LEGACY, ref_legacy, linked=True)

    pick([legacy])
    pick([], ADMIN_TOKEN)
    verified_repositories(db, connect, OWNER_TOKEN, 1, AUTHORITY["ORG_A"], INSTALL,
                          [{key: value for key, value in choice.items() if key != "linked"}
                           for choice in (first, second)] + [dict(repo_id=LEGACY, default_ref=ref_legacy)])
    admin_only = repository(ADMIN_ONLY, ref_first, "admin/only", True)
    verified_repositories(db, connect, ADMIN_TOKEN, 1, AUTHORITY["ORG_A"], INSTALL, [
        dict(repo_id=LEGACY, default_ref=ref_legacy),
        {key: value for key, value in admin_only.items() if key != "linked"},
    ])
    verified_repositories(db, connect, OWNER_TOKEN, 3, AUTHORITY["ORG_A"], INSTALL, [
        dict(repo_id=OTHER_PROJECT, default_ref=ref_first, full_name="owner/restricted", private=True),
    ])
    assert api(AUTHORITY["record"](2, OTHER_INSTALL, (FIRST, "refs/heads/foreign")),
               org=AUTHORITY["ORG_B"], project=2, actor=AUTHORITY["OTHER"]) == "t"

    pick([second, first, legacy])
    assert api(f"SELECT * FROM public.github_verified_repositories(1, {INSTALL})") == (
        f"{SECOND}|{ref_second}\n{FIRST}|{ref_first}\n{LEGACY}|{ref_legacy}"
    )
    with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as wire:
        wire.request("GET", f"{PATH}?installation_id={INSTALL}", headers={"Cookie": credentials(OWNER_TOKEN)["cookie"]})
        with wire.getresponse() as response:
            assert response.status == 200
            assert json.loads(response.read()) == {"installation_id": INSTALL, "repositories": [second, first, legacy]}
    pick([admin_only, legacy], ADMIN_TOKEN)
    status(get(token=None), 401, "unauthenticated")
    status(get(VIEWER_TOKEN), 403, DENIED)
    status(get(origin="https://other.example"), 403, "origin_mismatch")
    status(get(path=PATH.replace("/1/", "/2/")), 404, "project_not_found")
    status(get(installation=OTHER_INSTALL), 403, DENIED)
    status(get(installation="9223372036854775808"), 400, INVALID)
    status(post([FIRST], csrf=None), 403, "csrf_mismatch")
    status(post([FIRST], origin="https://other.example"), 403, "origin_mismatch")
    status(post([FIRST], content_type="text/plain"), 415, "json_required")
    status(post([FIRST], VIEWER_TOKEN), 403, DENIED)
    status(post([FIRST], ADMIN_TOKEN), 403, DENIED)
    status(post([FIRST, ADMIN_ONLY]), 403, DENIED)
    status(post([FIRST, OTHER_PROJECT]), 403, DENIED)
    status(post([FIRST], installation=OTHER_INSTALL), 403, DENIED)
    for malformed in (
        {"installation_id": INSTALL, "repo_ids": [int(FIRST)]},
        {"installation_id": int(INSTALL), "repo_ids": [FIRST]},
        {"installation_id": INSTALL, "repo_ids": [FIRST], "release_refs": []},
        {"installation_id": INSTALL, "repo_ids": [str(2**63)]},
        {"installation_id": INSTALL, "repo_ids": ["0" + FIRST]},
        {"installation_id": INSTALL, "repo_ids": FIRST},
        {"repo_ids": [FIRST]},
    ):
        status(call(port, "POST", PATH, malformed, **credentials(OWNER_TOKEN)), 400, INVALID)
    auth = credentials(OWNER_TOKEN)
    with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as wire:
        wire.request("POST", PATH, f'{{"repo_ids":["{FIRST}"],"installation_id":"{INSTALL}",'
                     f'"installation_id":"{INSTALL}"}}', browser_headers(auth))
        assert wire.getresponse().status == 400

    linked(post([], ADMIN_TOKEN), [])
    linked(post([LEGACY], ADMIN_TOKEN), [LEGACY])
    release = f"SELECT release_refs, actor_id FROM public.github_project_repositories WHERE repo_id = {LEGACY}"
    assert db.query(release) == f"{{refs/heads/release/v1}}|{AUTHORITY['OWNER']}"
    assert counts(db) == "1|0|0|0"
    assert db.query(f"SELECT count(*) FROM public.project_repositories WHERE (project_id, repo_id) = (1, {SECOND})") == "0"
    print("PASS exact IDs and nullable provider metadata through pending-connect, closed JSON, actor and project scope", flush=True)

    db.query(f"""
        CREATE SEQUENCE public.reject_second_repo_sync_called;
        CREATE FUNCTION public.reject_second_repo_sync() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            IF NEW.namespace = 'bind-github' AND NEW.args->>'repository_id' = '{SECOND}'
                AND EXISTS (SELECT FROM mesh_jobs.jobs WHERE namespace = NEW.namespace
                    AND args->>'repository_id' = '{FIRST}') THEN
                PERFORM nextval('public.reject_second_repo_sync_called');
                RAISE EXCEPTION 'fixture rejected second enqueue';
            END IF;
            RETURN NEW;
        END;
        $$;
        GRANT USAGE ON SEQUENCE public.reject_second_repo_sync_called TO bind_migrator, bind_api;
        CREATE TRIGGER reject_second_repo_sync BEFORE INSERT ON mesh_jobs.jobs
            FOR EACH ROW EXECUTE FUNCTION public.reject_second_repo_sync();
    """)
    status(post([FIRST, SECOND]), 503, "github_repositories_unavailable")
    assert db.query("SELECT is_called FROM public.reject_second_repo_sync_called") == "t"
    assert counts(db) == "1|0|0|0"
    assert db.query(f"SELECT count(*) FROM public.project_repositories WHERE (project_id, repo_id) = (1, {SECOND})") == "0"
    pick([second, first, legacy])
    db.query("""
        DROP TRIGGER reject_second_repo_sync ON mesh_jobs.jobs;
        DROP FUNCTION public.reject_second_repo_sync();
        DROP SEQUENCE public.reject_second_repo_sync_called;
    """)

    body = json.dumps(dict(installation_id=INSTALL, repo_ids=[FIRST, SECOND, FIRST, LEGACY]))
    with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as wire:
        wire.request("POST", PATH, body, browser_headers(auth))
        assert select([wire.sock], [], [], 5)[0]  # Drop the response without reading it.
    assert counts(db) == "3|2|2|2"
    linked(post([FIRST, SECOND, FIRST, LEGACY]), [FIRST, SECOND, LEGACY])
    assert counts(db) == "3|2|2|2"
    pick([{**choice, "linked": True} for choice in (second, first, legacy)])
    queued = json.loads(db.query("""
        SELECT jsonb_agg(args ORDER BY (args->>'repository_id')::bigint)
        FROM mesh_jobs.jobs WHERE namespace = 'bind-github' AND queue = 'github' AND worker = 'repo.sync'
    """))
    assert queued == [dict(project_id=1, installation_id=int(INSTALL), repository_id=int(repo_id), ref=ref)
                      for repo_id, ref in ((SECOND, ref_second), (FIRST, ref_first))], queued
    audited = db.query("""
        SELECT a.target_id, a.actor_id, a.target_type, host(a.client_address), a.user_agent,
            a.metadata->>'installation_id', a.metadata->>'default_ref', a.previous_hash IS NOT NULL
        FROM public.audit_log AS a JOIN mesh_jobs.receipts AS receipt
            ON receipt.request_key = 'repo.connect:' || a.id
        WHERE a.action = 'repo.connect' AND a.project_id = 1 ORDER BY a.created_at
    """).splitlines()
    assert len(audited) == 2
    assert sorted(line.rsplit("|", 1)[1] for line in audited) == ["f", "t"]
    assert {line.rsplit("|", 1)[0] for line in audited} == {
        f"{repo_id}|{AUTHORITY['OWNER']}|repository|198.51.100.1|picker-gate|{INSTALL}|{ref}"
        for repo_id, ref in ((FIRST, ref_first), (SECOND, ref_second))
    }, audited
    print("PASS second enqueue failure rolls back the first job, links, anchors and audit; lost-response replay is idempotent",
          flush=True)

    assert api(f"SELECT public.github_unlink_repository(1, {FIRST})") == "t"
    pick([{**second, "linked": True}, first, legacy])
    barrier = Barrier(2, timeout=5)

    def relink(token):
        barrier.wait()
        return post([FIRST], token)

    with ThreadPoolExecutor(max_workers=2) as executor:
        for reply in executor.map(relink, [OWNER_TOKEN, OWNER_TWO]):
            linked(reply, [FIRST])
    assert counts(db) == "3|3|3|3"
    assert db.query(f"SELECT count(*) FROM mesh_jobs.jobs WHERE args->>'repository_id' = '{FIRST}'") == "2"
    assert db.query(release) == f"{{refs/heads/release/v1}}|{AUTHORITY['OWNER']}"
    print("PASS concurrent requests after unlink enqueue one fresh sync and preserve existing release refs", flush=True)

    owner, admin, org = (AUTHORITY[key] for key in ("OWNER", "ADMIN", "ORG_A"))
    linked(post([ADMIN_ONLY], ADMIN_TOKEN), [ADMIN_ONLY])
    assert db.query(f"SELECT actor_id FROM public.audit_log WHERE target_id = '{ADMIN_ONLY}'") == admin
    pick([{**admin_only, "linked": True}, legacy], ADMIN_TOKEN)
    status(post([ADMIN_ONLY]), 403, DENIED)
    db.query(f"UPDATE public.memberships SET role = 'member' WHERE org_id = '{org}' AND user_id = '{admin}'")
    status(get(ADMIN_TOKEN), 403, DENIED)
    status(post([ADMIN_ONLY], ADMIN_TOKEN), 403, DENIED)
    restricted = PATH.replace("/1/", "/3/")
    status(get(path=restricted), 200)
    db.query("INSERT INTO public.loader_raw_project_states (project_id, deleted) VALUES (3, true)")
    status(get(path=restricted), 403, DENIED)
    status(post([OTHER_PROJECT], path=restricted), 403, DENIED)
    db.query(f"DELETE FROM public.sessions WHERE user_id = '{owner}' AND token_hash = "
             f"decode('{PENDING['digest'](OWNER_TWO)}', 'hex')")
    status(get(OWNER_TWO), 401, "unauthenticated")
    status(post([FIRST], OWNER_TWO), 401, "unauthenticated")
    assert db.query(f"SELECT public.github_observe_installation({INSTALL}, 'suspended')", "bind_worker") == "t"
    status(get(), 403, DENIED)
    status(post([FIRST]), 403, DENIED)
    assert db.query(f"SELECT public.github_observe_installation({INSTALL}, 'active')", "bind_worker") == "t"
    assert db.query(f"SELECT public.github_observe_repository({INSTALL}, {FIRST}, false)", "bind_worker") == "t"
    pick([{**second, "linked": True}, legacy])
    status(post([SECOND, FIRST]), 403, DENIED)
    assert db.query(f"SELECT public.github_observe_installation({INSTALL}, 'revoked')", "bind_worker") == "t"
    status(get(), 403, DENIED)
    status(post([SECOND]), 403, DENIED)
    assert counts(db) == "0|4|4|4"
    print("PASS admin selection, role downgrade, project deletion, logout and installation authority changes", flush=True)


def browser_headers(auth):
    return {"Cookie": auth["cookie"], "X-CSRF-Token": auth["csrf"], "Origin": ORIGIN,
            "Content-Type": "application/json", "User-Agent": "picker-gate", CLIENT_HEADER: "198.51.100.1"}


def main():
    with TemporaryDirectory(prefix="bind-github-repository-choice-") as scratch:
        work = Path(scratch)
        binary, connect, jobs = build(work)
        with AUTHORITY["POSTGRES"](work) as db:
            runner, migrations = AUTHORITY["bootstrap"](db)
            WEBHOOK["setup_jobs"](db, jobs)
            PENDING["seed_sessions"](db)
            db.query("GRANT SELECT ON public.memberships, public.projects TO bind_api")
            url = db.url("bind_migrator", "bind_test")
            pairs = runner["postgres_pairs"]()
            pending = next(pair for pair in pairs if pair[0].filename == PENDING["MIGRATION"] + ".up.sql")
            current = migrations + [pending]
            runner["migrate_postgres"](url, current)
            assert db.query(AUTHORITY["scope"](AUTHORITY["record"](1, INSTALL,
                            (LEGACY, "refs/heads/legacy"))), "bind_api") == "t"
            assert db.query(AUTHORITY["scope"](AUTHORITY["link"](1, INSTALL, LEGACY,
                            "ARRAY['refs/heads/release/v1']")), "bind_api") == "t"
            baseline = AUTHORITY["schema"](db)
            choice = next(pair for pair in pairs if pair[0].filename == MIGRATION + ".up.sql")
            runner["migrate_postgres"](url, current + [choice])
            print(db.run("postgres", "--version").strip(), flush=True)
            db.query(f"SELECT public.github_repository_choices(1, {INSTALL})", "bind_worker", error="42501")
            db.query(f"SELECT public.github_lock_repository_picker(1, {INSTALL})", "bind_api", error="42501")
            db.query("SELECT full_name, private FROM public.github_installation_repositories",
                     "bind_api", error="42501")
            with listener(db, binary) as port:
                verify(db, port, connect)
            down = ROOT / "db/migrations/postgres" / f"{MIGRATION}.down.sql"
            subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f", down, "-c",
                            f"DELETE FROM bind_schema_migrations WHERE filename = '{MIGRATION}.up.sql'"],
                           check=True, timeout=20)
            assert AUTHORITY["schema"](db) == baseline
            runner["migrate_postgres"](url, current + [choice])
            assert db.query("SELECT count(*) FROM public.audit_log WHERE action = 'repo.connect'") == "4"
            print("PASS migration down and reapply retain audit history", flush=True)


if __name__ == "__main__":
    main()
