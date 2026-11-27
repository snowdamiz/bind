#!/usr/bin/env python3
"""Run the native email drain against disposable PostgreSQL and synthetic loopback mail."""

from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread


DRAIN = Path(__file__).resolve().parents[1]
ROOT = DRAIN.parents[3]
CHANNELS = runpy.run_path(str(DRAIN.parent / "channels/tests/verify.py"))
MIGRATION = ROOT / "db/migrations/postgres/20261127081000_alert_email_drain"
ORG = CHANNELS["ORG"]
WORKER = CHANNELS["WORKER"]
API = CHANNELS["API"]
RECIPIENT = CHANNELS["EMAIL"]
OWNER = CHANNELS["user"](1)
RULE = "alr_checkout"
TEST_ID = "30000000-0000-0000-0000-000000000001"
DELETION_ID = "40000000-0000-0000-0000-000000000001"
PRIVATE = {
    "body": "raw-body-canary",
    "sample_rows": ["sample-canary"],
    "recipient": "untrusted@example.test",
    "url": "https://untrusted.example.test/private",
    "token": "raw-token-canary",
}
ECHO = "provider-echo-canary"
BASE = (datetime.now(timezone.utc) - timedelta(hours=1)).replace(microsecond=0)


def quote(value):
    return "'" + value.replace("'", "''") + "'"


def as_sql(value):
    return quote(json.dumps(value)) + "::jsonb"


def sql_receipt(db, expression, role=WORKER):
    return json.loads(db.query(CHANNELS["scoped"](1,
        f"SET LOCAL bind.user_id = '{OWNER}'; SELECT {expression}"), role))


def enqueue(source, kind, sequence=1, channel="chn_drain", transport="email", payload=PRIVATE):
    return f"public.notification_outbox_enqueue(1, '{source}', '{channel}', '{transport}', " \
        f"'{kind}', {sequence}, {as_sql(payload)})"


def observe(db, kind, minute, value):
    occurred = BASE + timedelta(minutes=minute)
    observation = f"public.alert_observe_incident(1, '{RULE}', 1, 0, 'checkout', '{occurred}', " \
        f"'{kind}', {value}, {as_sql({'service': 'private-instance-label-canary'})})"
    if kind == "sample":
        assert sql_receipt(db, observation)["status"] == "no_event"
        return
    notice = f"public.notification_outbox_enqueue(1, (event->>'incident_id')::uuid, 'chn_drain', " \
        f"'email', '{kind}', (event->>'event_sequence')::bigint, {as_sql(PRIVATE)})"
    row = json.loads(db.query(CHANNELS["scoped"](1, f"""
        WITH observed AS MATERIALIZED (SELECT {observation} AS event)
        SELECT jsonb_build_object('event', event, 'outbox', {notice}) FROM observed
    """), WORKER))
    assert row["event"]["status"] == "applied" and row["outbox"]["status"] == "enqueued"
    return row["event"]["incident_id"], row["outbox"]["message_key"]


@contextmanager
def loopback_mail(before_reply=lambda _request: None):
    requests = []
    replies = []

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            requests.append((self.path, self.headers["X-Postmark-Server-Token"], request))
            status, code = replies.pop(0) if replies else (200, 0)
            before_reply(request)
            body = json.dumps({"ErrorCode": code, "Message": ECHO}).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            if status == 307:
                self.send_header("Location", "/redirect-target")
            self.end_headers()
            self.wfile.write(body)

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}/email", requests, replies
        finally:
            server.shutdown()
            thread.join(timeout=5)


def no_private_material(value):
    serialized = json.dumps(value)
    for marker in (*PRIVATE.values(), ECHO, "private-instance-label-canary", "synthetic-drain-token",
                   "127.0.0.1", "9999999", "Bcc:"):
        assert (marker[0] if isinstance(marker, list) else marker) not in serialized


def expect_finished(result, key, reason, state, attempt):
    assert set(result) == {"message_key", "reason", "receipt"}
    assert result["message_key"] == key and result["reason"] == reason
    assert result["receipt"]["status"] == state and result["receipt"]["attempt"] == attempt
    assert (result["receipt"]["next_attempt_at"] is not None) == (state == "queued")
    return result["receipt"]


def expect_mail(request, key, tag="alert"):
    path, token, message = request
    assert (path, token) == ("/email", "synthetic-drain-token")
    assert set(message) == {"From", "To", "Subject", "TextBody", "Tag", "Metadata", "TrackLinks", "TrackOpens"}
    assert message["From"] == "alerts@example.test" and message["To"] == RECIPIENT
    assert message["Tag"] == tag and message["Metadata"] == {"message_key": key}
    assert message["TrackLinks"] == "None" and message["TrackOpens"] is False
    assert "\r" not in message["Subject"] and "\n" not in message["Subject"]
    no_private_material(message)
    return message["Subject"], message["TextBody"]


def check_delivery(db, drain, requests, replies):
    incident, firing_key = observe(db, "firing", 0, 942)
    observe(db, "sample", 1, 9999999)
    _, repeat_key = observe(db, "renotify", 2, 929)
    _, recovery_key = observe(db, "resolved", 3, 618)
    db.query(f"""
        INSERT INTO public.alert_rule_versions (project_id, rule_id, version, spec, validation, actor_user_id)
        SELECT project_id, rule_id, 2, spec || '{{"name":"New rule head"}}', validation, actor_user_id
        FROM public.alert_rule_versions WHERE (project_id, rule_id, version) = (1, '{RULE}', 1);
        UPDATE public.alert_rules SET head_version = 2 WHERE (project_id, id) = (1, '{RULE}');
    """)

    replies.append((503, 0))
    before = datetime.now(timezone.utc)
    retry = expect_finished(drain(), firing_key, "provider_retryable", "queued", 1)
    assert before + timedelta(seconds=5) <= datetime.fromisoformat(retry["next_attempt_at"]) \
        <= datetime.now(timezone.utc) + timedelta(seconds=5)
    assert len(requests) == 1
    subject, body = expect_mail(requests[-1], firing_key)
    assert subject == "[critical] Alert firing: Checkout latency (Main)"
    assert "Current value: 942\nThreshold: > 800\nEvaluation window: 5m\n" in body
    assert f"https://app.example.test/local/main/alerts/incidents/{incident}" in body
    assert f"https://app.example.test/local/main/alerts/rules/{RULE}" in body

    expect_finished(drain(), repeat_key, "provider_accepted", "sent", 1)
    subject, body = expect_mail(requests[-1], repeat_key)
    assert "still firing" in subject and "Current value: 929\n" in body
    expect_finished(drain(), recovery_key, "provider_accepted", "sent", 1)
    subject, body = expect_mail(requests[-1], recovery_key)
    assert subject == "[resolved] Alert resolved: Checkout latency (Main)"
    resolved_at = (BASE + timedelta(minutes=3)).strftime("%Y-%m-%dT%H:%M:%SZ")
    assert f"Resolved at: {resolved_at}\n" in body and "Recovery value: 618\nRecovery threshold: 700\n" in body
    assert len(requests) == 3 and drain() == {"status": "empty"}

    db.query(f"UPDATE public.notification_outbox SET next_attempt_at = clock_timestamp() WHERE message_key = '{firing_key}'")
    expect_finished(drain(), firing_key, "provider_accepted", "sent", 2)
    assert len(requests) == 4 and requests[0] == requests[-1]
    assert drain() == {"status": "empty"}
    assert db.query(f"""SELECT string_agg(outcome, ',' ORDER BY (result->>'attempt')::integer)
        FROM public.notification_outbox_receipts WHERE message_key = '{firing_key}'""") == "retry,sent"
    print("PASS exact firing, repeat and recovery events, saved receipts, and stable retry identity", flush=True)


def check_test_and_failure(db, drain, requests, replies):
    test = sql_receipt(db, f"public.alert_fire_test_incident(1, 'alr_unsafe', 1, '{TEST_ID}', '{OWNER}')", API)
    assert test["status"] == "ok"
    incident = test["incident_id"]
    key = db.query(f"SELECT message_key FROM public.notification_outbox WHERE source_id = '{incident}'")
    assert sql_receipt(db, f"public.alert_fire_test_incident(1, 'alr_unsafe', 1, '{TEST_ID}', '{OWNER}')", API) == test
    previous = len(requests)
    expect_finished(drain(), key, "provider_accepted", "sent", 1)
    subject, body = expect_mail(requests[-1], key, "test")
    assert subject == "[test] Alert firing: alr_unsafe (Main)" and "This is a test notification.\n" in body
    assert "Current value:" not in body and "Threshold:" not in body
    assert len(requests) == previous + 1 and drain() == {"status": "empty"}

    def unsupported(**kwargs):
        result = sql_receipt(db, enqueue(incident, "test", **kwargs))
        assert result["status"] == "enqueued"
        return result["message_key"]

    forged = unsupported(channel="chn_other")
    expect_finished(drain(), forged, "source_unavailable", "dead", 1)
    slack = unsupported(channel="chn_pending", transport="slack")
    webhook = unsupported(channel="chn_hook", transport="webhook")
    assert drain() == {"status": "empty"}
    for key in (slack, webhook):
        assert db.query(f"SELECT status, attempts FROM public.notification_outbox WHERE message_key = '{key}'") \
            == "queued|0"
    assert len(requests) == previous + 1

    approved_payload = {**PRIVATE, "test": True, "incident_id": incident, "rule_id": "alr_unsafe", "rule_version": "1"}
    rejected = unsupported(channel="chn_other2", payload=approved_payload)
    replies.append((422, 406))
    expect_finished(drain(), rejected, "provider_rejected", "dead", 1)
    expect_mail(requests[-1], rejected, "test")
    redirected = unsupported(channel="chn_other3", payload=approved_payload)
    replies.append((307, 0))
    expect_finished(drain(), redirected, "provider_retryable", "queued", 1)
    expect_mail(requests[-1], redirected, "test")
    assert len(requests) == previous + 3
    print("PASS test receipt, safe subject fallback, untouched non-email work, rejection, and no redirect", flush=True)


def check_authority(db, drain, requests):
    previous = len(requests)
    key = db.query("""SELECT message_key FROM public.notification_outbox AS msg
        JOIN public.notification_outbox_channels AS channel USING (project_id, channel_id)
        WHERE msg.status = 'queued' AND channel.transport = 'email'""")
    db.query(f"UPDATE public.notification_outbox SET next_attempt_at = clock_timestamp() WHERE message_key = '{key}'")
    assert drain(org=CHANNELS["FOREIGN"]) == {"status": "scope_denied"}
    claim = sql_receipt(db, "public.notification_outbox_claim_email(1)")
    assert claim["message_key"] == key
    args = f"(1, '{key}', '{claim['lease_token']}')"
    prepare = f"public.notification_alert_email_prepare{args}"
    authorize = f"public.notification_alert_email_authorize{args}"
    for role in (API, "bind_gateway", "bind_worker_sandbox"):
        db.query("SELECT " + prepare, role, error="42501")
        db.query("SELECT " + authorize, role, error="42501")
    assert sql_receipt(db, prepare.replace(claim["lease_token"], DELETION_ID)) == {"status": "stale_lease"}
    prepared = sql_receipt(db, prepare)
    assert prepared["status"] == "prepared" and prepared["recipient"] == RECIPIENT
    no_private_material(prepared)
    db.query(f"UPDATE public.identities SET email_verified = false WHERE email = '{RECIPIENT}'")
    assert sql_receipt(db, authorize) == {"status": "recipient_unavailable"}
    assert sql_receipt(db, authorize) == {"status": "already_authorized"}
    db.query(f"""UPDATE public.notification_outbox SET status = 'queued', lease_token = NULL, lease_expires_at = NULL,
        authorized_at = NULL, next_attempt_at = clock_timestamp() WHERE message_key = '{key}'""")
    expect_finished(drain(), key, "recipient_unavailable", "dead", 3)

    db.query(f"UPDATE public.identities SET email_verified = true WHERE email = '{RECIPIENT}'")
    test = db.query("SELECT id FROM public.alert_test_incidents")
    payload = {"test": True, "incident_id": test, "rule_id": "alr_unsafe", "rule_version": "1"}
    deleted = sql_receipt(db, enqueue(test, "test", channel="chn_other4", payload=payload))["message_key"]
    claim = sql_receipt(db, "public.notification_outbox_claim_email(1)")
    assert claim["message_key"] == deleted
    args = f"(1, '{deleted}', '{claim['lease_token']}')"
    assert sql_receipt(db, f"public.notification_alert_email_prepare{args}")["status"] == "prepared"
    sql_receipt(db, f"public.deletion_append_request(1, '{DELETION_ID}', '{{\"kind\":\"project\"}}')")
    assert sql_receipt(db, f"public.notification_alert_email_authorize{args}") == {"status": "project_authority_changed"}
    assert drain() == {"status": "project_authority_changed"} and len(requests) == previous
    print("PASS tenant and role scope, stale leases, recipient revocation and deletion at late authorization", flush=True)


def provision(db):
    CHANNELS["provision"](db)
    subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f", MIGRATION.with_suffix(".down.sql"),
                    "-f", MIGRATION.with_suffix(".up.sql")], check=True, timeout=20)
    for channel in ("chn_drain", "chn_other", "chn_other2", "chn_other3", "chn_other4"):
        setup = sql_receipt(db, f"public.notification_channel_create(1, '{channel}', 'email', '{RECIPIENT}')", API)
        assert setup["channel_status"] == "active"
    spec = {"spec_version": 1, "name": "Checkout latency", "type": "threshold", "enabled": True,
            "severity": "critical", "incident_per": "rule", "renotify": "1m", "window": "5m",
            "condition": {"op": "gt", "value": 800, "resolve_value": 700}, "channels": ["chn_drain"]}
    for rule, name in ((RULE, spec["name"]), ("alr_unsafe", "Unsafe\r\nBcc: untrusted@example.test")):
        db.query(f"""
            INSERT INTO public.alert_rules VALUES (1, '{rule}', 1);
            INSERT INTO public.alert_rule_versions (project_id, rule_id, version, spec, validation, actor_user_id)
            VALUES (1, '{rule}', 1, {as_sql(dict(spec, id=rule, name=name))}, '{{"execution":"measured"}}', '{OWNER}');
        """)


def main():
    with TemporaryDirectory(prefix="bind-alert-email-drain-") as directory:
        work = Path(directory)
        for package in (DRAIN, DRAIN.parent / "outbox", ROOT / "lib/magiclink", ROOT / "lib/session"):
            shutil.copytree(package, work / package.relative_to(ROOT),
                            ignore=shutil.ignore_patterns(".mesh", "build", "__pycache__"))
        binary = work / "fixture"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", work / DRAIN.relative_to(ROOT) / "tests/mesh",
                        "-o", binary], check=True, timeout=120)
        with CHANNELS["Postgres"](work) as db, loopback_mail() as (endpoint, requests, replies):
            print("PostgreSQL", db.query("SHOW server_version", database="postgres"), flush=True)
            provision(db)

            def drain(org=ORG):
                env = {key: value for key, value in os.environ.items() if not key.lower().endswith("_proxy")}
                env.update(DRAIN_TEST_ENDPOINT=endpoint, DRAIN_TEST_DATABASE=db.url(WORKER, "bind_test"),
                           DRAIN_TEST_ORG=org, DRAIN_TEST_APP_ORIGIN="https://app.example.test")
                process = subprocess.run([binary], env=env, capture_output=True, text=True, check=True, timeout=12)
                receipt = json.loads(process.stdout)
                assert process.stderr == ""
                no_private_material(receipt)
                assert RECIPIENT not in process.stdout
                return receipt

            check_delivery(db, drain, requests, replies)
            check_test_and_failure(db, drain, requests, replies)
            check_authority(db, drain, requests)


if __name__ == "__main__":
    main()
