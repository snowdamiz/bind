#!/usr/bin/env python3
"""Exercise the drift inbox through native HTTP, browser sessions and PostgreSQL."""

from dataclasses import replace
import json
import os
from pathlib import Path
import runpy
import shutil
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
API = HERE.parents[1]
ROOT = API.parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(API / "tests"))
from verify_auth import ORIGIN, TEMPLATE, api_process, call, cors, digest, open_port, status

STORE_TESTS = ROOT / "services/worker/drift/reports/tests"
STORE = runpy.run_path(str(STORE_TESTS / "verify.py"))
DB = STORE["DATABASE"]
MIGRATION = "20261127144037_drift_inbox"
REPO = 9223372036854775807
NUMBER = 9223372036854775806
FIRST = STORE["Pull"](repo=REPO, number=NUMBER)
SECOND = replace(FIRST, project=2, organization=STORE["org"](2))
OWNER = "10000000-0000-4000-8000-000000000001"
OTHER = "10000000-0000-4000-8000-000000000002"
VIEWER = "10000000-0000-4000-8000-000000000003"
TOKENS = {OWNER: "a1" * 32, OTHER: "b2" * 32, VIEWER: "c3" * 32}
MISSING = "drift_report_not_found"
SUMMARY_KEYS = {"report_id", "repo_id", "pull_number", "head_sha", "base_sha", "published_at",
                "finding_count", "is_current"}
FINDING_KEYS = {"ordinal", "kind", "level", "base_site_id", "head_site_id", "base_hole", "head_hole",
                "template_id", "event_type_id", "field_id", "registry_ids_omitted", "pii_class",
                "item_ids", "item_count", "alert_rule_ids", "alert_rule_count"}


def build(work, name, fixture, dependencies):
    package = work / name
    package.mkdir()
    shutil.copyfile(fixture, package / "main.mpl")
    paths = "\n".join(f"{key} = {{ path = {json.dumps(str(path))} }}" for key, path in dependencies.items())
    (package / "mesh.toml").write_text(f'[package]\nname = "{name}"\nversion = "0.1.0"\n[dependencies]\n{paths}\n')
    binary = work / (name + "-bin")
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", binary], check=True, timeout=180)
    return binary


def seed(db):
    db.query(f"""
        GRANT SELECT, UPDATE (last_seen_at) ON public.sessions TO bind_api;
        GRANT SELECT ON public.users, public.identities, public.organizations, public.projects, public.memberships TO bind_api;
        INSERT INTO public.users (id, display_name) VALUES ('{OWNER}', 'First owner'),
             ('{OTHER}', 'Second owner'), ('{VIEWER}', 'Read-only teammate');
        INSERT INTO public.memberships (org_id, user_id, role) VALUES
             ('{FIRST.organization}', '{OWNER}', 'owner'), ('{SECOND.organization}', '{OTHER}', 'owner'),
             ('{FIRST.organization}', '{VIEWER}', 'viewer');
        INSERT INTO public.identities (provider, subject, user_id, email, email_verified)
        SELECT 'email', id::text, id, id::text || '@fixture.example', true FROM public.users;
        INSERT INTO public.project_repositories (project_id, repo_id) VALUES (1, {REPO}), (2, {REPO});
        SELECT setval('public.drift_reports_id_seq', 9007199254740993, false);
    """)
    for user, token in TOKENS.items():
        db.query(f"INSERT INTO public.sessions (user_id, token_hash) VALUES ('{user}', decode('{digest(token)}', 'hex'))")


def scoped_write(db, pull, sql):
    return db.query(f"""
        BEGIN;
        SET LOCAL bind.org_id = '{pull.organization}'; SET LOCAL bind.project_id = '{pull.project}';
        {sql}; COMMIT;
    """, "bind_worker")


def publish_grid(db):
    # Generate pages through the same admission/publication functions used by the worker.
    scoped_write(db, FIRST, f"""
        DO $$ DECLARE
            i bigint; row record; observed_base public.repo_git_sha;
        BEGIN
            FOR i IN 1..26 LOOP
                SELECT * INTO STRICT row FROM public.drift_report_begin(1, {REPO}, i, '{FIRST.head}', '{FIRST.base}');
                PERFORM public.drift_report_publish(1, {REPO}, i, row.attempt_id, row.deletion_epoch,
                    '{FIRST.head}', '{FIRST.base}', NULL, '[]');
                observed_base := lpad(i::text, 40, '0');
                SELECT * INTO STRICT row FROM public.drift_report_begin(1, {REPO}, {NUMBER}, '{FIRST.head}', observed_base);
                PERFORM public.drift_report_publish(1, {REPO}, {NUMBER}, row.attempt_id, row.deletion_epoch,
                    '{FIRST.head}', observed_base, NULL, '[]');
            END LOOP;
        END $$
    """)


def publish_large(db, fixture, pull):
    admission = fixture.begin(pull)
    result = scoped_write(db, pull, f"""
        WITH samples AS (
            SELECT jsonb_agg('itm_' || lpad(i::text, 64, 'I') ORDER BY i) AS items,
                jsonb_agg('alr_' || lpad(i::text, 64, 'A') ORDER BY i) AS rules
            FROM generate_series(1, 35) AS sample(i)
        ), facts AS (
            SELECT jsonb_agg(jsonb_build_object('kind', 'field_removed', 'level', 'breaking',
                'base_site_id', '18446744073709551615', 'head_site_id', NULL,
                'base_hole', 9223372036854775807::bigint, 'head_hole', NULL,
                'template_id', '18446744073709551615', 'event_type_id', 'evt_' || repeat('Q', 10000),
                'field_id', 'fld_Price', 'pii_class', NULL, 'item_ids', items, 'alert_rule_ids', rules)) AS findings
            FROM samples CROSS JOIN generate_series(1, 46)
        )
        SELECT outcome || ' ' || report_id FROM facts CROSS JOIN LATERAL public.drift_report_publish(
            {pull.project}, {pull.repo}, {pull.number}, '{admission.token}', {admission.epoch},
            '{pull.head}', '{pull.base}', repeat('d', 40), findings)
    """)
    outcome, report_id = result.split()
    assert outcome == "published", result
    return report_id


def verify_privileges(db):
    for relation in ("drift_reports", "drift_report_pulls"):
        db.query(f"SELECT * FROM public.{relation}", "bind_api", error="42501")
    db.query("SELECT public.drift_inbox_page(1, NULL)", "bind_worker", error="42501")
    db.query("SELECT public.drift_inbox_epoch(1)", "bind_api", error="42501")
    assert db.query("SELECT public.drift_inbox_page(1, NULL) IS NULL", "bind_api") == "t"
    assert db.query(f"""
        SET LOCAL bind.org_id = '{FIRST.organization}'; SET LOCAL bind.project_id = '1';
        SET LOCAL bind.user_id = '{OTHER}'; SELECT public.drift_inbox_page(1, NULL) IS NULL
    """, "bind_api") == "t"


def verify(port, db, fixture):
    path = f"/repos/{REPO}/pulls/{NUMBER}/reports"

    def get(suffix="", *, user=OWNER, project=1, expected=200, code=None, origin=ORIGIN, cookie=True):
        reply = call(port, "GET", f"/v1/projects/{project}/drift{suffix}", origin=origin,
                     cookie=f"__Host-bind_session={TOKENS.get(user, '00' * 32)}" if cookie else None)
        headers, body = status(reply, expected, code)
        assert headers["cache-control"] == "no-store" and headers["vary"] == "Origin", headers
        if origin == ORIGIN:
            cors(headers)
        else:
            assert "access-control-allow-origin" not in headers, headers
        assert "application/json" in headers.get("content-type", ""), headers
        if expected == 200:
            assert int(headers["content-length"]) < 96 * 1024, headers
        else:
            assert set(body) == {"error"} and set(body["error"]) == {"code", "message", "fix"}, body
        return body

    def detail(report_id, *, suffix="", **scope):
        return get(f"{path}/{report_id}{suffix}", **scope)

    def publish(pull, variant="empty"):
        outcome, report_id = fixture.publish(fixture.begin(pull), variant).split()
        assert outcome == "published", outcome
        return report_id

    def check_page(page):
        assert set(page) == {"reports", "next_before"} and len(page["reports"]) <= 25, page
        assert all(set(row) == SUMMARY_KEYS for row in page["reports"]), page
        assert all(row["published_at"].endswith("Z") for row in page["reports"]), page
        ids = [int(row["report_id"]) for row in page["reports"]]
        assert ids == sorted(set(ids), reverse=True), page
        if page["next_before"] is not None:
            assert page["next_before"] == str(ids[-1]), page
        return page["reports"]

    known = publish(FIRST, "known")
    unknown = publish(SECOND, "unknown")
    assert known == "9007199254740993" and unknown == "9007199254740994"
    visible, = check_page(get())
    assert check_page(get(user=VIEWER)) == [visible]
    foreign, = check_page(get(user=OTHER, project=2))
    assert (visible["repo_id"], visible["pull_number"], visible["report_id"], visible["is_current"]) == (
        str(REPO), str(NUMBER), known, True)
    assert (foreign["repo_id"], foreign["pull_number"], foreign["report_id"]) == (str(REPO), str(NUMBER), unknown)
    current = detail(known)
    assert set(current) == {"report", "findings", "next_after_finding"}
    assert current["report"] == visible | {"merge_base_sha": "d" * 40}
    assert current["next_after_finding"] is None and visible["finding_count"] == 2
    removed, severity = current["findings"]
    assert set(removed) == FINDING_KEYS == set(severity)
    assert removed == dict(ordinal="1", kind="field_removed", level="breaking", base_site_id="18446744073709551615",
                           head_site_id="18446744073709551614", base_hole="1", head_hole=None, template_id="1",
                           event_type_id="evt_Paid", field_id="fld_Price", registry_ids_omitted=False, pii_class=None,
                           item_ids=["itm_Price"], item_count=1, alert_rule_ids=["alr_Price"], alert_rule_count=1)
    assert severity["item_ids"] == severity["alert_rule_ids"] == []
    assert severity["item_count"] == severity["alert_rule_count"] == 0
    unresolved = detail(unknown, user=OTHER, project=2)["findings"][0]
    assert all(unresolved[key] is None for key in ("template_id", "event_type_id", "field_id", "item_ids",
                                                    "item_count", "alert_rule_ids", "alert_rule_count"))
    assert not unresolved["registry_ids_omitted"] and unresolved["level"] == "warning"
    detail(unknown, expected=404, code=MISSING)
    detail(known, user=OTHER, project=2, expected=404, code=MISSING)
    get(f"/repos/{REPO}/pulls/1/reports/{known}", expected=404, code=MISSING)
    get(project=2, expected=404, code="project_not_found")
    get(expected=401, code="unauthenticated", cookie=False)
    get(expected=401, code="unauthenticated", user=None)
    get(expected=403, code="origin_mismatch", origin="https://outside.example")
    db.query("UPDATE public.projects SET access = 'restricted' WHERE id = 1")
    detail(known, user=VIEWER, expected=404, code="project_not_found")
    assert detail(known) == current
    db.query("UPDATE public.projects SET access = 'org' WHERE id = 1")
    db.query(f"DELETE FROM public.memberships WHERE user_id = '{VIEWER}'")
    get(user=VIEWER, expected=404, code="project_not_found")
    db.query(f"DELETE FROM public.sessions WHERE user_id = '{VIEWER}'")
    get(user=VIEWER, expected=401, code="unauthenticated")
    print("PASS scoped browser sessions, overlapping bigint pull identities, classifier facts, unknown and zero impact", flush=True)

    for raw in ("", "0", "01", "+1", "-1", "1.0", "1e2", "1%20", "1%27", "9223372036854775808"):
        get(f"?before={raw}", expected=400, code="invalid_drift_cursor")
    for raw in ("", "01", "-1", "2147483648"):
        detail(known, suffix=f"?after_finding={raw}", expected=400, code="invalid_drift_cursor")
    for raw in ("0" + known, "9223372036854775808", "1e2", known + "%27"):
        detail(raw, expected=404, code=MISSING)
    get(project="01", expected=404, code="project_not_found")

    moved = replace(FIRST, base="2" * 40)
    fixture.begin(moved)
    assert get() == {"reports": [], "next_before": None}
    assert not detail(known)["report"]["is_current"]
    assert not check_page(get(path))[0]["is_current"]
    large = publish_large(db, fixture, moved)
    assert check_page(get())[0]["report_id"] == large
    seen = []
    cursor = ""
    for expected_count in (20, 20, 6):
        page = detail(large, suffix=cursor)
        assert page["report"]["finding_count"] == 46 and len(page["findings"]) == expected_count
        for fact in page["findings"]:
            assert set(fact) == FINDING_KEYS and fact["base_hole"] == "9223372036854775807"
            assert fact["event_type_id"] is None and fact["registry_ids_omitted"]
            assert fact["item_count"] == fact["alert_rule_count"] == 35
            assert len(fact["item_ids"]) == len(fact["alert_rule_ids"]) == 25
            assert fact["item_ids"][-1].endswith("25") and fact["alert_rule_ids"][-1].endswith("25")
            seen.append(fact["ordinal"])
        cursor = f"?after_finding={page['next_after_finding']}"
    assert seen == [str(i) for i in range(1, 47)] and page["next_after_finding"] is None
    assert detail(large, suffix="?after_finding=2147483647")["findings"] == []
    fixture.begin(replace(moved, head="b" * 40))
    assert get()["reports"] == [] and not detail(large)["report"]["is_current"]
    assert fixture.publish(fixture.begin(FIRST), "empty") == f"already_published {known}"
    assert detail(known) == current and check_page(get())[0]["report_id"] == known
    print("PASS stale head and base exclusion, historical detail and prior-basis replay, bounded finding projection", flush=True)

    publish_grid(db)
    for suffix, expected_count in (("", 27), (path, 28)):
        first_page = get(suffix)
        assert len(check_page(first_page)) == 25
        second_page = get(f"{suffix}?before={first_page['next_before']}")
        rows = check_page(first_page) + check_page(second_page)
        ids = [int(row["report_id"]) for row in rows]
        assert ids == sorted(set(ids), reverse=True) and len(rows) == expected_count
        assert second_page["next_before"] is None
        if suffix:
            assert sum(row["is_current"] for row in rows) == 1 and rows[-1]["report_id"] == known
        else:
            assert len({row["pull_number"] for row in rows}) == 27 and all(row["is_current"] for row in rows)
    assert check_page(get("?before=1")) == []
    assert check_page(get(path + "?before=1")) == []
    print("PASS stable, exact keyset pagination for inbox and report history", flush=True)

    scoped_write(db, FIRST, "SELECT public.deletion_append_request(1, gen_random_uuid(), "
                            "'{\"kind\":\"record_ids\"}', ARRAY[123]::public.event_rec_seq[])")
    assert get()["reports"] == []
    detail(known, expected=404, code=MISSING)
    get(path, expected=404, code=MISSING)
    clean = publish(FIRST, "refs-unknown")
    refreshed, = detail(clean)["findings"][:1]
    assert refreshed["field_id"] == "fld_Price" and refreshed["item_ids"] is None
    assert [row["report_id"] for row in check_page(get(path))] == [clean]
    db.query(f"DELETE FROM public.project_repositories WHERE (project_id, repo_id) = (1, {REPO}); "
             f"INSERT INTO public.project_repositories (project_id, repo_id) VALUES (1, {REPO})")
    assert get()["reports"] == []
    detail(clean, expected=404, code=MISSING)
    get(path, expected=404, code=MISSING)
    detail(unknown, user=OTHER, project=2)
    pending = publish(FIRST)
    scoped_write(db, FIRST, "SELECT public.deletion_append_request(1, gen_random_uuid(), "
                            "jsonb_build_object('kind', 'actor', 'value_digest', repeat('a', 64)))")
    get(expected=404, code="project_not_found")
    detail(pending, expected=404, code=MISSING)
    scoped_write(db, SECOND, "SELECT public.deletion_append_request(2, gen_random_uuid(), '{\"kind\":\"project\"}')")
    assert db.query("SELECT count(*) FROM public.drift_reports WHERE project_id = 2") == "1"
    get(user=OTHER, project=2, expected=404, code="project_not_found")
    detail(unknown, user=OTHER, project=2, expected=404, code=MISSING)
    print("PASS deletion epoch, unlink and relink, pending deletion, and tombstone isolation", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-t92-") as tmp:
        work = Path(tmp)
        api = work / "api"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", API, "-o", api], check=True, timeout=180)
        drift = STORE_TESTS.parent
        writer = build(work, "bind-drift-inbox-writer", STORE_TESTS / "main.mpl", {
            "bind-drift-reports": drift, "bind-drift-analysis": drift.parent / "analysis",
            "bind-drift-references": drift.parent / "references",
        })
        with DB["POSTGRES"](work) as db:
            print("PostgreSQL", db.query("SHOW server_version", database="postgres"), flush=True)
            DB["bootstrap"](db, through=MIGRATION)
            seed(db)
            verify_privileges(db)
            port = open_port()
            token_file = work / "unused-token"
            token_file.write_text("unused-fixture-token\n")
            env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
            env.update(BIND_AUTH_DATABASE_URL=db.url("bind_api", "bind_test"), BIND_APP_ORIGIN=ORIGIN,
                       BIND_PUBLIC_DAILY_BYTE_CAP="1048576", BIND_AUTH_EMAIL_TEMPLATE=str(TEMPLATE),
                       BIND_AUTH_EMAIL_SENDER="login@bind.example", BIND_AUTH_SUPPORT_EMAIL="support@bind.example",
                       BIND_AUTH_POSTMARK_ENDPOINT="http://127.0.0.1:1/email",
                       BIND_AUTH_POSTMARK_TOKEN_FILE=str(token_file))
            cookie = f"__Host-bind_session={TOKENS[OWNER]}"
            with api_process(api, env, port):
                status(call(port, "GET", "/v1/session", cookie=cookie), 200)
                verify(port, db, STORE["Fixture"](db, writer))
                db.query((DB["MIGRATIONS"] / f"{MIGRATION}.down.sql").read_text(), "bind_migrator")
                headers, body = status(call(port, "GET", "/v1/projects/1/drift", cookie=cookie),
                                       503, "drift_inbox_unavailable")
                cors(headers)
                assert body == {"error": {"code": "drift_inbox_unavailable",
                                          "message": "Drift reports are temporarily unavailable.", "fix": "Try again."}}
            assert db.query("SELECT count(*) FROM public.drift_reports") == "2"
            assert db.query("SELECT to_regprocedure('public.drift_inbox_page(bigint,bigint)') IS NULL") == "t"
            print("PASS assembled API, API-only grants, generic HTTP errors, and report-preserving rollback", flush=True)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda number, _: sys.exit(128 + number))
    main()
