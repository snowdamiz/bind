#!/usr/bin/env python3
"""Exercise failed GitHub App deliveries and the signed inbox over loopback."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from pathlib import Path
from socket import SHUT_RDWR
from socketserver import ThreadingMixIn
from tempfile import TemporaryDirectory
from threading import Barrier
from unittest.mock import patch
import os
import platform
import re
import runpy
import subprocess
import threading
from urllib.parse import parse_qs, urlsplit


HERE = Path(__file__).resolve().parent
APP = HERE.parents[1]
ROOT = APP.parents[1]
INBOX = runpy.run_path(str(APP / "webhook/tests/verify.py"))
APP_GATE = runpy.run_path(str(APP / "tests/verify.py"))
MIGRATION = ROOT / "db/migrations/postgres/20261127001618_github_redeliveries"


def delivery(id, guid, code, event="push", repository=901):
    return {"id": id, "guid": guid, "status_code": code,
            "event": event, "repository_id": repository}


class RedeliveryHandler(APP_GATE["ProviderHandler"]):
    def authorized(self):
        return (self.headers.get("Accept") == "application/vnd.github+json"
                and self.headers.get("X-GitHub-Api-Version") == "2026-03-10"
                and self.headers.get("User-Agent") == "Bind"
                and self.server.verify_jwt(self.bearer()))

    def do_GET(self):
        server = self.server
        server.gets.append(self.path)
        if not self.authorized():
            return self.reply(401)
        url = urlsplit(self.path)
        assert url.path == "/app/hook/deliveries", self.path
        query = parse_qs(url.query)
        cursor = query.pop("cursor", [""])[0]
        assert query == {"per_page": ["30"]}, query
        status, body, headers = server.pages[cursor]
        self.reply(status, body, **headers)

    def do_POST(self):
        if not self.authorized():
            return self.reply(401)
        match = re.fullmatch(r"/app/hook/deliveries/([1-9][0-9]*)/attempts", self.path)
        assert match, self.path
        provider_id = int(match[1])
        server = self.server
        server.posts.append(provider_id)
        response = server.post_responses[provider_id]
        if response is None:
            self.connection.shutdown(SHUT_RDWR)
            return
        status, headers = response
        if status == 202:
            server.pending.append(provider_id)
        self.reply(status, **headers)


class Provider(ThreadingMixIn, APP_GATE["Provider"]):
    daemon_threads = True

    def __init__(self, work):
        super().__init__(work)
        self.RequestHandlerClass = RedeliveryHandler
        self.gets = []
        self.posts = []
        self.pending = []
        self.events = {}
        self.pages = {}
        self.post_responses = {}
        self.failed = False

    def show(self, rows, cursor="", **headers):
        self.pages[cursor] = (200, rows, headers)

    def deliver_pending(self, inbox):
        while self.pending:
            inbox.deliver(*self.events[self.pending.pop(0)])


@contextmanager
def provider(work):
    with Provider(work) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join()
        assert not server.failed


def build(work):
    subprocess.run([ROOT / "native/mesh-rs256/build-native.sh"],
                   env={**os.environ, "CARGO_NET_OFFLINE": "true"}, check=True, timeout=180)
    compiler = os.environ.get("MESHC", "meshc")
    for project, binary in ((HERE / "driver", "redeliver"), (APP / "webhook/tests/driver", "inbox")):
        subprocess.run([compiler, "build", project, "--output", work / binary],
                       check=True, timeout=60)
    for args in (["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048",
                  "-out", work / "app.pem"],
                 ["pkey", "-in", work / "app.pem", "-pubout", "-out", work / "public.pem"]):
        subprocess.run([APP_GATE["OPENSSL"], *args], check=True, capture_output=True, timeout=10)
    darwin = platform.system() == "Darwin"
    shim = work / ("loopback.dylib" if darwin else "loopback.so")
    flags = ["-dynamiclib"] if darwin else ["-shared", "-fPIC"]
    libraries = [] if darwin else ["-ldl"]
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", *flags, "-o", shim,
                    HERE / "loopback_bind.c", *libraries], check=True, timeout=10)
    return {"DYLD_INSERT_LIBRARIES" if darwin else "LD_PRELOAD": str(shim)}


def migrate(db, direction):
    subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f",
                    f"{MIGRATION}.{direction}.sql"], check=True, timeout=10)


def run_page(db, work, origin, cursor="", error=None):
    env = {key: value for key, value in os.environ.items() if not key.lower().endswith("_proxy")}
    env.update(BIND_REDELIVERY_DSN=db.url("bind_worker", "bind_test"),
               BIND_REDELIVERY_ORIGIN=origin, BIND_REDELIVERY_CURSOR=cursor,
               BIND_REDELIVERY_KEY=str(work / "app.pem"))
    result = subprocess.run([work / "redeliver"], env=env, text=True,
                            capture_output=True, timeout=15)
    if error is not None:
        assert result.returncode == 1 and error in result.stderr, result
    else:
        assert result.returncode == 0, result
        return result.stdout.strip().splitlines()


def verify_dropped(db, work, api, inbox):
    body = INBOX["push"]()
    inbox.deliver("already-admitted", "ping", b"{}")
    db.query("""
        CREATE FUNCTION reject_dropped() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            IF NEW.delivery_id = 'dropped-push' THEN
                RAISE EXCEPTION 'synthetic drop';
            END IF;
            RETURN NEW;
        END;
        $$;
        CREATE TRIGGER drop_push BEFORE INSERT ON public.github_deliveries
            FOR EACH ROW EXECUTE FUNCTION reject_dropped();
    """)
    inbox.deliver("dropped-push", "push", body, expected=503)
    db.query("DROP TRIGGER drop_push ON public.github_deliveries; DROP FUNCTION reject_dropped()")
    assert INBOX["counts"](db) == "1|0|0"

    api.show([delivery(12, "dropped-push", 503), delivery(11, "dropped-push", 0),
              delivery(81, "previously-delivered", 503), delivery(80, "previously-delivered", 202),
              delivery(10, "already-admitted", 503), delivery(9, "successful", 200)])
    api.post_responses[12] = (202, {})
    api.events[12] = ("dropped-push", "push", body)
    assert run_page(db, work, api.origin) == ["dropped-push requested 1", "already-admitted admitted"]
    assert api.posts == [12] and api.pending == [12]
    assert INBOX["counts"](db) == "1|0|0"
    api.deliver_pending(inbox)
    assert INBOX["counts"](db) == "2|1|1"
    assert db.query("""
        SELECT worker, args->>'repository_id', args->>'ref', args->>'head_sha'
        FROM mesh_jobs.jobs WHERE namespace = 'bind-github'
    """) == f"repo.sync|901|refs/heads/main|{'a' * 40}"
    assert run_page(db, work, api.origin) == ["dropped-push admitted", "already-admitted admitted"]
    inbox.deliver("dropped-push", "push", body)
    assert api.posts == [12] and INBOX["counts"](db) == "2|1|1"
    print("PASS original push returned 503, then the same GUID admitted one repo.sync job")


def verify_no_response(db, work, api, inbox):
    assert db.query("""
        SELECT count(*) FROM mesh_jobs.claim(
            'bind-github', 'github', '[{"worker":"repo.sync","version":1}]', 60000)
    """, "bind_worker") == "1"
    before = len(api.posts)
    event = ("no-response-push", "push", INBOX["push"]())
    api.show([delivery(70, event[0], None)])
    api.post_responses[70] = (202, {})
    api.events[70] = event
    assert run_page(db, work, api.origin) == [f"{event[0]} requested 1"]
    assert api.posts[before:] == [70] and api.pending == [70]
    api.deliver_pending(inbox)
    assert INBOX["counts"](db) == "3|2|2"
    assert run_page(db, work, api.origin) == [f"{event[0]} admitted"]
    assert api.posts[before:] == [70]
    print("PASS a delivery with no HTTP status was discovered and admitted once through the signed inbox")


def verify_attempt_cap(db, work, api):
    def workers():
        barrier = Barrier(8)

        def attempt(_):
            barrier.wait(timeout=10)
            return run_page(db, work, api.origin)

        with ThreadPoolExecutor(max_workers=8) as executor:
            return list(executor.map(attempt, range(8)))

    def expire_hold():
        assert db.query("""
            SELECT next_attempt_at > statement_timestamp() FROM public.github_redeliveries
            WHERE delivery_id = 'racing'
        """) == "t"
        db.query("""
            UPDATE public.github_redeliveries SET next_attempt_at = statement_timestamp()
            WHERE delivery_id = 'racing'
        """)

    first_post = len(api.posts)
    api.show([delivery(23, "racing", None)])
    api.post_responses[23] = None
    results = workers()
    assert results.count(["racing unconfirmed 1 -"]) == 1, results
    assert results.count(["racing deferred"]) == 7, results
    assert api.posts[first_post:] == [23]

    expire_hold()
    api.post_responses[23] = (500, {})
    assert run_page(db, work, api.origin) == ["racing unconfirmed 2 500"]
    assert run_page(db, work, api.origin) == ["racing deferred"]
    expire_hold()
    api.post_responses[23] = (500, {})
    results = workers()
    assert results.count(["racing unconfirmed 3 500"]) == 1, results
    assert results.count(["racing exhausted"]) == 7, results
    expire_hold()

    api.show([delivery(25, "racing", 503)])
    assert run_page(db, work, api.origin) == ["racing exhausted"]
    assert api.posts[first_post:] == [23, 23, 23]
    assert db.query("SELECT attempts FROM public.github_redeliveries WHERE delivery_id = 'racing'") == "3"
    print("PASS eight concurrent workers reserved one first attempt and one final attempt")
    print("PASS disconnect, provider errors, new numeric ID and resumed workers kept the cap at three")


def verify_oversized_and_pause(db, work, api):
    endpoint = api.origin + "/app/hook/deliveries"
    start = len(api.posts)
    api.show([delivery(34, "oversized", 503), delivery(33, "oversized", 413),
              delivery(32, "no-repo", 413, "installation", None)],
             Link=f'<{endpoint}?cursor=next%3D&per_page=30>; rel="next"')
    assert run_page(db, work, api.origin) == [
        "oversized oversized push 901", "no-repo oversized installation -", "cursor next%3D"]
    api.show([delivery(31, "oversized", 503), delivery(30, "paused", 503),
              delivery(29, "untouched", 503)], cursor="next=")
    api.post_responses[30] = (429, {"Retry-After": "60", "X-RateLimit-Reset": "2000000000"})
    assert run_page(db, work, api.origin, "next%3D") == [
        "oversized oversized push 901", "paused unconfirmed 1 429",
        "cursor next%3D", "pause 429 60 2000000000"]
    assert api.posts[start:] == [30]
    assert db.query("SELECT count(*) FROM public.github_redeliveries WHERE delivery_id = 'untouched'") == "0"
    api.pages["next="] = (403, None, {"Retry-After": "30"})
    assert run_page(db, work, api.origin, "next%3D") == ["cursor next%3D", "pause 403 30 -"]
    print("PASS pagination preserved oversized decisions and rate limiting paused before later reservations")


def verify_transport_controls(db, work, api):
    origin = api.origin
    endpoint = origin + "/app/hook/deliveries"
    api.show([delivery(43, "unsafe-link", 503)],
             Link=f'<{origin}/other?cursor=unsafe>; rel="next"')
    run_page(db, work, origin, error="invalid GitHub deliveries next link")
    api.pages[""] = (302, None, {"Location": origin + "/other"})
    run_page(db, work, origin, error="GitHub deliveries HTTP 302")
    api.show([delivery(44, "redirect", 503)])
    api.post_responses[44] = (307, {"Location": endpoint + "/999/attempts"})
    assert run_page(db, work, origin) == ["redirect unconfirmed 1 307"]
    gets = len(api.gets)
    run_page(db, work, origin + "/other", error="invalid GitHub App redelivery configuration")
    run_page(db, work, origin, "unsafe&status=success", error="invalid GitHub deliveries cursor")
    assert len(api.gets) == gets and api.posts[-1] == 44
    assert db.query("SELECT count(*) FROM public.github_redeliveries WHERE delivery_id = 'unsafe-link'") == "0"
    assert api.verified_jwts == len(api.gets) + len(api.posts)
    print("PASS the provider verified RS256 App JWTs and only received fixed app API requests")


def verify_migration(db):
    existing = INBOX["counts"](db)
    db.query("UPDATE public.github_redeliveries SET attempts = 0", "bind_worker", error="42501")
    db.query("SELECT * FROM public.reserve_github_redelivery('blocked', NULL, NULL)",
             "bind_api", error="42501")
    migrate(db, "down")
    assert db.query("SELECT to_regclass('public.github_redeliveries') IS NULL") == "t"
    migrate(db, "up")
    assert db.query("SELECT count(*) FROM public.github_redeliveries") == "0"
    assert INBOX["counts"](db) == existing
    print("PASS only the worker reserve function can write as the worker, and migration replay preserves the inbox")


def main():
    with TemporaryDirectory(prefix="bind-github-redelivery-") as directory:
        work = Path(directory)
        loopback = build(work)
        with INBOX["POSTGRES"](work) as db, provider(work) as api, ExitStack() as stack:
            print(db.run("postgres", "--version").strip(), flush=True)
            INBOX["setup"](db, work / "inbox")
            migrate(db, "up")
            with patch.dict(os.environ, loopback):
                inbox, log = stack.enter_context(INBOX["server"](db, work / "inbox", [], "inbox"))
            assert "fixture bound IPv4 loopback" in log.read_text()
            verify_dropped(db, work, api, inbox)
            verify_no_response(db, work, api, inbox)
            verify_attempt_cap(db, work, api)
            verify_oversized_and_pause(db, work, api)
            verify_transport_controls(db, work, api)
            verify_migration(db)


if __name__ == "__main__":
    main()
