#!/usr/bin/env python3
"""Verify T7.4 action confirmation in the production web build and native API."""

import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from uuid import uuid4

from verify import open_port
from verify_confirmation_wire import (
    CONFIRM, LOG, ORG, PROJECT, QUERY, ROOT, TOKEN, USER, build_fixtures,
    confirmation_fixture, cookie, save_proposal, stage_driver,
)

QUESTION = "Can you save recent checkout logs to the Orders page?"
ANSWER = "Review the proposed dashboard item."


def publish_offer(sql, thread, request, action):
    # Receipt-only asks do not create a turn. Enroll this fixture ask, then
    # use the same scoped claim and publication used by ChatFrames.
    sql("-c", f"""
        INSERT INTO public.chat_frame_turns (project_id,user_id,thread_id,request_id,deadline)
        VALUES ({PROJECT},'{USER}','{thread}','{request}',clock_timestamp() + interval '120 seconds')
    """)
    scope = f"""
        BEGIN; SET LOCAL ROLE bind_api;
        SET LOCAL bind.org_id = '{ORG}'; SET LOCAL bind.project_id = '{PROJECT}';
        SET LOCAL bind.user_id = '{USER}';
    """
    args = f"{PROJECT},'{USER}','{thread}','{request}','{uuid4()}'"
    assert sql("-c", scope + f"SELECT status, deletion_epoch FROM public.chat_frames_claim({args}); COMMIT") == "claimed|0"
    expires_ns = int(sql("-c", f"""
        SELECT (extract(epoch FROM expires_at) * 1000000000)::bigint
        FROM chat_pending_actions WHERE id='{action}'
    """))
    content = json.dumps([dict(kind="action", action_id=action), dict(kind="text", text=ANSWER)])
    assert sql("-c", scope + f"""
        SELECT * FROM public.chat_frames_publish({args}, 0, 'complete', $frames${content}$frames$, {expires_ns});
        COMMIT;
    """) == "committed|3|5"


def run_browser(work, origin, port, http, url, thread, request, action, title, engine, drop_ack):
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1",
        "-keyout", work / "browser.key", "-out", work / "browser.crt",
    ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
    pg = Path(os.environ.get("PG_BINDIR") or subprocess.check_output(["pg_config", "--bindir"], text=True).strip())
    web = ROOT / "web"
    subprocess.run([
        web / "node_modules/.bin/playwright", "test", "--config", "fixture/chat-confirmation.playwright.config.ts",
        "--project", engine, "--output", work / "browser-results",
    ], cwd=web, env={
        **os.environ, "BIND_API_PROXY": "", "VITE_BIND_API_ORIGIN": "",
        "BIND_CHAT_BROWSER": json.dumps(dict(
            work=str(work), origin=origin, cookie=cookie(TOKEN), user=USER, project=PROJECT, thread=thread,
            request=request, action=action, title=title, target=LOG, question=QUESTION, answer=ANSWER,
            http=f"http://127.0.0.1:{http}", ws=f"ws://127.0.0.1:{port}", psql=str(pg / "psql"), database=url,
            dropAck=drop_ack,
        )),
    }, check=True, timeout=90)


def verify_publication(sql, action, expected_item, reads):
    head, = json.loads(sql("-c", "SELECT json_agg(head_revision) FROM dashboards"))
    assert head == 2
    revisions = json.loads(sql("-c", "SELECT json_agg(snapshot ORDER BY revision) FROM dashboard_revisions"))
    base, saved = revisions
    assert base == CONFIRM["BASE"], base
    assert saved["pages"][0]["sections"][0]["items"] == [CONFIRM["PINNED"], LOG], saved
    old, item = saved["items"]
    assert old == CONFIRM["NOTE"], old
    for key in ("id", "title", "query", "ownership", "provenance"):
        assert item[key] == expected_item[key], item
    assert sorted(row["body"] for row in item["validation"]["queries"][0]["sample_rows"]) == ["deleted", "visible"]
    before, entry = json.loads(sql("-c", """
        SELECT json_agg(to_jsonb(c) ORDER BY revision) FROM dashboard_changelog c
    """))
    assert (before["revision"], before["actor_kind"]) == (1, "user"), before
    assert (entry["revision"], entry["base_revision"], entry["actor_kind"], entry["actor_id"], entry["trigger"]) == (
        2, 1, "chat", action, "chat_confirmation",
    ), entry
    assert [(change["op"], change.get("item", change.get("page"))) for change in entry["changes"]] == [
        ("change_page", CONFIRM["PAGE"]), ("add_item", LOG),
    ], entry
    assert sql("-c", """
        SELECT NOT EXISTS (
            SELECT FROM pg_class
            WHERE relname IN ('dashboard_revisions', 'dashboard_changelog')
              AND has_table_privilege('bind_api', oid, 'UPDATE, DELETE')
        )
    """) == "t"
    assert reads and all(params["SQL_bind_project"] == PROJECT and login == "bind_dash" and status == 200
                         for _, params, login, status in reads), reads


def main():
    with TemporaryDirectory(prefix="bind-chat-action-browser-") as scratch:
        work = Path(scratch)
        binary, driver = build_fixtures(work)
        with QUERY["clickhouse"]() as ch:
            CONFIRM["seed"](ch)
            print("ClickHouse", ch.execute("SELECT version()"), flush=True)
            for engine in ("chromium", "webkit"):
                for drop_ack in (False, True):
                    case = work / f"{engine}-{drop_ack}"
                    case.mkdir()
                    origin = f"https://127.0.0.1:{open_port()}"
                    with confirmation_fixture(case, binary, ch, origin=origin) as (port, http, url, sql, reads):
                        print(engine, "drop acknowledgement" if drop_ack else "deliver acknowledgement",
                              "PostgreSQL", sql("-c", "SHOW server_version"), flush=True)
                        assert CONFIRM["dashboard"](sql, PROJECT, "NULL", CONFIRM["BASE"]) == "1"
                        thread, request, stage = stage_driver(driver, url, port, origin=origin, question=QUESTION)()
                        proposed, item = save_proposal()
                        action = stage(0, "save", proposed, LOG, 1)
                        publish_offer(sql, thread, request, action)
                        assert not reads, reads
                        run_browser(case, origin, port, http, url, thread, request, action, item["title"], engine, drop_ack)
                        verify_publication(sql, action, item, reads)
                        print("PASS one immutable revision and changelog entry with scoped ClickHouse evidence", flush=True)
    print("PASS stopped fixture processes and removed disposable build and database resources", flush=True)


if __name__ == "__main__":
    main()
