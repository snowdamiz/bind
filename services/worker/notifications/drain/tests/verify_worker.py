#!/usr/bin/env python3
"""Run the trusted worker's email Jobs against PostgreSQL and loopback Postmark."""

from collections import Counter
from contextlib import contextmanager
import json
import os
from pathlib import Path
from queue import Queue
import shutil
import signal
import socket
import subprocess
from tempfile import TemporaryDirectory
from threading import Event
from time import monotonic, sleep
from urllib.request import urlopen
from uuid import UUID

from verify import API, CHANNELS, DRAIN, ORG, ROOT, WORKER, enqueue, expect_mail, loopback_mail, provision, sql_receipt


MIGRATION = ROOT / "db/migrations/postgres/20261127083323_notification_email_activation"
NAMESPACE = "namespace = 'bind-notify'"


def wait_for(read, ready=bool, seconds=15):
    deadline = monotonic() + seconds
    while True:
        value = read()
        if ready(value):
            return value
        if monotonic() >= deadline:
            raise AssertionError(value)
        sleep(0.05)


@contextmanager
def running_worker(binary, env):
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    with subprocess.Popen([binary], env={**env, "HTTP_PORT": str(port)},
                          stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
                          start_new_session=True) as worker:
        try:
            def ready():
                if worker.poll() is not None:
                    raise AssertionError(worker.stderr.read())
                try:
                    with urlopen(f"http://127.0.0.1:{port}/healthz", timeout=0.5) as response:
                        return json.load(response) == {"status": "ok", "name": "worker"}
                except OSError:
                    return False

            wait_for(ready)
            yield worker
        finally:
            if worker.poll() is None:
                worker.terminate()
                try:
                    _, stderr = worker.communicate(timeout=8)
                    assert worker.returncode == 0 and "worker: notification" not in stderr, (worker.returncode, stderr)
                except subprocess.TimeoutExpired:
                    os.killpg(worker.pid, signal.SIGKILL)
                    worker.communicate(timeout=5)
                    raise


def create_test(db, number):
    test = sql_receipt(db, f"public.alert_fire_test_incident(1, 'alr_unsafe', 1, "
                           f"'{UUID(int=number)}', '{CHANNELS['user'](1)}')", API)
    assert test["status"] == "ok"
    return db.query(f"SELECT message_key FROM public.notification_outbox WHERE source_id = '{test['incident_id']}'")


def outbox_state(db, key):
    return db.query(f"SELECT status, attempts FROM public.notification_outbox WHERE message_key = '{key}'")


def other_transports(db):
    return db.query("""
        SELECT jsonb_agg(jsonb_build_array(to_jsonb(msg), to_jsonb(channel),
            (SELECT jsonb_agg(to_jsonb(receipt)) FROM public.notification_outbox_receipts AS receipt
             WHERE (receipt.project_id, receipt.message_key) = (msg.project_id, msg.message_key)))
            ORDER BY msg.message_key)
        FROM public.notification_outbox AS msg
        JOIN public.notification_outbox_channels AS channel USING (project_id, channel_id)
        WHERE channel.transport IN ('slack', 'webhook')
    """)


def check_runtime(db, binary, env, jobs, requests, replies, arrivals, release, hold_mail, placements):
    def queue(sql):
        return db.query(sql, WORKER, database="notify_jobs")

    with running_worker(binary, {**env, "BIND_WORKER_ROLE": "sandbox", "CREDENTIALS_DIRECTORY": ""}):
        assert queue("SELECT count(*) FROM mesh_jobs.cron_schedules") == "0"
        assert not requests

    for transport in ("slack", "webhook"):
        for number in (101, 102):
            result = sql_receipt(db, enqueue(UUID(int=number), "test",
                                             channel=f"chn_{transport}", transport=transport))
            assert result["status"] == "enqueued"
            if number == 102:
                db.query(f"""UPDATE public.notification_outbox SET status = 'leased', attempts = 8,
                    lease_token = gen_random_uuid(), lease_expires_at = clock_timestamp() - interval '1 hour',
                    authorized_at = clock_timestamp() - interval '2 hours'
                    WHERE message_key = '{result["message_key"]}'""")
    db.query("UPDATE public.notification_outbox SET next_attempt_at = clock_timestamp() - interval '2 hours'")
    untouched = other_transports(db)

    with running_worker(binary, env) as worker:
        schedule = queue(f"""
            SELECT name, expression, timezone, misfire, job->>'max_attempts', job->'args'->>'org_id'
            FROM mesh_jobs.cron_schedules WHERE {NAMESPACE}
        """)
        assert schedule == f"notify.drain.1|* * * * *|Etc/UTC|coalesce|4|{ORG}"
        wait_for(lambda: queue(f"""SELECT EXISTS (SELECT FROM mesh_jobs.jobs WHERE {NAMESPACE}
            AND state = 'completed' AND scheduled_at_ms % 60000 = 0)"""),
            lambda completed: completed == "t")
        assert not requests and other_transports(db) == untouched
        # Keep later checks on the committed-outbox wake path.
        queue(f"UPDATE mesh_jobs.cron_schedules SET cursor_minute = mesh_jobs.now_ms() / 60000 + 10 WHERE {NAMESPACE}")

        foreign = jobs("enqueue", CHANNELS["FOREIGN"])["id"]
        wait_for(lambda: queue(f"SELECT state FROM mesh_jobs.jobs WHERE id = '{foreign}'"),
                 lambda state: state == "discarded")
        assert not requests

        # Let the first job claim and authorize its row before adding a second job.
        hold_mail.set()
        replies.append((503, 0))
        try:
            first = create_test(db, 1)
            assert arrivals.get(timeout=12) == first
            second = create_test(db, 2)
            jobs("enqueue", ORG)
            assert arrivals.get(timeout=4) == second
            for key in (first, second):
                assert outbox_state(db, key) == "leased|1"
            children = subprocess.check_output(["pgrep", "-P", str(worker.pid)], text=True).split()
            commands = subprocess.check_output(["ps", "-ww", "-p", ",".join(children), "-o", "command="], text=True)
            assert commands.count("--mesh-internal-job-attempt-v1") >= 2, commands
        finally:
            hold_mail.clear()
            release.set()
        wait_for(lambda: outbox_state(db, first), lambda state: state == "sent|2")
        assert outbox_state(db, second) == "sent|1"
        receipts = db.query(f"""SELECT string_agg(outcome, ',' ORDER BY (result->>'attempt')::integer)
            FROM public.notification_outbox_receipts WHERE message_key = '{first}'""")
        assert receipts == "retry,sent"
        assert Counter(request[2]["Metadata"]["message_key"] for request in requests) == {first: 2, second: 1}
        for request in requests:
            expect_mail(request, request[2]["Metadata"]["message_key"], "test")
        assert other_transports(db) == untouched
        print("PASS minute cron, committed email wakes, two concurrent fresh processes, and stable retry identity",
              flush=True)

    remaining = [create_test(db, number) for number in range(3, 14)]
    abandoned = sql_receipt(db, "public.notification_outbox_claim_email(1)")
    recovered = abandoned["message_key"]
    assert recovered in remaining
    assert sql_receipt(db, f"public.notification_alert_email_authorize(1, '{recovered}', "
                           f"'{abandoned['lease_token']}')")["status"] == "authorized"
    db.query(f"""UPDATE public.notification_outbox SET lease_expires_at = clock_timestamp() - interval '1 minute',
        next_attempt_at = clock_timestamp() WHERE message_key = '{recovered}'""")
    exhausted = create_test(db, 14)
    db.query(f"""UPDATE public.notification_outbox SET status = 'leased', attempts = 8,
        lease_token = gen_random_uuid(), lease_expires_at = clock_timestamp() - interval '1 minute',
        next_attempt_at = clock_timestamp() WHERE message_key = '{exhausted}'""")
    completed = queue(f"SELECT count(*) FROM mesh_jobs.jobs WHERE {NAMESPACE} AND state = 'completed'")
    with running_worker(binary, env):
        wait_for(lambda: db.query("SELECT count(*) FROM public.notification_outbox WHERE status = 'sent'"),
                 lambda count: count == str(len(remaining) + 2), seconds=18)
        wait_for(lambda: int(queue(f"SELECT count(*) FROM mesh_jobs.jobs WHERE {NAMESPACE} AND state = 'completed'")),
                 lambda count: count >= int(completed) + 2)
        assert outbox_state(db, recovered) == "sent|2"
        assert sql_receipt(db, f"public.notification_outbox_finish(1, '{recovered}', '{abandoned['lease_token']}', "
                               "'sent', NULL)") == {"status": "stale_lease"}
        assert Counter(request[2]["Metadata"]["message_key"] for request in requests) == {
            first: 2, second: 1, **dict.fromkeys(remaining, 1)
        }
        assert outbox_state(db, exhausted) == "dead|8"
        assert other_transports(db) == untouched
        print("PASS continuation, abandoned and exhausted email recovery, and intact Slack and webhook rows",
              flush=True)

    placements.write_text("[]")
    with running_worker(binary, env):
        assert queue(f"SELECT count(*) FROM mesh_jobs.cron_schedules WHERE {NAMESPACE}") == "0"
        old_assignment = jobs("enqueue", ORG)["id"]
        wait_for(lambda: queue(f"SELECT state FROM mesh_jobs.jobs WHERE id = '{old_assignment}'"),
                 lambda state: state == "discarded")
        assert len(requests) == len(remaining) + 3


def main():
    with TemporaryDirectory(prefix="bind-notify-worker-") as directory:
        work = Path(directory)
        for tree in (ROOT / "services/worker", ROOT / "lib"):
            shutil.copytree(tree, work / tree.relative_to(ROOT),
                            ignore=shutil.ignore_patterns(".mesh", "build", "__pycache__"))
        rs256 = Path(os.environ.get("BIND_RS256_PACKAGE", ROOT / "native/mesh-rs256")).resolve()
        (work / "native").mkdir()
        (work / "native/mesh-rs256").symlink_to(rs256, target_is_directory=True)
        binary, fixture = work / "worker", work / "fixture"
        for package, executable in ((work / "services/worker", binary),
                                    (work / DRAIN.relative_to(ROOT) / "tests/mesh", fixture)):
            subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", executable],
                           check=True, timeout=120)

        hold_mail, arrivals, release = Event(), Queue(), Event()

        def hold(request):
            if hold_mail.is_set():
                arrivals.put(request["Metadata"]["message_key"])
                release.wait(5)

        with CHANNELS["Postgres"](work) as db, loopback_mail(hold) as (endpoint, requests, replies):
            print("PostgreSQL", db.query("SHOW server_version", database="postgres"), flush=True)
            provision(db)
            for direction in ("down", "up"):
                subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f",
                                MIGRATION.with_suffix(f".{direction}.sql")], check=True, timeout=20)
                grant = db.query("SELECT has_function_privilege('bind_worker', "
                                 "to_regprocedure('public.notification_outbox_claim_email(bigint)'), 'EXECUTE')")
                assert grant == ("t" if direction == "up" else "")
            for role in (API, "bind_worker_sandbox", "bind_gateway"):
                for function in ("notification_outbox_claim_email", "notification_outbox_email_due"):
                    db.query(f"SELECT public.{function}(1)", role, error="42501")
            db.query("SELECT public.notification_outbox_claim_transport(1, 'email')", WORKER, error="42501")

            db.query(f"CREATE DATABASE notify_jobs OWNER {WORKER}", database="postgres")
            queue_url = db.url(WORKER, "notify_jobs")
            env = {key: value for key, value in os.environ.items() if not key.lower().endswith("_proxy")}

            def jobs(command, org=ORG):
                output = subprocess.check_output([fixture], env={**env, "DRAIN_TEST_JOBS": command,
                    "DRAIN_TEST_ORG": org, "DRAIN_TEST_QUEUE_DATABASE": queue_url}, text=True, timeout=10)
                result = json.loads(output)
                assert result != {"status": "fixture_error"}
                return result

            jobs("migrate")
            credentials = work / "credentials"
            credentials.mkdir(mode=0o700)
            for name, value in {"notify_queue_database_url": queue_url, "notify_database_url": db.url(WORKER, "bind_test"),
                                "email_api_key": "synthetic-drain-token"}.items():
                (credentials / name).write_text(value + "\n")
            placements = work / "projects.json"
            placements.write_text(json.dumps([{"project_id": 1, "org_id": ORG}]))
            env.update(BIND_WORKER_ROLE="trusted", BIND_NOTIFY_PROJECTS_FILE=str(placements),
                       CREDENTIALS_DIRECTORY=str(credentials), BIND_APP_ORIGIN="https://app.example.test",
                       BIND_NOTIFY_POSTMARK_ENDPOINT=endpoint, BIND_NOTIFY_EMAIL_SENDER="alerts@example.test",
                       BIND_NOTIFY_DRAIN_MAX_ATTEMPTS="4", BIND_FIELD_STATS_PROJECTS_FILE="",
                       BIND_APP_PROFILE_DATABASE_URL_FILE="", BIND_GITHUB_REDELIVERY_ENABLED="")
            check_runtime(db, binary, env, jobs, requests, replies, arrivals, release, hold_mail, placements)


if __name__ == "__main__":
    main()
