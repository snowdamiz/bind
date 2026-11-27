#!/usr/bin/env python3
"""Exercise the signed webhook on the normal API router."""

from contextlib import contextmanager
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory

from verify_auth import ORIGIN, TEMPLATE, open_port, wait_for_fixture

ROOT = Path(__file__).resolve().parents[3]
WEBHOOK = runpy.run_path(str(ROOT / "lib/github_app/webhook/tests/verify.py"))


def build(work):
    compiler = os.environ.get("MESHC", "meshc")
    api, jobs_driver = work / "api", work / "jobs-driver"
    for package, binary in ((ROOT / "services/api", api), (WEBHOOK["HERE"] / "driver", jobs_driver)):
        subprocess.run([compiler, "build", package, "--output", binary], check=True, timeout=120)
    return api, jobs_driver


def provision_tracking_fixture(db):
    db.query("""
        CREATE FUNCTION public.github_webhook_tracks_branch(bigint, bigint, text)
        RETURNS boolean LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
            SELECT coalesce($1 = 71 AND $2 = 901 AND $3 IN ('refs/heads/main', 'refs/heads/release/1'), false)
        $$;
        REVOKE ALL ON FUNCTION public.github_webhook_tracks_branch(bigint,bigint,text) FROM PUBLIC;
        GRANT EXECUTE ON FUNCTION public.github_webhook_tracks_branch(bigint,bigint,text) TO bind_api;
    """, "bind_migrator")


def environment(db, credentials):
    return {
        **{key: value for key, value in os.environ.items() if not key.startswith("BIND_")},
        "BIND_AUTH_DATABASE_URL": db.url("bind_api", "bind_test"),
        "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE),
        "BIND_AUTH_EMAIL_SENDER": "login@bind.example",
        "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example",
        "BIND_AUTH_POSTMARK_ENDPOINT": "http://127.0.0.1:1/email",
        "BIND_APP_ORIGIN": ORIGIN,
        "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576",
        "BIND_GITHUB_WEBHOOK": "1",
        "CREDENTIALS_DIRECTORY": str(credentials),
    }


@contextmanager
def listener(api, env, log, timings):
    port = open_port()
    with log.open("w") as output, subprocess.Popen(
        [api], env={**env, "HTTP_PORT": str(port)}, stdout=output, stderr=output,
    ) as process:
        try:
            wait_for_fixture(process, port)
            yield WEBHOOK["GitHubStub"](port, timings)
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)


def rejects_startup(api, env, expected):
    result = subprocess.run([api], env={**env, "HTTP_PORT": str(open_port())},
                            capture_output=True, text=True, timeout=8)
    assert result.returncode == 1 and expected in result.stderr, result


def verify(api, db, work):
    credentials = work / "credentials"
    credentials.mkdir(mode=0o700)
    (credentials / "email_api_key").write_text("disposable-postmark-key")
    key_file = credentials / "github_webhook_secret"
    env = environment(db, credentials)
    body = WEBHOOK["push"]()
    timings = []

    with listener(api, {**env, "BIND_GITHUB_WEBHOOK": "0"}, work / "disabled.log", timings) as github:
        github.deliver("disabled", "push", body, 404)
    rejects_startup(api, env, "GitHub webhook credential unavailable")
    key_file.write_bytes(WEBHOOK["SECRET"])
    rejects_startup(api, env, "GitHub webhook database setup is unavailable")
    provision_tracking_fixture(db)

    with listener(api, env, work / "webhook.log", timings) as github:
        WEBHOOK["verify_signature_and_duplicates"](db, github)
        WEBHOOK["verify_routing"](db, github)
        WEBHOOK["verify_rollback"](db, github)
        original = WEBHOOK["counts"](db)
        db.query("""
            ALTER FUNCTION public.github_webhook_tracks_branch(bigint,bigint,text)
            RENAME TO fixture_unavailable_tracking
        """, "bind_migrator")
        github.deliver("tracking-failed", "push", body, 503)
        github.deliver("tracking-failed", "push", body, 401, key=WEBHOOK["WRONG_KEY"])
        assert WEBHOOK["counts"](db) == original
        db.query("""
            ALTER FUNCTION public.fixture_unavailable_tracking(bigint,bigint,text)
            RENAME TO github_webhook_tracks_branch
        """, "bind_migrator")
        github.deliver("tracking-failed", "push", body)
        current = WEBHOOK["counts"](db)
        assert int(current.split("|")[0]) == int(original.split("|")[0]) + 1
        key_file.unlink()
        github.deliver("key-missing", "push", body, 503)
        assert WEBHOOK["counts"](db) == current

    rejected = (work / "webhook.log").read_text().splitlines()
    assert rejected.count("api github webhook: invalid_signature") == 7
    key_file.write_bytes(WEBHOOK["SECRET"] + b"\n")
    with listener(api, env, work / "restarted.log", timings) as github:
        github.deliver("first-push", "push", body, key=WEBHOOK["SECRET"] + b"\n")
        assert WEBHOOK["counts"](db) == current
    print("PASS assembled webhook startup, exact key bytes and verifier order, scope failure, jobs and replay")
    print(f"PASS {len(timings)} HTTP calls below {WEBHOOK['DEADLINE']} seconds with no external provider")


def main():
    with TemporaryDirectory(prefix="bind-api-github-webhook-") as scratch:
        work = Path(scratch)
        api, jobs_driver = build(work)
        with WEBHOOK["POSTGRES"](work) as db:
            WEBHOOK["setup"](db, jobs_driver)
            print(db.run("postgres", "--version").strip(), flush=True)
            verify(api, db, work)


if __name__ == "__main__":
    main()
