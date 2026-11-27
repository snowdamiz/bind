#!/usr/bin/env python3
"""Exercise dashboard annotation reads on disposable PostgreSQL."""

from datetime import datetime, timedelta
from hashlib import sha256
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import runpy
import secrets
import shutil
import socket
import subprocess
from tempfile import TemporaryDirectory
import time
from urllib.parse import urlencode

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
DATABASE = runpy.run_path(str(ROOT / "db/tests/migrations/event_visibility/verify.py"))
MIGRATION = "20261127065424_registry_parser_publication_time"
PREVIOUS = "20261127041100_dashboard_revert_audit"
TEMPLATE = "tpl_Checkout"
EVENT = "evt_Checkout"
OTHER_EVENT = "evt_Refund"
ORIGIN = "https://app.bind.example"
START = "2000-01-01T00:00:00Z"
END = "2260-01-01T00:00:00Z"
PRIVATE = "parser-fixture-sample-private"


def spec(template, event, version):
    return {
        "spec_version": 1, "template": template, "event": event, "version": version,
        "origin": "agent", "status": "active", "source": {"kind": "mined"},
        "match": {"kind": "text", "segments": [{"lit": "payload "}, {"hole": "data", "class": "json"}]},
        "fields": [{"id": "fld_RefundData" if event == "fixture.refund" else "fld_CheckoutData",
                    "name": "data", "type": "json", "semantic": "unknown",
                    "from": {"hole": "data"}, "transforms": []}],
        "tests": [{"line": f'payload {{"private":"{PRIVATE}"}}', "expect": {"data": {"private": PRIVATE}}}],
    }


def prepare(db):
    runner, _ = DATABASE["bootstrap"](db, through=PREVIOUS)
    db.query("""
        GRANT SELECT ON public.sessions, public.memberships, public.projects TO bind_api;
        GRANT UPDATE (last_seen_at) ON public.sessions TO bind_api;
        INSERT INTO users (id)
            SELECT ('20000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid
            FROM generate_series(1, 2) AS n;
        INSERT INTO memberships (org_id, user_id, role)
            SELECT org.id, usr.id, 'viewer' FROM organizations org JOIN users usr
            ON right(org.id::text, 12) = right(usr.id::text, 12);
        INSERT INTO registry_event_types (project_id, id, name) VALUES
            (1, 'evt_Checkout', 'fixture.checkout'), (2, 'evt_Checkout', 'fixture.checkout'),
            (1, 'evt_Refund', 'fixture.refund');
        INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, semantic, slot)
            SELECT project_id, 'fld_' || substr(id, 5) || 'Data', id, 'data', 'json', 'unknown', 'extra'
            FROM registry_event_types WHERE id IN ('evt_Checkout', 'evt_Refund');
    """)
    for project, template, event, name, version in (
        (1, TEMPLATE, EVENT, "fixture.checkout", 1), (2, TEMPLATE, EVENT, "fixture.checkout", 1),
        (1, "tpl_Refund", OTHER_EVENT, "fixture.refund", 1),
        (1, "tpl_Draft", EVENT, "fixture.checkout", 9),
        (1, "tpl_Rollback", EVENT, "fixture.checkout", 1),
    ):
        draft = spec(template, name, version)
        db.query(f"""
            INSERT INTO registry_templates (project_id, id, event_type_id, status, source, match_pattern)
            VALUES ({project}, '{template}', '{event}', 'active', '{{"kind":"mined"}}',
                $match${json.dumps(draft['match'])}$match$);
        """)
    legacy = json.dumps(spec(TEMPLATE, "fixture.checkout", 1))
    draft = json.dumps(spec("tpl_Draft", "fixture.checkout", 9))
    db.query(f"""
        INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec, spec_source)
        VALUES (1, '{TEMPLATE}', '{EVENT}', 1, $spec${legacy}$spec$, $spec${legacy}$spec$),
            (1, 'tpl_Draft', '{EVENT}', 9, $draft${draft}$draft$, $draft${draft}$draft$);
        WITH snapshot AS (
            INSERT INTO registry_project_snapshots (project_id, bundle)
            VALUES (1, jsonb_build_object('specs', jsonb_build_array($spec${legacy}$spec$::text)))
            RETURNING snapshot_version
        )
        INSERT INTO registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
        SELECT 1, '{TEMPLATE}', 1, snapshot_version FROM snapshot;
    """)
    previous = db.query("SELECT snapshot_version, bundle::text FROM registry_project_snapshots ORDER BY snapshot_version")
    pairs = runner["postgres_pairs"]()
    for _ in range(2):
        runner["migrate_postgres"](db.url("bind_migrator", "bind_test"), pairs)
    migration_dir = ROOT / "db/migrations/postgres"
    subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f", migration_dir / f"{MIGRATION}.down.sql",
                    "-f", migration_dir / f"{MIGRATION}.up.sql"], check=True, timeout=20)
    assert db.query("SELECT snapshot_version, bundle::text FROM registry_project_snapshots ORDER BY snapshot_version") == previous
    assert db.query("SELECT count(*) FROM registry_parser_specs WHERE published_at IS NOT NULL") == "0"
    return int(previous.splitlines()[-1].split("|", 1)[0])


def make_session(db, tenant):
    token = secrets.token_bytes(32)
    db.query(f"""INSERT INTO sessions (user_id, token_hash)
        VALUES ('20000000-0000-0000-0000-{tenant:012d}', decode('{sha256(token).hexdigest()}', 'hex'))""")
    return "__Host-bind_session=" + token.hex()


def publish(db, work, project, template, event, name, version, *, fails=False):
    draft = work / "draft.json"
    draft.write_text(json.dumps(spec(template, name, version)))
    env = dict(os.environ, BIND_REGISTRY_TEST_PG=db.url("bind_worker", "bind_test"), BIND_REGISTRY_TEST_CH="")
    result = subprocess.run([work / "publish", draft, str(project), template, event, ""],
                            text=True, capture_output=True, timeout=20, env=env)
    if fails:
        assert result.returncode == 1 and "fixture blocked the live receipt" in result.stdout, result
        return None
    assert result.returncode == 0 and result.stdout.startswith("published "), result
    return int(result.stdout.split()[1])


def get(port, project, cookie, *, expected=200, code=None, origin=ORIGIN, **scope):
    conn = HTTPConnection("127.0.0.1", port, timeout=5)
    headers = {"Origin": origin}
    if cookie:
        headers["Cookie"] = cookie
    params = urlencode({"from": START, "until": END, **scope})
    try:
        conn.request("GET", f"/v1/projects/{project}/annotations?{params}", headers=headers)
        reply = conn.getresponse()
        raw = reply.read().decode()
        assert reply.status == expected and PRIVATE not in raw, (reply.status, raw)
        assert reply.getheader("Cache-Control") == "no-store"
        if origin == ORIGIN:
            assert reply.getheader("Access-Control-Allow-Origin") == ORIGIN
        payload = json.loads(raw)
        if code:
            assert payload["error"]["code"] == code, payload
        return payload
    finally:
        conn.close()


def expected_row(project, template, version, event, timestamp):
    return {"id": f"parser_changes:{project}:{template}:{version}", "kind": "parser_changes",
            "timestamp": timestamp, "specVersion": version, "templateId": template,
            "eventTypes": [event], "summary": "Parser published"}


def verify_incidents(db, port, one, two, first_time):
    start = datetime.fromisoformat(first_time)
    end = start + timedelta(minutes=10)
    tick = timedelta(microseconds=1)

    def stamp(at):
        return at.isoformat(timespec="microseconds").replace("+00:00", "Z")

    def save_rule(project, rule, name, source, *, version=1, severity="critical"):
        document = {"id": rule, "spec_version": 1, "name": name, "type": "threshold", "severity": severity,
                    "enabled": True, "incident_per": "rule",
                    "query": {"kind": "scalar", "source": source, "measures": [{"name": "n", "agg": "count"}]}
                    if source else {"builtin": "log_count"}}
        head = (f"INSERT INTO public.alert_rules VALUES ({project}, '{rule}', 1)"
                if version == 1 else
                f"UPDATE public.alert_rules SET head_version = {version} WHERE project_id = {project} AND id = '{rule}'")
        db.query(f"""
            {head};
            INSERT INTO public.alert_rule_versions (project_id, rule_id, version, spec, validation, actor_user_id)
            VALUES ({project}, '{rule}', {version}, $spec${json.dumps(document)}$spec$, '{{"execution":"measured"}}',
                '20000000-0000-0000-0000-{project:012d}');
        """)

    def observe(project, rule, at, kind="firing"):
        sql = f"""
            SELECT public.alert_observe_incident({project}, '{rule}', 1, 0, 'all', '{stamp(at)}',
                '{kind}', 1, '{{"event_type":"{OTHER_EVENT}"}}');
        """
        reply = json.loads(db.query(DATABASE["scoped"](sql, project), "bind_worker"))
        assert reply["status"] == ("invalid_observation" if kind == "test" else "applied"), reply
        return reply.get("incident_id")

    def create(suffix, opened, source=None, resolved=None, project=1, name=None):
        rule = "alr_" + suffix
        save_rule(project, rule, name or suffix, source)
        incident = observe(project, rule, opened)
        if resolved:
            assert observe(project, rule, resolved, "resolved") == incident
        return f"alerts:{incident}"

    checkout = {"event": EVENT}
    refund = {"event": OTHER_EVENT}
    ended_at_start = create("EndsAtStart", start - timedelta(minutes=3), checkout, start)
    overlaps_start = create("OverlapsStart", start - timedelta(minutes=2), checkout, start + tick)
    ongoing = create("Ongoing", start - timedelta(minutes=1), checkout, name="Original checkout")
    save_rule(1, "alr_Ongoing", "Renamed refund", refund, version=2, severity="info")
    foreign = create("Ongoing", start - timedelta(minutes=1), checkout, project=2, name="Other tenant")
    starts_at_start = create("StartsAtStart", start, checkout)
    union = create("Union", start + tick, {"events": [EVENT, OTHER_EVENT]})
    refund_only = create("RefundOnly", start + 2 * tick, refund)
    builtin = create("BuiltIn", start + 3 * tick)
    project_ir = create("ProjectIR", start + 4 * tick, {"scope": "project"})
    starts_at_end = create("StartsAtEnd", end, checkout)
    save_rule(1, "alr_Test", "Rejected test", checkout)
    observe(1, "alr_Test", start, "test")
    assert db.query("SELECT count(*) FROM public.incidents WHERE rule_id = 'alr_Test'") == "0"

    def fetch(project, cookie, event_types=None, **overrides):
        scope = {"from": first_time, "until": stamp(end), "sources": "alerts", **overrides}
        if event_types is not None:
            scope["event_types"] = event_types
        result = get(port, project, cookie, **scope)
        assert not result["truncated"], result
        return result["annotations"]

    expected = [overlaps_start, ongoing, starts_at_start, union, builtin, project_ir]
    rows = fetch(1, one, EVENT)
    assert [row["id"] for row in rows] == expected, rows
    assert rows[0]["resolvedAt"] == stamp(start + tick)
    assert rows[1] == {"id": ongoing, "kind": "alerts", "openedAt": stamp(start - timedelta(minutes=1)),
                       "resolvedAt": None, "ruleId": "alr_Ongoing", "ruleName": "Original checkout",
                       "severity": "critical", "eventTypes": [EVENT], "projectWide": False}
    assert rows[3]["eventTypes"] == [EVENT, OTHER_EVENT] and not rows[3]["projectWide"]
    assert all(row["projectWide"] and row["eventTypes"] == [] for row in rows[4:])
    assert [row["id"] for row in fetch(1, one, OTHER_EVENT)] == [union, refund_only, builtin, project_ir]
    assert [row["id"] for row in fetch(1, one)] == [builtin, project_ir]
    assert [row["id"] for row in fetch(2, two, EVENT)] == [foreign]
    get(port, 2, one, sources="alerts", expected=404, code="project_not_found")
    get(port, 1, two, sources="alerts", expected=404, code="project_not_found")

    before_start = stamp(start - tick)[:-1] + "999Z"
    after_start = first_time[:-1] + "001Z"
    assert [row["id"] for row in fetch(1, one, EVENT, **{"from": before_start})] == [ended_at_start, *expected]
    assert [row["id"] for row in fetch(1, one, EVENT, **{"from": after_start})] == expected
    assert [row["id"] for row in fetch(1, one, EVENT, **{"from": stamp(start + tick)})] == expected[1:]
    before_window = fetch(1, one, EVENT, **{"from": before_start, "until": first_time})
    assert [row["id"] for row in before_window] == [ended_at_start, overlaps_start, ongoing]
    just_before_end = stamp(end - tick)[:-1] + "999Z"
    assert [row["id"] for row in fetch(1, one, EVENT, until=just_before_end)] == expected
    assert [row["id"] for row in fetch(1, one, EVENT, until=stamp(end)[:-1] + "001Z")] == [*expected, starts_at_end]

    db.query(f"""
        INSERT INTO public.deploys (project_id, occurred_at, service, release, origin)
        VALUES (1, '{first_time}', 'checkout', 'mixed', 'first_release_record');
    """)
    mixed = fetch(1, one, EVENT, sources="parser_changes,alerts,deploys")
    assert [row["kind"] for row in mixed[:4]] == ["alerts", "alerts", "alerts", "deploys"], mixed
    assert [row["id"] for row in mixed if row["kind"] == "alerts"] == expected
    assert any(row["kind"] == "parser_changes" and row["timestamp"] == first_time for row in mixed)
    get(port, 1, one, sources="alerts,deploys,alerts", expected=400, code="invalid_annotation_scope")
    print("PASS incident overlap at exact and nanosecond edges, opening versions, event scope, test rejection, and mixed sources")
    return foreign


def verify(db, work, port, legacy):
    one, two = make_session(db, 1), make_session(db, 2)
    no_rows = {"annotations": [], "truncated": False}
    assert get(port, 1, one) == no_rows and get(port, 2, two) == no_rows
    assert publish(db, work, 1, TEMPLATE, EVENT, "fixture.checkout", 1) == legacy
    assert get(port, 1, one) == no_rows

    before = datetime.fromisoformat(db.query("SELECT clock_timestamp()::text"))
    first = publish(db, work, 1, TEMPLATE, EVENT, "fixture.checkout", 2)
    after = datetime.fromisoformat(db.query("SELECT clock_timestamp()::text"))
    initial = get(port, 1, one)
    assert before <= datetime.fromisoformat(initial["annotations"][0]["timestamp"]) <= after
    assert publish(db, work, 1, TEMPLATE, EVENT, "fixture.checkout", 2) == first
    assert get(port, 1, one) == initial
    assert publish(db, work, 1, TEMPLATE, EVENT, "fixture.checkout", 3) > first > legacy
    publish(db, work, 1, "tpl_Refund", OTHER_EVENT, "fixture.refund", 1)
    publish(db, work, 2, TEMPLATE, EVENT, "fixture.checkout", 2)

    stamps = [line.split("|", 3) for line in db.query("""
        SET TIME ZONE 'UTC';
        SELECT project_id, template_id, version, published_at::text
        FROM registry_parser_specs WHERE published_at IS NOT NULL ORDER BY published_at, template_id, version
    """).splitlines()]
    by_project = {1: [], 2: []}
    for project, template, version, stamp in stamps:
        timestamp = datetime.fromisoformat(stamp).isoformat(timespec="microseconds").replace("+00:00", "Z")
        event = OTHER_EVENT if template == "tpl_Refund" else EVENT
        by_project[int(project)].append(expected_row(int(project), template, int(version), event, timestamp))
    assert len(by_project[1]) == 3 and len(by_project[2]) == 1, by_project
    assert get(port, 1, one) == {"annotations": by_project[1], "truncated": False}
    assert get(port, 2, two) == {"annotations": by_project[2], "truncated": False}
    checkout = [row for row in by_project[1] if row["eventTypes"] == [EVENT]]
    assert [row["specVersion"] for row in checkout] == [2, 3]
    assert get(port, 1, one, event_types=EVENT)["annotations"] == checkout
    assert get(port, 1, one, event_types=f"{EVENT},{OTHER_EVENT}")["annotations"] == by_project[1]
    assert get(port, 2, two, event_types=OTHER_EVENT) == no_rows
    first_time, second_time = [row["timestamp"] for row in checkout]
    assert get(port, 1, one, event_types=EVENT, **{"from": first_time, "until": second_time})["annotations"] == checkout[:1]
    assert get(port, 1, one, event_types=EVENT, **{"from": first_time[:-1] + "001Z"})["annotations"] == checkout[1:]
    assert get(port, 1, one, event_types=EVENT, until=first_time) == no_rows

    deploy_at = "2000-01-01T01:00:00.123456Z"
    db.query(f"""
        INSERT INTO public.deploys (project_id, occurred_at, service, release, origin)
        VALUES (1, '{deploy_at}', 'checkout', 'v1', 'first_release_record'),
               (2, '{deploy_at}', 'checkout', 'v2', 'first_release_record')
    """)
    for project, cookie in ((1, one), (2, two)):
        deploys = get(port, project, cookie, sources="deploys", event_types="evt_Unrelated")
        assert not deploys["truncated"] and len(deploys["annotations"]) == 1, deploys
        deploy, = deploys["annotations"]
        assert deploy.pop("id").startswith("deploys:")
        assert deploy == {"kind": "deploys", "timestamp": deploy_at, "service": "checkout",
                          "release": f"v{project}", "origin": "first_release_record"}, deploy
        combined = get(port, project, cookie, sources="deploys,parser_changes")
        assert combined["annotations"][0]["kind"] == "deploys"
        assert combined["annotations"][1:] == by_project[project]
        assert get(port, project, cookie, sources="deploys", until=deploy_at) == no_rows
        assert get(port, project, cookie, sources="deploys", **{"from": deploy_at})["annotations"]
        assert get(port, project, cookie, sources="parser_changes")["annotations"] == by_project[project]
    get(port, 1, one, sources="deploys,deploys", expected=400, code="invalid_annotation_scope")
    get(port, 1, one, sources="other", expected=400, code="invalid_annotation_scope")
    print("PASS deploy source selection, timestamp bounds, and tenant isolation")

    get(port, 2, one, expected=404, code="project_not_found")
    get(port, 1, two, expected=404, code="project_not_found")
    get(port, 1, None, expected=401, code="unauthenticated")
    get(port, 1, one, origin="https://other.example", expected=403, code="origin_mismatch")
    get(port, 1, one, until=START, expected=400, code="invalid_annotation_scope")
    get(port, 1, one, event_types="evt_Checkout;SELECT", expected=400, code="invalid_annotation_scope")

    db.query(f"SET LOCAL bind.project_id = '1'; DELETE FROM registry_live_versions "
             f"WHERE project_id = 1 AND template_id = '{TEMPLATE}' AND parser_version = 2", "bind_worker")
    assert get(port, 1, one)["annotations"] == by_project[1]
    print("PASS exact timestamps, replay, legacy and draft exclusion, bounds, retirement, and two-tenant HTTP scope")

    db.query("""
        CREATE FUNCTION reject_fixture_live_receipt() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            RAISE EXCEPTION 'fixture blocked the live receipt';
        END;
        $$;
        CREATE TRIGGER reject_fixture_live_receipt BEFORE INSERT ON registry_live_versions
        FOR EACH ROW WHEN (NEW.template_id = 'tpl_Rollback') EXECUTE FUNCTION reject_fixture_live_receipt();
    """)
    publish(db, work, 1, "tpl_Rollback", EVENT, "fixture.checkout", 1, fails=True)
    assert db.query("SELECT count(*) FROM registry_parser_specs WHERE template_id = 'tpl_Rollback'") == "0"
    assert get(port, 1, one)["annotations"] == by_project[1]
    print("PASS failed live receipt rolls back the publication timestamp")

    db.query(f"""
        INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec, published_at)
        SELECT 1, 'tpl_Refund', '{OTHER_EVENT}', n,
            jsonb_build_object('template', 'tpl_Refund', 'version', n, 'origin', 'user',
                'status', 'active', 'match', '{{"kind":"text"}}'::jsonb, 'fields', '[]'::jsonb, 'tests', '[]'::jsonb),
            '2000-01-02 00:00:00.123456+00' FROM generate_series(2, 252) AS n;
    """)
    page = get(port, 1, one, until="2000-01-03T00:00:00Z")
    assert page["truncated"] and [row["specVersion"] for row in page["annotations"]] == list(range(2, 252))
    page = get(port, 1, one, sources="parser_changes,deploys", until="2000-01-03T00:00:00Z")
    assert page["truncated"] and len(page["annotations"]) == 250 and page["annotations"][0]["kind"] == "deploys"
    assert [row["specVersion"] for row in page["annotations"][1:]] == list(range(2, 251))
    foreign_incident = verify_incidents(db, port, one, two, first_time)
    db.query(DATABASE["scoped"]("SELECT public.deletion_append_request(1, "
                             "'10000000-0000-0000-0000-000000000001', '{\"kind\":\"project\"}', "
                             "ARRAY[]::public.event_rec_seq[])"), "bind_worker")
    get(port, 1, one, expected=404, code="project_not_found")
    get(port, 1, one, sources="deploys", expected=404, code="project_not_found")
    get(port, 1, one, sources="alerts", event_types=EVENT, expected=404, code="project_not_found")
    assert get(port, 2, two)["annotations"] == by_project[2]
    assert [row["id"] for row in get(port, 2, two, sources="alerts", event_types=EVENT)["annotations"]] == [foreign_incident]
    print("PASS stable equal-time ordering, 250-row cap, and project tombstone")


def main():
    compiler = os.getenv("MESHC", "meshc")
    with TemporaryDirectory(prefix="bind-parser-annotations-") as temp:
        work = Path(temp)
        fixture = work / "http"
        fixture.mkdir()
        shutil.copyfile(HERE / "main.mpl", fixture / "main.mpl")
        shutil.copyfile(ROOT / "services/api/logs_access.mpl", fixture / "logs_access.mpl")
        (fixture / "mesh.toml").write_text(f'''[package]
name = "bind-parser-annotations-test"
version = "0.1.0"

[dependencies]
bind-dashboard-annotations = {{ path = "{HERE.parent}" }}
bind-session = {{ path = "{ROOT / 'lib/session'}" }}
''')
        for package, executable in ((fixture, "api"), (ROOT / "lib/registry/tests/publish", "publish")):
            subprocess.run([compiler, "build", package, "-o", work / executable], check=True, timeout=120)
        with DATABASE["POSTGRES"](work) as db:
            print(db.query("SHOW server_version", database="postgres"), flush=True)
            legacy = prepare(db)
            with socket.socket() as listener:
                listener.bind(("127.0.0.1", 0))
                port = listener.getsockname()[1]
            env = dict(os.environ, ANNOTATIONS_TEST_PG=db.url("bind_api", "bind_test"), ANNOTATIONS_TEST_PORT=str(port))
            with subprocess.Popen([work / "api"], env=env) as api:
                try:
                    for _ in range(100):
                        try:
                            get(port, 1, None, expected=401, code="unauthenticated")
                            break
                        except ConnectionRefusedError:
                            assert api.poll() is None, "Mesh fixture exited before listening"
                            time.sleep(0.05)
                    else:
                        raise AssertionError("Mesh fixture did not listen")
                    verify(db, work, port, legacy)
                finally:
                    if api.poll() is None:
                        api.terminate()
                        try:
                            api.wait(timeout=5)
                        except subprocess.TimeoutExpired:
                            api.kill()
                            api.wait(timeout=5)


if __name__ == "__main__":
    main()
