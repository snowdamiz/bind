#!/usr/bin/env python3
"""Exercise the native webhook handler with a loopback GitHub sender and fresh PostgreSQL."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from hashlib import sha256
import hmac
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import runpy
import socket
import subprocess
from tempfile import TemporaryDirectory
from threading import Barrier
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
MIGRATIONS = ROOT / "db/migrations/postgres"
MIGRATION = "20261127000012_github_deliveries"
POSTGRES = runpy.run_path(str(ROOT / "db/tests/migrations/loader_metadata/verify.py"))["Postgres"]
MESH_SOURCE = Path(os.environ.get("BIND_MESH_SOURCE", ROOT / "vendor/mesh"))
SECRET = b"disposable-bind-webhook-gate-key"
WRONG_KEY = b"another-disposable-gate-key"
DEADLINE = 10


def encode(payload):
    # Keep non-ASCII bytes, whitespace and key ordering in the wire fixture.
    return (" \r\n" + json.dumps(payload, ensure_ascii=False, indent=1) + "\r\n").encode()


def push(git_ref="refs/heads/main", repository_id=901, head="a" * 40, *, installation_id=71):
    return encode({
        "repository": {"id": repository_id},
        "after": head,
        "ref": git_ref,
        "installation": {"id": installation_id},
        "commits": [{"message": "disposable café", "author": {"email": "fixture@example.com"}}],
    })


class GitHubStub:
    def __init__(self, port, timings):
        self.port = port
        self.timings = timings

    def deliver(self, delivery_id, event, body, expected=202, *, key=SECRET,
                signature=None, signed_body=None):
        headers = {"Content-Type": "application/json"}
        if delivery_id is not None:
            headers["x-github-delivery"] = delivery_id
        if event is not None:
            headers["x-github-event"] = event
        if key is not None:
            headers["x-hub-signature-256"] = signature or "sha256=" + hmac.new(
                key, body if signed_body is None else signed_body, sha256).hexdigest()
        connection = HTTPConnection("127.0.0.1", self.port, timeout=DEADLINE)
        started = time.monotonic()
        try:
            connection.request("POST", "/v1/webhooks/github", body, headers)
            with connection.getresponse() as response:
                status, reply = response.status, response.read()
        finally:
            connection.close()
        elapsed = time.monotonic() - started
        assert elapsed < DEADLINE, (delivery_id, elapsed)
        assert status == expected, (delivery_id, event, status, reply)
        self.timings.append((status, elapsed))
        return reply


def driver_env(db, role, **options):
    return {
        **os.environ,
        "BIND_WEBHOOK_GATE_DSN": db.url(role, "bind_test"),
        "BIND_WEBHOOK_GATE_SECRET": SECRET.decode(),
        "BIND_WEBHOOK_GATE_ACTION": "",
        **{"BIND_WEBHOOK_GATE_" + name: str(value) for name, value in options.items()},
    }


@contextmanager
def server(db, binary, timings, label):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    log = binary.parent / f"{label}.log"
    with log.open("w") as output:
        with subprocess.Popen([binary], stdout=output, stderr=output,
                              env=driver_env(db, "bind_api", PORT=port)) as process:
            try:
                started = time.monotonic()
                while time.monotonic() - started < DEADLINE:
                    assert process.poll() is None, log.read_text()
                    connection = HTTPConnection("127.0.0.1", port, timeout=1)
                    try:
                        connection.request("GET", "/healthz")
                        with connection.getresponse() as ready:
                            if ready.status == 200 and ready.read() == b"ready":
                                break
                    except OSError:
                        time.sleep(0.02)
                    finally:
                        connection.close()
                else:
                    raise AssertionError(f"webhook fixture failed to start\n{log.read_text()}")
                yield GitHubStub(port, timings), log
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait(timeout=5)


def migration(db, direction):
    subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f",
                    MIGRATIONS / f"{MIGRATION}.{direction}.sql"], check=True, timeout=20)


def setup_jobs(db, binary):
    subprocess.run([binary], env=driver_env(db, "bind_migrator", ACTION="migrate-jobs"),
                   check=True, timeout=20)
    subprocess.run([
        *db.psql("bind_migrator", "bind_test"),
        "-v", "producer=bind_api", "-v", "worker=bind_worker",
        "-v", "operator=bind_migrator", "-v", "inspector=bind_migrator",
        "-f", MESH_SOURCE / "scripts/fixtures/jobs-role-grants.sql",
    ], check=True, timeout=20)


def setup(db, binary):
    for role in ("bind_migrator", "bind_api", "bind_worker"):
        db.query(f"CREATE ROLE {role} LOGIN NOBYPASSRLS", database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    migration(db, "up")
    setup_jobs(db, binary)


def counts(db):
    return db.query("""
        SELECT (SELECT count(*) FROM public.github_deliveries),
               (SELECT count(*) FROM mesh_jobs.jobs WHERE namespace = 'bind-github'),
               (SELECT count(*) FROM mesh_jobs.receipts WHERE namespace = 'bind-github')
    """)


def verify_signature_and_duplicates(db, github):
    body = push()
    github.deliver("wrong-key", "push", body, 401, key=WRONG_KEY)
    github.deliver("missing-signature", "push", body, 401, key=None)
    github.deliver("malformed-signature", "push", body, 401, signature="sha1=" + "a" * 40)
    github.deliver("tampered-body", "push", body + b" ", 401, signed_body=body)
    github.deliver("reserialized", "push", body, 401, signed_body=json.dumps(json.loads(body)).encode())
    github.deliver(None, None, b"\xff bad JSON", 401, key=WRONG_KEY)
    github.deliver(None, "push", body, 400)
    github.deliver("missing-event", None, body, 400)
    github.deliver("signed-bad-utf8", "push", b"\xff", 400)
    github.deliver("signed-bad-json", "push", b"{", 400)
    github.deliver("signed-no-id", "push", encode({"ref": "refs/heads/main", "after": "a" * 40}), 400)
    assert counts(db) == "0|0|0"

    github.deliver("first-push", "push", body)
    github.deliver("first-push", "push", body)
    assert counts(db) == "1|1|1"
    assert db.query("SELECT worker, queue, unique_key, args FROM mesh_jobs.jobs").split("|")[:3] == [
        "repo.sync", "github", "repository:71:901"]
    args = json.loads(db.query("SELECT args FROM mesh_jobs.jobs"))
    assert args == {"installation_id": 71, "repository_id": 901, "ref": "refs/heads/main", "head_sha": "a" * 40}

    assert db.query("""
        SELECT count(*) FROM mesh_jobs.claim(
            'bind-github', 'github', '[{"worker":"repo.sync","version":1}]', 60000)
    """, "bind_worker") == "1"
    start_race = Barrier(8, timeout=DEADLINE)

    def race_replay(_):
        start_race.wait()
        github.deliver("racing-push", "push", body)

    with ThreadPoolExecutor(max_workers=8) as threads:
        list(threads.map(race_replay, range(8)))
    assert counts(db) == "2|2|2"
    github.deliver("release-branch", "push", push("refs/heads/release/1", head="b" * 40))
    assert counts(db) == "3|2|3"
    assert db.query("SELECT count(DISTINCT receipt->>'id') FROM mesh_jobs.receipts "
                    "WHERE request_key IN ('racing-push', 'release-branch')") == "1"
    assert db.query("SELECT count(*) FROM public.github_deliveries WHERE delivery_id = 'racing-push'",
                    "bind_worker") == "1"
    assert db.query("SELECT count(*) FROM public.github_deliveries WHERE delivery_id = 'racing-push'",
                    "bind_api") == "1"
    db.query("DELETE FROM public.github_deliveries", "bind_api", error="42501")


def verify_routing(db, github):
    repo = {"installation": {"id": 71}, "repository": {"id": 901}}
    github.deliver("feature-push", "push", push("refs/heads/feature"))
    github.deliver("tag-push", "push", push("refs/tags/release"))
    github.deliver("unlinked-push", "push", push(repository_id=902))
    github.deliver("ping", "ping", encode({"zen": "synthetic ping"}))
    github.deliver("title-only", "pull_request",
                   encode({**repo, "action": "edited", "number": 3, "changes": {"title": {"from": "old"}}}))
    assert counts(db) == "8|2|3"
    github.deliver("edited-base", "pull_request",
                   encode({**repo, "action": "edited", "number": 3,
                           "changes": {"base": {"ref": {"from": "old-branch"}}}}))
    github.deliver("close-pr", "pull_request", encode({**repo, "action": "closed", "number": 3}))
    github.deliver("open-pr", "pull_request", encode({**repo, "action": "opened", "number": 4}))
    github.deliver("deployment-status", "deployment_status",
                   encode({**repo, "action": "created", "deployment": {"id": 45}}))
    github.deliver("install", "installation", encode({"installation": {"id": 71}, "action": "created"}))
    github.deliver("rename", "repository", encode({**repo, "action": "renamed"}))
    github.deliver("remove-repository", "installation_repositories",
                   encode({"installation": {"id": 72}, "action": "removed"}))
    assert counts(db) == "15|7|10"
    expected = [
        ("drift.analyze", "pull:901:3", {"installation_id": 71, "repository_id": 901, "number": 3}),
        ("drift.analyze", "pull:901:4", {"installation_id": 71, "repository_id": 901, "number": 4}),
        ("github.lifecycle", "installation:71", {"installation_id": 71, "event": "installation", "action": "created"}),
        ("github.lifecycle", "installation:72",
         {"installation_id": 72, "event": "installation_repositories", "action": "removed"}),
        ("release.record", "deployment:45", {"installation_id": 71, "repository_id": 901, "deployment_id": 45}),
    ]
    rows = db.query("SELECT worker, unique_key, args FROM mesh_jobs.jobs "
                    "WHERE worker <> 'repo.sync' ORDER BY worker, unique_key")
    assert [(worker, key, json.loads(args)) for worker, key, args in (
        line.split("|") for line in rows.splitlines()
    )] == expected
    base = encode({"installation": {"id": 73}, "action": "suspend"})
    largest = base.ljust(64 * 1024)
    github.deliver("oversized", "installation", largest + b" ", 413)
    assert counts(db) == "15|7|10"
    github.deliver("large", "installation", largest)
    assert counts(db) == "16|8|11"


def verify_rollback(db, github):
    body = encode({"installation": {"id": 74}, "action": "created"})
    original = counts(db)
    db.query("""
        CREATE FUNCTION public.fixture_reject_job() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            IF NEW.args->>'installation_id' = '74' THEN
                RAISE EXCEPTION 'disposable enqueue failure';
            END IF;
            RETURN NEW;
        END;
        $$;
    """)
    for timing, trigger in (
        ("enqueue", "CREATE TRIGGER fixture_failure AFTER INSERT ON mesh_jobs.jobs"),
        ("commit", "CREATE CONSTRAINT TRIGGER fixture_failure AFTER INSERT ON mesh_jobs.jobs "
                   "DEFERRABLE INITIALLY DEFERRED"),
    ):
        db.query(trigger + " FOR EACH ROW EXECUTE FUNCTION public.fixture_reject_job()")
        assert github.deliver("rollback", "installation", body, 503) == b'{"error":"webhook_unavailable"}'
        assert counts(db) == original, timing
        db.query("DROP TRIGGER fixture_failure ON mesh_jobs.jobs")
    github.deliver("rollback", "installation", body)
    assert counts(db) == "17|9|12"

    with subprocess.Popen(db.psql("bind_test_admin", "bind_test"), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as lock:
        try:
            lock.stdin.write("BEGIN; LOCK public.github_deliveries IN ACCESS EXCLUSIVE MODE;\n\\echo LOCKED\n")
            lock.stdin.flush()
            assert lock.stdout.readline().strip() == "LOCKED"
            github.deliver("blocked", "installation", body, 503)
        finally:
            lock.communicate("ROLLBACK;\n", timeout=5)
    assert counts(db) == "17|9|12"
    github.deliver("blocked", "installation", body)
    assert counts(db) == "18|9|13"


def verify(db, binary):
    setup(db, binary)
    timings = []
    with server(db, binary, timings, "initial") as (github, log):
        verify_signature_and_duplicates(db, github)
        verify_routing(db, github)
        verify_rollback(db, github)
    assert log.read_text().splitlines().count("fixture_invalid_signature") == 6
    print("PASS native raw-body HMAC, rejection counter, and event routing")
    print("PASS native sequential and concurrent duplicates and distinct-delivery coalescing")
    print("PASS enqueue and commit rollback, lock timeout, and same-ID retry")

    db.query("""
        DELETE FROM mesh_jobs.receipts WHERE namespace = 'bind-github' AND request_key = 'first-push';
        DELETE FROM mesh_jobs.jobs WHERE namespace = 'bind-github' AND state = 'executing';
    """)
    with server(db, binary, timings, "restarted") as (github, _):
        github.deliver("first-push", "push", push())
        assert counts(db) == "18|8|12"
        github.deliver("other-installation", "push", push(installation_id=72))
        github.deliver("other-installation-replay", "push", push(installation_id=72))
        assert counts(db) == "20|9|14"
        assert db.query("""
            SELECT unique_key, args->>'installation_id'
            FROM mesh_jobs.jobs WHERE worker = 'repo.sync' ORDER BY unique_key
        """).splitlines() == ["repository:71:901|71", "repository:72:901|72"]
        assert db.query("""
            SELECT count(DISTINCT receipt->>'id') FROM mesh_jobs.receipts
            WHERE request_key IN ('other-installation', 'other-installation-replay')
        """) == "1"
    print("PASS durable replay after handler restart and Jobs row pruning")
    print("PASS matching repositories coalesce within one installation and enqueue independently across installations")
    migration(db, "down")
    assert db.query("SELECT to_regclass('public.github_deliveries') IS NULL") == "t"
    migration(db, "up")
    assert db.query("SELECT count(*) FROM public.github_deliveries") == "0"
    print("PASS delivery table migration down and reapply")
    accepted = [elapsed for status, elapsed in timings if status == 202]
    print(f"PASS all {len(timings)} webhook responses < {DEADLINE}s "
          f"(max accepted {max(accepted) * 1000:.1f} ms, max overall {max(t for _, t in timings) * 1000:.1f} ms)")


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-github-webhook-") as work, POSTGRES(work) as postgres:
        print(postgres.run("postgres", "--version").strip(), flush=True)
        binary = Path(work) / "webhook"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", HERE / "driver",
                        "--output", binary], check=True, timeout=60)
        verify(postgres, binary)
