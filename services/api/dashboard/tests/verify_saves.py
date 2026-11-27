#!/usr/bin/env python3
"""Verify authenticated saves and publication races with disposable databases."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from copy import deepcopy
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Event, Thread
from urllib.parse import parse_qsl, urlencode, urlsplit

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(HERE.parents[1] / "dashboard_query/tests"))
from verify import EVENT, PLAN, PRICE, order_query, prepare_registry, seed_events
from verify_logs import (
    CLIENT_HEADER, FOREIGN, ORIGIN, PROJECT, RESTRICTED, ROOT, TEMPLATE, USER_ID, VISIBLE_ORG,
    api_process, append_deletion, call, clickhouse, cors, database, login, mock_email, open_port,
    provision, seed, status,
)
from native_clickhouse import native_clickhouse


@contextmanager
def reader_witness(engine):
    ready, release = Event(), Event()
    observed = []

    class Reader(BaseHTTPRequestHandler):
        def do_POST(self):
            query = self.rfile.read(int(self.headers["Content-Length"])).decode()
            params = dict(parse_qsl(urlsplit(self.path).query))
            code, payload, _ = engine.raw(query, params=params,
                                          user=self.headers.get("X-ClickHouse-User"),
                                          password=self.headers.get("X-ClickHouse-Key"))
            observed.append((self.headers.get("X-ClickHouse-User"), params, code))
            if not release.is_set():
                ready.set()
                release.wait(4)
            body = payload.encode()
            self.send_response(code)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    release.set()
    with ThreadingHTTPServer(("127.0.0.1", 0), Reader) as server:
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}", observed, ready, release
        finally:
            release.set()
            server.shutdown()
            thread.join()


def apply_dashboard_migrations(sql):
    migrations = ROOT / "db/migrations/postgres"
    revisions, = migrations.glob("*_dashboard_revisions.up.sql")
    authority, = migrations.glob("*_dashboard_save_authority.up.sql")
    sql("-1", "-f", revisions)
    sql("-1", "-f", authority)
    sql("-1", "-f", authority.with_name(authority.name.replace(".up.", ".down.")))
    sql("-1", "-f", authority)
    audit, = migrations.glob("*_dashboard_revert_audit.up.sql")
    sql("-1", "-f", audit)
    sql("-1", "-f", audit.with_name(audit.name.replace(".up.", ".down.")))
    sql("-1", "-f", audit)


def verify_annotations(port, cookie, sql, current):
    migrations = ROOT / "db/migrations/postgres"
    publication, = migrations.glob("*_registry_parser_publication_time.up.sql")
    deploys, = migrations.glob("*_deploy_release_observation.up.sql")
    rules, = migrations.glob("*_alert_rules.up.sql")
    incidents, = migrations.glob("*_alert_incidents.up.sql")
    sql("-1", "-f", rules, "-f", publication, "-f", incidents, "-f", deploys)
    stamp = current + timedelta(minutes=1, microseconds=123456)
    opened_at = current - timedelta(minutes=1, microseconds=123456)
    sql("-c", f"""
      UPDATE registry_parser_specs SET published_at = '{stamp.isoformat()}'::timestamptz
      WHERE project_id = {PROJECT} AND template_id = 'tpl_Orders' AND version = 2;
      INSERT INTO deploys (project_id, occurred_at, service, release, origin)
      VALUES ({PROJECT}, '{stamp.isoformat()}', 'checkout', 'v1', 'first_release_record'),
             ({FOREIGN}, '{stamp.isoformat()}', 'checkout', 'v2', 'first_release_record');
      INSERT INTO alert_rules VALUES ({PROJECT}, 'alr_Checkout', 1);
      INSERT INTO alert_rule_versions (project_id, rule_id, version, spec, validation, actor_user_id)
      VALUES ({PROJECT}, 'alr_Checkout', 1, '{{"id":"alr_Checkout","spec_version":1,
        "name":"Checkout latency","enabled":true,"type":"threshold","incident_per":"rule","severity":"warning",
        "query":{{"kind":"scalar","source":{{"event":"{EVENT}"}}}}}}', '{{"execution":"measured"}}', '{USER_ID}');
    """)
    observation = json.loads(sql("-c", f"""
      BEGIN;
      SET LOCAL ROLE bind_worker;
      SET LOCAL bind.org_id = '{VISIBLE_ORG}';
      SET LOCAL bind.project_id = '{PROJECT}';
      SELECT public.alert_observe_incident({PROJECT}, 'alr_Checkout', 1,
        (SELECT epoch FROM public.deletion_read_snapshot({PROJECT})), '', '{opened_at.isoformat()}',
        'firing', 9, '{{}}');
      COMMIT;
    """))
    assert observation["status"] == "applied", observation
    params = "?" + urlencode({"from": current.isoformat(), "until": (current + timedelta(hours=1)).isoformat(),
                              "event_types": EVENT})
    path = f"/v1/projects/{PROJECT}/annotations" + params
    status(call(port, "GET", path), 401, "unauthenticated")
    status(call(port, "GET", f"/v1/projects/{FOREIGN}/annotations" + params, cookie=cookie), 404, "project_not_found")
    _, result = status(call(port, "GET", path, cookie=cookie), 200)
    row, = result["annotations"]
    assert not result["truncated"] and row["kind"] == "parser_changes" and row["eventTypes"] == [EVENT], result
    assert row["specVersion"] == 2 and row["timestamp"] == stamp.isoformat().replace("+00:00", "Z"), row
    _, mixed = status(call(port, "GET", path + "&sources=alerts,deploys,parser_changes", cookie=cookie), 200)
    alert, deploy, parser = mixed["annotations"]
    assert parser == row and not mixed["truncated"], mixed
    assert deploy["kind"] == "deploys" and deploy["origin"] == "first_release_record", deploy
    assert deploy["service"] == "checkout" and deploy["release"] == "v1" and deploy["timestamp"] == row["timestamp"], deploy
    assert alert["id"] == "alerts:" + observation["incident_id"] and alert["ruleName"] == "Checkout latency", alert
    assert alert["openedAt"] == opened_at.isoformat().replace("+00:00", "Z") and alert["resolvedAt"] is None, alert
    print("PASS assembled authenticated incident, deploy and parser annotations, exact timestamps and foreign refusal")


def fixture(current):
    schema = ROOT / "lib/query/schema/fixtures/valid"
    item = json.loads((schema / "item-section7-timeseries.json").read_text())
    item.pop("provenance")
    item["ownership"]["origin"] = "user"
    item["query"] = order_query(current - timedelta(hours=1), current + timedelta(hours=1))
    item["query"]["measures"] = [{"name": "revenue", "agg": "sum", "field": PRICE}]
    scalar = json.loads((schema / "item-metric-tile-scalar.json").read_text())
    scalar["ownership"]["origin"] = "user"
    scalar.pop("provenance", None)
    scalar["query"] = deepcopy(item["query"])
    scalar["query"]["kind"] = "scalar"
    scalar["query"]["time"].pop("interval")
    snapshot = {
        "spec_version": 1, "items": [item, scalar],
        "pages": [{"id": "pg_Overview", "title": "Overview", "sections": [{
            "id": "sec_Main", "title": "Sales", "items": [item["id"], scalar["id"]],
        }]}],
    }
    return snapshot


def verify(port, cookie, csrf, sql, current, observed, ready, release):
    path = f"/v1/projects/{PROJECT}/dashboard"
    candidate = fixture(current)
    membership = f"WHERE org_id = '{VISIBLE_ORG}' AND user_id = '{USER_ID}'"
    field = f"WHERE project_id = {PROJECT} AND id = '{PRICE}'"

    def save(snapshot=candidate, expected=None, route=path, **options):
        body = {"expected_revision": expected, "snapshot": snapshot}
        return call(port, "POST", route, body, **({"cookie": cookie, "csrf": csrf} | options))

    def stored():
        return sql("-c", f"""
          SELECT (SELECT head_revision FROM dashboards WHERE project_id = {PROJECT}),
                 (SELECT count(*) FROM dashboard_revisions),
                 (SELECT count(*) FROM dashboard_changelog)
        """)

    status(save(cookie=None), 401, "unauthenticated")
    status(call(port, "GET", path + "/catalog"), 401, "unauthenticated")
    status(save(csrf="wrong"), 403, "csrf_mismatch")
    status(save(origin="https://other.bind.example"), 403, "origin_mismatch")
    for blocked in (FOREIGN, RESTRICTED):
        status(save(route=f"/v1/projects/{blocked}/dashboard"), 404, "project_not_found")
        status(call(port, "GET", f"/v1/projects/{blocked}/dashboard/catalog", cookie=cookie),
               404, "project_not_found")
    for invalid in (0, "01", "9223372036854775808"):
        status(save(expected=invalid), 400, "invalid_dashboard_save")
    sql("-c", f"UPDATE memberships SET role = 'viewer' {membership}")
    status(save(), 403, "dashboard_edit_denied")
    status(call(port, "GET", path + "/catalog", cookie=cookie), 403, "dashboard_edit_denied")
    _, viewer_head = status(call(port, "GET", path, cookie=cookie), 200)
    assert viewer_head["revision"] is None and viewer_head["can_edit"] is False
    sql("-c", f"UPDATE memberships SET role = 'member' {membership}")
    _, editor_head = status(call(port, "GET", path, cookie=cookie), 200)
    assert editor_head["revision"] is None and editor_head["can_edit"] is True
    _, catalog = status(call(port, "GET", path + "/catalog", cookie=cookie), 200)
    fields = {field["id"]: field for event in catalog["events"] for field in event["fields"]}
    assert fields[PRICE]["type"] in ("number", "money") and not fields[PRICE]["retired"]
    assert fields["fld_Retired"]["retired"] and not any("sampleValues" in field for field in fields.values())
    print("PASS dashboard edit permission and project-scoped editor catalog")
    retired = deepcopy(candidate)
    retired["items"][0]["query"]["measures"][0]["field"] = "fld_Retired"
    _, denied = status(save(retired), 422, "dashboard_save_invalid_snapshot")
    assert "fld_Retired" in denied["error"]["fix"], denied
    assert not observed and stored() == "|0|0", (observed, stored())
    print("PASS authorization, CSRF, closed input and retired fields before ClickHouse")

    headers, first = status(save(), 200)
    cors(headers)
    assert first == {"revision": "1"} and stored() == "1|1|1"
    assert len(observed) == 2
    assert all(user == "bind_dash" and code == 200 and params["SQL_bind_project"] == PROJECT
               and params["readonly"] == "1" for user, params, code in observed)
    saved = json.loads(sql("-c", f"SELECT snapshot FROM dashboard_revisions WHERE project_id = {PROJECT}"))
    for item in saved["items"]:
        query, = item["validation"]["queries"]
        assert 0 < len(query["sample_rows"]) <= 10 and query["rows_read"] > 0, query
        assert sum(int(row["m0"]) for row in query["sample_rows"] if row["m0"] is not None) == 9007199254741052
    _, read = status(call(port, "GET", path, cookie=cookie), 200)
    assert read["revision"] == "1" and read["snapshot"]["items"] == candidate["items"]
    _, changelog = status(call(port, "GET", path + "/changelog", cookie=cookie), 200)
    entry, = changelog["entries"]
    assert entry["actor"] == {"kind": "user", "id": USER_ID} and entry["trigger"] == "manual_edit"
    assert [change["op"] for change in entry["changes"]] == ["add_item", "add_item", "add_page"]
    print("PASS scoped live Series and scalar reads, samples and immutable revision/changelog")

    edited = deepcopy(candidate)
    edited["pages"][0]["title"] = "Commerce"
    assert status(save(edited, "1"), 200)[1] == {"revision": "2"}
    status(save(expected="1"), 409, "dashboard_save_stale_head")
    assert stored() == "2|2|2"
    assert sql("-c", "SELECT changes->0->>'op' FROM dashboard_changelog WHERE revision = 2") == "change_page"

    def race(mutate, expected_status, expected_code):
        ready.clear()
        release.clear()
        with ThreadPoolExecutor(max_workers=1) as requests:
            pending = requests.submit(save, edited, "2")
            try:
                assert ready.wait(3), "no completed database read reached the witness"
                mutate()
            finally:
                release.set()
            status(pending.result(timeout=5), expected_status, expected_code)
        assert stored() == "2|2|2"

    race(lambda: sql("-c", f"UPDATE registry_fields SET retired_at = now() {field}"),
         409, "dashboard_save_authority_changed")
    sql("-c", f"UPDATE registry_fields SET retired_at = NULL {field}")
    race(lambda: sql("-c", f"UPDATE memberships SET role = 'viewer' {membership}"),
         403, "dashboard_edit_denied")
    sql("-c", f"UPDATE memberships SET role = 'member' {membership}")
    race(lambda: append_deletion(sql, 2, "record_ids", [5]), 409, "dashboard_save_authority_changed")
    race(lambda: sql("-c", f"DELETE FROM sessions WHERE user_id = '{USER_ID}'"), 401, "unauthenticated")
    print("PASS stale head and in-flight registry, membership, deletion and session changes")


def verify_reverts(port, cookie, csrf, sql, current, observed, ready, release):
    path = f"/v1/projects/{PROJECT}/dashboard"
    candidate = fixture(current)
    item, restored_item = candidate["items"]
    changed = deepcopy(candidate)
    changed["items"] = [dict(item, title="Renamed by agent")]
    changed["pages"][0]["title"] = "Commerce"
    changed["pages"][0]["sections"][0]["items"] = [item["id"]]
    agent_snapshot = deepcopy(changed)
    agent_snapshot["items"][0]["validation"] = {"sample_rows": [{"m0": "obsolete"}]}
    sql("-c", f"""
      SET LOCAL bind.project_id = '{PROJECT}';
      SET LOCAL ROLE bind_worker;
      SELECT public.dashboard_publish_revision({PROJECT}, 2, $spec${json.dumps(agent_snapshot)}$spec$,
        'agent', 'run_Test', 'scheduled', 'Agent changed two items', '[]');
    """)
    changed["pages"][0]["title"] = "Later user page name"
    assert status(call(port, "POST", path, {"expected_revision": "3", "snapshot": changed},
                       cookie=cookie, csrf=csrf), 200)[1] == {"revision": "4"}

    def revert(expected="4", target="3", *, project=PROJECT, body=None, **options):
        route = f"/v1/projects/{project}/dashboard/changelog/{target}/revert"
        payload = {"expected_revision": expected} if body is None else body
        return call(port, "POST", route, payload, **({"cookie": cookie, "csrf": csrf,
                    "headers": {"User-Agent": "Dashboard revert fixture"}} | options))

    def audit_count():
        return sql("-c", "SELECT count(*) FROM audit_log WHERE action = 'dashboard.revert'")

    def history(before):
        return sql("-c", f"""
          SELECT jsonb_agg(snapshot ORDER BY revision) FROM dashboard_revisions
          WHERE project_id = {PROJECT} AND revision < {before}
        """)

    def head():
        return sql("-c", f"SELECT head_revision FROM dashboards WHERE project_id = {PROJECT}")

    original = history(5)
    baseline = len(observed)
    status(revert(cookie=None), 401, "unauthenticated")
    status(revert(csrf="wrong"), 403, "csrf_mismatch")
    status(revert(project=FOREIGN), 404, "project_not_found")
    status(revert(target="99"), 404, "dashboard_revert_not_found")
    status(revert(expected="3"), 409, "dashboard_revert_stale_head")
    status(revert(body={"expected_revision": "4", "snapshot": {}}), 400, "invalid_dashboard_revert")
    member = f"WHERE org_id = '{VISIBLE_ORG}' AND user_id = '{USER_ID}'"
    sql("-c", f"UPDATE memberships SET role = 'viewer' {member}")
    status(revert(), 403, "dashboard_edit_denied")
    sql("-c", f"UPDATE memberships SET role = 'member' {member}")
    field = f"WHERE project_id = {PROJECT} AND id = '{PRICE}'"
    sql("-c", f"UPDATE registry_fields SET retired_at = now() {field}")
    status(revert(), 422, "dashboard_save_invalid_snapshot")
    sql("-c", f"UPDATE registry_fields SET retired_at = NULL {field}")
    assert len(observed) == baseline and head() == "4" and audit_count() == "0"

    def concurrent_publish():
        sql("-c", f"""
          SET LOCAL bind.project_id = '{PROJECT}';
          SET LOCAL ROLE bind_worker;
          SELECT public.dashboard_publish_revision({PROJECT}, 4, snapshot,
            'user', '{USER_ID}', 'manual_edit', 'Concurrent publish', '[]')
          FROM dashboard_revisions WHERE project_id = {PROJECT} AND revision = 4
        """)

    def race(mutate, code):
        ready.clear()
        release.clear()
        with ThreadPoolExecutor(max_workers=1) as requests:
            pending = requests.submit(revert)
            try:
                assert ready.wait(3), "no completed revert query reached the witness"
                mutate()
            finally:
                release.set()
            status(pending.result(timeout=5), 409, code)
        assert audit_count() == "0"

    race(lambda: append_deletion(sql, 3, "record_ids", [9]), "dashboard_save_authority_changed")
    assert head() == "4"
    race(concurrent_publish, "dashboard_revert_stale_head")
    assert head() == "5"
    sql("-c", """
      CREATE FUNCTION reject_revert_audit() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.action = 'dashboard.revert' THEN RAISE EXCEPTION 'fixture audit unavailable'; END IF;
        RETURN NEW;
      END;
      $$;
      CREATE TRIGGER reject_revert_audit BEFORE INSERT ON audit_log
      FOR EACH ROW EXECUTE FUNCTION reject_revert_audit();
    """)
    status(revert("5"), 503, "dashboard_save_unavailable")
    assert head() == "5" and audit_count() == "0"
    sql("-c", "DROP TRIGGER reject_revert_audit ON audit_log")
    assert status(revert("5"), 200)[1] == {"revision": "6"}
    _, result = status(call(port, "GET", path, cookie=cookie), 200)
    assert result["revision"] == "6"
    assert result["snapshot"]["items"] == [item, restored_item]
    assert result["snapshot"]["pages"][0]["title"] == "Later user page name"
    saved = json.loads(sql("-c", f"SELECT snapshot FROM dashboard_revisions WHERE project_id = {PROJECT} AND revision = 6"))
    for spec in saved["items"]:
        evidence, = spec["validation"]["queries"]
        assert evidence["rows_read"] > 0
        assert sum(int(row["m0"]) for row in evidence["sample_rows"] if row["m0"] is not None) == 57
    assert history(5) == original
    assert sql("-c", f"""
      SELECT org_id, project_id, actor_id, target_id, host(client_address), user_agent,
             metadata->>'published_revision' FROM audit_log WHERE action = 'dashboard.revert'
    """) == f"{VISIBLE_ORG}|{PROJECT}|{USER_ID}|3|198.51.100.1|Dashboard revert fixture|6"
    assert sql("-c", f"""
      SET LOCAL ROLE bind_worker;
      SET LOCAL bind.project_id = '{PROJECT}';
      SELECT source.actor_id, undo.revision, undo.base_revision
      FROM dashboard_changelog undo JOIN dashboard_changelog source
        ON (source.project_id, source.revision) = (undo.project_id, undo.reverts_revision)
      WHERE undo.trigger = 'revert' AND source.actor_kind = 'agent'
    """) == "run_Test|6|5"
    baseline = len(observed)
    _, conflict = status(revert("6"), 409, "dashboard_revert_conflict")
    assert "/items/" in conflict["error"]["fix"], conflict
    assert head() == "6" and audit_count() == "1" and len(observed) == baseline
    print("PASS authenticated revert restores items, regenerates evidence and preserves a later edit")
    print("PASS revert audit and agent signal, stale-head and journal races, and audit rollback")


def verify_breakdown_save(port, cookie, csrf, sql, current):
    candidate = fixture(current)
    base = ROOT / "lib/query/schema/fixtures/valid"
    items = []
    time = {"from": (current - timedelta(hours=1)).isoformat(),
            "until": (current + timedelta(hours=1)).isoformat()}
    for primitive, groups, limit, other in (("bar", [PLAN], 1, True),
                                            ("heatmap", ["env", "severity"], 50, False)):
        item = json.loads((base / f"item-{primitive}.json").read_text())
        item["ownership"]["origin"] = "user"
        item["query"] = {
            "kind": "breakdown", "source": {"event": EVENT}, "group_by": groups, "time": time,
            "limit": limit, "other_bucket": other,
            "measures": [{"name": "revenue", "agg": "sum", "field": PRICE}],
        }
        if primitive == "bar":
            item["config"]["limit"] = limit
        else:
            item["config"]["x"], item["config"]["y"] = groups
        items.append(item)
    candidate["items"] = items
    candidate["pages"][0]["sections"][0]["items"] = [item["id"] for item in items]
    path = f"/v1/projects/{PROJECT}/dashboard"
    body = {"expected_revision": "6", "snapshot": candidate}
    response = status(call(port, "POST", path, body, cookie=cookie, csrf=csrf), 200)[1]
    assert response == {"revision": "7"}
    saved = json.loads(sql("-c", f"SELECT snapshot FROM dashboard_revisions WHERE project_id = {PROJECT} AND revision = 7"))
    bar, heatmap = [item["validation"]["queries"][0]["sample_rows"] for item in saved["items"]]
    assert [(row["d0"], row["is_other"], int(row["m0"])) for row in bar] == [
        ("growth", False, 42), (None, True, 15),
    ], bar
    assert [(row["d0"], row["d1"], int(row["m0"])) for row in heatmap] == [("production", 17, 57)], heatmap
    print("PASS saved bar and heatmap with live scoped breakdown evidence")

def verify_distribution(port, cookie, csrf, sql, current, observed):
    path = f"/v1/projects/{PROJECT}/dashboard"
    time = {"from": (current - timedelta(days=15)).isoformat(),
            "until": (current + timedelta(hours=1)).isoformat(), "compare": "previous_period"}
    query = {
        "kind": "distribution", "source": {"event": EVENT}, "field": PRICE, "time": time,
        "buckets": 200, "percentiles": ["p95", "p25"],
        "filters": [{"field": "env", "op": "eq", "value": "production"}],
    }

    def read(body):
        return call(port, "POST", path + "/query", body, cookie=cookie, csrf=csrf)

    before = len(observed)
    for bad in (
        query | {"buckets": 201}, query | {"buckets": 2.5}, query | {"percentiles": ["p50", "p50"]},
        query | {"source": {"scope": "project"}}, query | {"field": "fld_Foreign"},
        query | {"field": "fld_Retired"}, query | {"field": PLAN},
        query | {"time": time | {"interval": "1d"}}, query | {"unexpected": True},
    ):
        status(read(bad), 400, "invalid_dashboard_query")
    missing_time = {key: value for key, value in query.items() if key != "time"}
    status(read(missing_time), 400, "invalid_dashboard_query")
    assert len(observed) == before, observed[before:]
    _, result = status(read(query), 200)
    assert result["percentiles"] == [95, 25]
    assert int(result["current"]["sample_count"]) == int(result["current"]["row_count"]) == 2
    assert int(result["current"]["missing_count"]) == 0
    assert result["current"]["quantiles"][0] > result["current"]["quantiles"][1], result
    assert sum(bucket[2] for bucket in result["current"]["histogram"]) == 2, result
    assert result["previous"]["quantiles"] == [10, 10] and int(result["previous"]["sample_count"]) == 1
    assert observed[-1][2] == 200 and observed[-1][1]["SQL_bind_project"] == PROJECT
    _, filtered = status(read(query | {"filters": [{"field": PLAN, "op": "eq", "value": "growth"}]}), 200)
    assert filtered["current"]["quantiles"] == [42, 42] and filtered["previous"]["histogram"] == []
    _, empty = status(read(query | {"filters": [{"field": "env", "op": "eq", "value": "unseen"}]}), 200)
    assert empty["current"]["histogram"] == empty["previous"]["quantiles"] == []

    item = json.loads((ROOT / "lib/query/schema/fixtures/valid/item-distribution.json").read_text())
    item["ownership"]["origin"] = "user"
    item["query"] = query
    candidate = fixture(current)
    candidate["items"] = [item]
    candidate["pages"][0]["sections"][0]["items"] = [item["id"]]
    assert status(call(port, "POST", path, {"expected_revision": "7", "snapshot": candidate},
                       cookie=cookie, csrf=csrf), 200)[1] == {"revision": "8"}
    saved = json.loads(sql("-c", f"SELECT snapshot FROM dashboard_revisions WHERE project_id = {PROJECT} AND revision = 8"))
    evidence, = saved["items"][0]["validation"]["queries"]
    assert [r["period"] for r in evidence["sample_rows"]] == [0, 1], evidence
    assert [int(r["sample_count"]) for r in evidence["sample_rows"]] == [2, 1], evidence
    print("PASS distribution authorization, era filters, prior period, empty results and saved evidence")


def verify_event_rows(port, cookie, csrf, sql, current, observed, ch, ids):
    path = f"/v1/projects/{PROJECT}/dashboard"
    event_id, template_id, _, _ = ids
    stamp = current.strftime("%Y-%m-%d %H:%M:%S")
    control = {"ts": stamp, "ingest_ts": stamp, "retention_days": 396, "project_id": int(PROJECT),
               "event_id": event_id, "template_id": template_id, "parser_version": 1, "rec_seq": 63,
               "service": "checkout", "i01": 9007199254740997}
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, [
        control, control | {"rec_seq": 64, "ts": stamp + ".001", "i01": 12345},
    ])), user="logs_seed")
    columns = ["ts", "event", "service", PRICE, PLAN, "actor"]
    time = {"from": current.isoformat(), "until": (current + timedelta(milliseconds=1)).isoformat()}
    query = {"kind": "rows", "source": {"event": EVENT}, "fields": columns, "time": time, "limit": 10000,
             "sort": {"field": PRICE, "direction": "desc"}}

    def read(body):
        return call(port, "POST", path + "/query", body, cookie=cookie, csrf=csrf)

    before = len(observed)
    for bad in (
        query | {"limit": 10001}, query | {"limit": 2.5}, query | {"fields": []},
        query | {"fields": ["ts", "ts"]}, query | {"fields": ["project_id"]},
        query | {"fields": [PRICE, "fld_Foreign"]}, query | {"fields": ["fld_Retired"]},
        query | {"sort": {"field": "fld_Foreign", "direction": "desc"}},
        query | {"sort": {"field": "ts", "direction": "reverse"}},
        query | {"time": time | {"compare": "previous_period"}}, query | {"source": {"scope": "project"}},
    ):
        status(read(bad), 400, "invalid_dashboard_query")
    assert len(observed) == before, observed[before:]
    _, result = status(read(query), 200)
    assert result["columns"] == columns and result["sort"] == query["sort"] and result["row_count"] == 3, result
    assert [row[PRICE] for row in result["rows"]] == ["9007199254740997", "42", "15"], result
    ts_ns = str(int(current.timestamp()) * 1_000_000_000)
    assert result["window"] == {"from_ns": ts_ns, "until_ns": str(int(ts_ns) + 1_000_000)}, result
    for row in result["rows"]:
        assert set(row) == set(columns) and row["event"] == EVENT and row["ts"] == ts_ns and row["service"] == "checkout"
    assert [row[PLAN] for row in result["rows"]] == [None, "growth", None]
    assert observed[-1][1]["SQL_bind_project"] == PROJECT and observed[-1][2] == 200
    _, ascending = status(read(query | {"sort": {"field": "ts", "direction": "asc"}}), 200)
    assert [row[PRICE] for row in ascending["rows"]] == ["42", "15", "9007199254740997"]
    _, filtered = status(read(query | {
        "fields": ["service"], "limit": 1, "filters": [{"field": PLAN, "op": "eq", "value": "growth"}],
    }), 200)
    assert filtered["rows"] == [{"service": "checkout"}], filtered
    _, empty = status(read(query | {"filters": [{"field": "env", "op": "eq", "value": "unseen"}]}), 200)
    assert empty["rows"] == [] and empty["row_count"] == 0

    item = json.loads((ROOT / "lib/query/schema/fixtures/valid/item-table-rows.json").read_text())
    item["query"] = query
    item["config"]["columns"] = [{"key": "ts", "label": "Time", "format": "timestamp"},
                                 {"key": PRICE, "label": "Amount", "format": "integer"}]
    item["config"].pop("sort")
    candidate = fixture(current)
    candidate["items"] = [item]
    candidate["pages"][0]["sections"][0]["items"] = [item["id"]]
    assert status(call(port, "POST", path, {"expected_revision": "8", "snapshot": candidate},
                       cookie=cookie, csrf=csrf), 200)[1] == {"revision": "9"}
    saved = json.loads(sql("-c", f"SELECT snapshot FROM dashboard_revisions WHERE project_id = {PROJECT} AND revision = 9"))
    evidence, = saved["items"][0]["validation"]["queries"]
    assert evidence["sample_rows"] == result["rows"], evidence
    print("PASS rows authorized projection, exact ordered values, tied timestamps, filters and saved evidence")


def verify_log_stream(port, cookie, csrf, sql, current, base):
    path = f"/v1/projects/{PROJECT}/dashboard"
    item = json.loads((ROOT / "lib/query/schema/fixtures/valid/item-log-stream.json").read_text())
    item["ownership"]["origin"] = "user"
    item["query"] = {"kind": "logs", "text": "restart timeout", "limit": 1,
                     "time": {"from_ns": str(base + 1), "until_ns": str(base + 3)}}
    candidate = fixture(current)
    candidate["items"] = [item]
    candidate["pages"][0]["sections"][0]["items"] = [item["id"]]
    request = {"expected_revision": "9", "snapshot": candidate}
    got = status(call(port, "POST", path, request, cookie=cookie, csrf=csrf), 200)[1]
    assert got == {"revision": "10"}, got
    scoped = f"/v1/projects/{PROJECT}/logs/query"
    _, first = status(call(port, "POST", scoped, item["query"], cookie=cookie, csrf=csrf), 200)
    assert first["next_cursor"]["rec_seq"] == str(2**64 - 1) and len(first["rows"]) == 1, first
    assert "inspection" not in first, first
    body = {"kind": "logs", "text": "restart timeout", "limit": 1,
            **item["query"]["time"], "page_after": first["next_cursor"]}
    _, older = status(call(port, "POST", scoped, body, cookie=cookie, csrf=csrf), 200)
    assert older["rows"][0]["rec_seq"] == str(2**64 - 2) and older["next_cursor"] is None, older
    _, inspected = status(call(port, "POST", scoped + "?inspect=1", body, cookie=cookie, csrf=csrf), 200)
    inspection = inspected.pop("inspection")
    assert inspected == older and inspection["row_count"] == 1 and inspection["cache_hit"] is False, inspection
    assert "FROM bind.logs" in inspection["sql"] and "restart timeout" not in inspection["sql"], inspection
    assert "rec_seq NOT IN {excluded_records:Array(UInt64)}" in inspection["sql"], inspection
    status(call(port, "POST", f"/v1/projects/{FOREIGN}/logs/query?inspect=1", body, cookie=cookie, csrf=csrf),
           404, "project_not_found")
    saved = json.loads(sql("-c", f"SELECT snapshot FROM dashboard_revisions WHERE project_id = {PROJECT} AND revision = 10"))
    evidence, = saved["items"][0]["validation"]["queries"]
    expected = [{key: value.replace("\x00", "␀") if isinstance(value, str) else value
                 for key, value in row.items()} for row in first["rows"]]
    assert "\x00" in first["rows"][0]["body"] and evidence["sample_rows"] == expected, evidence
    print("PASS saved log stream, exact history cursor and validation samples")


def verify_entity_timeline(port, cookie, csrf, sql, current, observed, ch, ids):
    path = f"/v1/projects/{PROJECT}/dashboard"
    event, template, _, pending = ids
    stamp = current.strftime("%Y-%m-%d %H:%M:%S")
    sql("-c", f"""
      INSERT INTO registry_event_types (project_id, id, name) VALUES ({PROJECT}, 'evt_Later', 'order.shipped');
      INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot, entity_id)
        VALUES ({PROJECT}, 'fld_LaterAccount', 'evt_Later', 'account_id', 'string', 'account', 'ent_Timeline');
    """)
    shipped = int(sql("-c", f"SELECT storage_id FROM registry_event_types WHERE project_id = {PROJECT} AND id = 'evt_Later'"))
    max_seq = 2**64 - 1
    identity = "acct_timeline"
    base = {"ts": stamp, "ingest_ts": stamp, "retention_days": 396, "project_id": int(PROJECT),
            "event_id": event, "template_id": template, "parser_version": 1,
            "service": "checkout", "env": "production", "account": identity, "severity": 9}
    rows = [
        base | {"rec_seq": max_seq, "event_id": shipped, "service": "shipping\x00dock"},
        base | {"rec_seq": max_seq - 1, "i01": 41},
        base | {"rec_seq": 3, "service": "journal-deleted"},
        base | {"rec_seq": 73, "gen": pending, "parser_version": 2, "service": "pending"},
        base | {"rec_seq": 74, "project_id": int(FOREIGN), "service": "foreign"},
        base | {"rec_seq": 75, "account": "other-account", "service": "different-account"},
    ]
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)), user="logs_seed")
    time = {"from": current.isoformat(), "until": (current + timedelta(seconds=1)).isoformat()}
    query = {"kind": "entity_timeline", "source": {"events": [EVENT, "evt_Later"]}, "entity": "account",
             "entity_value": identity, "filters": [{"field": "env", "op": "eq", "value": "production"}],
             "time": time, "order": "desc", "limit": 1}

    def read(body):
        return call(port, "POST", path + "/query", body, cookie=cookie, csrf=csrf)

    before = len(observed)
    for bad in (
        query | {"entity_value": ""}, query | {"entity": "ent_Foreign"}, query | {"limit": 1001},
        query | {"source": {"events": [EVENT, "evt_Foreign"]}},
        query | {"filters": [{"field": "fld_Retired", "op": "exists"}]},
        query | {"page_after": None},
        {"query": query, "page_after": {"ts_ms": str(int(current.timestamp() * 1000)), "rec_seq": max_seq}},
    ):
        status(read(bad), 400, "invalid_dashboard_query")
    assert len(observed) == before, observed[before:]
    _, first = status(read(query), 200)
    assert [row["event"] for row in first["events"]] == ["evt_Later"], first
    statement = first["inspection"]["sql"]
    assert "FROM bind.events" in statement and identity not in statement and "production" not in statement, statement
    assert "rec_seq NOT IN {excluded_records:Array(UInt64)}" in statement, statement
    assert "rec_seq NOT IN (" not in statement and first["inspection"]["row_count"] == 2, first
    assert first["events"][0]["name"] == "order.shipped" and first["events"][0]["service_name"] == "shipping\x00dock"
    cursor = first["next_cursor"]
    assert cursor == {"ts_ms": str(int(current.timestamp() * 1000)), "rec_seq": str(max_seq)}, cursor
    _, second = status(read({"query": query | {"time": first["window"]}, "page_after": cursor}), 200)
    assert [row["rec_seq"] for row in second["events"]] == [str(max_seq - 1)] and second["next_cursor"] is None, second
    _, across = status(read(query | {"source": {"scope": "project"}, "limit": 5, "order": "asc"}), 200)
    assert [(row["rec_seq"], row["event"]) for row in across["events"]] == [
        (str(max_seq - 1), EVENT), (str(max_seq), "evt_Later"),
    ], across
    assert observed[-1][1]["SQL_bind_project"] == PROJECT and observed[-1][2] == 200
    typed = {"field": PRICE, "op": "eq", "value": 41}
    # Storage v1 certifies the alias and selects the historical numbered slot.
    alias = query | {"source": {"event": EVENT}, "entity": "ent_Timeline", "filters": [typed]}
    _, resolved = status(read(alias), 200)
    assert [row["rec_seq"] for row in resolved["events"]] == [str(max_seq - 1)], resolved
    _, empty = status(read(query | {"entity_value": "not-present"}), 200)
    assert empty["events"] == [] and empty["next_cursor"] is None

    item = json.loads((ROOT / "lib/query/schema/fixtures/valid/item-entity-timeline.json").read_text())
    item["ownership"]["origin"] = "user"
    item["query"] = query
    item["config"]["event_types"] = [EVENT, "evt_Later"]
    candidate = fixture(current)
    candidate["items"] = [item]
    candidate["pages"][0]["sections"][0]["items"] = [item["id"]]
    assert status(call(port, "POST", path, {"expected_revision": "10", "snapshot": candidate},
                       cookie=cookie, csrf=csrf), 200)[1] == {"revision": "11"}
    saved = json.loads(sql("-c", f"SELECT snapshot FROM dashboard_revisions WHERE project_id = {PROJECT} AND revision = 11"))
    evidence, = saved["items"][0]["validation"]["queries"]
    assert [row["record_seq"] for row in evidence["sample_rows"]] == [str(max_seq)], evidence
    assert evidence["sample_rows"][0]["service"] == "shipping␀dock", evidence
    print("PASS timeline scope, visibility, exact pagination, registry labels and saved samples")


def verify_retention(port, cookie, csrf, sql, current, observed, ch, ids):
    path = f"/v1/projects/{PROJECT}/dashboard"
    event, template, _, pending = ids
    start = current.replace(hour=0, minute=0, second=0, microsecond=0) - timedelta(days=2)
    end = start + timedelta(days=3)

    def row(seq, day, hour, account, price, **changes):
        stamp = (start + timedelta(days=day, hours=hour)).strftime("%Y-%m-%d %H:%M:%S")
        return {"ts": stamp, "ingest_ts": stamp, "retention_days": 396, "project_id": int(PROJECT),
                "event_id": event, "template_id": template, "parser_version": 1,
                "rec_seq": seq, "service": "checkout", "env": "production", "account": account,
                "i01": price} | changes

    rows = [
        row(130, 0, 1, "acct_a", 10),
        row(131, 0, 1, "acct_a", 20),
        row(132, 0, 2, "acct_b", 10),
        row(133, 1, 1, "acct_a", 999, parser_version=2, i02=20),
        row(134, 1, 2, "acct_a", 20),
        row(135, 1, 2, "acct_b", 20, parser_version=2, gen=pending, i02=20),
        row(136, 1, 3, "acct_b", 20, project_id=int(FOREIGN)),
        row(137, 1, 4, "acct_b", 20),
        row(138, 2, 1, "acct_c", 10),
        row(139, 2, 2, "acct_c", 20, env="staging"),
        row(140, -3, 1, "acct_a", 10),
        row(141, -2, 1, "acct_a", 20),
        row(142, 1, 2, "acct_without_anchor", 20),
    ]
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)), user="logs_seed")
    assert append_deletion(sql, 4, "record_ids", [137])
    query = {"kind": "retention", "source": {"event": EVENT}, "entity": "account", "period": "day", "periods": 4,
             "cohort": {"event": EVENT, "where": [{"field": PRICE, "op": "eq", "value": 10}]},
             "return": {"events": [EVENT], "where": [{"field": PRICE, "op": "eq", "value": 20}]},
             "filters": [{"field": "env", "op": "eq", "value": "production"}],
             "time": {"from": start.isoformat(), "until": end.isoformat(), "compare": "previous_period"}}

    def read(body):
        return call(port, "POST", path + "/query", body, cookie=cookie, csrf=csrf)

    before = len(observed)
    for bad in (
        query | {"periods": 53}, query | {"periods": 3.5}, query | {"period": "year"},
        query | {"entity": "actor"}, query | {"entity": "ent_Foreign"},
        query | {"source": {"scope": "project"}},
        query | {"cohort": {"event": "evt_Foreign"}},
        query | {"return": {"event": EVENT, "events": [EVENT]}},
        query | {"return": {"events": [EVENT, EVENT]}},
        query | {"cohort": {"event": EVENT, "where": [{"field": "fld_Retired", "op": "exists"}]}},
        query | {"return": {"event": EVENT, "project_id": FOREIGN}},
    ):
        status(read(bad), 400, "invalid_dashboard_query")
    assert len(observed) == before, observed[before:]

    _, response = status(read(query), 200)
    assert len(observed) == before + 1 and observed[-1][1]["SQL_bind_project"] == PROJECT, observed[before:]

    def cells(rows):
        return [(row["cohort_start"], int(row["period_index"]), int(row["cohort_size"]),
                 int(row["returning_entities"])) for row in rows]

    a = start.date().isoformat()
    c = (start + timedelta(days=2)).date().isoformat()
    p = (start - timedelta(days=3)).date().isoformat()
    assert cells(response["current"]) == [(a, 0, 2, 0), (a, 1, 2, 1), (a, 2, 2, 0), (c, 0, 1, 0)], response
    assert cells(response["previous"]) == [(p, 0, 1, 0), (p, 1, 1, 1), (p, 2, 1, 0)], response
    _, alias = status(read(query | {"entity": "ent_Timeline", "return": {"where": query["return"]["where"]}}), 200)
    assert alias["current"] == response["current"] and alias["previous"] == response["previous"]
    _, hourly = status(read(query | {"period": "hour", "time": {"from": start.isoformat(), "until": end.isoformat()}}), 200)
    assert hourly["previous"] is None and hourly["current"][0]["cohort_start"].startswith(a + " 01:00:00")

    item = json.loads((ROOT / "lib/query/schema/fixtures/valid/item-retention.json").read_text())
    item["ownership"]["origin"] = "user"
    item["query"] = query
    item["config"] = {"period": "day", "periods_shown": 4}
    candidate = fixture(current)
    candidate["items"] = [item]
    candidate["pages"][0]["sections"][0]["items"] = [item["id"]]
    assert status(call(port, "POST", path, {"expected_revision": "11", "snapshot": candidate},
                       cookie=cookie, csrf=csrf), 200)[1] == {"revision": "12"}
    saved = json.loads(sql("-c", f"SELECT snapshot FROM dashboard_revisions WHERE project_id = {PROJECT} AND revision = 12"))
    evidence, = saved["items"][0]["validation"]["queries"]
    assert evidence["sample_rows"] == response["current"] + response["previous"], evidence
    print("PASS retention role and alias, typed selectors, UTC cohorts, comparison, visibility and saved samples")


def publish_fixture_entity_parser(sql, event, template, field, slot):
    sql("-c", f"""
      INSERT INTO registry_templates (project_id, id, event_type_id, status, source, match_pattern)
        VALUES ({PROJECT}, '{template}', '{event}', 'active', '{{"kind":"mined"}}', '{{"kind":"text"}}');
      INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
        VALUES ({PROJECT}, '{template}', '{event}', 1,
          '{{"template":"{template}","version":1,"origin":"user","status":"active","match":{{"kind":"text"}},
             "fields":[{{"id":"{field}","type":"string"}}],"tests":[]}}');
      WITH published AS (
        INSERT INTO registry_project_snapshots (project_id, bundle)
        SELECT p.project_id, jsonb_build_object('specs', jsonb_build_array(p.spec::text), 'storage',
          jsonb_build_object('version', 1, 'parsers', jsonb_build_array(jsonb_build_object(
            'template_id', t.id, 'parser_version', p.version, 'event_type_id', e.id,
            'template_storage_id', t.storage_id::text, 'event_type_storage_id', e.storage_id::text,
            'fields', '[{{"field_id":"{field}","type":"string","pii":"none","slot":"{slot}"}}]'::jsonb))))
        FROM registry_parser_specs p JOIN registry_templates t
          ON (p.project_id, p.template_id) = (t.project_id, t.id)
        JOIN registry_event_types e ON (p.project_id, p.event_type_id) = (e.project_id, e.id)
        WHERE p.project_id = {PROJECT} AND p.template_id = '{template}'
        RETURNING project_id, snapshot_version
      )
      INSERT INTO registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
      SELECT project_id, '{template}', 1, snapshot_version FROM published;
    """)
    event_id = int(sql("-c", f"SELECT storage_id FROM registry_event_types WHERE project_id = {PROJECT} AND id = '{event}'"))
    template_id = int(sql("-c", f"SELECT storage_id FROM registry_templates WHERE project_id = {PROJECT} AND id = '{template}'"))
    return event_id, template_id


def verify_funnel(port, cookie, csrf, sql, current, observed, ch, ids):
    path = f"/v1/projects/{PROJECT}/dashboard"
    event, template, _, pending = ids
    start = current.replace(minute=0, second=0, microsecond=0) - timedelta(days=10)
    end = start + timedelta(hours=2)

    def row(seq, minute, account, price, plan=None, **changes):
        stamp = (start + timedelta(minutes=minute)).strftime("%Y-%m-%d %H:%M:%S")
        fields = {"i01": price} if plan is None else {"parser_version": 2, "i02": price, "s01": plan}
        return {"ts": stamp, "ingest_ts": stamp, "retention_days": 396, "project_id": int(PROJECT),
                "event_id": event, "template_id": template, "parser_version": 1,
                "rec_seq": seq, "service": "checkout", "env": "production", "account": account} | fields | changes

    rows = [
        row(240, -60, "acct_a", 10, "legacy"),
        row(241, -59, "acct_a", 20),
        row(242, -58, "acct_a", 30),
        row(243, 0, "acct_a", 10, "pro"),
        row(244, 1, "acct_a", 20),
        row(245, 2, "acct_a", 30),
        row(246, 75, "acct_a", 10, "basic"),
        row(247, 2, "acct_b", 10),
        row(248, 2, "acct_b", 20),
        row(249, 5, "acct_b", 20, "pro", gen=pending),
        row(250, 6, "acct_b", 20, project_id=int(FOREIGN)),
        row(251, 7, "acct_b", 20),
        row(252, 8, "acct_b", 20, env="staging"),
        row(253, 50, "acct_c", 10, "basic"),
        row(254, 55, "acct_c", 20),
        row(255, 56, "acct_c", 30),
    ]
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)), user="logs_seed")
    assert append_deletion(sql, 5, "record_ids", [251])
    steps = [{"event": EVENT, "where": [{"field": PRICE, "op": "eq", "value": price}]}
             for price in (10, 20, 30)]
    steps[0]["label"] = "Entered"
    steps[-1]["label"] = "Finished"
    query = {"kind": "funnel", "source": {"events": [EVENT, "evt_Later"]}, "entity": "account", "window": "30m",
             "steps": steps, "filters": [{"field": "env", "op": "eq", "value": "production"}], "group_by": [PLAN],
             "time": {"from": start.isoformat(), "until": end.isoformat(), "compare": "previous_period"}}

    def read(body):
        return call(port, "POST", path + "/query", body, cookie=cookie, csrf=csrf)

    before = len(observed)
    for bad in (
        query | {"window": "30m extra"}, query | {"window": "0s"}, query | {"steps": steps[:1]},
        query | {"steps": steps + [{"event": "evt_Foreign"}]},
        query | {"steps": steps + [{"event": EVENT, "where": [{"field": "fld_Retired", "op": "exists"}]}]},
        query | {"steps": steps + [{"event": EVENT, "label": "x" * 121}]},
        query | {"group_by": ["env", "service"]}, query | {"group_by": ["fld_Foreign"]},
        query | {"source": {"scope": "project"}}, query | {"entity": "actor"},
    ):
        status(read(bad), 400, "invalid_dashboard_query")
    assert len(observed) == before, observed[before:]

    _, result = status(read(query), 200)
    assert len(observed) == before + 1 and observed[-1][1]["SQL_bind_project"] == PROJECT, observed[before:]
    assert result["steps"] == ["Entered", EVENT, "Finished"] and result["group_by"] == [PLAN], result

    def grouped(rows):
        groups = {}
        for row in rows:
            group = groups.setdefault(row["d0"], [])
            assert int(row["step"]) == len(group) + 1, row
            group.append(int(row["entities"]))
        return groups

    assert grouped(result["current"]) == {"basic": [2, 1, 1], "pro": [1, 1, 1], None: [1, 0, 0]}, result
    assert grouped(result["previous"]) == {"legacy": [1, 1, 1]}, result
    _, total = status(read(query | {"group_by": [], "entity": "ent_Timeline"}), 200)
    assert [int(row["entities"]) for row in total["current"]] == [3, 2, 2], total
    assert [int(row["entities"]) for row in total["previous"]] == [1, 1, 1], total
    _, empty = status(read(query | {"filters": [{"field": "env", "op": "eq", "value": "unseen"}]}), 200)
    assert empty["current"] == [] and empty["previous"] == [], empty

    # The shipped event has an active account slot, but it cannot participate
    # until its exact parser era has a published storage binding.
    two_events = query | {"steps": [steps[0], {"event": "evt_Later", "label": "Shipped"}]}
    no_reads = len(observed)
    status(read(two_events), 400, "invalid_dashboard_query")
    assert len(observed) == no_reads
    shipped, shipped_template = publish_fixture_entity_parser(sql, "evt_Later", "tpl_Later", "fld_LaterAccount", "account")
    later_rows = [
        row(256, 5, "acct_a", 0, event_id=shipped, template_id=shipped_template),
        row(257, 110, "acct_c", 0, event_id=shipped, template_id=shipped_template),
    ]
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, later_rows)), user="logs_seed")
    _, two = status(read(two_events), 200)
    assert grouped(two["current"]) == {"basic": [2, 0], "pro": [1, 1], None: [1, 0]}, two
    assert grouped(two["previous"]) == {"legacy": [1, 0]}, two

    item = json.loads((ROOT / "lib/query/schema/fixtures/valid/item-funnel.json").read_text())
    item["ownership"]["origin"] = "user"
    item["query"] = query
    item["config"] = {"window": "30m", "breakdown": PLAN}
    candidate = fixture(current)
    candidate["items"] = [item]
    candidate["pages"][0]["sections"][0]["items"] = [item["id"]]
    assert status(call(port, "POST", path, {"expected_revision": "12", "snapshot": candidate},
                       cookie=cookie, csrf=csrf), 200)[1] == {"revision": "13"}
    saved = json.loads(sql("-c", f"SELECT snapshot FROM dashboard_revisions WHERE project_id = {PROJECT} AND revision = 13"))
    evidence, = saved["items"][0]["validation"]["queries"]
    assert evidence["sample_rows"] == (result["current"] + result["previous"])[:10], evidence
    print("PASS grouped, ungrouped and two-event funnels, typed steps, shared entities, visibility, comparison and saved samples")


def verify_ranked_entities(port, cookie, csrf, sql, current, observed, ch, ids):
    path = f"/v1/projects/{PROJECT}/dashboard"
    event, template, _, pending = ids
    start = current.replace(minute=0, second=0, microsecond=0) - timedelta(days=16)
    end = start + timedelta(hours=2)
    sql("-c", f"""
      INSERT INTO registry_event_types (project_id, id, name) VALUES ({PROJECT}, 'evt_ActorFollowup', 'account.followup');
      INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot, entity_id)
        VALUES ({PROJECT}, 'fld_ActorFollowup', 'evt_ActorFollowup', 'linked_account', 'string', 'actor', 'ent_Timeline');
    """)
    followup, followup_template = publish_fixture_entity_parser(
        sql, "evt_ActorFollowup", "tpl_ActorFollowup", "fld_ActorFollowup", "actor")

    def row(seq, minute, account, price, **changes):
        stamp = (start + timedelta(minutes=minute)).strftime("%Y-%m-%d %H:%M:%S")
        return {"ts": stamp, "ingest_ts": stamp, "retention_days": 396, "project_id": int(PROJECT),
                "event_id": event, "template_id": template, "parser_version": 1,
                "rec_seq": seq, "service": "checkout", "env": "production", "account": account,
                "actor": "user_a", "i01": price} | changes

    wide = 9_007_199_254_740_997
    rows = [
        row(310, -10, "acct_a", 3),
        row(311, -9, "previous_only", 900),
        row(312, 1, "acct_a", wide),
        row(313, 2, "physical_account", 0, actor="acct_a", event_id=followup, template_id=followup_template),
        row(314, 2, "acct_b", 1),
        row(315, 3, "acct_c", 1),
        row(316, 4, "acct_a", 100, env="staging"),
        row(317, 5, "acct_a", 100, parser_version=2, gen=pending, i02=100),
        row(318, 6, "acct_a", 100, project_id=int(FOREIGN)),
        row(319, 7, "acct_a", 100),
    ]
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)), user="logs_seed")
    assert append_deletion(sql, 6, "record_ids", [319])
    source = {"events": [EVENT, "evt_ActorFollowup"]}
    window = {"from": start.isoformat(), "until": end.isoformat()}
    query = {"kind": "entities", "source": source, "entity": "ent_Timeline",
             "time": window | {"compare": "previous_period"},
             "sort": {"by": "amount", "direction": "desc"}, "limit": 3,
             "filters": [{"field": "env", "op": "eq", "value": "production"}],
             "measures": [{"name": "ratio", "formula": "positive / records"},
                          {"name": "amount", "agg": "sum", "field": PRICE},
                          {"name": "records", "agg": "count"},
                          {"name": "positive", "agg": "count", "where": [{"field": PRICE, "op": "gt", "value": 0}]},
                          {"name": "actors", "agg": "count_distinct", "field": "actor"}]}

    def read(body):
        return call(port, "POST", path + "/query", body, cookie=cookie, csrf=csrf)

    before = len(observed)
    for bad in (
        query | {"limit": 501}, query | {"limit": 3.5}, query | {"entity": "ent_Missing"},
        query | {"entity": "account"}, query | {"source": {"scope": "project"}},
        query | {"source": {"events": [EVENT, "evt_Foreign"]}},
        query | {"sort": {"by": "missing", "direction": "asc"}},
        query | {"measures": [{"name": "v", "agg": "sum", "field": "actor"}]},
        query | {"measures": [{"name": "v", "formula": "v / 2"}]},
        query | {"measures": [{"name": "old", "agg": "count_distinct", "field": "fld_Retired"}]},
    ):
        status(read(bad), 400, "invalid_dashboard_query")
    assert len(observed) == before, observed[before:]

    _, got = status(read(query), 200)
    assert len(observed) == before + 1 and observed[-1][1]["SQL_bind_project"] == PROJECT
    assert [row["entity_value"] for row in got["rows"]] == ["acct_a", "acct_b", "acct_c"], got
    assert got["compared"] and got["measures"] == ["ratio", "amount", "records", "positive", "actors"], got
    first, second, _ = got["rows"]
    assert [first["m1"], int(first["m2"]), int(first["m3"]), int(first["m4"])] == [str(wide), 2, 1, 2], first
    assert float(first["m0"]) == 0.5 and int(first["pm1"]) == 3 and second["pm1"] is None, got
    _, recent = status(read(query | {"sort": {"by": "last_seen", "direction": "desc"}, "limit": 1}), 200)
    assert [row["entity_value"] for row in recent["rows"]] == ["acct_c"], recent
    _, builtin = status(read(query | {"entity": "account", "source": {"event": EVENT}, "time": window}), 200)
    assert int(builtin["rows"][0]["m2"]) == 1 and not builtin["compared"] and "pm2" not in builtin["rows"][0], builtin

    timeline = {"kind": "entity_timeline", "entity": query["entity"], "entity_value": first["entity_value"],
                "source": source, "time": got["window"], "filters": query["filters"], "order": "asc"}
    _, history = status(read(timeline), 200)
    assert [item["rec_seq"] for item in history["events"]] == ["312", "313"], history

    item = json.loads((ROOT / "lib/query/schema/fixtures/valid/item-entity-list.json").read_text())
    item["ownership"]["origin"] = "user"
    item["query"] = query
    item["config"] = {"entity": query["entity"], "columns": [{"key": "amount", "format": "integer"}],
                      "row_link": {"to": "entity_timeline", "entity": query["entity"], "filters_from": ["time", "filters"]}}
    candidate = fixture(current)
    candidate["items"] = [item]
    candidate["pages"][0]["sections"][0]["items"] = [item["id"]]
    assert status(call(port, "POST", path, {"expected_revision": "13", "snapshot": candidate},
                       cookie=cookie, csrf=csrf), 200)[1] == {"revision": "14"}
    saved = json.loads(sql("-c", f"SELECT snapshot FROM dashboard_revisions WHERE project_id = {PROJECT} AND revision = 14"))
    evidence, = saved["items"][0]["validation"]["queries"]
    assert evidence["sample_rows"] == got["rows"], evidence
    print("PASS ranked entities, named measures, exact values, comparison, mixed-slot timelines and saved samples")


def main():
    with TemporaryDirectory(prefix="bind-dashboard-save-api-") as temp:
        work = Path(temp)
        api = work / "api"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api", "-o", api],
                       check=True, timeout=150)
        engine = native_clickhouse(work) if os.environ.get("CLICKHOUSE_BIN") else clickhouse()
        with database(work) as (url, sql), mock_email() as mail, engine as ch:
            print(f"PostgreSQL {sql('-c', 'SHOW server_version')} / ClickHouse {ch.execute('SELECT version()')}")
            provision(sql)
            current = datetime.now(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0)
            current -= timedelta(days=2)
            previous = current - timedelta(days=30)
            ids = prepare_registry(sql, current)
            apply_dashboard_migrations(sql)
            password = secrets.token_hex(24)
            logs_base = seed(ch, password)
            seed_events(ch, ids, current, previous)
            (work / "email_api_key").write_text("fixture-server-token\n")
            (work / "clickhouse_password").write_text(password + "\n")
            mail.release.set()
            with reader_witness(ch) as (endpoint, observed, ready, release):
                env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
                env.update({
                    "CREDENTIALS_DIRECTORY": str(work), "BIND_AUTH_DATABASE_URL": url.replace("//postgres@", "//bind_api@"),
                    "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE), "BIND_AUTH_EMAIL_SENDER": "login@bind.example",
                    "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example", "BIND_AUTH_CLIENT_IP_HEADER": CLIENT_HEADER,
                    "BIND_AUTH_POSTMARK_ENDPOINT": f"http://127.0.0.1:{mail.server_port}/email", "BIND_APP_ORIGIN": ORIGIN,
                    "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576", "BIND_CLICKHOUSE_URL": endpoint,
                })
                port = open_port()
                with api_process(api, env, port):
                    cookie, csrf = login(port, mail)
                    verify(port, cookie, csrf, sql, current, observed, ready, release)
                    cookie, csrf = login(port, mail)
                    verify_reverts(port, cookie, csrf, sql, current, observed, ready, release)
                    verify_breakdown_save(port, cookie, csrf, sql, current)
                    verify_distribution(port, cookie, csrf, sql, current, observed)
                    verify_event_rows(port, cookie, csrf, sql, current, observed, ch, ids)
                    verify_log_stream(port, cookie, csrf, sql, current, logs_base)
                    verify_entity_timeline(port, cookie, csrf, sql, current, observed, ch, ids)
                    verify_retention(port, cookie, csrf, sql, current, observed, ch, ids)
                    verify_funnel(port, cookie, csrf, sql, current, observed, ch, ids)
                    verify_ranked_entities(port, cookie, csrf, sql, current, observed, ch, ids)
                    verify_annotations(port, cookie, sql, current)


if __name__ == "__main__":
    main()
