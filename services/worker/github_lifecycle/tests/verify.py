#!/usr/bin/env python3
"""Run signed ingress, durable claims and lifecycle dispatch on disposable services."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory
from threading import Event, Thread


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
WEBHOOK_DIR = ROOT / "lib/github_app/webhook/tests"
WEBHOOK = runpy.run_path(str(WEBHOOK_DIR / "verify.py"))
STORE = runpy.run_path(str(HERE.parent.parent / "github_uninstall/tests/verify.py"))
APP = 413
INSTALL_A, INSTALL_B, REPO = (STORE[key] for key in ("OLD", "OTHER", "PAIR"))
JWT = "synthetic.fixture.jwt"
LIST = "/app/installations?per_page=100&page=1"


def exact(installation):
    return f"/app/installations/{installation}"


def row(installation, app=APP, suspended=None):
    return {"id": installation, "app_id": app, "suspended_at": suspended}


def reply(body, status=200, **headers):
    return status, json.dumps(body).encode(), headers


def signed(github, action, installation, delivery, status=202, event="installation", **options):
    payload = {"action": action, "installation": {"id": installation, "app_id": APP}}
    github.deliver(delivery, event, WEBHOOK["encode"](payload), status, **options)


@contextmanager
def provider():
    class GitHub(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            requests.append(self.path)
            if (self.headers.get("Authorization") != f"Bearer {JWT}"
                    or self.headers.get("Cache-Control") != "no-cache"
                    or self.path not in routes):
                unexpected.append(self.path)
                self.send_error(500)
                return
            response = routes[self.path]
            status, body, headers = response() if callable(response) else response
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            for name, value in headers.items():
                self.send_header(name, value)
            self.end_headers()
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

    routes, requests, unexpected = {}, [], []
    with ThreadingHTTPServer(("127.0.0.1", 0), GitHub) as server:
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield server.server_port, routes, requests
        finally:
            server.shutdown()
            thread.join(timeout=5)
            assert not thread.is_alive()
            assert not unexpected, unexpected


def claim(db):
    jobs = json.loads(db.query("""
        SELECT coalesce(json_agg(claim), '[]') FROM mesh_jobs.claim(
            'bind-github', 'github', '[{"worker":"github.lifecycle","version":1}]', 60000) claim
    """, "bind_worker"))
    if not jobs:
        return None
    job, = jobs
    return job


def settle(db, job):
    assert db.query(f"""
        SELECT mesh_jobs.settle('bind-github', '{job['id']}', '{job['token']}',
            '{{"action":"complete"}}', false)
    """, "bind_worker") == "t"


def status(db, installation):
    return db.query(f"SELECT status, org_id FROM public.github_installations WHERE installation_id = {installation}")


def snapshot(db):
    tables = (*STORE["CODE"], "github_installations", "github_installation_repositories",
              "github_project_repositories", "github_installation_uninstalls", "github_uninstall_targets")
    return db.query(" UNION ALL ".join(
        "SELECT coalesce(jsonb_agg(jsonb_build_array(xmin::text, to_jsonb(r)) ORDER BY to_jsonb(r)), '[]') "
        f"FROM public.{table} r" for table in tables))


def exercise(db, binary, github, port, routes, requests):
    missing = reply({"message": "Not Found"}, 404)
    present = reply(row(INSTALL_A))
    paused = reply(row(INSTALL_A, suspended="2026-11-27T16:22:00Z"))
    other = row(INSTALL_B)
    app = reply({"id": APP, "installations_count": 1})
    exact_a = exact(INSTALL_A)

    def run(context, expected, jwt=JWT, db_role="bind_worker"):
        result = subprocess.run([binary], capture_output=True, text=True, timeout=25, env={
            **os.environ, "GITHUB_LIFECYCLE_GATE_PG": db.url(db_role, "bind_test"),
            "GITHUB_LIFECYCLE_GATE_JOB": context, "GITHUB_LIFECYCLE_GATE_APP": str(APP),
            "GITHUB_LIFECYCLE_GATE_PORT": str(port), "GITHUB_LIFECYCLE_GATE_JWT": jwt,
        })
        if expected == "role denied":
            assert result.returncode == 1 and "requires bind_worker" in result.stderr, result
        else:
            assert result.returncode == 0 and result.stdout.strip() == expected, (expected, result)

    def dispatch(job, expected, **kwargs):
        run(job["context"], expected, **kwargs)

    def consume(action, installation, delivery, expected, **kwargs):
        signed(github, action, installation, delivery, **kwargs)
        job = claim(db)
        assert job is not None, delivery
        dispatch(job, expected)
        settle(db, job)
        return job

    authority = snapshot(db)
    signed(github, "deleted", INSTALL_A, "unsigned-delete", 401, key=WEBHOOK["WRONG_KEY"])
    assert claim(db) is None
    consume("removed", INSTALL_A, "repository-removal", "outside", event="installation_repositories")
    assert requests == [] and snapshot(db) == authority

    routes[exact(700)] = reply(row(700))
    consume("created", 700, "unclaimed-created", "available")
    assert status(db, 700) == "unclaimed|"
    routes[exact(701)] = reply(row(701, suspended="2026-11-27T16:22:00Z"))
    consume("suspend", 701, "unclaimed-suspend", "suspended")
    assert status(db, 701) == "suspended|"
    routes[exact(701)] = reply(row(701))
    consume("unsuspend", 701, "unclaimed-unsuspend", "available")
    assert status(db, 701) == "unclaimed|"

    before_suspend = [STORE["code_counts"](db, project, REPO) for project in (1, 2)]
    assert set(before_suspend[0] + before_suspend[1]) == {"1"}
    routes[exact_a] = paused
    old_resume = consume("unsuspend", INSTALL_A, "reordered-resume", "suspended")
    assert status(db, INSTALL_A) == f"suspended|{STORE['ORG_A']}"
    assert db.query(STORE["tracks"](INSTALL_A), "bind_worker") == "f"
    assert db.query(STORE["tracks"](INSTALL_B, 2), "bind_worker") == "t"
    assert [STORE["code_counts"](db, project, REPO) for project in (1, 2)] == before_suspend
    routes[exact_a] = present
    late_suspend = consume("suspend", INSTALL_A, "reordered-suspend", "available")
    assert status(db, INSTALL_A) == f"active|{STORE['ORG_A']}"
    assert db.query(STORE["tracks"](INSTALL_A), "bind_worker") == "t"
    print("PASS signed ingress, actual Jobs claims, unclaimed install, and reordered suspend/resume", flush=True)

    # Simulate a signed delivery whose transaction drops before enqueue commits.
    db.query("""
        CREATE FUNCTION public.fixture_drop_lifecycle() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN RAISE EXCEPTION 'dropped signed delivery'; END; $$;
        CREATE TRIGGER fixture_drop_lifecycle BEFORE INSERT ON mesh_jobs.jobs
        FOR EACH ROW EXECUTE FUNCTION public.fixture_drop_lifecycle();
    """)
    signed(github, "deleted", INSTALL_A, "dropped-delete", 503)
    assert claim(db) is None
    assert db.query("SELECT count(*) FROM public.github_deliveries WHERE delivery_id = 'dropped-delete'") == "0"
    db.query("DROP TRIGGER fixture_drop_lifecycle ON mesh_jobs.jobs")

    # Retry the dropped delete while an ordinary lifecycle job is waiting.
    signed(github, "suspend", INSTALL_A, "waiting-suspend")
    signed(github, "deleted", INSTALL_A, "dropped-delete")
    signed(github, "deleted", INSTALL_A, "second-delete")
    assert db.query("SELECT count(DISTINCT receipt->>'id') FROM mesh_jobs.receipts "
                    "WHERE request_key IN ('waiting-suspend', 'dropped-delete', 'second-delete')") == "2"
    assert db.query("SELECT count(DISTINCT receipt->>'id') FROM mesh_jobs.receipts "
                    "WHERE request_key IN ('dropped-delete', 'second-delete')") == "1"
    suspended = claim(db)
    assert json.loads(suspended["context"])["args"]["action"] == "suspend"
    authority = snapshot(db)
    routes[exact_a] = missing
    requests.clear()
    dispatch(suspended, "held: GitHub installation missing without signed delete")
    assert requests == [exact_a]
    settle(db, suspended)
    assert snapshot(db) == authority

    deleted = claim(db)
    assert json.loads(deleted["context"])["args"]["action"] == "deleted"
    signed(github, "deleted", INSTALL_A, "dropped-delete")
    assert claim(db) is None

    requests.clear()
    dispatch(deleted, "held: GitHub app JWT unavailable", jwt="")
    dispatch(deleted, "role denied", db_role="bind_worker_sandbox")
    invalid = json.loads(deleted["context"])
    for key, value in (("queue", "sandbox"), ("worker", "repo.sync"), ("version", 2)):
        run(json.dumps({**invalid, key: value}), "outside")
    for value in (str(INSTALL_A), float(INSTALL_A), INSTALL_A + 1):
        run(json.dumps({**invalid, "args": {**invalid["args"], "installation_id": value}}), "outside")
    assert not requests

    routes.update({"/app": app, LIST: reply([other])})
    uncertainty = (
        (exact_a, present, "GitHub installation still exists after signed delete"),
        (exact_a, reply(row(INSTALL_B)), "GitHub returned a different installation"),
        (exact_a, reply(row(INSTALL_A, app=APP + 1)), "GitHub installation app mismatch"),
        (exact_a, reply({"id": INSTALL_A, "app_id": APP}), "missing or duplicate JSON field"),
        (exact_a, reply({}, 401), "GitHub lifecycle authorization or rate limit"),
        (exact_a, reply({}, 429, **{"Retry-After": "30"}), "GitHub lifecycle authorization or rate limit"),
        (exact_a, reply({}, 503), "GitHub installation lookup unavailable"),
        (exact_a, reply({}, 404, **{"X-RateLimit-Remaining": "0"}), "GitHub lifecycle authorization or rate limit"),
        (exact_a, reply({}, 302, Location="/must-not-follow"), "GitHub installation lookup unavailable"),
        (exact_a, (200, b"x" * 65537, {}), "GitHub lifecycle transport failed"),
        ("/app", reply({"id": APP + 1, "installations_count": 1}), "GitHub app identity mismatch"),
        ("/app", reply({"id": APP}), "missing or duplicate JSON field"),
        ("/app", reply({"id": APP, "installations_count": 100}), "GitHub installation enumeration exceeds the single-page bound"),
        (LIST, reply([other], Link="</new-page>; rel=\"next\""), "GitHub installation enumeration is incomplete"),
        (LIST, reply([other], 206), "GitHub installation enumeration is incomplete"),
        (LIST, reply([other], **{"Content-Range": "items 0-0/2"}), "GitHub lifecycle response is partial"),
        (LIST, reply([]), "GitHub installation enumeration does not match the app count"),
        (LIST, reply([{"id": INSTALL_B, "app_id": APP}]), "missing or duplicate JSON field"),
        (LIST, (200, b'[{"id":1,"id":2,"app_id":413,"suspended_at":null}]', {}), "missing or duplicate JSON field"),
        (LIST, reply([row(INSTALL_A)]), "GitHub installation is present in the app enumeration"),
        (LIST, (200, b"[{", {}), "invalid GitHub lifecycle JSON"),
        (LIST, reply([row(INSTALL_B, app=APP + 1)]), "GitHub installation app mismatch"),
        (LIST, (200, b"x" * 524289, {}), "GitHub lifecycle transport failed"),
    )
    for path, response, reason in uncertainty:
        previous = routes[path]
        routes[path] = response
        dispatch(deleted, f"held: {reason}")
        assert snapshot(db) == authority, (path, reason)
        routes[path] = previous

    routes["/app"] = reply({"id": APP, "installations_count": 2})
    routes[LIST] = reply([other, other])
    dispatch(deleted, "held: GitHub installation enumeration contains duplicate IDs")
    assert snapshot(db) == authority
    routes.update({"/app": app, LIST: reply([other])})

    entered, release = Event(), Event()

    def blocked_read():
        entered.set()
        assert release.wait(4)
        return present

    routes[exact_a] = blocked_read
    with ThreadPoolExecutor(max_workers=1) as thread:
        first = thread.submit(dispatch, old_resume, "available")
        try:
            assert entered.wait(3)
            dispatch(late_suspend, "held: GitHub installation observation already in progress")
        finally:
            release.set()
        first.result(timeout=6)
    assert status(db, INSTALL_A) == f"active|{STORE['ORG_A']}"
    print("PASS dropped signed delete retry, independent pending terminal job, held responses, and read fencing", flush=True)

    routes[exact_a] = missing
    requests.clear()
    dispatch(deleted, "recorded")
    assert requests == [exact_a, "/app", LIST]
    assert status(db, INSTALL_A) == f"revoked|{STORE['ORG_A']}"
    assert status(db, INSTALL_B) == f"active|{STORE['ORG_B']}"
    assert STORE["code_counts"](db, 1, REPO) == ["0"] * len(STORE["CODE"])
    assert STORE["code_counts"](db, 2, REPO) == before_suspend[1]
    assert db.query(f"SELECT installation_id, org_id, project_id, repo_id, checkout_completed_at IS NULL "
                    f"FROM public.github_uninstall_targets") == f"{INSTALL_A}|{STORE['ORG_A']}|1|{REPO}|t"
    authority = snapshot(db)
    dispatch(deleted, "recorded")
    settle(db, deleted)
    signed(github, "deleted", INSTALL_A, "dropped-delete")
    assert claim(db) is None
    routes[exact_a] = present
    consume("unsuspend", INSTALL_A, "post-revoke-resume", "revoked")
    routes[exact_a] = paused
    consume("suspend", INSTALL_A, "post-revoke-suspend", "revoked")
    assert snapshot(db) == authority
    print("PASS scoped terminal purge, pending checkout target, replay, and monotonic revocation", flush=True)


def main():
    meshc = os.environ.get("MESHC", "meshc")
    with TemporaryDirectory(prefix="bind-github-lifecycle-") as temp:
        scratch = Path(temp)
        webhook, lifecycle = scratch / "webhook", scratch / "lifecycle"
        for package, output in ((WEBHOOK_DIR / "driver", webhook), (HERE, lifecycle)):
            subprocess.run([meshc, "build", package, "-o", output], check=True, timeout=120)
        auth = STORE["AUTH"]
        with auth["POSTGRES"](scratch) as db:
            print(db.run("postgres", "--version").strip(), flush=True)
            runner, _ = auth["bootstrap"](db)
            runner["migrate_postgres"](db.url("bind_migrator", "bind_test"), runner["postgres_pairs"]())
            WEBHOOK["setup_jobs"](db, webhook)
            for project, installation in ((1, INSTALL_A), (2, INSTALL_B)):
                assert db.query(STORE["verified"](project, installation, REPO), "bind_api") == "t"
                assert db.query(STORE["link"](project, installation), "bind_api") == "t"
            STORE["seed_project_data"](db)
            STORE["seed_code"](db, 1, REPO, "alpha")
            STORE["seed_code"](db, 2, REPO, "beta")
            with WEBHOOK["server"](db, webhook, [], "ingress") as (github, _), provider() as upstream:
                exercise(db, lifecycle, github, *upstream)


if __name__ == "__main__":
    main()
