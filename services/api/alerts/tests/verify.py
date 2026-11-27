#!/usr/bin/env python3
"""Run T8.1 against the assembled Mesh API and isolated PostgreSQL and ClickHouse."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
from datetime import datetime, timedelta, timezone
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import secrets
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory

API = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
sys.path[:0] = [str(API / directory) for directory in ("tests", "dashboard_query/tests", "dashboard/tests")]
from verify_saves import apply_dashboard_migrations, reader_witness
from verify import EVENT, PLAN, PRICE, prepare_registry, seed_events
from verify_auth import HIDDEN_ORG, SESSION, digest
from verify_logs import (
    CLIENT_HEADER, EMPTY, FOREIGN, ORIGIN, PROJECT, RESTRICTED, ROOT, TEMPLATE,
    USER_ID, VISIBLE_ORG, api_process, append_deletion, call, clickhouse, cors, database,
    login, mock_email, open_port, provision, status,
)
from native_clickhouse import native_clickhouse


def path(project=PROJECT, suffix=""):
    return f"/v1/projects/{project}/alerts/rules{suffix}"


def spec(kind, **fields):
    return {"id": "alr_" + kind.replace("_", ""), "spec_version": 1, "name": kind, "type": kind, **fields}


SCALAR = {
    "kind": "scalar", "source": {"event": EVENT},
    "measures": [{"name": "revenue", "agg": "sum", "field": PRICE}],
    "filters": [{"field": "env", "op": "eq", "value": "production"}],
}
THRESHOLD = spec("threshold", query=SCALAR,
                 condition={"measure": "revenue", "op": "gt", "value": 40, "resolve_value": 30},
                 severity="critical", provenance={"created_by": "chat", "thread": "thr_Fixture"})
BREAKDOWN = {**SCALAR, "kind": "breakdown", "group_by": [PLAN]}
HOSTILE_LITERAL = "production\\N'&SQL_bind_project=" + FOREIGN


def fixtures(ch, sql, current, password):
    # Keep the built-ins on a tenant without pending record exclusions.
    sql("-c", f"INSERT INTO projects (org_id, slug, name) VALUES ('{VISIBLE_ORG}', 'rollups', 'Rollups')")
    ids = prepare_registry(sql, current)
    ch.execute(f"CREATE USER bind_dash IDENTIFIED WITH sha256_password BY '{password}' "
               "DEFAULT ROLE bind_dash_role SETTINGS log_query_settings = 1")
    ch.execute("CREATE USER logs_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    seed_events(ch, ids, current, current - timedelta(minutes=5))
    minute = (current - timedelta(minutes=3)).strftime("%Y-%m-%d %H:%M:00")
    rows = [
        (EMPTY, "production", "api", 17, 4, 1),
        (EMPTY, "production", "api", 9, 8, 2),
        (EMPTY, HOSTILE_LITERAL, "worker", 17, 0, 4),
        (FOREIGN, "production", "foreign", 24, 4, 1000),
        (FOREIGN, HOSTILE_LITERAL, "worker", 17, 0, 1000),
    ]
    newest = (current - timedelta(minutes=1)).strftime("%Y-%m-%d %H:%M:00")
    ch.execute("INSERT INTO bind.template_counts_1m FORMAT JSONEachRow\n" + "\n".join(
        json.dumps(dict(project_id=int(project), minute=minute, env=env, service=service,
                        severity=severity, event_id=event, record_count=count))
        for minute in (minute, newest) for project, env, service, severity, event, count in rows))
    ch.execute(f"""
      INSERT INTO bind.event_counts_1m
      SELECT {EMPTY}, toUInt64(4), 'production', toDateTime('{minute}', 'UTC'),
             toUInt64(2), uniqHLL12State(actor)
      FROM (SELECT arrayJoin(['fixture-one', 'fixture-two']) AS actor)
    """)


class QuerySamples:
    def __init__(self, engine):
        self.engine = engine
        self.rows = []

    def raw(self, query, **options):
        result = self.engine.raw(query, **options)
        if result[0] == 200:
            self.rows.append(json.loads(result[1])["data"])
        return result


def verify_limits(sql, send):
    setup = f"""
      BEGIN; SET LOCAL ROLE bind_api;
      SET LOCAL bind.org_id = '{VISIBLE_ORG}'; SET LOCAL bind.project_id = '{EMPTY}';
      SET LOCAL bind.user_id = '{USER_ID}';
    """
    write = f"""
      SELECT alert_publish_rule({EMPTY}, id, NULL,
        jsonb_build_object('id', id, 'spec_version', 1, 'type', category),
        proof, '{USER_ID}', registry_epoch, deletion_epoch)
      FROM dashboard_save_basis({EMPTY})
    """
    assert sql("-c", setup + write + """
      CROSS JOIN (SELECT 'alr_Raw' || lpad(number::text, 2, '0') AS id, 'threshold' AS category,
        '{"execution":"measured","source":"ir"}'::jsonb AS proof
        FROM generate_series(1, 21) AS number ORDER BY number) AS rules;
      COMMIT;
    """).splitlines() == ["1"] * 20 + ["alert_limit_reached"]
    assert sql("-c", setup + write + """
      CROSS JOIN (SELECT 'alr_Cap' || lpad(number::text, 2, '0') AS id, 'drift' AS category,
        '{"execution":"not_applicable"}'::jsonb AS proof
        FROM generate_series(1, 75) AS number ORDER BY number) AS rules;
      COMMIT;
    """).splitlines() == ["1"] * 75
    candidate = spec("drift", level="info")
    status(send(candidate, project=EMPTY), 409, "alert_limit_reached")
    assert sql("-c", f"SELECT count(*) FROM alert_rules WHERE project_id = {EMPTY}") == "100"
    print("PASS live-rule and raw-query caps reject over-capacity writes without reserving IDs")


def verify(port, cookie, csrf, sql, observed, ready, release, samples):
    def request(method, target="", body=None, project=PROJECT, **options):
        return call(port, method, path(project, target), body, **({"cookie": cookie, "csrf": csrf} | options))

    def save(candidate, expected=None, *, project=PROJECT, **options):
        target = "/" + candidate["id"] if expected is not None else ""
        return request("POST", target, {"expected_version": expected, "spec": candidate}, project=project, **options)

    def get(candidate, project=PROJECT):
        return status(request("GET", "/" + candidate["id"], project=project), 200)[1]

    def erase(candidate, expected, **options):
        return request("DELETE", "/" + candidate["id"], {"expected_version": expected}, **options)

    membership = f"WHERE org_id = '{VISIBLE_ORG}' AND user_id = '{USER_ID}'"
    assert status(request("GET"), 200)[1] == {"rules": []}
    status(request("GET", cookie=None), 401, "unauthenticated")
    status(save(THRESHOLD, cookie=None), 401, "unauthenticated")
    status(save(THRESHOLD, origin="https://outside.bind.example"), 403, "origin_mismatch")
    status(save(THRESHOLD, csrf="0" * 64), 403, "csrf_mismatch")
    status(save(THRESHOLD, content_type="text/plain"), 415, "json_required")
    headers, _ = status(request("OPTIONS"), 204)
    cors(headers)
    assert "DELETE" in headers["access-control-allow-methods"]
    for hidden in (FOREIGN, RESTRICTED):
        status(request("GET", project=hidden), 404, "project_not_found")
        status(save(THRESHOLD, project=hidden), 404, "project_not_found")
        status(request("GET", "/alr_threshold/versions/1", project=hidden), 404, "project_not_found")
    sql("-c", "UPDATE memberships SET role = 'viewer' " + membership)
    status(request("GET"), 200)
    status(save(THRESHOLD), 403, "alert_edit_denied")
    status(erase(THRESHOLD, "1"), 403, "alert_edit_denied")
    sql("-c", "UPDATE memberships SET role = 'member' " + membership)
    print("PASS session, origin, CSRF, editor role and hidden-project boundaries")

    wrong_measure = {**THRESHOLD["condition"], "measure": "other"}
    bad_recovery = {**THRESHOLD["condition"], "resolve_value": 41}
    invalid = (
        THRESHOLD | {"level": "breaking"},
        THRESHOLD | {"spec_version": 2},
        THRESHOLD | {"name": "\0"},
        THRESHOLD | {"window": "365d"},
        THRESHOLD | {"every": "2m"},
        THRESHOLD | {"enabled": 1},
        THRESHOLD | {"no_data": "ignore"},
        THRESHOLD | {"channels": ["chn_Unknown"]},
        THRESHOLD | {"ownership": {"origin": "system"}},
        THRESHOLD | {"provenance": {"created_by": "system"}},
        THRESHOLD | {"provenance": {"created_by": "chat", "thread": " thr_Fixture "}},
        THRESHOLD | {"condition": wrong_measure},
        THRESHOLD | {"condition": bad_recovery},
        THRESHOLD | {"query": SCALAR | {"time": {"range": "5m"}}},
        THRESHOLD | {"query": SCALAR | {"project_id": FOREIGN}},
        THRESHOLD | {"query": SCALAR | {"kind": "sql"}},
        THRESHOLD | {"query": BREAKDOWN | {"group_by": [PLAN, "env"]}},
        THRESHOLD | {"query": BREAKDOWN | {"limit": 51}},
        THRESHOLD | {"query": BREAKDOWN | {"other_bucket": True}},
        THRESHOLD | {"query": {"builtin": "active_actors", "group_by": ["service"]}},
        spec("change", query=SCALAR, offset="3d", pct=20, min_delta=1),
        spec("change", query=SCALAR, pct=0, min_delta=1),
        spec("anomaly", query=SCALAR, k=3, min_delta=1),
        spec("anomaly", query={"builtin": "error_rate"}, k=-1, min_delta=1),
        spec("absence", query=SCALAR),
        spec("absence", query={"builtin": "error_rate"}),
        spec("ingestion_stopped", query={"builtin": "log_count", "group_by": ["service"]}),
        spec("quota", thresholds=[100, 80]),
        spec("quota", query={"builtin": "log_count"}),
        spec("new_error_template", env="production", min_count=0),
        spec("drift", level="fatal"),
    )
    for candidate in invalid:
        status(save(candidate), 422, "invalid_alert_rule")
    for version in (0, "0", "01", "9223372036854775808"):
        status(save(THRESHOLD, version), 400, "invalid_alert_request")
    status(request("POST", body={"spec": THRESHOLD}), 400, "invalid_alert_request")
    status(request("POST", body={"expected_version": None, "spec": THRESHOLD, "project_id": FOREIGN}),
           400, "invalid_alert_request")
    raw = json.dumps({"expected_version": None, "spec": THRESHOLD}).replace(
        '"spec_version": 1', '"spec_version": 1, "spec_version": 1')
    with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as conn:
        conn.request("POST", path(), raw, {"Origin": ORIGIN, "Content-Type": "application/json",
                                            "Cookie": cookie, "X-CSRF-Token": csrf})
        reply = conn.getresponse()
        assert reply.status == 422 and json.loads(reply.read())["error"]["code"] == "invalid_alert_rule"
    status(save(THRESHOLD | {"name": "a" * 48000}), 413, "alert_rule_too_large")
    for event in ("evt_Foreign", "evt_Missing"):
        status(save(THRESHOLD | {"query": SCALAR | {"source": {"event": event}}}), 422, "invalid_alert_rule")
    for field in ("fld_Foreign", "fld_Retired"):
        query = SCALAR | {"measures": [{"name": "revenue", "agg": "sum", "field": field}]}
        status(save(THRESHOLD | {"query": query}), 422, "invalid_alert_rule")
    assert not observed
    assert sql("-c", "SELECT count(*) FROM alert_rule_versions") == "0"
    print("PASS all eight negative shapes, duplicate keys, query limits, retired fields, missing and foreign references")

    headers, first = status(save(THRESHOLD), 201)
    cors(headers)
    assert first == {"id": THRESHOLD["id"], "version": "1"}
    original = get(THRESHOLD)
    assert original["spec"]["every"] == "5m" and original["spec"]["renotify"] == "4h"
    assert original["actor_user_id"] == USER_ID
    assert original["validation"]["rows_read"] > 0 and original["validation"]["result_rows"] == 1
    assert original["validation"]["source"] == "ir"
    assert len(observed) == 1 and int(samples.rows[0][0]["m0"]) == 57

    change = spec("change", query=BREAKDOWN, offset="window", pct=20, direction="up", min_delta=5)
    status(save(change), 201)
    assert get(change)["validation"]["statements"] == 1 and len(observed) == 2
    assert set(row["period"] for row in samples.rows[1]) == {0, 1}
    status(save(change | {"offset": "1d"}, "1"), 200)
    assert get(change)["validation"]["statements"] == 2 and len(observed) == 4

    rollup_cases = [
        (spec("anomaly", query={"builtin": "error_rate", "scope": {"env": "production"},
                               "group_by": ["service"]}, direction="either", min_delta=2), "error_rate"),
        (spec("absence", query={"builtin": "error_count", "scope": {"env": HOSTILE_LITERAL}}), "error_count"),
        (spec("ingestion_stopped"), "log_count"),
        (THRESHOLD | {"id": "alr_eventCount", "query": {"builtin": "event_count"},
                      "condition": {"op": "gte", "value": 1}}, "event_count"),
        (THRESHOLD | {"id": "alr_activeActors", "query": {"builtin": "active_actors", "group_by": ["env"]},
                      "condition": {"op": "gte", "value": 1}}, "active_actors"),
    ]
    for candidate, name in rollup_cases:
        status(save(candidate, project=EMPTY), 201)
        saved = get(candidate, EMPTY)
        assert saved["spec"]["query"]["builtin"] == name and saved["spec"]["every"] == "1m"
        assert saved["validation"]["source"] == "rollup" and saved["validation"]["rows_read"] > 0
        assert saved["validation"]["result_rows"] == 1
        if name == "active_actors":
            assert saved["spec"]["delay"] == "5m"
    status(save(rollup_cases[0][0]), 503, "alert_unavailable")
    assert len(observed) == 9
    assert all(user == "bind_dash" and code == 200 and params["readonly"] == "1"
               and params["quota_key"] == params["SQL_bind_project"]
               and params["SQL_bind_project"] in (PROJECT, EMPTY) for user, params, code in observed)
    assert observed[5][1]["param_alert_env"] == HOSTILE_LITERAL.encode().hex()
    assert abs(float(samples.rows[4][0]["m0"]) - 100 / 3) < 1e-9
    assert int(samples.rows[5][0]["m0"]) in {4, 8}
    assert {row["service"] for row in samples.rows[6]} == {"api"}
    assert int(samples.rows[7][0]["m0"]) in {3, 6}
    assert int(samples.rows[8][0]["m0"]) == 2
    print("PASS all five rollup readers and compiled scalar, breakdown and change windows execute with scoped bindings")

    for candidate in (spec("quota"), spec("new_error_template", env="production"), spec("drift", level="breaking")):
        status(save(candidate), 201)
        assert get(candidate)["validation"] == {"execution": "not_applicable"}
    quota = spec("quota")
    assert get(quota)["spec"]["thresholds"] == [80, 100]
    status(erase(quota, "1"), 409, "alert_quota_protected")
    status(save(spec("drift", level="breaking") | {"id": quota["id"]}, "1"), 409, "alert_quota_protected")
    assert len(observed) == 9

    # Hold the actual read, then change the catalog. Publication must recheck the basis.
    release.clear()
    ready.clear()
    with ThreadPoolExecutor(max_workers=1) as pool:
        pending = pool.submit(save, THRESHOLD | {"name": "Retirement race"}, "1")
        try:
            assert ready.wait(4)
            sql("-c", f"UPDATE registry_fields SET retired_at = now() WHERE project_id = {PROJECT} AND id = '{PRICE}'")
        finally:
            release.set()
        status(pending.result(timeout=6), 409, "alert_authority_changed")
    assert get(THRESHOLD) == original
    status(save(THRESHOLD, "1"), 422, "invalid_alert_rule")
    sql("-c", f"UPDATE registry_fields SET retired_at = NULL WHERE project_id = {PROJECT} AND id = '{PRICE}'")

    release.clear()
    ready.clear()
    with ThreadPoolExecutor(max_workers=1) as pool:
        pending = pool.submit(save, THRESHOLD | {"name": "Role race"}, "1")
        try:
            assert ready.wait(4)
            sql("-c", "UPDATE memberships SET role = 'viewer' " + membership)
        finally:
            release.set()
        status(pending.result(timeout=6), 403, "alert_edit_denied")
    assert get(THRESHOLD) == original
    sql("-c", "UPDATE memberships SET role = 'member' " + membership)

    with ThreadPoolExecutor(max_workers=2) as pool:
        replies = list(pool.map(lambda name: save(THRESHOLD | {"name": name}, "1"), ("One", "Two")))
    assert sorted(reply[0] for reply in replies) == [200, 409], replies
    status(next(reply for reply in replies if reply[0] == 409), 409, "alert_head_conflict")
    target = "/" + THRESHOLD["id"]
    assert status(request("GET", target + "/versions/1"), 200)[1] == original
    assert get(THRESHOLD)["version"] == "2"
    before = len(observed)
    status(save(THRESHOLD, "1"), 409, "alert_head_conflict")
    status(erase(THRESHOLD, "1"), 409, "alert_head_conflict")
    status(save(THRESHOLD), 409, "alert_head_conflict")
    assert len(observed) == before
    status(erase(THRESHOLD, "2"), 200)
    status(request("GET", target), 404, "alert_not_found")
    assert status(request("GET", target + "/versions/3"), 200)[1]["spec"] is None
    assert status(request("GET", target + "/versions/1"), 200)[1] == original
    status(save(THRESHOLD, "3"), 404, "alert_not_found")
    status(save(THRESHOLD), 409, "alert_head_conflict")
    listed = status(request("GET"), 200)[1]["rules"]
    assert {entry["spec"]["type"] for entry in listed} == {"change", "quota", "new_error_template", "drift"}
    print("PASS catalog and membership races, concurrent compare-and-swap, stale writes and tombstone history")

    # Same logical ID in both projects. The foreign history cannot be selected by a runtime role.
    foreign_rule = spec("drift", level="info")
    sql("-c", f"INSERT INTO memberships (org_id, user_id, role) VALUES ('{HIDDEN_ORG}', '{USER_ID}', 'member')")
    status(save(foreign_rule, project=FOREIGN), 201)
    sql("-c", f"DELETE FROM memberships WHERE org_id = '{HIDDEN_ORG}' AND user_id = '{USER_ID}'")
    status(request("GET", "/alr_drift/versions/1", project=FOREIGN), 404, "project_not_found")
    assert get(foreign_rule)["spec"]["level"] == "breaking"

    for role in ("bind_api", "bind_worker"):
        # RLS hides the other tenant even when IDs match, and scope is transaction-local.
        assert sql("-c", f"""
          BEGIN; SET LOCAL ROLE {role}; SET LOCAL bind.org_id = '{VISIBLE_ORG}'; SET LOCAL bind.project_id = '{PROJECT}';
          SELECT count(*) FROM alert_rule_versions WHERE project_id = {FOREIGN};
          SELECT count(*) FROM alert_rule_versions WHERE rule_id = 'alr_threshold';
          COMMIT; SET ROLE {role}; SELECT count(*) FROM alert_rule_versions;
        """) == "0\n3\n0"
        assert sql("-c", f"""
          SELECT NOT has_table_privilege('{role}', 'alert_rule_versions', 'UPDATE,DELETE,INSERT,TRUNCATE')
             AND NOT has_table_privilege('{role}', 'alert_rules', 'UPDATE,DELETE,INSERT,TRUNCATE')
        """) == "t"
    assert sql("-c", f"""
      SELECT string_agg(action || ':' || (metadata->>'version'), ',' ORDER BY created_at)
      FROM audit_log WHERE project_id = {PROJECT} AND target_id = 'alr_threshold'
    """) == "alert_rule.create:1,alert_rule.update:2,alert_rule.delete:3"
    assert sql("-c", f"""
      BEGIN;
      SET LOCAL ROLE bind_api;
      SET LOCAL bind.org_id = '{VISIBLE_ORG}';
      SET LOCAL bind.project_id = '{PROJECT}';
      SET LOCAL bind.user_id = '{USER_ID}';
      SELECT alert_publish_rule({FOREIGN}, 'alr_drift', 1, NULL, NULL, '{USER_ID}', 1, 0);
      COMMIT
    """) == "alert_edit_denied"

    append_deletion(sql, 100, "project")
    status(request("GET"), 404, "project_not_found")
    status(save(spec("drift", level="info") | {"id": "alr_projectGone"}), 404, "project_not_found")
    sql("-c", f"DELETE FROM projects WHERE id = {PROJECT}")
    assert sql("-c", f"SELECT count(*) FROM alert_rule_versions WHERE project_id = {PROJECT}") == "0"
    print("PASS PostgreSQL privileges and RLS, tenant-local IDs, chained audit and deletion authority")
    verify_limits(sql, save)


@contextmanager
def interrupt_cleanup():
    def terminate(signum, _):
        raise SystemExit(128 + signum)

    previous = signal.signal(signal.SIGTERM, terminate)
    try:
        yield
    finally:
        signal.signal(signal.SIGTERM, previous)


def provision_browser(sql):
    migrations = ROOT / "db/migrations/postgres"
    sql("-c", "CREATE ROLE bind_gateway LOGIN NOBYPASSRLS")
    names = ("project_deletion_requests", "alert_incidents", "notification_outbox",
             "notification_channel_authority", "alert_test_incidents")
    for name in names:
        migration, = migrations.glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)
    token = secrets.token_hex(32)
    sql("-c", f"""
      UPDATE memberships SET role = 'owner' WHERE (org_id, user_id) = ('{VISIBLE_ORG}', '{USER_ID}');
      INSERT INTO sessions (token_hash, user_id, authenticated_at, created_at, last_seen_at)
      VALUES (decode('{digest(token)}', 'hex'), '{USER_ID}', now(), now(), now());
    """)
    return "__Host-bind_session=" + token


def run_browser(work, origin, port, cookie):
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1",
        "-keyout", work / "browser.key", "-out", work / "browser.crt",
    ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
    web = ROOT / "web"
    subprocess.run([
        web / "node_modules/.bin/playwright", "test", "--config", "fixture/alert-test-fire.playwright.config.ts",
        "--output", work / "browser-results",
    ], cwd=web, env={
        **os.environ, "BIND_API_PROXY": f"http://127.0.0.1:{port}", "VITE_BIND_API_ORIGIN": "",
        "BIND_ALERT_FLOW_ORIGIN": origin, "BIND_ALERT_FLOW_COOKIE": cookie, "BIND_ALERT_FLOW_WORK": str(work),
        "BIND_ALERT_FLOW_PATH": "/acme/rollups/alerts", "BIND_ALERT_FLOW_PROJECT": EMPTY,
    }, check=True, timeout=120)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--browser", action="store_true", help="exercise create and test fire through the built app")
    args = parser.parse_args()
    password = secrets.token_hex(24)
    with interrupt_cleanup(), TemporaryDirectory(prefix="bind-t81-fixture-") as tmp:
        work = Path(tmp)
        api = work / "api"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api", "-o", api],
                       check=True, timeout=120)
        engine = native_clickhouse(work) if os.environ.get("CLICKHOUSE_BIN") else clickhouse()
        with database(work) as (url, sql), mock_email() as mail, engine as ch:
            print(f"PostgreSQL {sql('-c', 'SHOW server_version')} / ClickHouse {ch.execute('SELECT version()')}")
            provision(sql)
            now = datetime.now(timezone.utc).replace(second=0, microsecond=0)
            fixtures(ch, sql, now - timedelta(minutes=3), password)
            apply_dashboard_migrations(sql)
            migration, = (ROOT / "db/migrations/postgres").glob("*_alert_rules.up.sql")
            rollback = migration.with_name(migration.name.replace(".up.", ".down."))
            sql("-1", "-f", migration, "-f", rollback, "-f", migration)
            assert sql("-c", "SELECT count(*) FROM alert_rules") == "0"
            origin = f"https://127.0.0.1:{open_port()}" if args.browser else ORIGIN
            (work / "email_api_key").write_text("fixture-server-token\n")
            mail.release.set()
            env = {name: value for name, value in os.environ.items() if not name.startswith("BIND_")}
            env.update({
                "CREDENTIALS_DIRECTORY": str(work), "BIND_AUTH_DATABASE_URL": url.replace("//postgres@", "//bind_api@"),
                "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE), "BIND_AUTH_EMAIL_SENDER": "login@bind.example",
                "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example", "BIND_AUTH_CLIENT_IP_HEADER": CLIENT_HEADER,
                "BIND_AUTH_POSTMARK_ENDPOINT": f"http://127.0.0.1:{mail.server_port}/email", "BIND_APP_ORIGIN": origin,
                "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576",
            })
            samples = QuerySamples(ch)
            with reader_witness(samples) as (endpoint, observed, ready, release):
                env["BIND_CLICKHOUSE_URL"] = endpoint
                port = open_port()
                if args.browser:
                    cookie = provision_browser(sql)
                    (work / "clickhouse_password").write_text(password + "\n")
                    with api_process(api, env, port):
                        status(call(port, "GET", SESSION, cookie=cookie, origin=origin), 200)
                        run_browser(work, origin, port, cookie)
                        assert observed and all(call[1]["SQL_bind_project"] == EMPTY for call in observed), observed
                        assert sql("-c", f"SELECT count(*) FROM alert_test_incidents WHERE project_id = {EMPTY}") == "2"
                        assert sql("-c", f"SELECT count(*) FROM notification_outbox WHERE project_id = {EMPTY} "
                                         "AND kind = 'test' AND payload->'test' = 'true'::jsonb") == "2"
                        assert sql("-c", "SELECT count(*) FROM incidents") == "0"
                    print("PASS built app creates and test-fires real rules with isolated test outbox notices")
                    return
                with api_process(api, env, port):
                    cookie, csrf = login(port, mail)
                    status(call(port, "POST", path(), {"expected_version": None, "spec": THRESHOLD},
                                cookie=cookie, csrf=csrf), 503, "alert_unavailable")
                    assert not observed and sql("-c", "SELECT count(*) FROM alert_rule_versions") == "0"
                (work / "clickhouse_password").write_text(password + "\n")
                with api_process(api, env, port):
                    verify(port, cookie, csrf, sql, observed, ready, release, samples)
            sql("-1", "-f", rollback)
            assert sql("-c", "SELECT to_regclass('alert_rules') IS NULL AND "
                             "to_regclass('alert_rule_versions') IS NULL") == "t"
            print("PASS missing reader fails closed and migration rolls back and reapplies")


if __name__ == "__main__":
    main()
