#!/usr/bin/env python3
"""Drive the assembled suggestions API and optionally the built web app."""

import argparse
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parents[1] / "tests"))
from verify_reads import (EMPTY, FOREIGN, HIDDEN_ORG, ORIGIN, PROJECT, RESTRICTED, ROOT, TEMPLATE,
                          USER_ID, VISIBLE_ORG, api_process, append_deletion, call, database, mock_email, open_port,
                          prepare, status)
from verify_auth import SESSION, digest

VIEWER = "10000000-0000-4000-8000-000000000003"
ID = "30000000-0000-4000-8000-000000000001"
EXPIRED = "30000000-0000-4000-8000-000000000002"
OTHER = "30000000-0000-4000-8000-000000000003"
WHY = "Order volume is available for the payments dashboard."
CANARY = "private-test-patch-metadata"
RENAME_PROJECT = "4294967294"
ACCEPT = "30000000-0000-4000-8000-000000000007"
INVALID = "30000000-0000-4000-8000-000000000008"
RENAME = "30000000-0000-4000-8000-000000000009"
EMPTY_SNAPSHOT = {"spec_version": 1, "pages": [], "items": []}


def session(sql, user):
    token = secrets.token_hex(32)
    sql("-c", f"""
        INSERT INTO sessions (token_hash, user_id, authenticated_at, created_at, last_seen_at)
        VALUES (decode('{digest(token)}', 'hex'), '{user}', now(), now(), now())
    """)
    return "__Host-bind_session=" + token


def seed_run(sql, project, org, run_id, suggestions, *, patches=()):
    body = [dict(patch={"ops": [{"op": "add_page", "ref": "p1", "title": "Orders", "icon": "overview"}],
                       "internal": CANARY}, candidate_keys=[f"{index + 1:064x}"], reason=reason, score=0.74)
            for index, (_, reason) in enumerate(suggestions)]
    for entry, patch in zip(body, patches):
        entry["patch"] = patch
    sql("-c", f"""
      SET LOCAL bind.org_id = '{org}';
      SET LOCAL bind.project_id = '{project}';
      SET LOCAL ROLE bind_worker;
      DO $$
        DECLARE lease uuid;
        DECLARE checkpoint record;
        BEGIN
          IF dashboard_run_admit({project}, '{run_id}', 'first_structured_events', NULL,
            jsonb_build_object('total_events', 200, 'published_event_types', 3, 'first_event_ns',
                              (extract(epoch FROM now() - interval '1 second') * 1000000000)::bigint)) <> 'admitted'
          THEN RAISE EXCEPTION 'fixture run admission failed'; END IF;
          lease := (dashboard_run_step({project}, '{run_id}', 'claim', NULL, NULL, NULL, NULL) ->> 'lease')::uuid;
          FOR checkpoint IN SELECT * FROM (VALUES (1, '{{}}'), (3, '{{"inputs_hash":"{'a' * 64}"}}'),
              (4, '{{"candidates":[]}}'), (5, '{{"scores":[]}}'), (6, '{{"model_output":null}}'),
              (7, '{{"dropped":[]}}'), (8, '{{"dropped":[]}}')) AS stage(number, evidence)
          LOOP
            IF dashboard_run_step({project}, '{run_id}', 'checkpoint', lease, checkpoint.number,
                                  checkpoint.evidence::jsonb, NULL) ->> 'status' <> 'checkpointed'
            THEN RAISE EXCEPTION 'fixture checkpoint failed'; END IF;
          END LOOP;
          IF (dashboard_stage_suggestions({project}, '{run_id}', lease, $offers${json.dumps(body)}$offers$)
              ->> 'count')::int <> {len(body)} THEN RAISE EXCEPTION 'fixture staging failed'; END IF;
          IF dashboard_run_step({project}, '{run_id}', 'finish', lease, NULL, '{{"applied_patches":[]}}', NULL)
            ->> 'status' <> 'completed' THEN RAISE EXCEPTION 'fixture finish failed'; END IF;
        END
      $$;
    """)
    for index, (identifier, _) in enumerate(suggestions, 1):
        sql("-c", f"UPDATE dashboard_suggestions SET id = '{identifier}' "
                  f"WHERE (project_id, run_id, ordinal) = ({project}, '{run_id}', {index})")


def provision(sql, browser):
    prepare(sql)
    for name in ("field_stats", "field_stats_worker_authority", "dashboard_runs", "dashboard_suggestions",
                 "dashboard_negative_signals", "dashboard_suggestion_acceptance"):
        path, = (ROOT / "db/migrations/postgres").glob(f"*_{name}.up.sql")
        sql("-1", "-f", path)
    sql("-1", "-f", path.with_name(path.name.replace(".up.sql", ".down.sql")))
    sql("-1", "-f", path)
    sql("-c", f"""
      INSERT INTO users (id) VALUES ('{VIEWER}');
      INSERT INTO identities(provider, subject, user_id, email, email_verified)
        VALUES ('email', 'fixture-inbox-viewer', '{VIEWER}', 'viewer@acme.example', true);
      INSERT INTO memberships(org_id, user_id, role) VALUES ('{VISIBLE_ORG}', '{VIEWER}', 'viewer');
      ALTER ROLE bind_api SET timezone = 'Asia/Tokyo';
    """)
    offers = [(ID, WHY), (EXPIRED, "Expired suggestion")]
    if browser:
        offers.extend([(f"30000000-0000-4000-8000-00000000000{index}", f"Review the {name} order overview.")
                       for index, name in enumerate(("chromium", "webkit"), 4)])
    seed_run(sql, PROJECT, VISIBLE_ORG, "20000000-0000-4000-8000-000000000001", offers)
    seed_run(sql, FOREIGN, HIDDEN_ORG, "20000000-0000-4000-8000-000000000002", [(OTHER, "Other tenant")])
    sql("-c", f"UPDATE dashboard_suggestions SET expires_at = now() - interval '1 second' WHERE id = '{EXPIRED}'")
    return session(sql, USER_ID), session(sql, VIEWER)


def materializer(work):
    source = work / "materializer"
    source.mkdir()
    shutil.copyfile(HERE.with_name("materialize.mpl.fixture"), source / "main.mpl")
    patches = ROOT / "services/worker/dashboard/patches"
    record = ROOT / "lib/record"
    (source / "mesh.toml").write_text(f'''[package]
name = "bind-fixture-suggestion-materializer"
version = "0.1.0"

[dependencies]
bind-dashboard-patches = {{ path = {json.dumps(str(patches))} }}
bind-record = {{ path = {json.dumps(str(record))} }}
''')
    binary = work / "materialize"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", source, "-o", binary], check=True, timeout=100)

    def materialize(project, run, head, base, draft, ops):
        env = os.environ | {
            "FIXTURE_PROJECT": project, "FIXTURE_RUN": run, "FIXTURE_HEAD": head or "",
            "FIXTURE_BASE": json.dumps(base), "FIXTURE_DRAFT": json.dumps(draft), "FIXTURE_OPS": json.dumps(ops),
        }
        return json.loads(subprocess.check_output([binary], env=env, timeout=10))

    return materialize


def seed_acceptance(sql, materialize):
    run = "20000000-0000-4000-8000-000000000003"
    note = {"id": "itm_Orders", "primitive": "note", "title": "Order context", "layout": {"w": 12, "h": 2},
            "ownership": {"origin": "agent", "pinned": False, "user_modified": []},
            "provenance": {"created_by": "dashboard-agent", "reason": "Explain the overview.",
                           "run": "run_" + run.replace("-", "")},
            "config": {"text": "Review settled orders from this overview."}}
    page = {"id": "pg_Orders", "title": "Order overview", "sections": [
        {"id": "sec_Orders", "title": "Order activity", "items": [note["id"]]},
    ]}
    draft = {"spec_version": 1, "pages": [page], "items": [note]}
    ops = [{"op": "add_page", "index": 0, "page": page["id"], "summary": "Add the order overview."},
           {"op": "add_section", "index": 1, "page": page["id"], "section": "sec_Orders", "summary": "Add order activity."},
           {"op": "add_note", "index": 2, "page": page["id"], "section": "sec_Orders", "item": note["id"],
            "summary": "Add order context."}]
    invalid = draft | {"items": [note | {"layout": {"w": 13, "h": 2}}]}
    sql("-c", f"INSERT INTO dashboard_run_settings (project_id, autoplay, epoch) VALUES ({EMPTY}, 'suggest_only', 1)")
    seed_run(sql, EMPTY, VISIBLE_ORG, run, [(ACCEPT, "Add an order overview."), (INVALID, "Invalid note.")],
             patches=[materialize(EMPTY, run, None, EMPTY_SNAPSHOT, spec, ops) for spec in (draft, invalid)])

    run = "20000000-0000-4000-8000-000000000004"
    base = draft | {"pages": [page | {"title": "Draft overview"}]}
    rename = {"op": "set_text", "index": 0, "page": page["id"], "summary": "Name the order overview.", "rename_to": page["title"]}
    sql("-c", f"""
        INSERT INTO projects (org_id, slug, name) VALUES ('{VISIBLE_ORG}', 'rename', 'Rename dashboard');
        INSERT INTO dashboard_run_settings (project_id, autoplay, epoch) VALUES ({RENAME_PROJECT}, 'suggest_only', 1);
        SET LOCAL bind.org_id = '{VISIBLE_ORG}';
        SET LOCAL bind.project_id = '{RENAME_PROJECT}';
        SET LOCAL ROLE bind_worker;
        SELECT dashboard_publish_revision({RENAME_PROJECT}, NULL, $snapshot${json.dumps(base)}$snapshot$,
            'user', '{USER_ID}', 'manual', 'Initial dashboard', '[]');
    """)
    seed_run(sql, RENAME_PROJECT, VISIBLE_ORG, run, [(RENAME, "Rename the order overview.")],
             patches=[materialize(RENAME_PROJECT, run, "1", base, draft, [rename])])


def verify_http(port, sql, origin, editor, viewer):
    route = f"/v1/projects/{PROJECT}/dashboard/suggestions"
    _, current = status(call(port, "GET", SESSION, cookie=editor, origin=origin), 200)
    _, readonly = status(call(port, "GET", SESSION, cookie=viewer, origin=origin), 200)
    csrf = current["csrf_token"]
    for project in (FOREIGN, RESTRICTED, "0", "01"):
        status(call(port, "GET", f"/v1/projects/{project}/dashboard/suggestions", cookie=editor, origin=origin),
               404, "project_not_found")
    status(call(port, "GET", route, origin=origin), 401, "unauthenticated")
    status(call(port, "GET", route, cookie=editor, origin="https://different.example"), 403, "origin_mismatch")
    status(call(port, "GET", route, cookie=viewer, origin=origin), 403, "dashboard_edit_denied")
    assert status(call(port, "GET", f"/v1/projects/{EMPTY}/dashboard/suggestions", cookie=editor, origin=origin),
                  200)[1] == {"suggestions": []}
    headers, inbox = status(call(port, "GET", route, cookie=editor, origin=origin), 200)
    assert headers["cache-control"] == "no-store" and headers["access-control-allow-origin"] == origin
    assert CANARY not in json.dumps(inbox) and OTHER not in json.dumps(inbox)
    first = inbox["suggestions"][0]
    assert first == dict(id=ID, reason=WHY, score=0.74, expected_revision=None, can_accept=False,
                         expires_at=first["expires_at"], operation_count=1, preview=[]), first
    assert first["expires_at"].endswith("Z") and EXPIRED not in json.dumps(inbox)

    def dismiss(identifier=ID, body=None, **options):
        args = {"cookie": editor, "origin": origin, "csrf": csrf} | options
        return call(port, "POST", f"{route}/{identifier}/dismiss", {} if body is None else body, **args)

    status(dismiss(csrf=None), 403, "csrf_mismatch")
    status(dismiss(csrf=readonly["csrf_token"], cookie=viewer), 403, "dashboard_edit_denied")
    status(dismiss(body={"id": OTHER}), 400, "invalid_suggestion_request")
    status(dismiss("unknown"), 404, "suggestion_not_found")
    status(dismiss(OTHER), 404, "suggestion_not_found")
    status(dismiss(EXPIRED), 409, "suggestion_not_open")
    for _ in range(2):
        assert status(dismiss(), 200)[1] == {"status": "dismissed"}
    assert ID not in [item["id"] for item in status(call(port, "GET", route, cookie=editor, origin=origin), 200)[1]["suggestions"]]
    assert sql("-c", f"SELECT count(*) FROM dashboard_suppressions WHERE project_id = {PROJECT}") == "1"
    assert sql("-c", f"SELECT count(*) FROM dashboard_revisions WHERE project_id = {PROJECT}") == "0"
    print("PASS real authenticated suggestions list, private metadata omission, scoped dismissal and unchanged head", flush=True)


def verify_acceptance(port, sql, origin, editor, viewer, browser, work):
    def csrf(cookie):
        return status(call(port, "GET", SESSION, cookie=cookie, origin=origin), 200)[1]["csrf_token"]

    def accept(project=EMPTY, identifier=ACCEPT, head=None, *, user=editor, **options):
        args = {"cookie": user, "origin": origin, "csrf": csrf(user)} | options
        return call(port, "POST", f"/v1/projects/{project}/dashboard/suggestions/{identifier}/accept",
                    {"expected_revision": head}, **args)

    def dashboard(project):
        return status(call(port, "GET", f"/v1/projects/{project}/dashboard", cookie=editor, origin=origin), 200)[1]

    _, inbox = status(call(port, "GET", f"/v1/projects/{EMPTY}/dashboard/suggestions", cookie=editor, origin=origin), 200)
    offer = next(row for row in inbox["suggestions"] if row["id"] == ACCEPT)
    assert offer["can_accept"] and offer["preview"][0] == {"summary": "Add the order overview."}, offer
    assert not any(field in json.dumps(offer) for field in ("base_digest", "delta", "candidate_key", "FIXTURE")), offer
    assert dashboard(EMPTY)["revision"] is None
    assert dashboard(RENAME_PROJECT)["snapshot"]["pages"][0]["title"] == "Draft overview"
    status(accept(csrf=None), 403, "csrf_mismatch")
    status(accept(user=viewer), 403, "dashboard_edit_denied")
    status(accept(PROJECT), 404, "suggestion_not_found")
    status(accept(head="1"), 409, "suggestion_stale")
    status(accept(identifier=INVALID), 422, "dashboard_save_invalid_snapshot")
    assert dashboard(EMPTY)["revision"] is None

    if browser:
        run_browser(work, origin, port, editor)
    else:
        assert status(accept(), 200)[1] == {"revision": "1"}
        assert status(accept(RENAME_PROJECT, RENAME, "1"), 200)[1] == {"revision": "2"}
    assert status(accept(), 200)[1] == {"revision": "1"}
    assert status(accept(RENAME_PROJECT, RENAME, "1"), 200)[1] == {"revision": "2"}
    status(accept(identifier=INVALID), 409, "suggestion_stale")
    assert dashboard(EMPTY)["revision"] == "1" and dashboard(RENAME_PROJECT)["revision"] == "2"
    for project in (EMPTY, RENAME_PROJECT):
        assert dashboard(project)["snapshot"]["pages"][0]["title"] == "Order overview"
    assert sql("-c", f"SELECT count(*) FROM dashboard_revisions WHERE project_id = {EMPTY}") == "1"
    assert sql("-c", f"SELECT count(*) FROM dashboard_revisions WHERE project_id = {RENAME_PROJECT}") == "2"
    assert sql("-c", f"SELECT snapshot#>>'{{pages,0,title}}' FROM dashboard_revisions "
                     f"WHERE project_id = {RENAME_PROJECT} AND revision = 1") == "Draft overview"
    assert sql("-c", f"SELECT count(*) FROM dashboard_changelog WHERE project_id IN ({EMPTY}, {RENAME_PROJECT}) "
                     f"AND trigger = 'suggestion_accepted' AND actor_kind = 'user' AND actor_id = '{USER_ID}'") == "2"
    assert sql("-c", f"SELECT applied#>>'{{0,title}}' FROM dashboard_revision_suppression_metadata "
                     f"WHERE project_id = {RENAME_PROJECT} AND revision = 2") == "Order overview"
    print("PASS suggest-only acceptance, snapshot validation, stale head, replay, immutable revisions and rename metadata", flush=True)


def run_browser(work, origin, port, cookie):
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1",
        "-keyout", work / "browser.key", "-out", work / "browser.crt",
    ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
    web = ROOT / "web"
    subprocess.run([
        web / "node_modules/.bin/playwright", "test", "--config", "fixture/dashboard-suggestions.playwright.config.ts",
        "--output", work / "browser-results",
    ], cwd=web, env={**os.environ, "BIND_API_PROXY": f"http://127.0.0.1:{port}", "VITE_BIND_API_ORIGIN": "",
                     "BIND_SUGGESTIONS_ORIGIN": origin, "BIND_SUGGESTIONS_COOKIE": cookie,
                     "BIND_SUGGESTIONS_WORK": str(work)}, check=True, timeout=120)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--browser", action="store_true")
    args = parser.parse_args()
    with TemporaryDirectory(prefix="bind-dashboard-suggestions-api-") as scratch:
        work = Path(scratch)
        binary = work / "api"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api", "-o", binary],
                       check=True, timeout=150)
        materialize = materializer(work)
        with database(work) as (url, sql), mock_email() as mail:
            editor, viewer = provision(sql, args.browser)
            port = open_port()
            origin = f"https://127.0.0.1:{open_port()}" if args.browser else ORIGIN
            (work / "email_api_key").write_text("fixture-server-token\n")
            env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
            env.update({"CREDENTIALS_DIRECTORY": str(work), "BIND_AUTH_DATABASE_URL": url.replace("//postgres@", "//bind_api@"),
                        "BIND_APP_ORIGIN": origin, "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE),
                        "BIND_AUTH_EMAIL_SENDER": "login@bind.example", "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example",
                        "BIND_AUTH_POSTMARK_ENDPOINT": f"http://127.0.0.1:{mail.server_port}/email",
                        "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576"})
            mail.release.set()
            with api_process(binary, env, port):
                verify_http(port, sql, origin, editor, viewer)
                seed_acceptance(sql, materialize)
                verify_acceptance(port, sql, origin, editor, viewer, args.browser, work)
                if args.browser:
                    assert sql("-c", f"SELECT count(*) FROM dashboard_suggestions WHERE project_id = {PROJECT} "
                                     "AND status = 'dismissed'") == "3"
                    assert sql("-c", f"SELECT count(*) FROM dashboard_suppressions WHERE project_id = {PROJECT}") == "3"
                append_deletion(sql, 971, "project")
                status(call(port, "GET", f"/v1/projects/{PROJECT}/dashboard/suggestions", cookie=editor, origin=origin),
                       404, "project_not_found")
                print("PASS project tombstone hides the inbox", flush=True)
                assert mail.messages.empty()


if __name__ == "__main__":
    main()
