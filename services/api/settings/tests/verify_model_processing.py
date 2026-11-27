#!/usr/bin/env python3
"""Exercise the project model-processing setting through the assembled API."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from http.client import HTTPConnection
import argparse
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from uuid import uuid4

from verify_autonomy import (
    ADMIN, CLIENT_HEADER, FOREIGN, ORIGIN, PROJECT, RESTRICTED, ROOT, SESSION, TEMPLATE, USER_ID,
    api_process, append_deletion, call, database, mock_email, open_port, provision, run_browser, scoped, status,
)


def endpoint(project=PROJECT):
    return f"/v1/projects/{project}/settings/model-processing"


def verify(port, sql, cookies, origin, browser_work=None):
    csrf = {role: status(call(port, "GET", SESSION, cookie=cookie, origin=origin), 200)[1]["csrf_token"]
            for role, cookie in cookies.items()}

    def read(role="owner", project=PROJECT, **options):
        return call(port, "GET", endpoint(project), **({"cookie": cookies[role], "origin": origin} | options))

    def update(enabled, revision, role="owner", project=PROJECT, **options):
        settings = {"cookie": cookies[role], "csrf": csrf[role], "origin": origin} | options
        return call(port, "POST", endpoint(project), {"enabled": enabled, "expected_revision": revision}, **settings)

    for role in cookies:
        headers, state = status(read(role), 200)
        assert headers["cache-control"] == "no-store" and headers["access-control-allow-origin"] == origin
        assert state == {"enabled": True, "revision": "0", "can_edit": role in ("owner", "admin")}, state
    status(read(cookie=None), 401, "unauthenticated")
    status(read(origin="https://other.example"), 403, "origin_mismatch")
    for role, project in (("owner", FOREIGN), ("member", RESTRICTED), ("owner", "01")):
        status(read(role, project), 404, "project_not_found")
        status(update(False, "0", role, project), 404, "project_not_found")
    for role in ("member", "viewer"):
        status(update(False, "0", role), 403, "model_processing_edit_denied")
    status(update(False, "0", csrf=None), 403, "csrf_mismatch")
    status(update(False, "0", origin="https://other.example"), 403, "origin_mismatch")
    status(update(False, "0", content_type="text/plain"), 415, "json_required")
    for enabled, revision in ((1, "0"), ("false", "0"), (False, 0), (False, "00"), (False, "-1"),
                              (False, "9223372036854775808")):
        status(update(enabled, revision), 400, "invalid_model_processing")
    for raw in ('{"enabled":false,"enabled":true,"expected_revision":"0"}',
                '{"enabled":false,"expected_revision":"0","project_id":9}',
                '{"enabled":false,"expected_revision":"0"}' + " " * 128):
        with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as connection:
            connection.request("POST", endpoint(), raw, {"Origin": origin, "Content-Type": "application/json",
                               "Cookie": cookies["owner"], "X-CSRF-Token": csrf["owner"]})
            response = connection.getresponse()
            assert response.status == 400 and json.loads(response.read())["error"]["code"] == "invalid_model_processing"
    assert sql("-c", "SELECT count(*) FROM project_model_processing") == "0"
    print("PASS assembled settings API authorization, exact request shape, no-store and browser mutation checks", flush=True)

    sql("-c", """
        UPDATE llm_controls SET daily_limit_nusd=100000, default_project_daily_nusd=10000;
        INSERT INTO llm_purpose_limits VALUES ('chat.answer', 10000), ('structure.enrich', 10000);
    """)

    def reserve(purpose):
        return scoped(sql, f"SELECT decision FROM public.llm_reserve({PROJECT},'{uuid4()}',0,"
                           f"'{purpose}','fast','fixture/model',1,100)")

    with ThreadPoolExecutor(max_workers=2) as pool:
        replies = list(pool.map(lambda role: update(False, "0", role), ("owner", "admin")))
    assert sorted(response[0] for response in replies) == [200, 409], replies
    winner = USER_ID if replies[0][0] == 200 else ADMIN
    stored = {"enabled": False, "revision": "1", "can_edit": True}
    assert status(read(), 200)[1] == stored
    assert status(update(False, "1"), 200)[1] == stored
    status(update(True, "0"), 409, "model_processing_stale")
    for purpose in ("chat.answer", "structure.enrich"):
        assert reserve(purpose) == "project_processing_disabled"
    assert sql("-c", "SELECT count(*) FROM llm_calls") == "0"
    assert status(update(True, "1", "admin"), 200)[1] == {"enabled": True, "revision": "2", "can_edit": True}
    assert reserve("chat.answer") == reserve("structure.enrich") == "admitted"
    audit = json.loads(sql("-c", """
        SELECT jsonb_agg(jsonb_build_object('actor', actor_id, 'ip', host(client_address), 'details', metadata)
            ORDER BY (metadata->>'revision')::bigint) FROM audit_log WHERE action='project.model_processing.update'
    """))
    assert audit == [
        {"actor": winner, "ip": "198.51.100.1", "details": {"previous_enabled": True, "enabled": False, "revision": "1"}},
        {"actor": ADMIN, "ip": "198.51.100.1", "details": {"previous_enabled": False, "enabled": True, "revision": "2"}},
    ], audit
    revision = 2
    if browser_work is not None:
        for browser in ("chromium", "webkit"):
            run_browser(browser_work, origin, port, cookies, grep="disables model processing", project=browser)
            revision += 1
            assert status(read(), 200)[1] == {"enabled": False, "revision": str(revision), "can_edit": True}
            calls = sql("-c", "SELECT count(*) FROM llm_calls")
            for purpose in ("chat.answer", "structure.enrich"):
                assert reserve(purpose) == "project_processing_disabled"
            assert sql("-c", "SELECT count(*) FROM llm_calls") == calls
            assert sql("-c", f"""
                SELECT actor_id::text FROM audit_log WHERE action = 'project.model_processing.update'
                  AND metadata->>'revision' = '{revision}' AND metadata->>'enabled' = 'false'
            """) == USER_ID
            _, accepted = status(update(True, str(revision), "admin"), 200)
            revision += 1
            assert accepted == {"enabled": True, "revision": str(revision), "can_edit": True}
            assert reserve("chat.answer") == reserve("structure.enrich") == "admitted"
            print(f"PASS {browser} Settings disable persisted and denied both metering lanes", flush=True)
    append_deletion(sql, 970, "project")
    status(read(), 404, "project_not_found")
    status(update(False, str(revision)), 404, "project_not_found")
    print("PASS concurrent edits, audit, and committed HTTP settings stop and resume both metering lanes", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--browser", action="store_true")
    args = parser.parse_args()
    with TemporaryDirectory(prefix="bind-model-settings-") as scratch:
        work = Path(scratch)
        binary = work / "api"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api", "-o", binary],
                       check=True, timeout=150)
        with database(work) as (url, sql), mock_email() as mail:
            cookies = provision(sql)
            sql("-c", "CREATE ROLE bind_gateway LOGIN NOBYPASSRLS")
            migrations = ROOT / "db/migrations/postgres"
            for suffix in ("llm_metering", "project_deletion_requests", "project_model_processing"):
                migration, = migrations.glob(f"*_{suffix}.up.sql")
                sql("-1", "-f", migration)
            port = open_port()
            origin = f"https://127.0.0.1:{open_port()}" if args.browser else ORIGIN
            (work / "email_api_key").write_text("fixture-server-token\n")
            env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
            env.update(CREDENTIALS_DIRECTORY=str(work), BIND_AUTH_DATABASE_URL=url.replace("//postgres@", "//bind_api@"),
                       BIND_APP_ORIGIN=origin, BIND_AUTH_EMAIL_TEMPLATE=str(TEMPLATE),
                       BIND_AUTH_EMAIL_SENDER="login@bind.example", BIND_AUTH_SUPPORT_EMAIL="support@bind.example",
                       BIND_AUTH_POSTMARK_ENDPOINT=f"http://127.0.0.1:{mail.server_port}/email",
                       BIND_AUTH_CLIENT_IP_HEADER=CLIENT_HEADER, BIND_PUBLIC_DAILY_BYTE_CAP="1048576")
            mail.release.set()
            with api_process(binary, env, port):
                verify(port, sql, cookies, origin, work if args.browser else None)


if __name__ == "__main__":
    main()
