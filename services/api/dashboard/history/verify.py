#!/usr/bin/env python3
"""Verify dashboard history and revert through the assembled API."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
from urllib.parse import parse_qs, urlsplit

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parents[1] / "tests"))
from verify_reads import (CLIENT_HEADER, EMPTY, FOREIGN, HIDDEN_ORG, ORIGIN, PROJECT, RESTRICTED,
                          ROOT, TEMPLATE, USER_ID, VISIBLE_ORG, api_process, append_deletion,
                          call, database, mock_email, open_port, prepare, status)
from verify_auth import CONFIRM, EMAIL, EMAIL_ROUTE, SESSION

ANCHOR = 9_007_199_254_740_992
TARGET = str(ANCHOR + 1)
HEAD = str(ANCHOR + 51)
REVERTED = str(ANCHOR + 52)
OTHER_USER = "10000000-0000-0000-0000-000000000003"
OTHER_EMAIL = "reader@other.example"
TIMESTAMP = "2026-11-26T15:20:01.123456Z"
REASON = "Use the name everyone knows."
SUMMARY = "Renamed the overview page"
PUBLIC_CHANGE = {"op": "change_page", "page": "pg_Overview", "reason": REASON}


def snapshot(title):
    return json.dumps({"spec_version": 1, "pages": [{"id": "pg_Overview", "title": title,
                       "sections": []}], "items": []})


def seed_history(sql):
    prior, renamed = snapshot("Overview"), snapshot("Commerce")
    prepare(sql)
    audit, = (ROOT / "db/migrations/postgres").glob("*_dashboard_revert_audit.up.sql")
    sql("-1", "-f", audit)
    sql("-c", f"""
      ALTER ROLE bind_api SET timezone = 'Asia/Tokyo';
      INSERT INTO users (id) VALUES ('{OTHER_USER}');
      INSERT INTO identities(provider, subject, user_id, email, email_verified)
      VALUES ('email', 'other-history-reader', '{OTHER_USER}', '{OTHER_EMAIL}', true);
      INSERT INTO memberships (org_id, user_id, role) VALUES ('{HIDDEN_ORG}', '{OTHER_USER}', 'viewer');
      SET LOCAL bind.project_id = '{FOREIGN}';
      SELECT public.dashboard_publish_revision({FOREIGN}, NULL, $doc${prior}$doc$,
        'chat', 'thr_Other', 'chat_save', 'Other tenant entry', '[]');
    """)
    sql("-c", f"""
      BEGIN;
      INSERT INTO dashboards(project_id) VALUES ({PROJECT});
      INSERT INTO dashboard_revisions(project_id, revision, snapshot)
      VALUES ({PROJECT}, {ANCHOR}, $doc${prior}$doc$);
      -- Seed one predecessor beyond the JavaScript safe integer range.
      -- Only its base foreign key needs a bypass. All later rows use the publisher.
      SET LOCAL session_replication_role = replica;
      INSERT INTO dashboard_changelog(project_id, revision, base_revision, actor_kind, actor_id,
        trigger, summary, changes, suggested)
      VALUES ({PROJECT}, {ANCHOR}, {ANCHOR - 1}, 'user', '{USER_ID}', 'seed', 'Initial dashboard', '[]', 0);
      SET LOCAL session_replication_role = origin;
      UPDATE dashboards SET head_revision = {ANCHOR} WHERE project_id = {PROJECT};
      SET LOCAL bind.project_id = '{PROJECT}';
      SET LOCAL ROLE bind_worker;
      SELECT public.dashboard_publish_revision({PROJECT}, {ANCHOR}, $doc${renamed}$doc$,
        'agent', 'run_History', 'scheduled', '{SUMMARY}', jsonb_build_array(
          $change${json.dumps(PUBLIC_CHANGE)}$change$::jsonb ||
            jsonb_build_object('snapshot', repeat('private-sample', 85000), 'query', 'private-query'),
          '{{"op":"set_text","item":{{"secret":"private-item"}},"reason":42,"items":["itm_Public"],
            "pages":["pg_Public",["private-page"]],"validation":"private-validation"}}'::jsonb,
          '{{"op":{{"secret":"private-operation"}}}}'::jsonb
        ), 2);
      DO $$
      BEGIN
        FOR n IN 2..51 LOOP
          PERFORM public.dashboard_publish_revision({PROJECT}, {ANCHOR} + n - 1, $doc${renamed}$doc$,
            'user', '{USER_ID}', 'manual_edit',
            CASE WHEN n = 51 THEN repeat('é', 600) ELSE 'Dashboard unchanged' END, '[]');
        END LOOP;
      END;
      $$;
      RESET ROLE;
      UPDATE dashboard_changelog SET created_at = '2026-11-26 10:20:01.123456-05'
        WHERE project_id = {PROJECT} AND revision = {TARGET};
      COMMIT;
    """)


def login(port, mail, origin, email):
    headers, _ = status(call(port, "POST", EMAIL_ROUTE, {"email": email}, origin=origin), 202)
    nonce = headers["set-cookie"].split(";", 1)[0]
    _, _, message = mail.messages.get(timeout=4)
    assert message["To"] == email, message
    link = re.search(r"https://[^\s]+", message["TextBody"]).group()
    token, = parse_qs(urlsplit(link).query)["token"]
    headers, _ = status(call(port, "POST", CONFIRM, {"token": token}, cookie=nonce, origin=origin), 200)
    cookie = headers["set-cookie"].split(";", 1)[0]
    _, session = status(call(port, "GET", SESSION, cookie=cookie, origin=origin), 200)
    return cookie, session["csrf_token"]


def verify(port, sql, origin, editor, viewer, browser):
    cookie, csrf = editor
    route = f"/v1/projects/{PROJECT}/dashboard/changelog"

    def get(query="", *, project=PROJECT, session=cookie, app_origin=origin):
        return call(port, "GET", f"/v1/projects/{project}/dashboard/changelog{query}",
                    cookie=session, origin=app_origin)

    def revert():
        return call(port, "POST", f"{route}/{TARGET}/revert", {"expected_revision": HEAD},
                    cookie=cookie, csrf=csrf, origin=origin)

    status(get(session=None), 401, "unauthenticated")
    status(get("?before=0", session=cookie.split("=")[0] + "=" + "0" * 64), 401, "unauthenticated")
    status(get(app_origin="https://other.bind.example"), 403, "origin_mismatch")
    for project in (FOREIGN, RESTRICTED, "0", "01", "4294967296"):
        status(get(project=project), 404, "project_not_found")
    status(get(session=viewer), 404, "project_not_found")
    _, other = status(get(project=FOREIGN, session=viewer), 200)
    assert other["head_revision"] == "1" and other["can_revert"] is False, other
    foreign_entry, = other["entries"]
    assert foreign_entry["summary"] == "Other tenant entry", other
    assert foreign_entry["actor"] == {"kind": "chat", "id": "thr_Other"}, other
    _, empty = status(get(project=EMPTY), 200)
    assert empty == {"head_revision": None, "can_revert": True, "entries": [], "next_before": None}, empty
    print("PASS authenticated project isolation in both directions, origin, and empty history", flush=True)

    headers, latest = status(get(), 200)
    assert headers["access-control-allow-origin"] == origin and headers["cache-control"] == "no-store", headers
    assert latest["head_revision"] == HEAD and latest["can_revert"] is True, latest
    assert latest["next_before"] == str(ANCHOR + 2), latest
    assert [entry["revision"] for entry in latest["entries"]] == [
        str(i) for i in range(ANCHOR + 51, ANCHOR + 1, -1)
    ], latest
    assert latest["entries"][0]["summary"] == "é" * 512, latest["entries"][0]
    _, older = status(get(f"?before={latest['next_before']}"), 200)
    assert older["head_revision"] == HEAD and older["can_revert"] is True and older["next_before"] is None, older
    target, anchor = older["entries"]
    assert target["revision"] == TARGET and anchor["revision"] == str(ANCHOR), older
    assert target["created_at"] == TIMESTAMP and target["reverts_revision"] is None, target
    assert target["actor"] == {"kind": "agent", "id": "run_History"}, target
    assert target["summary"] == SUMMARY and target["suggested"] == 2, target
    assert target["changes"] == [PUBLIC_CHANGE, {"op": "set_text", "items": ["itm_Public"]}, None], target
    _, exactly_full = status(get(f"?before={ANCHOR + 50}"), 200)
    assert len(exactly_full["entries"]) == 50 and exactly_full["next_before"] is None, exactly_full
    assert status(get("?before=1"), 200)[1]["entries"] == []
    assert status(get("?before=9223372036854775807"), 200)[1] == latest
    for cursor in ("", "0", "01", "-1", "+1", "1.5", "1e1", "%201", "%31", "9223372036854775808"):
        status(get(f"?before={cursor}"), 400, "invalid_dashboard_cursor")
    print("PASS 50-entry bound, exclusive cursors, exact int64 IDs and UTC timestamps, public changes", flush=True)

    membership = f"WHERE user_id = '{USER_ID}' AND org_id = '{VISIBLE_ORG}'"
    sql("-c", f"UPDATE memberships SET role = 'viewer' {membership}")
    assert status(get(), 200)[1]["can_revert"] is False
    status(revert(), 403, "dashboard_edit_denied")
    sql("-c", f"UPDATE memberships SET role = 'member' {membership}")

    if browser:
        browser(cookie)
    else:
        assert status(revert(), 200)[1] == {"revision": REVERTED}
    _, after = status(get(), 200)
    assert after["head_revision"] == REVERTED and after["can_revert"] is True, after
    entry = after["entries"][0]
    reason = f"Reverted dashboard revision {TARGET}."
    assert entry["revision"] == REVERTED and entry["reverts_revision"] == TARGET, entry
    assert entry["actor"] == {"kind": "user", "id": USER_ID} and entry["summary"] == reason, entry
    assert entry["changes"] == [{"op": "revert", "pages": ["pg_Overview"], "items": [], "reason": reason}], entry
    assert status(get(f"?before={ANCHOR + 2}"), 200)[1]["entries"][0] == target
    _, dashboard = status(call(port, "GET", route.removesuffix("/changelog"), cookie=cookie, origin=origin), 200)
    assert dashboard["snapshot"]["pages"][0]["title"] == "Overview", dashboard
    assert sql("-c", "SELECT count(*) FROM audit_log WHERE action = 'dashboard.revert'") == "1"
    print("PASS viewer read and denial, member revert publishes an audited entry and restores the page", flush=True)

    assert append_deletion(sql, 1, "actor", value_digest="a" * 64) == "1"
    status(get(), 503, "dashboard_read_unavailable")
    assert append_deletion(sql, 2, "project") == "2"
    status(get(), 404, "project_not_found")
    print("PASS pending deletion and project tombstone match dashboard readers", flush=True)


def run_browser(work, origin, port, cookie):
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1",
        "-keyout", work / "browser.key", "-out", work / "browser.crt",
    ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
    web = ROOT / "web"
    subprocess.run([
        web / "node_modules/.bin/playwright", "test", "--config", "fixture/dashboard-changelog.playwright.config.ts",
        "--output", work / "browser-results",
    ], cwd=web, env={
        **os.environ, "BIND_API_PROXY": f"http://127.0.0.1:{port}", "VITE_BIND_API_ORIGIN": "",
        "BIND_HISTORY_ORIGIN": origin, "BIND_HISTORY_COOKIE": cookie, "BIND_HISTORY_WORK": str(work),
        "BIND_HISTORY_TARGET": TARGET, "BIND_HISTORY_BEFORE": str(ANCHOR + 2), "BIND_HISTORY_REVERTED": REVERTED,
    }, check=True, timeout=120)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--browser", action="store_true", help="publish the revert through the real web app")
    args = parser.parse_args()
    with TemporaryDirectory(prefix="bind-dashboard-history-") as temporary:
        work = Path(temporary)
        binary = work / "api"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api", "-o", binary],
                       check=True, timeout=150)
        with database(work) as (url, sql), mock_email() as mail:
            print(f"PostgreSQL {sql('-c', 'SHOW server_version')}", flush=True)
            seed_history(sql)
            (work / "email_api_key").write_text("fixture-server-token\n")
            mail.release.set()
            port = open_port()
            origin = f"https://127.0.0.1:{open_port()}" if args.browser else ORIGIN
            env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
            env.update({
                "CREDENTIALS_DIRECTORY": str(work), "BIND_AUTH_DATABASE_URL": url.replace("//postgres@", "//bind_api@"),
                "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE), "BIND_AUTH_EMAIL_SENDER": "login@bind.example",
                "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example", "BIND_AUTH_CLIENT_IP_HEADER": CLIENT_HEADER,
                "BIND_AUTH_POSTMARK_ENDPOINT": f"http://127.0.0.1:{mail.server_port}/email", "BIND_APP_ORIGIN": origin,
                "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576",
            })
            with api_process(binary, env, port):
                editor = login(port, mail, origin, EMAIL)
                viewer, _ = login(port, mail, origin, OTHER_EMAIL)
                browser = (lambda cookie: run_browser(work, origin, port, cookie)) if args.browser else None
                verify(port, sql, origin, editor, viewer, browser)


if __name__ == "__main__":
    main()
