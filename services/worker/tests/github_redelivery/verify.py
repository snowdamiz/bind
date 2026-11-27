#!/usr/bin/env python3
"""Exercise the assembled trusted worker's redelivery schedule on loopback."""

from contextlib import contextmanager
from email.utils import formatdate
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import platform
import re
import runpy
import shutil
import signal
import socket
from socketserver import ThreadingMixIn
import subprocess
from tempfile import TemporaryDirectory
from threading import Event, Thread
from time import monotonic, sleep, time
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit


ROOT = Path(__file__).resolve().parents[4]
APP = ROOT / "lib/github_app"
INBOX = runpy.run_path(str(APP / "webhook/tests/verify.py"))
JWT = runpy.run_path(str(APP / "tests/verify.py"))
MIGRATIONS = ROOT / "db/migrations/postgres"
NAMESPACE = "namespace = 'bind-github-redelivery'"
REDELIVERY = f"{NAMESPACE} AND queue = 'github_redelivery'"
JOBS_DB = "github_redelivery_jobs"
JOBS_ROLE = "redelivery_jobs"


def check_until(read, accepts=bool, *, seconds=12):
    deadline = monotonic() + seconds
    while True:
        value = read()
        if accepts(value):
            return value
        if monotonic() >= deadline:
            raise AssertionError(f"Timed out waiting for {value!r} to change")
        sleep(0.05)


def build(work):
    source = work / "source"
    for tree in ("services/worker", "lib"):
        shutil.copytree(ROOT / tree, source / tree,
                        ignore=shutil.ignore_patterns(".mesh", "build", "__pycache__"))
    package = Path(os.environ.get("BIND_RS256_PACKAGE", ROOT / "native/mesh-rs256")).resolve()
    assert (package / "mesh.toml").is_file(), "Build mesh-rs256 or point BIND_RS256_PACKAGE at its built package"
    (source / "native").mkdir()
    (source / "native/mesh-rs256").symlink_to(package, target_is_directory=True)
    compiler = os.environ.get("MESHC", "meshc")
    for project, name in (("services/worker", "worker"), ("lib/github_app/webhook/tests/driver", "inbox")):
        subprocess.run([compiler, "build", source / project, "-o", work / name], check=True, timeout=120)

    darwin = platform.system() == "Darwin"
    output = work / ("loopback.dylib" if darwin else "loopback.so")
    flags = ["-dynamiclib"] if darwin else ["-shared", "-fPIC"]
    libraries = [] if darwin else ["-ldl"]
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", *flags, "-o", output,
                    APP / "redelivery/tests/loopback_bind.c", *libraries], check=True, timeout=15)
    return {"DYLD_INSERT_LIBRARIES" if darwin else "LD_PRELOAD": str(output)}


def rotate_key(work):
    credentials = work / "credentials"
    pem = credentials / "new.pem"
    pem.touch(mode=0o600)
    for command in (("genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", pem),
                    ("pkey", "-in", pem, "-pubout", "-out", work / "public.pem")):
        subprocess.run([JWT["OPENSSL"], *command], check=True, capture_output=True, timeout=10)
    pem.replace(credentials / "github_app_private_key_pem")


class GithubReplies(JWT["ProviderHandler"]):
    def authenticate(self):
        assert self.headers.get("Accept") == "application/vnd.github+json"
        assert self.headers.get("X-GitHub-Api-Version") == "2026-03-10"
        assert self.headers.get("User-Agent") == "Bind"
        assert self.server.verify_jwt(self.bearer())

    def do_GET(self):
        self.authenticate()
        request = urlsplit(self.path)
        assert request.path == "/app/hook/deliveries", request.path
        query = parse_qs(request.query)
        cursor, = query.pop("cursor", [""])
        assert query in ({"per_page": ["30"]}, {"per_page": ["30"], "status": ["failure"]}), query
        server = self.server
        server.gets.append(cursor)
        server.queries.add(request.query)
        if cursor == "page-2" and server.hold_page_two:
            server.page_two_arrived.set()
            assert server.release_page_two.wait(8)
        if cursor == "page-2" and server.timeout_page_two:
            assert server.release_timeout.wait(12)
            return
        self.reply(*server.pages[cursor][:2], **server.pages[cursor][2])

    def do_POST(self):
        self.authenticate()
        match = re.fullmatch(r"/app/hook/deliveries/([1-9][0-9]*)/attempts", self.path)
        assert match, self.path
        provider_id = int(match[1])
        server = self.server
        server.posts.append(provider_id)
        assert provider_id == 101
        assert server.db.query("SELECT attempts FROM github_redeliveries WHERE delivery_id = 'dropped-push'") == "1"
        server.inbox.deliver("dropped-push", "push", INBOX["push"]())
        self.reply(202)


class Provider(ThreadingMixIn, JWT["Provider"]):
    daemon_threads = True
    block_on_close = False

    def __init__(self, work, db, inbox):
        super().__init__(work)
        self.RequestHandlerClass = GithubReplies
        self.db, self.inbox = db, inbox
        self.gets, self.posts, self.queries = [], [], set()
        self.pages = {}
        self.page_two_arrived, self.release_page_two, self.release_timeout = Event(), Event(), Event()
        self.hold_page_two = self.timeout_page_two = False
        self.failed = False

    def page(self, cursor, deliveries, next_cursor=None):
        endpoint = self.origin + "/app/hook/deliveries"
        headers = {"Link": f'<{endpoint}?per_page=30&cursor={next_cursor}>; rel="next"'} if next_cursor else {}
        self.pages[cursor] = (200, deliveries, headers)


@contextmanager
def serving_provider(work, db, inbox):
    with Provider(work, db, inbox) as server:
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield server
            assert not server.failed
        finally:
            server.release_page_two.set()
            server.release_timeout.set()
            server.shutdown()
            thread.join(5)


@contextmanager
def worker_process(work, env, *, startup_error=None):
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    log = work / "worker.log"
    with log.open("w") as output, subprocess.Popen([work / "worker"],
            env={**env, "HTTP_PORT": str(port)}, stdout=output, stderr=output, start_new_session=True) as worker:
        def healthy():
            assert worker.poll() is None, log.read_text()
            connection = HTTPConnection("127.0.0.1", port, timeout=0.5)
            try:
                connection.request("GET", "/healthz")
                with connection.getresponse() as response:
                    return response.status == 200 and json.loads(response.read()) == {"status": "ok", "name": "worker"}
            except OSError:
                return False
            finally:
                connection.close()

        try:
            if startup_error:
                assert worker.wait(timeout=8) == 1 and startup_error in log.read_text(), log.read_text()
            else:
                check_until(healthy)
                assert "fixture bound IPv4 loopback" in log.read_text()
            yield worker
        finally:
            if worker.poll() is None:
                worker.terminate()
                try:
                    assert worker.wait(timeout=8) == 0, log.read_text()
                except subprocess.TimeoutExpired:
                    os.killpg(worker.pid, signal.SIGKILL)
                    worker.wait(timeout=5)
                    raise


def provision(db, inbox):
    INBOX["setup"](db, inbox)
    for migration in ("20261127001618_github_redeliveries", "20261127170201_github_redelivery_cursor"):
        for direction in (("up", "down", "up") if migration.endswith("_cursor") else ("up",)):
            subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f",
                            MIGRATIONS / f"{migration}.{direction}.sql"], check=True, timeout=15)
    db.query(f"CREATE ROLE {JOBS_ROLE} LOGIN NOBYPASSRLS;", database="postgres")
    db.query(f"CREATE DATABASE {JOBS_DB} OWNER {JOBS_ROLE}", database="postgres")
    db.query(f"REVOKE CONNECT ON DATABASE {JOBS_DB} FROM PUBLIC", database="postgres")
    subprocess.run([inbox], env={**os.environ, "BIND_WEBHOOK_GATE_ACTION": "migrate-jobs",
                    "BIND_WEBHOOK_GATE_DSN": db.url(JOBS_ROLE, JOBS_DB)}, check=True, timeout=15)
    db.query("SELECT cursor FROM public.github_redelivery_cursor", "bind_api", error="42501")
    db.query("DELETE FROM public.github_redelivery_cursor", "bind_worker", error="42501")


def drop_original(db, inbox):
    db.query("""
        CREATE FUNCTION reject_dropped() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            RAISE EXCEPTION 'synthetic inbox outage';
        END;
        $$;
        CREATE TRIGGER drop_push BEFORE INSERT ON public.github_deliveries
            FOR EACH ROW EXECUTE FUNCTION reject_dropped();
    """)
    inbox.deliver("dropped-push", "push", INBOX["push"](), expected=503)
    db.query("DROP TRIGGER drop_push ON public.github_deliveries; DROP FUNCTION reject_dropped()")
    assert INBOX["counts"](db) == "0|0|0"


def check_activation(db, work, env, api):
    def queue_sql(sql):
        return db.query(sql, JOBS_ROLE, database=JOBS_DB)

    def is_scheduled():
        return queue_sql(f"SELECT state FROM mesh_jobs.jobs WHERE {REDELIVERY} ORDER BY position LIMIT 1") == "scheduled"

    def cursor():
        return db.query("SELECT cursor, resume_at_ms FROM public.github_redelivery_cursor").split("|")

    def backdate_cron():
        queue_sql(f"UPDATE mesh_jobs.cron_schedules SET cursor_minute = mesh_jobs.now_ms() / 900000 * 15 - 1 "
                  f"WHERE {NAMESPACE}")

    def suppress_cron():
        queue_sql(f"UPDATE mesh_jobs.cron_schedules SET cursor_minute = mesh_jobs.now_ms() / 60000 + 15 "
                  f"WHERE {NAMESPACE}")

    def make_due():
        queue_sql(f"UPDATE mesh_jobs.jobs SET scheduled_at_ms = mesh_jobs.now_ms() WHERE {REDELIVERY} "
                  "AND state IN ('scheduled', 'retryable')")

    for overrides in ({"BIND_WORKER_ROLE": "sandbox", "CREDENTIALS_DIRECTORY": ""},
                      {"BIND_GITHUB_REDELIVERY_ENABLED": "", "CREDENTIALS_DIRECTORY": ""}):
        with worker_process(work, {**env, **overrides}):
            assert queue_sql("SELECT count(*) FROM mesh_jobs.cron_schedules") == "0"
    with worker_process(work, {**env, "BIND_GITHUB_REDELIVERY_ORIGIN": "https://api.github.com.invalid"},
                        startup_error="GitHub redelivery configuration unavailable"):
        assert queue_sql("SELECT count(*) FROM mesh_jobs.cron_schedules") == "0"
    worker_database = work / "credentials/github_redelivery_database_url"
    worker_database.write_text(db.url("bind_api", "bind_test"))
    with worker_process(work, env, startup_error="GitHub redelivery database or Jobs authority unavailable"):
        assert queue_sql("SELECT count(*) FROM mesh_jobs.cron_schedules") == "0"
    worker_database.write_text(db.url("bind_worker", "bind_test"))
    assert not api.gets and not api.posts

    # These jobs are due in the same Jobs database. Each tests one dimension of the claim scope.
    for namespace, queue in (("bind-github", "github_redelivery"), ("bind-github-redelivery", "github")):
        spec = json.dumps(dict(worker="github.redeliver", queue=queue, version=1, args={},
                               metadata={}, tags=[], suspended=False, priority=0, max_attempts=3,
                               timeout_ms=30_000, backoff_base_ms=1000, backoff_max_ms=1000))
        queue_sql(f"SELECT mesh_jobs.enqueue('{namespace}', '{spec}', NULL, NULL)")
    drop_original(db, api.inbox)
    api.page("", [{"id": 101, "guid": "dropped-push", "status_code": None},
                  {"id": 102, "guid": "oversized-push", "status_code": 413, "event": "push", "repository_id": 901},
                  {"id": 103, "guid": "successful", "status_code": 200}], "page-2")
    for number in range(3, 7):
        api.page(f"page-{number}", [], f"page-{number + 1}" if number < 6 else None)
    api.hold_page_two = True
    with worker_process(work, env) as worker:
        schedule = queue_sql(f"SELECT id, name, expression, timezone, misfire, lookback_minutes, job->'args' "
                             f"FROM mesh_jobs.cron_schedules WHERE {NAMESPACE}")
        assert schedule.split("|")[1:] == ["github.redeliver", "*/15 * * * *", "Etc/UTC", "coalesce", "15", "{}"]
        backdate_cron()
        assert api.page_two_arrived.wait(12), ((api.gets, api.posts), (work / "worker.log").read_text())
        children = subprocess.check_output(["pgrep", "-P", str(worker.pid)], text=True).split()
        child_commands = subprocess.check_output(["ps", "-ww", "-p", ",".join(children), "-o", "command="], text=True)
        assert "--mesh-internal-job-attempt-v1" in child_commands
        assert queue_sql(f"SELECT scheduled_at_ms % 900000 FROM mesh_jobs.jobs WHERE {REDELIVERY}") == "0"
        assert INBOX["counts"](db) == "1|1|1"
        reset = int(time()) + 50
        api.pages["page-2"] = (429, None, {"Retry-After": "40", "X-RateLimit-Reset": str(reset)})
        api.release_page_two.set()
        check_until(is_scheduled)
        assert cursor() == ["page-2", str(reset * 1000)]
        assert int(queue_sql(f"SELECT scheduled_at_ms FROM mesh_jobs.jobs WHERE {REDELIVERY}")) >= reset * 1000
        assert api.gets == ["", "page-2"] and api.posts == [101]
        api.hold_page_two = False
        suppress_cron()
    print("PASS UTC cron started a fresh-process job, and the no-response push reached the signed inbox", flush=True)

    with worker_process(work, env):
        assert queue_sql(f"SELECT id, name, expression, timezone, misfire, lookback_minutes, job->'args' "
                         f"FROM mesh_jobs.cron_schedules WHERE {NAMESPACE}") == schedule
        backdate_cron()
        check_until(lambda: queue_sql(f"SELECT cursor_minute >= mesh_jobs.now_ms() / 60000 FROM "
                                      f"mesh_jobs.cron_schedules WHERE {NAMESPACE}") == "t")
        assert queue_sql(f"SELECT count(*) FROM mesh_jobs.jobs WHERE {REDELIVERY}") == "1"
        suppress_cron()
        make_due()
        check_until(lambda: queue_sql(f"SELECT metadata->>'snoozed' FROM mesh_jobs.jobs WHERE {REDELIVERY}") == "2")
        assert api.gets == ["", "page-2"]
        rotate_key(work)
        retry = int(time()) + 55
        api.pages["page-2"] = (403, None, {"Retry-After": formatdate(retry, usegmt=True),
                                         "X-RateLimit-Reset": str(retry - 30)})
        db.query("UPDATE public.github_redelivery_cursor SET resume_at_ms = 0")
        make_due()
        check_until(lambda: queue_sql(f"SELECT metadata->>'snoozed' FROM mesh_jobs.jobs WHERE {REDELIVERY}") == "3")
        assert cursor() == ["page-2", str(retry * 1000)]
        assert api.gets == ["", "page-2", "page-2"]

        now = int(time() * 1000)
        api.pages["page-2"] = (429, None, {"X-RateLimit-Reset": str(now // 1000 - 60)})
        db.query("UPDATE public.github_redelivery_cursor SET resume_at_ms = 0")
        make_due()
        check_until(lambda: queue_sql(f"SELECT metadata->>'snoozed' FROM mesh_jobs.jobs WHERE {REDELIVERY}") == "4")
        assert now + 900_000 <= int(cursor()[1]) <= int(time() * 1000) + 900_000

        api.timeout_page_two = True
        db.query("UPDATE public.github_redelivery_cursor SET resume_at_ms = 0")
        make_due()
        check_until(lambda: queue_sql(f"SELECT state, attempt, errors->0->>'reason' FROM mesh_jobs.jobs "
                                      f"WHERE {REDELIVERY}") == "retryable|1|GitHub redelivery page failed")
        api.release_timeout.set()
        assert cursor() == ["page-2", "0"]
        assert api.gets == [""] + ["page-2"] * 4
    print("PASS restart preserved the pause, both header forms deferred the next call, and a GET timeout was retryable",
          flush=True)

    api.timeout_page_two = False
    api.page("page-2", [], "page-3")
    with worker_process(work, env):
        make_due()
        check_until(lambda: queue_sql(f"SELECT state FROM mesh_jobs.jobs WHERE {REDELIVERY}") == "completed")
        assert cursor() == ["page-6", "0"]
        assert api.gets[-4:] == ["page-2", "page-3", "page-4", "page-5"]

    with worker_process(work, env):
        backdate_cron()
        check_until(lambda: queue_sql(f"SELECT count(*) FROM mesh_jobs.jobs WHERE {REDELIVERY} "
                                      "AND state = 'completed'") == "2")
        assert cursor() == ["", "0"]
        assert api.gets == [""] + ["page-2"] * 5 + ["page-3", "page-4", "page-5", "page-6"]
        assert api.posts == [101] and api.verified_jwts == len(api.gets) + len(api.posts)
        assert queue_sql(f"SELECT count(*) FROM mesh_jobs.jobs WHERE NOT ({REDELIVERY}) AND attempt = 0") == "2"
        assert db.query("SELECT worker, queue, attempt, args->>'repository_id' FROM mesh_jobs.jobs") == "repo.sync|github|0|901"
        assert db.query("SELECT attempts, oversized_event, oversized_repository_id FROM github_redeliveries "
                        "WHERE delivery_id = 'oversized-push'") == "0|push|901"
        api.inbox.deliver("dropped-push", "push", INBOX["push"]())
        assert INBOX["counts"](db) == "1|1|1"
    print("PASS four-page budget, durable continuation after restart, webhook deduplication, oversized state, and queue isolation",
          flush=True)
    print("Provider GET variants exercised " + ", ".join(sorted({q.split("&cursor=")[0] for q in api.queries})), flush=True)


def main():
    with TemporaryDirectory(prefix="bind-github-redelivery-worker-") as name:
        work = Path(name)
        shim = build(work)
        credentials = work / "credentials"
        credentials.mkdir(mode=0o700)
        rotate_key(work)
        with INBOX["POSTGRES"](work) as db:
            print(db.run("postgres", "--version").strip(), flush=True)
            provision(db, work / "inbox")
            for name, url in (("github_redelivery_database_url", db.url("bind_worker", "bind_test")),
                              ("github_redelivery_queue_database_url", db.url(JOBS_ROLE, JOBS_DB))):
                credential = credentials / name
                credential.touch(mode=0o600)
                credential.write_text(url + "\n")
            with patch.dict(os.environ, shim), INBOX["server"](db, work / "inbox", [], "inbox") as (inbox, log):
                assert "fixture bound IPv4 loopback" in log.read_text()
                with serving_provider(work, db, inbox) as api:
                    env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")
                           and not key.lower().endswith("_proxy")}
                    env.update(BIND_WORKER_ROLE="trusted", BIND_GITHUB_REDELIVERY_ENABLED="1",
                               BIND_GITHUB_APP_CLIENT_ID="disposable-app-client",
                               BIND_GITHUB_REDELIVERY_ORIGIN=api.origin, CREDENTIALS_DIRECTORY=str(credentials))
                    check_activation(db, work, env, api)


if __name__ == "__main__":
    main()
