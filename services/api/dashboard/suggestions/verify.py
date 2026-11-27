#!/usr/bin/env python3
"""Drive the assembled suggestions API and optionally the built web app."""

import argparse
import json
import os
from pathlib import Path
import secrets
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


def session(sql, user):
    token = secrets.token_hex(32)
    sql("-c", f"""
        INSERT INTO sessions (token_hash, user_id, authenticated_at, created_at, last_seen_at)
        VALUES (decode('{digest(token)}', 'hex'), '{user}', now(), now(), now())
    """)
    return "__Host-bind_session=" + token


def seed_run(sql, project, org, run_id, suggestions):
    body = [dict(patch={"ops": [{"op": "add_page", "ref": "p1", "title": "Orders", "icon": "overview"}],
                       "internal": CANARY}, candidate_keys=[f"{index + 1:064x}"], reason=reason, score=0.74)
            for index, (_, reason) in enumerate(suggestions)]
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
    for name in ("field_stats", "field_stats_worker_authority", "dashboard_runs", "dashboard_suggestions"):
        path, = (ROOT / "db/migrations/postgres").glob(f"*_{name}.up.sql")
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
    assert first == dict(id=ID, reason=WHY, score=0.74, expected_revision=None,
                         expires_at=first["expires_at"], operation_count=1), first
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
                if args.browser:
                    run_browser(work, origin, port, editor)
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
