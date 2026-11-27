#!/usr/bin/env python3
"""Run the worker outbox against PostgreSQL and the native Mesh adapter."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from hashlib import sha256
import json
import os
from pathlib import Path
from select import select
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from time import monotonic, sleep

OUTBOX = Path(__file__).resolve().parents[1]
ROOT = OUTBOX.parents[3]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT))
from lib.magiclink.tests.verify_http import database

ORG = "10000000-0000-0000-0000-000000000001"
OTHER_ORG = "10000000-0000-0000-0000-000000000002"
ACTOR = "20000000-0000-0000-0000-000000000001"
TEST_SOURCE = "30000000-0000-0000-0000-000000000001"
DELETION = "40000000-0000-0000-0000-000000000001"
BASE = datetime.now(timezone.utc) - timedelta(hours=1)


def quote(value):
    return "'" + value.replace("'", "''") + "'"


def psql(url):
    bindir = Path(os.environ.get("PG_BINDIR") or subprocess.check_output(
        ["pg_config", "--bindir"], text=True
    ).strip())
    return [bindir / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", url]


def provision(admin_url, boot_sql):
    boot_sql("-c", """
      CREATE ROLE bind_migrator LOGIN NOBYPASSRLS;
      CREATE ROLE bind_api LOGIN NOBYPASSRLS;
      CREATE ROLE bind_worker LOGIN NOBYPASSRLS;
      CREATE ROLE bind_gateway LOGIN NOBYPASSRLS;
      CREATE ROLE bind_loader LOGIN NOBYPASSRLS;
    """)
    boot_sql("-c", "CREATE DATABASE outbox OWNER bind_migrator")
    url = admin_url.replace("/postgres?", "/outbox?")
    migrations = ROOT / "db/migrations/postgres"

    def sql(*args, role="postgres"):
        return subprocess.check_output(
            [*psql(url.replace("//postgres@", f"//{role}@")), *args], text=True, timeout=10
        ).strip()

    names = (
        "accounts", "projects_and_ingest", "audit_log", "loader_metadata", "load_plan",
        "load_write_authority", "load_finish", "install_progress", "load_policy", "load_install_sample",
        "registry", "registry_parser_spec_source", "event_visibility", "deletion_journal",
        "project_deletion_requests", "dashboard_revisions", "dashboard_save_authority",
        "alert_rules", "alert_incidents", "notification_outbox",
    )
    files = [next(migrations.glob(f"*_{name}.up.sql")) for name in names]
    rollback = files[-1].with_name(files[-1].name.replace(".up.", ".down."))
    activation = next(migrations.glob("*_notification_email_activation.up.sql"))
    sql("-1", *(arg for file in (*files, rollback, files[-1], activation) for arg in ("-f", file)),
        role="bind_migrator")

    sql("-c", f"""
      INSERT INTO public.organizations (id, slug, name)
      VALUES ('{ORG}', 'local', 'Local'), ('{OTHER_ORG}', 'foreign', 'Foreign');
      INSERT INTO public.projects (org_id, slug, name)
      VALUES ('{ORG}', 'primary', 'Primary'), ('{OTHER_ORG}', 'foreign', 'Foreign'),
             ('{ORG}', 'sibling', 'Sibling');
      INSERT INTO public.alert_rules (project_id, id, head_version)
      VALUES (1, 'alr_normal', 1), (1, 'alr_silence', 1), (1, 'alr_maintained', 1), (2, 'alr_normal', 1);
      INSERT INTO public.alert_rule_versions (project_id, rule_id, version, spec, validation, actor_user_id)
      SELECT project_id, id, 1, jsonb_build_object('id', id, 'spec_version', 1, 'type', 'drift', 'enabled', true,
        'severity', 'warning', 'incident_per', 'rule', 'renotify', '1m'),
        '{{"execution":"not_applicable"}}', '{ACTOR}' FROM public.alert_rules;
      INSERT INTO public.alert_suppression_windows
        (project_id, kind, matcher, reason, starts_at, ends_at, created_by)
      VALUES (1, 'silence', '{{"rule_ids":["alr_silence"]}}', 'fixture',
              now() - interval '1 hour', now() + interval '1 hour', '{ACTOR}');
      INSERT INTO public.alert_suppression_windows
        (project_id, kind, matcher, weekday, start_time, duration_minutes, time_zone, created_by)
      VALUES (1, 'maintenance', '{{"rule_ids":["alr_maintained"]}}', 1, '00:00', 10080, 'UTC', '{ACTOR}');
    """)
    assert sql("-c", """
      SELECT NOT has_table_privilege('bind_worker', 'public.notification_outbox', 'SELECT,UPDATE')
        AND NOT has_table_privilege('bind_worker', 'public.notification_outbox_channels', 'SELECT,UPDATE')
        AND NOT has_table_privilege('bind_worker', 'public.notification_outbox_receipts', 'SELECT,INSERT')
        AND NOT has_function_privilege('bind_api', 'public.notification_outbox_claim(bigint)', 'EXECUTE')
        AND NOT has_function_privilege('bind_gateway',
                                      'public.notification_outbox_read(bigint,text)', 'EXECUTE')
        AND NOT (SELECT rolsuper OR rolbypassrls FROM pg_roles WHERE rolname = 'bind_migrator')
    """) == "t"
    return url, sql


def fixture_env(url, command, project=1, org=ORG, **params):
    return {
        **{k: v for k, v in os.environ.items() if not k.startswith("OUTBOX_")},
        "OUTBOX_DATABASE": url.replace("//postgres@", "//bind_worker@"),
        "OUTBOX_COMMAND": command,
        "OUTBOX_PROJECT": str(project),
        "OUTBOX_ORG": org,
        **{f"OUTBOX_{name.upper()}": str(value) for name, value in params.items()},
    }


def expect(result, status):
    assert result["status"] == status, (status, result)
    return result


def lease(claim):
    return {"key": claim["message_key"], "token": claim["lease_token"]}


def observe(run, *, minute=0, kind="firing", instance="first", rule="alr_normal", **params):
    return run("observe", rule=rule, instance=instance, horizon=(BASE + timedelta(minutes=minute)).isoformat(),
               kind=kind, channel="chn_alert", transport="email", **params)


def enqueue(run, channel, *, sequence=1, transport="email", **params):
    row = run("enqueue", channel=channel, source=TEST_SOURCE, sequence=sequence, transport=transport,
              payload='{"test":true}', **params)
    return expect(row, "enqueued")["message_key"]


def check_observation(run, sql):
    rolled_back = observe(run, rollback="yes")
    assert rolled_back == {"fixture_error": "fixture rollback"}, rolled_back
    assert sql("-c", "SELECT (SELECT count(*) FROM public.incidents), "
                      "(SELECT count(*) FROM public.notification_outbox)") == "0|0"
    first = observe(run, payload='{"summary":"first"}')
    event = expect(first["observation"], "applied")
    source = event["incident_id"]
    first_key = expect(first["enqueue"], "enqueued")["message_key"]
    assert sha256(json.dumps([1, source, "chn_alert", "firing", 1]).encode()).hexdigest() == first_key
    assert expect(observe(run)["observation"], "duplicate")["disposition"] == "none"
    args = {"source": source, "sequence": 1, "channel": "chn_alert", "kind": "firing"}
    assert run("enqueue", **args, transport="email", payload='{"summary":"replacement"}') == {
        "message_key": first_key, "status": "duplicate",
    }
    expect(run("enqueue", **args, transport="slack"), "channel_transport_conflict")
    for rule, disposition, instance in [
        ("alr_normal", "grouped", "second"),
        ("alr_silence", "silenced", "first"),
        ("alr_maintained", "silenced", "first"),
    ]:
        result = observe(run, rule=rule, minute=1, instance=instance)
        assert expect(result["observation"], "applied")["disposition"] == disposition
        expect(result["enqueue"], "ineligible_event")

    foreign = observe(run, project=2, org=OTHER_ORG)
    expect(foreign["enqueue"], "enqueued")
    expect(run("enqueue", **(args | {"source": foreign["observation"]["incident_id"]}), transport="email"),
           "ineligible_event")
    repeat = observe(run, minute=2, kind="renotify")
    expect(repeat["enqueue"], "enqueued")
    expect(observe(run, minute=3, kind="resolved")["enqueue"], "ineligible_event")
    expect(observe(run, minute=4, kind="resolved", instance="second")["enqueue"], "enqueued")
    assert sql("-c", "SELECT count(*) FROM public.notification_outbox") == "4"
    claimed = expect(run("claim"), "claimed")
    assert claimed["message_key"] == first_key and "payload" not in claimed
    sent = expect(run("authorize", **lease(claimed)), "authorized")
    assert sent["payload"] == {"summary": "first"} and sent["source_id"] == source and sent["sequence"] == "1"
    enqueue(run, "chn_digest", kind="digest")
    print("PASS atomic incident enqueue, rollback, stable hash, evaluator and enqueue replay, and suppression")


def read_line(process):
    assert select([process.stdout], [], [], 5)[0], "fixture did not report readiness"
    return process.stdout.readline().strip()


@contextmanager
def hold_sql(url, commands):
    with subprocess.Popen(psql(url), stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as process:
        try:
            process.stdin.write(f"BEGIN;\n{commands}\n\\echo ready\n")
            process.stdin.flush()
            assert read_line(process) == "ready"
            yield process.stdin
        finally:
            process.stdin.write("\\q\n")
            process.stdin.flush()
            assert process.wait(timeout=6) == 0


def check_claims(run, sql, url):
    locked = enqueue(run, "chn_locked")
    ready = enqueue(run, "chn_ready")
    foreign = enqueue(run, "chn_locked", project=2, org=OTHER_ORG)
    same_org = enqueue(run, "chn_locked", project=3)
    assert len({locked, foreign, same_org}) == 3
    expect(run("claim", project=2), "scope_denied")
    expect(run("read", key=foreign), "not_found")
    expect(run("read", key=same_org), "not_found")

    with hold_sql(url, f"""DO $$
      BEGIN PERFORM FROM public.notification_outbox WHERE message_key = '{locked}' FOR NO KEY UPDATE; END $$;
    """):
        claim = expect(run("claim"), "claimed")
        assert claim["message_key"] == ready
        assert expect(run("claim", project=2, org=OTHER_ORG), "claimed")["message_key"] == foreign

    with ThreadPoolExecutor(max_workers=8) as pool:
        receipts = list(pool.map(lambda _: run("claim"), range(8)))
    elected = [row for row in receipts if row["status"] == "claimed"]
    assert len(elected) == 1 and elected[0]["message_key"] == locked, receipts
    assert sum(row["status"] == "empty" for row in receipts) == 7
    expect(run("authorize", project=2, org=OTHER_ORG, **lease(elected[0])), "stale_lease")
    expect(run("sent", project=3, **lease(elected[0])), "stale_lease")
    print("PASS SKIP LOCKED, concurrent exclusive claims, and same-org and cross-org isolation")


def clock(sql):
    return datetime.fromisoformat(sql("-c", "SELECT clock_timestamp()"))


def expire(sql, key):
    sql("-c", f"""
      UPDATE public.notification_outbox
      SET lease_expires_at = clock_timestamp() - interval '1 second',
          next_attempt_at = clock_timestamp() - interval '1 second' WHERE message_key = '{key}';
    """)


def ready(sql, key):
    sql("-c", f"UPDATE public.notification_outbox SET next_attempt_at = clock_timestamp() WHERE message_key = '{key}'")


def crashed_authorization(binary, url, claim):
    env = fixture_env(url, "authorize", hold="yes", **lease(claim))
    with subprocess.Popen([binary], env=env, stdout=subprocess.PIPE, text=True) as process:
        try:
            expect(json.loads(read_line(process)), "authorized")
        finally:
            assert process.poll() is None
            process.kill()
            assert process.wait(timeout=5) == -9


def check_retry(run, sql, url, binary):
    key = enqueue(run, "chn_retry", transport="webhook")
    old = expect(run("claim"), "claimed")
    assert old["attempt"] == 1
    expect(run("sent", **lease(old)), "invalid_result")
    crashed_authorization(binary, url, old)
    expect(run("authorize", **lease(old)), "already_authorized")
    expect(run("claim"), "empty")
    expiry = datetime.fromisoformat(old["lease_expires_at"])
    scheduled = datetime.fromisoformat(expect(run("read", key=key), "leased")["next_attempt_at"])
    assert scheduled == expiry + timedelta(seconds=5)
    expire(sql, key)
    expect(run("sent", **lease(old)), "stale_lease")
    fresh = expect(run("claim"), "claimed")
    assert fresh["attempt"] == 2 and fresh["message_key"] == key and fresh["lease_token"] != old["lease_token"]
    expect(run("authorize", **lease(old)), "stale_lease")
    expect(run("retry", **lease(old)), "stale_lease")
    expect(run("authorize", **lease(fresh)), "authorized")
    expect(run("retry", **lease(fresh), retry_after=10), "invalid_result")
    with ThreadPoolExecutor(max_workers=2) as pool:
        sent, replay = pool.map(lambda _: run("sent", **lease(fresh)), range(2))
    expect(sent, "sent")
    assert replay == sent
    expect(run("dead", **lease(fresh)), "receipt_conflict")

    key = enqueue(run, "chn_offsets")
    previous = None
    for attempt, delay in enumerate((5, 30, 120, 300, 900, 1800, 3600, None), 1):
        claim = expect(run("claim"), "claimed")
        assert claim["attempt"] == attempt and claim["message_key"] == key
        if previous:
            previous_lease, original = previous
            assert run("retry", **previous_lease) == original
            expect(run("sent", **previous_lease), "receipt_conflict")
        assert "payload" in expect(run("authorize", **lease(claim)), "authorized")
        before = clock(sql)
        finished = expect(run("retry", **lease(claim)), "queued" if delay is not None else "dead")
        assert finished["attempt"] == attempt
        assert run("retry", **lease(claim)) == finished
        if delay is not None:
            scheduled = datetime.fromisoformat(finished["next_attempt_at"])
            assert before <= scheduled - timedelta(seconds=delay) <= clock(sql)
            expect(run("claim"), "empty")
            ready(sql, key)
        else:
            assert finished["next_attempt_at"] is None
            expect(run("claim"), "empty")
        previous = lease(claim), finished

    exhausted = enqueue(run, "chn_exhausted")
    sql("-c", f"UPDATE public.notification_outbox SET attempts = 7 WHERE message_key = '{exhausted}'")
    last = expect(run("claim"), "claimed")
    assert last["attempt"] == 8 and last["message_key"] == exhausted
    crashed_authorization(binary, url, last)
    expire(sql, exhausted)
    expect(run("claim"), "empty")
    expect(run("read", key=exhausted), "dead")
    expect(run("sent", **lease(last)), "stale_lease")

    permanent = enqueue(run, "chn_permanent")
    claim = expect(run("claim"), "claimed")
    assert claim["message_key"] == permanent
    expect(run("dead", **lease(claim)), "dead")
    expect(run("claim"), "empty")
    print("PASS crash recovery, stale lease fencing, durable finish replay, eight attempts, and both dead paths")


def check_pacing(run, sql):
    first = enqueue(run, "chn_slack", transport="slack")
    second = enqueue(run, "chn_slack", sequence=2, transport="slack")
    third = enqueue(run, "chn_other", transport="slack")
    with ThreadPoolExecutor(max_workers=5) as pool:
        receipts = list(pool.map(lambda _: run("claim"), range(5)))
    claimed = {row["message_key"]: row for row in receipts if row["status"] == "claimed"}
    assert set(claimed) == {first, third}, receipts
    first_lease = lease(claimed[first])
    expect(run("retry", retry_after=87, **first_lease), "invalid_result")
    expect(run("authorize", **first_lease), "authorized")
    retried = expect(run("retry", retry_after=87, **first_lease), "queued")
    expect(run("claim"), "empty")
    expect(run("authorize", **lease(claimed[third])), "authorized")
    expect(run("sent", **lease(claimed[third])), "sent")

    def next_channel_time():
        return datetime.fromisoformat(sql("-c", """
          SELECT next_claim_at FROM public.notification_outbox_channels
          WHERE project_id = 1 AND channel_id = 'chn_slack'
        """))

    assert next_channel_time() == datetime.fromisoformat(retried["next_attempt_at"])
    sql("-c", """UPDATE public.notification_outbox_channels SET next_claim_at = clock_timestamp()
                 WHERE project_id = 1 AND channel_id = 'chn_slack'""")
    next_claim = expect(run("claim"), "claimed")
    assert next_claim["message_key"] == second
    reserved = next_channel_time()
    assert run("retry", retry_after=87, **first_lease) == retried
    expect(run("retry", retry_after=88, **first_lease), "receipt_conflict")
    assert next_channel_time() == reserved
    expect(run("authorize", **lease(next_claim)), "authorized")
    ready(sql, first)
    before = clock(sql)
    expect(run("sent", **lease(next_claim)), "sent")
    assert before <= next_channel_time() - timedelta(seconds=1) <= clock(sql)
    expect(run("claim"), "empty")
    print("PASS concurrent Slack lane reservation, one-second spacing, and channel-wide Retry-After")


def check_deletion(run, sql, url):
    sent_key = enqueue(run, "chn_sent")
    held_key = enqueue(run, "chn_held")
    racing_key = enqueue(run, "chn_racing")
    foreign_key = enqueue(run, "chn_racing", project=2, org=OTHER_ORG)
    claimed = [expect(run("claim"), "claimed") for _ in range(3)]
    leases = {claim["message_key"]: lease(claim) for claim in claimed}
    expect(run("authorize", **leases[sent_key]), "authorized")
    expect(run("sent", **leases[sent_key]), "sent")
    expect(run("authorize", **leases[held_key]), "authorized")
    with hold_sql(url, f"""
      SET LOCAL ROLE bind_worker;
      SET LOCAL bind.org_id = '{ORG}';
      SET LOCAL bind.project_id = '1';
      DO $$ BEGIN
        PERFORM public.deletion_append_request(1, '{DELETION}', '{{"kind":"project"}}');
      END $$;
    """) as deletion, ThreadPoolExecutor(max_workers=1) as pool:
        racing = pool.submit(run, "authorize", **leases[racing_key])
        try:
            deadline = monotonic() + 3
            while not racing.done() and monotonic() < deadline:
                if sql("-c", """
                  SELECT EXISTS (SELECT FROM pg_stat_activity WHERE usename = 'bind_worker'
                    AND wait_event_type = 'Lock' AND query LIKE '%notification_outbox_authorize%')
                """) == "t":
                    break
                sleep(0.025)
            else:
                raise AssertionError("send authorization did not contend with the deletion transaction")
        finally:
            deletion.write("COMMIT;\n")
            deletion.flush()
        expect(racing.result(timeout=5), "project_authority_changed")

    for command, args in [
        ("read", {"key": held_key}), ("claim", {}),
        ("authorize", leases[racing_key]), ("sent", leases[held_key]), ("sent", leases[sent_key]),
        ("enqueue", {"channel": "chn_denied", "source": TEST_SOURCE, "transport": "webhook"}),
    ]:
        assert run(command, **args) == {"status": "project_authority_changed"}
    sql("-c", "DELETE FROM public.projects WHERE id = 1")
    assert sql("-c", """
      SELECT (SELECT count(*) FROM public.notification_outbox WHERE project_id = 1),
             (SELECT count(*) FROM public.notification_outbox_channels WHERE project_id = 1),
             (SELECT count(*) FROM public.notification_outbox_receipts WHERE project_id = 1)
    """) == "0|0|0"
    assert expect(run("claim", project=2, org=OTHER_ORG), "claimed")["message_key"] == foreign_key
    print("PASS deletion ordered against send authorization, all scoped operations fenced, and tenant-local cascade")


def main():
    with TemporaryDirectory(prefix="bind-outbox-") as directory:
        work = Path(directory)
        source = work / "outbox"
        shutil.copytree(OUTBOX, source, ignore=shutil.ignore_patterns(".mesh", "build", "__pycache__"))
        binary = work / "outbox-fixture"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", source / "tests/mesh", "-o", binary],
                       check=True, timeout=120)
        with database(work) as (admin_url, boot_sql):
            url, sql = provision(admin_url, boot_sql)
            print("PostgreSQL", sql("-c", "SHOW server_version"), flush=True)

            def run(command, **params):
                output = subprocess.check_output([binary], env=fixture_env(url, command, **params),
                                                 text=True, timeout=8)
                return json.loads(output)

            check_observation(run, sql)
            for check, args in [
                (check_claims, (url,)), (check_retry, (url, binary)), (check_pacing, ()), (check_deletion, (url,)),
            ]:
                sql("-c", """
                  SET client_min_messages = warning;
                  TRUNCATE public.notification_outbox_channels CASCADE;
                """)
                check(run, sql, *args)


if __name__ == "__main__":
    main()
