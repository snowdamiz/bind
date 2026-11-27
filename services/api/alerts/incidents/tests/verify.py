#!/usr/bin/env python3
"""Exercise T8.3 with the native Bind API and a disposable PostgreSQL cluster."""

from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from decimal import Decimal
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Barrier
from urllib.parse import urlencode

API = Path(__file__).resolve().parents[3]
sys.dont_write_bytecode = True
sys.path[:0] = [str(API / directory) for directory in ("tests", "dashboard/tests")]
from verify_auth import (
    CLIENT_HEADER, HIDDEN_ORG, ORIGIN, ROOT, SESSION, TEMPLATE, USER_ID, VISIBLE_ORG,
    api_process, call, database, digest, open_port, provision, status,
)
from verify_logs import FOREIGN, PROJECT, RESTRICTED, append_deletion, provision_logs_authority
from verify_saves import apply_dashboard_migrations

RULE = "alr_grouped"
SINGLE = "alr_single"
OTHER = "alr_other"
FOREIGN_ONLY = "alr_foreign"
BASE = (datetime.now(timezone.utc) - timedelta(days=2)).replace(second=0, microsecond=0)
SESSION_TOKEN = "e5" * 32


def sql_text(value):
    return "'" + str(value).replace("'", "''") + "'"


def scoped(project=PROJECT, org=VISIBLE_ORG, role="bind_worker"):
    return f"""BEGIN; SET LOCAL ROLE {role};
        SET LOCAL bind.org_id = '{org}'; SET LOCAL bind.project_id = '{project}';
        SET LOCAL bind.user_id = '{USER_ID}';"""


def observe(sql, instance, minute, kind="firing", *, rule=RULE, project=PROJECT, org=VISIBLE_ORG,
            scope_project=None, version=1, epoch=0, value="1", labels=None, commit=True):
    at = BASE + timedelta(minutes=minute)
    args = ", ".join((str(project), sql_text(rule), str(version), str(epoch), sql_text(instance),
                      sql_text(at.isoformat()), sql_text(kind), str(value), sql_text(json.dumps(labels or {}))))
    result = sql("-c", scoped(scope_project or project, org) + f"""
        WITH receipt AS MATERIALIZED (SELECT public.alert_observe_incident({args}) AS result),
        eligible AS (
          INSERT INTO fixture_queue (project_id, incident_id, event_sequence, kind)
          SELECT {project}, (result->>'incident_id')::uuid, (result->>'event_sequence')::bigint, result->>'disposition'
          FROM receipt
          WHERE result->>'status' = 'applied' AND result->>'disposition' IN ('firing', 'resolved', 'renotify')
          ON CONFLICT DO NOTHING
        )
        SELECT result FROM receipt;
        {"COMMIT" if commit else "ROLLBACK"};
    """)
    return json.loads(result)


def provision_incidents(sql, migration, rollback):
    provision(sql)
    provision_logs_authority(sql)
    apply_dashboard_migrations(sql)
    rules, = migration.parent.glob("*_alert_rules.up.sql")
    sql("-1", "-f", rules, "-f", migration, "-f", rollback, "-f", migration)
    sql("-c", "CREATE ROLE bind_gateway LOGIN NOBYPASSRLS")
    deletion, = migration.parent.glob("*_project_deletion_requests.up.sql")
    outbox, = migration.parent.glob("*_notification_outbox.up.sql")
    channels, = migration.parent.glob("*_notification_channel_authority.up.sql")
    sql("-1", "-f", deletion, "-f", outbox, "-f", channels)
    tests, = migration.parent.glob("*_alert_test_incidents.up.sql")
    test_rollback = tests.with_name(tests.name.replace(".up.", ".down."))
    sql("-1", "-f", tests, "-f", test_rollback, "-f", tests)
    publication, = migration.parent.glob("*_registry_parser_publication_time.up.sql")
    deploys, = migration.parent.glob("*_deploy_release_observation.up.sql")
    sql("-1", "-f", publication, "-f", deploys)
    sql("-c", f"""
        CREATE TABLE fixture_queue (
            project_id bigint NOT NULL, incident_id uuid NOT NULL, event_sequence bigint NOT NULL,
            kind text NOT NULL, PRIMARY KEY (project_id, incident_id, event_sequence)
        );
        GRANT INSERT, SELECT ON fixture_queue TO bind_worker;
        INSERT INTO memberships (org_id, user_id, role) VALUES ('{HIDDEN_ORG}', '{USER_ID}', 'member');
        INSERT INTO sessions (token_hash, user_id, authenticated_at, created_at, last_seen_at)
        VALUES (decode('{digest(SESSION_TOKEN)}','hex'), '{USER_ID}', now(), now(), now());
    """)
    assert sql("-c", """
        SELECT NOT has_function_privilege('bind_api',
                 'alert_observe_incident(bigint,text,bigint,bigint,text,timestamptz,text,numeric,jsonb)', 'EXECUTE')
           AND NOT has_function_privilege('bind_worker',
                 'alert_acknowledge_incident(bigint,uuid,uuid,integer)', 'EXECUTE')
           AND NOT has_table_privilege('bind_worker', 'incidents', 'INSERT')
           AND NOT has_table_privilege('bind_api', 'incident_events', 'UPDATE')
           AND NOT has_table_privilege('bind_api', 'alert_test_incidents', 'INSERT')
           AND NOT has_function_privilege('bind_worker', 'alert_fire_test_incident(bigint,text,bigint,uuid,uuid)', 'EXECUTE')
    """) == "t"


def verify_schedule(sql):
    assert sql("-c", """
        SET TIME ZONE 'Pacific/Auckland';
        SELECT string_agg(
            (alert_maintenance_active(at::timestamptz, weekday, start_time::time, minutes, zone) = expected)::text,
            ' ' ORDER BY number)
        FROM (VALUES
            (1,  '2026-01-06T04:29:59.999999Z', 1, '23:30', 120, 'America/New_York', false),
            (2,  '2026-01-06T04:30:00Z',        1, '23:30', 120, 'America/New_York', true),
            (3,  '2026-01-06T06:29:59.999999Z', 1, '23:30', 120, 'America/New_York', true),
            (4,  '2026-01-06T06:30:00Z',        1, '23:30', 120, 'America/New_York', false),
            (5,  '2026-03-08T07:29:59.999999Z', 7, '02:30',  60, 'America/New_York', false),
            (6,  '2026-03-08T07:30:00Z',        7, '02:30',  60, 'America/New_York', true),
            (7,  '2026-03-08T08:30:00Z',        7, '02:30',  60, 'America/New_York', false),
            (8,  '2026-11-01T05:30:00Z',        7, '01:30',  60, 'America/New_York', false),
            (9,  '2026-11-01T06:30:00Z',        7, '01:30',  60, 'America/New_York', true),
            (10, '2026-11-01T07:30:00Z',        7, '01:30',  60, 'America/New_York', false),
            (11, '2026-01-04T18:20:00Z',        1, '00:05',  60, 'Asia/Kathmandu',   true),
            (12, '2026-03-08T06:00:00Z',        7, '01:00', 180, 'America/New_York', true),
            (13, '2026-03-08T09:00:00Z',        7, '01:00', 180, 'America/New_York', false),
            (14, '2026-11-01T06:29:59.999999Z', 7, '01:30', 10080, 'America/New_York', false),
            (15, '2026-03-08T07:15:00Z',        7, '03:30', 10080, 'America/New_York', true)
        ) AS cases(number, at, weekday, start_time, minutes, zone, expected)
    """) == " ".join(["true"] * 15)
    print("PASS weekly half-open boundaries, midnight, fractional offsets, and both DST transitions")


def verify_api(port, sql):
    cookie = "__Host-bind_session=" + SESSION_TOKEN
    csrf = status(call(port, "GET", SESSION, cookie=cookie), 200)[1]["csrf_token"]

    def request(method, path, body=None, project=PROJECT, **options):
        return call(port, method, f"/v1/projects/{project}/alerts{path}", body,
                    **({"cookie": cookie, "csrf": csrf} | options))

    def publish(rule, incident_per="rule", project=PROJECT, version=None, **changes):
        spec = {"id": rule, "name": "Synthetic incident", "spec_version": 1, "type": "drift", "level": "info",
                "severity": "critical", "incident_per": incident_per, "renotify": "1m"} | changes
        path = "/rules" if version is None else "/rules/" + rule
        status(request("POST", path, {"spec": spec, "expected_version": version}, project),
               201 if version is None else 200)

    def queue(incident):
        return sql("-c", f"SELECT coalesce(string_agg(kind, ',' ORDER BY event_sequence), '') "
                         f"FROM fixture_queue WHERE incident_id = '{incident}'")

    for rule in (RULE, SINGLE, OTHER):
        publish(rule, "instance" if rule == SINGLE else "rule")
    publish(RULE, project=FOREIGN)
    publish(FOREIGN_ONLY, project=FOREIGN)
    verify_grouping(sql, request, publish, queue)
    verify_suppression(sql, request, queue)
    publish(OTHER, version="1", enabled=False)
    assert observe(sql, "worker", 2, "resolved", rule=OTHER, version=2)["status"] == "rule_authority_changed"
    status(request("DELETE", "/rules/" + OTHER, {"expected_version": "2"}), 200)
    assert observe(sql, "worker", 2, "resolved", rule=OTHER, version=3)["status"] == "rule_authority_changed"
    verify_retention(sql, request)
    verify_test_fire(sql, request, publish, port, cookie)

    sql("-c", f"DELETE FROM memberships WHERE (org_id, user_id) = ('{HIDDEN_ORG}', '{USER_ID}')")
    status(request("GET", "/incidents", project=FOREIGN), 404, "project_not_found")
    status(request("GET", "/incidents", project=RESTRICTED), 404, "project_not_found")
    status(request("GET", "/incidents", cookie=None), 401, "unauthenticated")
    status(request("GET", "/incidents", origin="https://outside.example"), 403, "origin_mismatch")
    append_deletion(sql, 103, "project")
    status(request("GET", "/incidents"), 404, "project_not_found")
    status(request("POST", f"/rules/{SINGLE}/test-fire", {"expected_version": "1",
                    "request_id": "10000000-0000-4000-8000-0000000000ff"}), 404, "project_not_found")
    assert observe(sql, "blocked", 1000)["status"] == "project_authority_changed"
    sql("-c", f"DELETE FROM projects WHERE id = {PROJECT}")
    for relation in ("incidents", "incident_instances", "incident_events", "alert_test_incidents",
                     "alert_suppression_windows", "alert_incident_observations"):
        assert sql("-c", f"SELECT count(*) FROM {relation} WHERE project_id = {PROJECT}") == "0"
    assert sql("-c", f"SELECT count(*) FROM incidents WHERE project_id = {FOREIGN}") == "1"
    print("PASS project deletion fences worker and API and cascades only the deleted project's rows")


def verify_test_fire(sql, request, publish, port, cookie):
    rule = "alr_FixtureTest"
    publish(rule, "instance")
    path = f"/rules/{rule}/test-fire"
    body = {"expected_version": "1", "request_id": "10000000-0000-4000-8000-000000000001"}
    fresh = dict(body, request_id="10000000-0000-4000-8000-000000000002")
    status(request("POST", path, fresh, csrf=None), 403, "csrf_mismatch")
    status(request("POST", path, dict(fresh, expected_version="0")), 400, "invalid_test_incident")
    status(request("POST", path, dict(fresh, expected_version="2")), 409, "alert_head_conflict")
    status(request("POST", f"/rules/{FOREIGN_ONLY}/test-fire", fresh), 404, "alert_not_found")
    owner = "30000000-0000-0000-0000-000000000001"
    sql("-c", f"""
      INSERT INTO users (id) VALUES ('{owner}');
      INSERT INTO identities (provider, subject, user_id, email, email_verified)
      VALUES ('email', 'test-notification-owner', '{owner}', 'test-owner@bind.example', true);
      INSERT INTO memberships (org_id, user_id, role) VALUES ('{VISIBLE_ORG}', '{owner}', 'owner');
    """)
    sql("-c", f"UPDATE memberships SET role = 'viewer' "
              f"WHERE (org_id, user_id) = ('{VISIBLE_ORG}', '{USER_ID}')")
    status(request("POST", path, fresh), 403, "alert_edit_denied")
    sql("-c", f"UPDATE memberships SET role = 'member' "
              f"WHERE (org_id, user_id) = ('{VISIBLE_ORG}', '{USER_ID}')")

    gate = Barrier(2)

    def fire():
        gate.wait(timeout=5)
        return status(request("POST", path, body), 201)[1]["incident_id"]

    with ThreadPoolExecutor(max_workers=2) as pool:
        requests = [pool.submit(fire), pool.submit(fire)]
        incident, replay = (reply.result(timeout=8) for reply in requests)
    assert incident == replay
    assert sql("-c", "SELECT count(*) FROM alert_test_incidents") == "1"
    assert sql("-c", "SELECT count(*) FROM audit_log WHERE action = 'alert_rule.test_fire'") == "1"
    queued = json.loads(sql("-c", f"""
        SELECT jsonb_build_object('kind', q.kind, 'source_id', q.source_id, 'payload', q.payload,
          'transport', c.transport, 'owner_default', c.channel_id LIKE 'chn_owner_%')
        FROM notification_outbox AS q
        JOIN notification_outbox_channels AS c USING (project_id, channel_id)
        WHERE q.project_id = {PROJECT}
    """))
    assert queued == {"kind": "test", "source_id": incident, "transport": "email", "owner_default": True,
                      "payload": {"test": True, "incident_id": incident, "rule_id": rule, "rule_version": "1"}}, queued
    assert sql("-c", f"SELECT count(*) FROM incidents WHERE rule_id = '{rule}'") == "0"
    assert sql("-c", f"SELECT count(*) FROM alert_incident_observations WHERE rule_id = '{rule}'") == "0"
    status(request("POST", f"/rules/{SINGLE}/test-fire", body), 409, "test_request_conflict")

    history = status(request("GET", "/incidents"), 200)[1]["incidents"]
    assert history[0]["id"] == incident and history[0]["is_test"] and history[0]["resolved_at"] is None, history
    assert any(not row["is_test"] for row in history)
    status(request("GET", f"/incidents/{incident}", project=FOREIGN), 404, "incident_not_found")
    live = status(request("GET", f"/incidents/{incident}"), 200)[1]
    assert live["is_test"] and live["rule_name"] == "Synthetic incident" and live["instances"] == [], live
    status(request("POST", f"/incidents/{incident}/acknowledge", {"expected_flaps": 0}), 404, "incident_not_found")
    events = status(request("GET", f"/incidents/{incident}/events"), 200)[1]["events"]
    assert [(event["kind"], event["sequence"]) for event in events] == [("firing", "1")], events
    scope = urlencode({"sources": "alerts",
                       "from": (datetime.now(timezone.utc) - timedelta(minutes=10)).isoformat(),
                       "until": (datetime.now(timezone.utc) + timedelta(minutes=10)).isoformat()})
    _, annotations = status(call(port, "GET", f"/v1/projects/{PROJECT}/annotations?{scope}",
                                 cookie=cookie), 200)
    assert all(row["ruleId"] != rule for row in annotations["annotations"]), annotations

    sql("-c", f"""
        UPDATE alert_test_incidents
          SET opened_at = opened_at - interval '5 minutes', resolved_after = resolved_after - interval '5 minutes'
        WHERE id = '{incident}'
    """)
    resolved = status(request("GET", f"/incidents/{incident}"), 200)[1]
    opened_at = datetime.fromisoformat(resolved["opened_at"])
    assert datetime.fromisoformat(resolved["resolved_at"]) == opened_at + timedelta(minutes=5), resolved
    events = status(request("GET", f"/incidents/{incident}/events?after=1"), 200)[1]["events"]
    assert [(event["kind"], event["sequence"]) for event in events] == [("resolved", "2")], events

    def filtered(**filters):
        return status(request("GET", "/incidents?" + urlencode(filters)), 200)[1]["incidents"]

    opened = opened_at.astimezone(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")
    assert [row["id"] for row in filtered(rule_id=rule, severity="critical", state="resolved",
                                         **{"from": opened})] == [incident]
    assert filtered(rule_id=rule, until=opened) == []
    assert filtered(rule_id=rule, **{"from": opened[:-1] + "001Z"}) == []
    assert filtered(rule_id=rule, state="open") == []
    status(request("GET", f"/incidents?state=other"), 400, "invalid_incident_filters")
    status(request("GET", "/incidents?" + urlencode({"from": opened, "until": opened})),
           400, "invalid_incident_filters")
    service = "cart + / worker"
    real = observe(sql, "live-control", 103, rule=rule, labels={"service": service})["incident_id"]
    found = filtered(rule_id=rule, severity="critical", state="open", service=service)
    assert [row["id"] for row in found] == [real] and not found[0]["is_test"], found
    assert filtered(rule_id=rule, severity="warning", service=service) == []

    publish(rule, version="1", enabled=False)
    assert status(request("POST", path, body), 201)[1]["incident_id"] == incident
    status(request("POST", path, fresh), 409, "alert_head_conflict")
    sql("-c", f"""
      INSERT INTO alert_test_incidents(project_id, request_id, rule_id, rule_version, severity,
        opened_at, resolved_after, requested_by)
      SELECT {PROJECT}, gen_random_uuid(), '{rule}', 1, 'critical',
        cutoff - interval '10 minutes', cutoff - interval '5 minutes', '{USER_ID}'
      FROM public.alert_incident_retention_cutoff() AS cutoff
    """)
    assert sql("-c", scoped() + f"SELECT public.alert_prune_incident_history({PROJECT}); COMMIT") == "t"
    assert sql("-c", "SELECT count(*) FROM alert_test_incidents") == "1"
    print("PASS authorized test fire, one queued test notice, replay, isolated chart/state, timed resolution, and filtered history")


def verify_grouping(sql, request, publish, queue):
    exact = "126.123456789012345678901234567890"
    pending = Barrier(2)

    def firing(instance):
        pending.wait(timeout=5)
        return observe(sql, instance, 0, value=exact, labels={"service": instance})

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(firing, ("api", "db")))
    first, second = sorted(results, key=lambda result: int(result["event_sequence"]))
    incident = first["incident_id"]
    assert incident == second["incident_id"]
    assert [first["disposition"], second["disposition"]] == ["firing", "grouped"]
    assert queue(incident) == "firing"

    target = "/incidents/" + incident
    detail = status(request("GET", target), 200)[1]
    assert detail["rule_version"] == "1" and detail["rule_name"] == "Synthetic incident"
    assert detail["instances"] == [
        {"key": "api", "labels": {"service": "api"}, "firing": True},
        {"key": "db", "labels": {"service": "db"}, "firing": True},
    ]
    events = status(request("GET", target + "/events"), 200)[1]
    assert [e["kind"] for e in events["events"]] == ["firing", "instance_firing"]
    rows = sql("-c", f"SELECT jsonb_agg(value ORDER BY sequence) FROM incident_events WHERE incident_id = '{incident}'")
    assert json.loads(rows, parse_float=Decimal) == [Decimal(exact)] * 2
    replay = observe(sql, "api", 0, value=exact, labels={"service": "api"})
    assert replay["status"] == "duplicate" and replay["disposition"] == "none"
    assert observe(sql, "api", 0, value="5", labels={"service": "api"})["status"] == "observation_conflict"
    assert observe(sql, "late", -1)["status"] == "stale_observation"
    assert observe(sql, "api", 1, "sample", value="150")["status"] == "no_event"
    assert status(request("GET", target), 200)[1]["peak_value"] == 150
    assert observe(sql, "api", 2, "renotify")["disposition"] == "renotify"
    assert observe(sql, "db", 2, "renotify")["disposition"] == "not_due"

    id_path = target + "/acknowledge"
    status(request("POST", id_path, {"expected_flaps": 0}, csrf="0" * 64), 403, "csrf_mismatch")
    status(request("POST", id_path, {"expected_flaps": "0"}), 400, "invalid_acknowledgement")
    membership = f"WHERE (org_id, user_id) = ('{VISIBLE_ORG}', '{USER_ID}')"
    sql("-c", "UPDATE memberships SET role = 'viewer' " + membership)
    status(request("GET", target), 200)
    status(request("POST", id_path, {"expected_flaps": 0}), 403, "alert_edit_denied")
    sql("-c", "UPDATE memberships SET role = 'member' " + membership)
    ack = status(request("POST", id_path, {"expected_flaps": 0}), 200)[1]
    assert ack["acknowledged_by"] == USER_ID
    assert status(request("POST", id_path, {"expected_flaps": 0}), 200)[1] == ack
    assert status(request("GET", target), 200)[1]["resolved_at"] is None
    assert observe(sql, "api", 3, "renotify")["disposition"] == "acknowledged"

    publish(RULE, version="1", name="Edited rule")
    assert observe(sql, "api", 4, "resolved")["status"] == "rule_authority_changed"
    partial = observe(sql, "api", 4, "resolved", version=2, value="NULL")
    assert partial["disposition"] == "none"
    assert status(request("GET", target), 200)[1]["resolved_at"] is None
    assert observe(sql, "db", 4, "resolved", version=2)["disposition"] == "resolved"
    assert queue(incident) == "firing,renotify,resolved"
    assert status(request("POST", id_path, {"expected_flaps": 0}), 200)[1] == ack
    events = status(request("GET", target + "/events?after=4"), 200)[1]["events"]
    assert [e["kind"] for e in events] == ["acknowledged", "renotify", "instance_resolved", "resolved"]
    assert [e["rule_version"] for e in events] == [None, "1", "2", "2"]
    assert events[2]["value"] is None

    assert observe(sql, "api", 34, version=2)["incident_id"] == incident
    reopened = status(request("GET", target), 200)[1]
    assert reopened["flaps"] == 1 and reopened["acknowledged_at"] is None and reopened["rule_version"] == "1"
    status(request("POST", id_path, {"expected_flaps": 0}), 409, "incident_changed")
    assert observe(sql, "api", 35, "resolved", version=2)["disposition"] == "resolved"
    assert observe(sql, "api", 66, version=2)["incident_id"] != incident
    assert observe(sql, "api", 67, version=2, epoch=99)["status"] == "project_authority_changed"
    assert observe(sql, "api", 67, project=FOREIGN, scope_project=PROJECT)["status"] == "scope_denied"

    foreign = observe(sql, "api", 0, project=FOREIGN, org=HIDDEN_ORG)
    assert foreign["incident_id"] != incident and queue(foreign["incident_id"]) == "firing"
    assert sql("-c", scoped() + "SELECT count(*) FROM incidents WHERE project_id = " + FOREIGN) == "0"
    assert sql("-c", scoped(org=HIDDEN_ORG) + "SELECT count(*) FROM incidents") == "0"
    assert sql("-c", "SET ROLE bind_worker; SELECT count(*) FROM incidents") == "0"
    status(request("GET", target, project=FOREIGN), 404, "incident_not_found")
    status(request("GET", target + "/events", project=FOREIGN), 404, "incident_not_found")
    status(request("POST", id_path, {"expected_flaps": 1}, project=FOREIGN), 404, "incident_not_found")
    status(request("GET", "/incidents?before=" + incident, project=FOREIGN), 400, "invalid_alert_cursor")
    assert len(status(request("GET", "/incidents"), 200)[1]["incidents"]) == 2
    assert len(status(request("GET", "/incidents?before=" + incident), 200)[1]["incidents"]) == 0
    discarded = observe(sql, "rollback", 0, rule=SINGLE, commit=False)
    assert queue(discarded["incident_id"]) == ""
    assert sql("-c", f"SELECT count(*) FROM incidents WHERE id = '{discarded['incident_id']}'") == "0"
    assert observe(sql, "rollback", 0, rule=SINGLE)["status"] == "applied"

    def retry(_):
        pending.wait(timeout=5)
        return observe(sql, "retry-race", 0, rule=SINGLE)

    with ThreadPoolExecutor(max_workers=2) as pool:
        originals = list(pool.map(retry, range(2)))
    applied, duplicate = sorted(originals, key=lambda result: result["status"])
    assert (applied["status"], duplicate["status"]) == ("applied", "duplicate")
    assert applied["incident_id"] == duplicate["incident_id"] and queue(applied["incident_id"]) == "firing"
    print("PASS concurrent grouping, exact typed history, retries, rollback, acknowledgement, recovery, flaps and fences")


def verify_suppression(sql, request, queue):
    now = datetime.now(timezone.utc).replace(microsecond=0)

    def silence(matcher, start=-120, end=120):
        return {"matcher": matcher, "reason": "Synthetic window",
                "starts_at": (now + timedelta(minutes=start)).isoformat(),
                "ends_at": (now + timedelta(minutes=end)).isoformat()}

    active = silence({"labels": {"env": "prod", "service": "api"}})
    for invalid in (active | {"ends_at": active["starts_at"]}, active | {"project_id": FOREIGN},
                    active | {"matcher": {"labels": {}}}, active | {"matcher": {"labels": {"release": "v1"}}},
                    active | {"matcher": {"rule_ids": [FOREIGN_ONLY]}}, active | {"ends_at": "2026-02-29T00:00:00Z"}):
        status(request("POST", "/silences", invalid), 400, "invalid_suppression_window")
    status(request("POST", "/silences", active, origin="https://outside.example"), 403, "origin_mismatch")
    status(request("POST", "/silences", active, content_type="text/plain"), 415, "json_required")
    saved = status(request("POST", "/silences", active), 201)[1]["window"]
    assert saved["matcher"] == active["matcher"]
    silence_id = saved["id"]
    status(request("DELETE", "/silences/" + silence_id, project=FOREIGN), 404, "window_not_found")
    assert status(request("GET", "/silences", project=FOREIGN), 200)[1] == {"windows": []}
    status(request("POST", "/silences", silence({"rule_ids": [SINGLE]}, -120, -60)), 201)
    status(request("POST", "/silences", silence({"rule_ids": [SINGLE]}, 60, 120)), 201)

    labels = {"env": "prod", "service": "api", "event_type": "evt_Test"}
    hidden = observe(sql, "silenced", 1, rule=SINGLE, labels=labels)
    assert hidden["disposition"] == "silenced"
    muted = hidden["incident_id"]
    assert observe(sql, "silenced", 1, rule=SINGLE, labels=labels)["status"] == "duplicate"
    visible = observe(sql, "unsilenced", 1, rule=SINGLE, labels={"env": "dev", "service": "api"})
    assert visible["incident_id"] != muted and queue(visible["incident_id"]) == "firing"
    assert observe(sql, "silenced", 2, "renotify", rule=SINGLE, labels=labels)["disposition"] == "silenced"
    assert observe(sql, "silenced", 3, "resolved", rule=SINGLE, labels=labels)["disposition"] == "silenced"
    assert queue(muted) == ""
    item = "/incidents/" + muted
    detail = status(request("GET", item), 200)[1]
    assert detail["was_silenced"] and detail["resolved_at"] is not None and not detail["instances"][0]["firing"]
    events = status(request("GET", item + "/events"), 200)[1]["events"]
    assert [(e["kind"], e["window_id"], e["disposition"]) for e in events] == [
        (kind, silence_id, "silenced") for kind in ("firing", "renotify", "resolved")
    ]
    status(request("DELETE", "/silences/" + silence_id), 200)
    assert status(request("GET", item + "/events"), 200)[1]["events"] == events

    start = now - timedelta(minutes=10)
    schedule = {"matcher": {"rule_ids": [OTHER]}, "weekday": start.isoweekday(),
                "start_time": start.strftime("%H:%M"), "duration_minutes": 30, "time_zone": "UTC"}
    for invalid in (schedule | {"weekday": 0}, schedule | {"start_time": "24:00"},
                    schedule | {"duration_minutes": 10081}, schedule | {"time_zone": "Unknown/Zone"}):
        status(request("POST", "/maintenance-windows", invalid), 400, "invalid_suppression_window")
    window = status(request("POST", "/maintenance-windows", schedule), 201)[1]["window"]
    assert status(request("GET", "/maintenance-windows"), 200)[1] == {"windows": [window]}
    weekly = observe(sql, "worker", 0, rule=OTHER)
    assert weekly["disposition"] == "silenced" and queue(weekly["incident_id"]) == ""
    assert status(request("GET", "/incidents/" + weekly["incident_id"]), 200)[1]["was_silenced"]
    status(request("DELETE", "/maintenance-windows/" + window["id"]), 200)
    assert observe(sql, "worker", 1, "renotify", rule=OTHER)["disposition"] == "renotify"
    print("PASS timed and weekly suppression writes events with zero queued sends during the window")


def verify_retention(sql, request):
    active = "1f516f5a-66ac-4201-be10-343dfbecfc01"
    resolved = "1f516f5a-66ac-4201-be10-343dfbecfc02"
    sql("-c", f"""
        INSERT INTO incidents (project_id, id, rule_id, rule_version, fingerprint_instance,
          severity, opened_at, firing_since, resolved_at, event_count)
        SELECT {PROJECT}, id::uuid, '{SINGLE}', 1, fingerprint, 'critical',
          now() - interval '14 months', now() - interval '14 months', closed_at, 1
        FROM (VALUES ('{active}', 'retained', NULL::timestamptz),
                     ('{resolved}', 'expired', now() - interval '14 months')) AS entry(id, fingerprint, closed_at);
        INSERT INTO incident_events (project_id, incident_id, sequence, kind, occurred_at, disposition)
        VALUES ({PROJECT}, '{active}', 1, 'firing', now() - interval '14 months', 'firing');
        INSERT INTO incident_instances (project_id, incident_id, instance_key, labels, firing)
        VALUES ({PROJECT}, '{active}', 'retained', '{{}}', true);
        UPDATE incident_events SET occurred_at = now() - interval '14 months'
        WHERE project_id = {FOREIGN};
        INSERT INTO alert_incident_observations (project_id, rule_id, rule_version, instance_key,
          observed_at, fingerprint_instance, kind, labels, incident_id, event_sequence)
        SELECT {PROJECT}, '{SINGLE}', 1, 'retained', occurred_at, 'retained', 'firing', '{{}}', '{active}', 1
        FROM incident_events WHERE (project_id, incident_id) = ({PROJECT}, '{active}');
    """)
    assert sql("-c", scoped() + f"SELECT alert_prune_incident_history({FOREIGN}); COMMIT") == "f"
    assert sql("-c", scoped() + f"SELECT alert_prune_incident_history({PROJECT}); COMMIT") == "t"
    status(request("GET", "/incidents/" + resolved), 404, "incident_not_found")
    status(request("GET", "/incidents/" + active), 200)
    assert status(request("GET", f"/incidents/{active}/events"), 200)[1]["events"] == []
    assert sql("-c", f"SELECT count(*) FROM incident_events WHERE project_id = {FOREIGN}") == "1"
    assert sql("-c", f"SELECT count(*) FROM alert_incident_observations WHERE incident_id = '{active}'") == "0"
    assert observe(sql, "retained", 5, "resolved", rule=SINGLE)["event_sequence"] == "2"
    assert observe(sql, "retained", -650000, rule=SINGLE)["status"] == "stale_observation"
    print("PASS 13-month cleanup expires history without closing active incidents or recycling sequence numbers")


def build_api(work):
    binary = work / "api"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", API, "-o", binary], check=True, timeout=120)
    return binary


def main():
    migration, = (ROOT / "db/migrations/postgres").glob("*_alert_incidents.up.sql")
    rollback = migration.with_name(migration.name.replace(".up.", ".down."))
    with TemporaryDirectory(prefix="bind-t83-") as tmp:
        work = Path(tmp)
        binary = build_api(work)
        with database(work) as (url, sql):
            print("PostgreSQL", sql("-c", "SHOW server_version"), flush=True)
            provision_incidents(sql, migration, rollback)
            verify_schedule(sql)
            (work / "email_api_key").write_text("unused-fixture-credential\n")
            env = {k: v for k, v in os.environ.items() if not k.startswith("BIND_")}
            env.update({
                "CREDENTIALS_DIRECTORY": str(work), "BIND_AUTH_DATABASE_URL": url.replace("//postgres@", "//bind_api@"),
                "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE), "BIND_AUTH_EMAIL_SENDER": "login@bind.example",
                "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example", "BIND_AUTH_CLIENT_IP_HEADER": CLIENT_HEADER,
                "BIND_AUTH_POSTMARK_ENDPOINT": "http://127.0.0.1:1/email", "BIND_APP_ORIGIN": ORIGIN,
                "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576",
            })
            port = open_port()
            with api_process(binary, env, port):
                verify_api(port, sql)
            test_rollback, = migration.parent.glob("*_alert_test_incidents.down.sql")
            channels_rollback, = migration.parent.glob("*_notification_channel_authority.down.sql")
            outbox_rollback, = migration.parent.glob("*_notification_outbox.down.sql")
            sql("-1", "-f", test_rollback, "-f", channels_rollback, "-f", outbox_rollback, "-f", rollback)
            assert sql("-c", "SELECT to_regclass('incidents') IS NULL AND "
                             "to_regclass('incident_events') IS NULL "
                             f"AND EXISTS (SELECT FROM alert_rules WHERE project_id = {FOREIGN})") == "t"
            print("PASS rollback removes incident storage and preserves the existing T8.1 rules")


if __name__ == "__main__":
    def terminate(signum, _frame):
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, terminate)
    main()
