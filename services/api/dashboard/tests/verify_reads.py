#!/usr/bin/env python3
"""Exercise the production dashboard read routes against disposable PostgreSQL."""

import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parents[2] / "tests"))
from verify_auth import HIDDEN_ORG
from verify_logs import (CLIENT_HEADER, EMPTY, FOREIGN, ORIGIN, PROJECT,
                         RESTRICTED, ROOT, TEMPLATE, USER_ID, VISIBLE_ORG, api_process, call,
                         cors, database, login, mock_email, open_port, provision, status)


def prepare(sql):
    provision(sql)
    sql("-c", "CREATE ROLE bind_worker LOGIN NOBYPASSRLS; CREATE ROLE bind_loader LOGIN NOBYPASSRLS")
    migrations = ROOT / "db/migrations/postgres"
    for name in ("loader_metadata", "load_plan", "load_write_authority", "load_finish", "install_progress",
                 "load_policy", "load_install_sample", "registry", "registry_parser_spec_source", "event_visibility",
                 "dashboard_revisions", "deletion_journal"):
        path, = migrations.glob(f"*_{name}.up.sql")
        sql("-1", "-f", path)
    sql("-c", f"INSERT INTO projects (org_id, slug, name) VALUES ('{VISIBLE_ORG}', 'empty', 'Empty dashboard')")


def publish(sql, project, org, count, title):
    snapshot = {
        "spec_version": 1,
        "pages": [{"id": "pg_Payments", "title": title, "sections": [{"id": "sec_1", "items": ["itm_Total"]}]}],
        "items": [{"id": "itm_Total", "primitive": "metric_tile", "title": title,
                   "ownership": {"origin": "user", "pinned": True, "user_modified": ["title"]},
                   "validation": {"queries": [{"sample": [{"body": "synthetic stored sample"}],
                                               "parameters": ["private-storage-binding"]}]}}],
    }
    return sql("-c", f"""
      BEGIN;
      SET LOCAL ROLE bind_worker;
      SET LOCAL bind.org_id = '{org}';
      SET LOCAL bind.project_id = '{project}';
      DO $$
      BEGIN
        FOR i IN 1..{count} LOOP
          PERFORM public.dashboard_publish_revision({project}, NULLIF(i-1, 0),
            $snapshot${json.dumps(snapshot)}$snapshot$::jsonb,
            CASE WHEN i = 1 THEN 'agent' ELSE 'user' END,
            CASE WHEN i = 1 THEN 'run_Intro' ELSE '{USER_ID}' END,
            CASE WHEN i = 2 THEN 'revert' ELSE 'manual' END,
            'Dashboard revision ' || i, '[{{"op":"set_text","item":"itm_Total","reason":"Clarify the item"}}]',
            0, CASE WHEN i = 2 THEN 1 END);
        END LOOP;
      END;
      $$;
      COMMIT;
    """)


def test_reads(port, cookie, sql):
    def read(project=PROJECT, suffix="", **kwargs):
        return call(port, "GET", f"/v1/projects/{project}/dashboard{suffix}", **({"cookie": cookie} | kwargs))

    for suffix in ("", "/changelog"):
        status(read(suffix=suffix, cookie=None), 401, "unauthenticated")
        status(read(suffix=suffix, origin="https://other.bind.example"), 403, "origin_mismatch")
        for blocked in (RESTRICTED, FOREIGN, "0", "010", "4294967296"):
            status(read(blocked, suffix=suffix), 404, "project_not_found")
    headers, empty = status(read(EMPTY), 200)
    cors(headers)
    assert headers["content-type"].startswith("application/json"), headers
    assert empty == {"revision": None, "snapshot": {"spec_version": 1, "pages": [], "items": []}}, empty
    _, empty_changelog = status(read(EMPTY, "/changelog"), 200)
    assert empty_changelog == {"entries": [], "next_before": None}, empty_changelog

    headers, loaded = status(read(), 200)
    cors(headers)
    assert loaded["revision"] == "54", loaded
    snapshot = loaded["snapshot"]
    assert snapshot["pages"][0]["title"] == "Payment dashboard", loaded
    assert snapshot["items"][0]["ownership"]["pinned"], loaded
    assert "validation" not in snapshot["items"][0], loaded
    text = json.dumps(loaded)
    assert "synthetic stored sample" not in text and "private-storage-binding" not in text, loaded
    assert sql("-c", f"SELECT snapshot->'items'->0 ? 'validation' FROM dashboard_revisions "
                     f"WHERE project_id = {PROJECT} AND revision = 54") == "t"
    print("PASS authenticated live head and empty project, with samples kept out of the editable snapshot")

    headers, recent = status(read(suffix="/changelog"), 200)
    cors(headers)
    assert [entry["revision"] for entry in recent["entries"]] == [str(i) for i in range(54, 4, -1)], recent
    assert recent["next_before"] == "5", recent
    _, earlier = status(read(suffix=f"/changelog?before={recent['next_before']}"), 200)
    assert [entry["revision"] for entry in earlier["entries"]] == ["4", "3", "2", "1"], earlier
    assert earlier["next_before"] is None, earlier
    revert, initial = earlier["entries"][-2:]
    assert revert["reverts_revision"] == "1" and revert["base_revision"] == "1", revert
    assert revert["actor"] == {"kind": "user", "id": USER_ID} and revert["trigger"] == "revert", revert
    assert initial["actor"] == {"kind": "agent", "id": "run_Intro"}, initial
    assert initial["base_revision"] is None and initial["created_at"].endswith("Z"), initial
    for cursor in ("0", "01", "-1", "1.5", "not-a-revision", "9223372036854775808"):
        status(read(suffix=f"/changelog?before={cursor}"), 400, "invalid_dashboard_cursor")
    _, newest = status(read(suffix="/changelog?before=9223372036854775807"), 200)
    assert newest == recent, newest
    print("PASS bounded changelog and exclusive decimal cursor, including immutable revert links")

    def append_deletion(number, selector):
        return sql("-c", f"""
          BEGIN;
          SET LOCAL ROLE bind_worker;
          SET LOCAL bind.org_id = '{VISIBLE_ORG}';
          SET LOCAL bind.project_id = '{PROJECT}';
          SELECT public.deletion_append_request({PROJECT}, '00000000-0000-0000-0000-{number:012d}',
            $selector${json.dumps(selector)}$selector$::jsonb);
          COMMIT;
        """)

    sql("-c", f"UPDATE memberships SET role = 'viewer' WHERE user_id = '{USER_ID}' AND org_id = '{VISIBLE_ORG}'")
    status(read(), 200)
    status(read(suffix="/changelog"), 200)
    assert append_deletion(1, {"kind": "actor", "value_digest": "a" * 64}) == "1"
    status(read(), 503, "dashboard_read_unavailable")
    status(read(suffix="/changelog"), 503, "dashboard_read_unavailable")
    assert append_deletion(2, {"kind": "project"}) == "2"
    status(read(), 404, "project_not_found")
    status(read(suffix="/changelog"), 404, "project_not_found")
    sql("-c", f"DELETE FROM memberships WHERE user_id = '{USER_ID}' AND org_id = '{VISIBLE_ORG}'")
    status(read(EMPTY), 404, "project_not_found")
    print("PASS viewer reads, membership revocation, pending journal and project tombstone")


def main():
    meshc = os.environ.get("MESHC", "meshc")
    with TemporaryDirectory(prefix="bind-dashboard-reads-") as work:
        directory = Path(work)
        binary = directory / "api"
        subprocess.run([meshc, "build", ROOT / "services/api", "-o", binary], check=True, timeout=120)
        with database(directory) as (url, sql), mock_email() as mail:
            prepare(sql)
            publish(sql, PROJECT, VISIBLE_ORG, 54, "Payment dashboard")
            publish(sql, FOREIGN, HIDDEN_ORG, 1, "Foreign project canary")
            publish(sql, RESTRICTED, VISIBLE_ORG, 1, "Restricted project canary")
            (directory / "email_api_key").write_text("fixture-server-token\n")
            mail.release.set()
            env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
            env.update({
                "CREDENTIALS_DIRECTORY": str(directory), "BIND_AUTH_DATABASE_URL": url.replace("//postgres@", "//bind_api@"),
                "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE), "BIND_AUTH_EMAIL_SENDER": "login@bind.example",
                "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example", "BIND_AUTH_CLIENT_IP_HEADER": CLIENT_HEADER,
                "BIND_AUTH_POSTMARK_ENDPOINT": f"http://127.0.0.1:{mail.server_port}/email", "BIND_APP_ORIGIN": ORIGIN,
                "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576",
            })
            port = open_port()
            with api_process(binary, env, port):
                cookie, _ = login(port, mail)
                test_reads(port, cookie, sql)


if __name__ == "__main__":
    main()
