#!/usr/bin/env python3
"""Check project autonomy through the assembled API and the built web app."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parents[2] / "dashboard/tests"))
from verify_reads import (CLIENT_HEADER, FOREIGN, ORIGIN, PROJECT, RESTRICTED, ROOT, TEMPLATE, USER_ID, VISIBLE_ORG,
                          api_process, append_deletion, call, database, mock_email, open_port, prepare, status)
from verify_auth import SESSION, digest

ADMIN = "f0000000-0000-4000-8000-000000000001"
MEMBER = "f0000000-0000-4000-8000-000000000002"
VIEWER = "f0000000-0000-4000-8000-000000000003"
RUN = "f0000000-0000-4000-8000-000000000004"
MANUAL = "f0000000-0000-4000-8000-000000000005"
API = f"/v1/projects/{PROJECT}/settings/dashboard-autonomy"
MIGRATION = "20261127084200_dashboard_autonomy_audit"


def provision(sql):
    prepare(sql)
    migrations = ROOT / "db/migrations/postgres"
    for name in ("field_stats", "field_stats_worker_authority", "dashboard_runs", "dashboard_autonomy_audit"):
        migration, = migrations.glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)
    sql("-1", "-f", migrations / f"{MIGRATION}.down.sql", "-f", migrations / f"{MIGRATION}.up.sql")
    sql("-c", f"UPDATE memberships SET role = 'owner' WHERE user_id = '{USER_ID}' AND org_id = '{VISIBLE_ORG}'")
    cookies = {}
    for role, user in (("owner", USER_ID), ("admin", ADMIN), ("member", MEMBER), ("viewer", VIEWER)):
        if role != "owner":
            sql("-c", f"""
              INSERT INTO users(id) VALUES ('{user}');
              INSERT INTO identities(provider, subject, user_id, email, email_verified)
                VALUES ('email', 'fixture-{role}', '{user}', '{role}@acme.example', true);
              INSERT INTO memberships(org_id, user_id, role) VALUES ('{VISIBLE_ORG}', '{user}', '{role}');
            """)
        token = secrets.token_hex(32)
        sql("-c", f"""
          INSERT INTO sessions(token_hash, user_id, authenticated_at, created_at, last_seen_at)
          VALUES (decode('{digest(token)}', 'hex'), '{user}', now(), now(), now());
        """)
        cookies[role] = f"__Host-bind_session={token}"
    return cookies


def scoped(sql, statement, role="bind_worker"):
    return sql("-c", f"""
      SET LOCAL ROLE {role};
      SET LOCAL bind.org_id = '{VISIBLE_ORG}';
      SET LOCAL bind.project_id = '{PROJECT}';
      {statement}
    """)


def prepare_run(sql):
    signal = ("jsonb_build_object('total_events', 200, 'published_event_types', 3, 'first_event_ns', "
              "(extract(epoch FROM now() - interval '1 second') * 1000000000)::bigint)")
    assert scoped(sql, f"SELECT dashboard_run_admit({PROJECT}, '{RUN}', 'first_structured_events', NULL, {signal})") == "admitted"
    lease = scoped(sql, f"SELECT dashboard_run_step({PROJECT}, '{RUN}', 'claim', NULL, NULL, NULL, NULL)->>'lease'")
    for number, evidence in ((1, {}), (3, {"inputs_hash": "a" * 64}), (4, {"candidates": []}), (5, {"scores": []}),
                             (6, {"model_output": None}), (7, {"dropped": []}), (8, {"dropped": []})):
        assert scoped(sql, f"SELECT dashboard_run_step({PROJECT}, '{RUN}', 'checkpoint', '{lease}', {number}, "
                           f"'{json.dumps(evidence)}', NULL)->>'status'") == "checkpointed"
    return lease


def verify_http(port, sql, origin, cookies):
    csrf = {role: status(call(port, "GET", SESSION, cookie=cookie, origin=origin), 200)[1]["csrf_token"]
            for role, cookie in cookies.items()}

    def read(role="owner", **options):
        return call(port, "GET", API, **({"cookie": cookies[role], "origin": origin} | options))

    def save(mode, version, role="owner", **options):
        args = {"cookie": cookies[role], "origin": origin, "csrf": csrf[role]} | options
        return call(port, "POST", API, {"mode": mode, "expected_version": version}, **args)

    status(read(cookie=None), 401, "unauthenticated")
    status(read(origin="https://foreign.example"), 403, "origin_mismatch")
    for project, role in ((FOREIGN, "owner"), (RESTRICTED, "viewer"), ("01", "owner")):
        status(call(port, "GET", API.replace(PROJECT, project), cookie=cookies[role], origin=origin), 404, "project_not_found")
    for role in cookies:
        response, policy = status(read(role), 200)
        assert response["cache-control"] == "no-store"
        assert policy == {"mode": "automatic", "version": "0", "can_edit": role in ("owner", "admin")}, policy
    for role in ("member", "viewer"):
        status(save("off", "0", role), 403, "autonomy_edit_denied")
    for mode, version in (("always", "0"), ("automatic", "00"), ("automatic", "9223372036854775808"), ("off", 0)):
        status(save(mode, version), 400, "invalid_autonomy")
    status(save("off", "0", csrf=None), 403, "csrf_mismatch")
    assert sql("-c", "SELECT count(*) FROM dashboard_run_settings") == "0"
    print("PASS default reads, owner and admin authority, closed mode and version, project scope and CSRF", flush=True)

    lease = prepare_run(sql)
    publication = (f"SELECT dashboard_run_step({PROJECT}, '{RUN}', 'publication', '{lease}', NULL, NULL, NULL)->>'status'")
    assert scoped(sql, publication) == "apply"
    with ThreadPoolExecutor(max_workers=2) as pool:
        replies = list(pool.map(lambda role: save("suggest_only", "0", role), ("owner", "admin")))
    assert sorted(response[0] for response in replies) == [200, 409], replies
    winner = ADMIN if replies[1][0] == 200 else USER_ID
    assert status(read(), 200)[1] == {"mode": "suggest_only", "version": "1", "can_edit": True}
    assert scoped(sql, publication) == "suggest"
    assert status(save("suggest_only", "1"), 200)[1]["version"] == "1"
    status(save("off", "0"), 409, "autonomy_stale")
    assert status(save("automatic", "1", "admin"), 200)[1]["version"] == "2"
    assert scoped(sql, publication) == "suggest"
    assert status(save("off", "2"), 200)[1]["version"] == "3"
    assert scoped(sql, publication) == "policy_off"
    assert scoped(sql, f"SELECT dashboard_run_admit({PROJECT}, '{MANUAL}', 'weekly_review', NULL, '{{}}')") == "policy_off"
    assert scoped(sql, f"SELECT dashboard_run_admit({PROJECT}, '{MANUAL}', 'user_request', '{MEMBER}', '{{}}')") == "admitted"
    audit = json.loads(sql("-c", """
      SELECT jsonb_agg(jsonb_build_object('actor', actor_id, 'client', host(client_address), 'detail', metadata)
        ORDER BY (metadata->>'version')::bigint) FROM audit_log WHERE action = 'dashboard.autonomy.update'
    """))
    assert audit == [
        {"actor": winner, "client": "198.51.100.1", "detail": {"previous": "automatic", "mode": "suggest_only", "version": "1"}},
        {"actor": ADMIN, "client": "198.51.100.1", "detail": {"previous": "suggest_only", "mode": "automatic", "version": "2"}},
        {"actor": USER_ID, "client": "198.51.100.1", "detail": {"previous": "automatic", "mode": "off", "version": "3"}},
    ], audit
    assert sql("-c", "SELECT count(*) FROM dashboard_revisions") == "0"
    print("PASS concurrent change, audit and idempotence, automatic publication fence, and off with manual requests", flush=True)


def run_browser(work, origin, port, cookies, *, grep="saves autonomy", project=None):
    if not (work / "browser.crt").exists():
        subprocess.run([
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1",
            "-keyout", work / "browser.key", "-out", work / "browser.crt",
        ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
    web = ROOT / "web"
    subprocess.run([
        web / "node_modules/.bin/playwright", "test", "--config", "fixture/dashboard-autonomy.playwright.config.ts",
        "--output", work / "browser-results", "--grep", grep, *(["--project", project] if project else []),
    ], cwd=web, env={**os.environ, "BIND_API_PROXY": f"http://127.0.0.1:{port}", "VITE_BIND_API_ORIGIN": "",
                     "BIND_AUTONOMY_ORIGIN": origin, "BIND_AUTONOMY_WORK": str(work),
                     "BIND_AUTONOMY_OWNER": cookies["owner"], "BIND_AUTONOMY_VIEWER": cookies["viewer"]},
        check=True, timeout=120)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--browser", action="store_true")
    args = parser.parse_args()
    with TemporaryDirectory(prefix="bind-dashboard-autonomy-api-") as scratch:
        work = Path(scratch)
        binary = work / "api"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api", "-o", binary],
                       check=True, timeout=150)
        with database(work) as (url, sql), mock_email() as mail:
            cookies = provision(sql)
            port = open_port()
            origin = f"https://127.0.0.1:{open_port()}" if args.browser else ORIGIN
            (work / "email_api_key").write_text("fixture-server-token\n")
            env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
            env.update({"CREDENTIALS_DIRECTORY": str(work), "BIND_AUTH_DATABASE_URL": url.replace("//postgres@", "//bind_api@"),
                        "BIND_APP_ORIGIN": origin, "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE),
                        "BIND_AUTH_EMAIL_SENDER": "login@bind.example", "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example",
                        "BIND_AUTH_POSTMARK_ENDPOINT": f"http://127.0.0.1:{mail.server_port}/email",
                        "BIND_AUTH_CLIENT_IP_HEADER": CLIENT_HEADER, "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576"})
            mail.release.set()
            with api_process(binary, env, port):
                verify_http(port, sql, origin, cookies)
                if args.browser:
                    run_browser(work, origin, port, cookies)
                    assert sql("-c", "SELECT count(*) FROM audit_log WHERE action = 'dashboard.autonomy.update'") == "5"
                append_deletion(sql, 972, "project")
                status(call(port, "GET", API, cookie=cookies["owner"], origin=origin), 404, "project_not_found")
                assert mail.messages.empty()
                print("PASS project tombstone hides dashboard autonomy", flush=True)


if __name__ == "__main__":
    main()
