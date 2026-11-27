#!/usr/bin/env python3
"""Exercise browser action review and confirmation over the assembled native API."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from copy import deepcopy
import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory
from uuid import uuid4

from verify import (
    FRAMES, ORIGIN, ROOT, append, ask, call_api, chat_api, closed, cookie, error,
    migrate_admission, recv, replay, send, socket,
)

CHAT = Path(__file__).resolve().parents[1]
CONFIRM = runpy.run_path(str(CHAT / "confirmation/fixture/verify.py"))
STORE, QUERY = CONFIRM["STORE"], CONFIRM["QUERY"]
PROJECT, ORG, USER, TOKEN, FOREIGN, PINNED, LOG, PASSWORD = (
    CONFIRM[key] for key in ("PROJECT", "ORG", "USER", "TOKEN", "FOREIGN", "PINNED", "LOG", "PASSWORD")
)
PEER, PEER_TOKEN, SECOND_TOKEN, OTHER_THREAD = (
    STORE[key] for key in ("PEER", "PEER_TOKEN", "SECOND_TOKEN", "OTHER_THREAD")
)


def stage_driver(binary, url, port, *, origin=ORIGIN, question="Prepare a dashboard change."):
    env = os.environ | dict(CONFIRM_DATABASE=url.replace("//postgres@", "//bind_api@"),
                            CONFIRM_PROJECT=PROJECT, CONFIRM_ORG=ORG, CONFIRM_USER=USER,
                            CONFIRM_TOKEN=TOKEN)

    def open_turn():
        command = ask(str(uuid4()), text=question)
        with socket(port, TOKEN, PROJECT, origin=origin) as ws:
            thread = append(ws, command)["thread_id"]
        turn_env = env | dict(CONFIRM_THREAD=thread, CONFIRM_ASK=command["request_id"])

        def call(operation, **values):
            settings = {f"CONFIRM_{key.upper()}": str(value) for key, value in values.items()}
            result = subprocess.run([binary], env=turn_env | settings | dict(CONFIRM_OP=operation),
                                    check=True, capture_output=True, text=True, timeout=12)
            return json.loads(result.stdout)

        basis = call("open")
        assert set(basis) == {"cutoff", "registry", "deletion"}, basis

        def stage(index, kind, body, target="", base=""):
            result = call("stage", index=index, kind=kind, target=target, base=base,
                          body=CONFIRM["encode"](body), **basis)
            assert set(result) == {"id"}, result
            return result["id"]

        return thread, command["request_id"], stage

    return open_turn


def confirm(ws, thread, action, seq):
    send(ws, dict(kind="confirm", seq=seq, thread_id=thread, action_id=action))


def save_proposal():
    item = json.loads((ROOT / "lib/query/schema/fixtures/valid/item-log-stream.json").read_text())
    item.update(id=LOG, query={"kind": "logs", "source": {"scope": "project"}, "time": {"range": "1h"}, "limit": 10},
                ownership={"origin": "user", "pinned": False, "user_modified": []},
                provenance={"created_by": "chat"}, validation={"sample_rows": ["SAMPLE_CANARY"]})
    placed = deepcopy(CONFIRM["BASE"])
    placed["pages"][0]["sections"][0]["items"].append(LOG)
    placed["items"].append(item)
    return placed, item


def verify(port, http, driver, url, sql, reads):
    open_turn = stage_driver(driver, url, port)
    thread, _, stage = open_turn()
    absent = str(uuid4())

    def review(action, *, token=TOKEN, project=PROJECT, selected=thread, origin=ORIGIN, status=200):
        route = f"/v1/projects/{project}/chat/threads/{selected}/actions/{action}"
        code, headers, body = call_api(http, "GET", route, cookie=cookie(token) if token else None, origin=origin)
        assert code == status, (route, code, body)
        assert headers["cache-control"] == "no-store" and headers["vary"] == "Origin", headers
        assert headers.get("access-control-allow-origin") == (ORIGIN if origin == ORIGIN else None), headers
        assert len(body) < 2200, body
        return json.loads(body)

    def pending(action, kind, target, title, **fields):
        assert review(action) == dict(action_id=action, status="pending", kind=kind, target_id=target,
                                      title=title, **fields)

    def applied(action, kind, target, version, *, seq, selected=thread):
        return dict(kind="action", status="applied", seq=0, reply_to=seq, thread_id=selected,
                    action_id=action, action_kind=kind, target_id=target, version=version)

    def census():
        return sql("-c", """
            SELECT (SELECT count(*) FROM dashboard_revisions),
                   (SELECT count(*) FROM dashboard_changelog),
                   (SELECT count(*) FROM alert_rule_versions),
                   (SELECT jsonb_object_agg(id, status) FROM chat_pending_actions),
                   (SELECT count(*) FROM chat_frames)
        """), len(reads)

    def denied(ws, action, code, selected=thread, seq=90):
        before = census()
        confirm(ws, selected, action, seq)
        error(ws, code, seq)
        assert census() == before

    assert CONFIRM["dashboard"](sql, PROJECT, "NULL", CONFIRM["BASE"]) == "1"
    placed, item = save_proposal()
    save = stage(0, "save", placed, LOG, 1)
    old_head = stage(1, "save", placed, LOG, 1)
    sql("-c", f"""
        INSERT INTO chat_threads(project_id,user_id,id,first_request_id) VALUES
            ({PROJECT},'{PEER}','{thread}','{uuid4()}'),
            ({FOREIGN},'{USER}','{thread}','{uuid4()}');
    """)
    pending(save, "save_item", LOG, item["title"])
    missing = review(absent, status=404)
    assert missing["error"]["code"] == "chat_action_not_found"
    for action, options in (
        (save, {"token": PEER_TOKEN}), (save, {"project": FOREIGN}),
        (save, {"selected": OTHER_THREAD}), (save, {"project": "0" + PROJECT}),
        ("bad-id", {}), (save, {"selected": "bad-thread"}),
    ):
        assert review(action, status=404, **options) == missing
    assert review(save, token=None, status=401)["error"]["code"] == "unauthenticated"
    assert review(save, origin="https://wrong.example", status=403)["error"]["code"] == "origin_mismatch"

    before = census()
    for options in ({"origin": "https://wrong.example"}, {"headers": [("Origin", ORIGIN)]}, {"token": None}):
        with socket(port, **({"token": TOKEN, "project": PROJECT} | options)) as ws:
            closed(ws, 1008)
    with socket(port, PEER_TOKEN, PROJECT) as ws:
        denied(ws, save, "no_pending_action")
    with socket(port, TOKEN, FOREIGN) as ws:
        denied(ws, save, "no_pending_action")
    with socket(port, TOKEN, PROJECT) as ws:
        denied(ws, save, "no_pending_action", OTHER_THREAD)
        denied(ws, absent, "no_pending_action")
    assert census() == before and len(reads) == 0
    print("PASS scoped review projection, strict upgrade, and zero unauthorized database effects or queries", flush=True)

    def save_on_socket(token, seq):
        with socket(port, token, PROJECT) as ws:
            confirm(ws, thread, save, seq)
            assert recv(ws) == applied(save, "save_item", LOG, "2", seq=seq)

    with ThreadPoolExecutor(max_workers=2) as workers:
        futures = [workers.submit(save_on_socket, token, seq) for token, seq in ((TOKEN, 17), (SECOND_TOKEN, 18))]
        for future in futures:
            future.result(timeout=12)
    assert sql("-c", f"SELECT count(*) FROM dashboard_changelog WHERE actor_id = '{save}'") == "1"
    proof = json.loads(sql("-c", f"SELECT snapshot FROM dashboard_revisions WHERE project_id={PROJECT} AND revision=2"))
    saved = next(row for row in proof["items"] if row["id"] == LOG)
    assert sorted(row["body"] for row in saved["validation"]["queries"][0]["sample_rows"]) == ["deleted", "visible"]
    assert reads and all(params["SQL_bind_project"] == PROJECT and login == "bind_dash" and status == 200
                         for _, params, login, status in reads), reads
    reads_before_retry = len(reads)
    save_on_socket(SECOND_TOKEN, 19)
    assert len(reads) == reads_before_retry
    assert review(save, token=SECOND_TOKEN) == dict(action_id=save, status="applied", kind="save_item",
                                                  target_id=LOG, version="2")
    with socket(port, TOKEN, PROJECT) as ws:
        frames, page = replay(ws, thread, 0)
        assert [frame["kind"] for frame in frames] == ["status", "done"] and page["head_seq"] == 2
        denied(ws, old_head, "action_base_changed")
    assert review(old_head, status=404) == missing
    print("PASS real dashboard execution, concurrent and reconnect receipts, no replay frame, and exact-head rejection", flush=True)

    alert_rule = {"rule": {"name": "Checkout errors", "type": "threshold",
                           "query": {"builtin": "error_count", "group_by": ["service"]},
                           "condition": {"op": "gt", "value": 2}},
                  "channel_ids": [CONFIRM["CHANNEL"]]}
    alert = stage(2, "alert_tool", alert_rule)
    rule = sql("-c", f"SELECT target_id FROM chat_pending_actions WHERE id='{alert}'")
    pending(alert, "create_alert", rule, "Checkout errors")

    note = CONFIRM["NOTE"]
    bad = note | {"title": "Changed", "ownership": note["ownership"] | {"pinned": False}}
    bad_update = stage(3, "update", bad, PINNED, 2)
    long_title = "🧪" * 256
    expires = stage(4, "update", note | {"title": long_title}, PINNED, 2)
    pending(expires, "update_item", PINNED, long_title[:160], changed_fields=["title"])
    sql("-c", f"UPDATE chat_pending_actions SET expires_at=clock_timestamp() WHERE id='{expires}'")
    assert review(expires, status=404) == missing

    replacement = note | {"title": "Updated title", "config": {"text": "PRIVATE_CANARY"},
                          "ownership": note["ownership"] | {"user_modified": ["title", "description", "config"]}}
    replacement.pop("description")
    update = stage(5, "update", replacement, PINNED, 2)
    pending(update, "update_item", PINNED, "Updated title", changed_fields=["title", "description", "config"])
    with socket(port, TOKEN, PROJECT) as ws:
        denied(ws, bad_update, "action_validation_failed")
        denied(ws, expires, "no_pending_action")
        confirm(ws, thread, update, 20)
        assert recv(ws) == applied(update, "update_item", PINNED, "3", seq=20)
        confirm(ws, thread, alert, 21)
        assert recv(ws) == applied(alert, "create_alert", rule, "1", seq=21)
    assert review(save)["version"] == "2"
    assert review(update)["version"] == "3"
    applied_alert = review(alert)
    assert applied_alert == dict(action_id=alert, status="applied", kind="create_alert", target_id=rule, version="1")
    sql("-c", f"UPDATE chat_pending_actions SET expires_at=clock_timestamp() WHERE id='{alert}'")
    assert review(alert, status=404) == missing
    with socket(port, TOKEN, PROJECT) as ws:
        before = census()
        confirm(ws, thread, alert, 23)
        assert recv(ws) == applied(alert, "create_alert", rule, "1", seq=23)
        assert census() == before
    print("PASS bounded title and safe field summary, all three receipt kinds, validation denial and expiry", flush=True)

    rejected = stage(6, "alert_tool", alert_rule)
    sql("-c", f"UPDATE chat_pending_actions SET status='rejected', draft=NULL WHERE id='{rejected}'")
    assert review(rejected, status=404) == missing
    stale = stage(7, "alert_tool", alert_rule)
    with socket(port, SECOND_TOKEN, PROJECT) as ws:
        before = census()
        sql("-c", f"DELETE FROM sessions WHERE token_hash=decode('{STORE['digest'](SECOND_TOKEN)}','hex')")
        confirm(ws, thread, stale, 22)
        closed(ws, 1008)
        assert census() == before
    sql("-c", f"UPDATE dashboard_registry_epochs SET epoch=epoch+1 WHERE project_id={PROJECT}")
    with socket(port, TOKEN, PROJECT) as ws:
        denied(ws, stale, "action_authority_changed")
    assert review(stale, status=404) == review(save, status=404) == missing

    new_thread, _, new_stage = open_turn()
    deletion = new_stage(0, "alert_tool", alert_rule)
    assert review(deletion, selected=new_thread)["status"] == "pending"
    assert STORE["append_deletion"](sql, 8127, "record_ids", [2]) == "1"
    assert review(deletion, selected=new_thread, status=404) == missing
    with socket(port, TOKEN, PROJECT) as ws:
        denied(ws, deletion, "action_authority_changed", new_thread)
        before = census()
        assert STORE["append_deletion"](sql, 8128, "project") == "2"
        confirm(ws, new_thread, deletion, 24)
        closed(ws, 1008)
        assert census() == before
    assert review(deletion, selected=new_thread, status=404) == missing
    print("PASS stale session, registry, deletion and tombstone fencing", flush=True)


def build_fixtures(work):
    binary = work / "api"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", ROOT / "services/api", "-o", binary],
                   check=True, timeout=150)
    return binary, CONFIRM["build"](work)


@contextmanager
def confirmation_fixture(work, binary, ch, *, origin=ORIGIN):
    with STORE["database"](work) as (url, sql), QUERY["traced_clickhouse"](ch) as (endpoint, reads, _):
        CONFIRM["setup"](sql)
        migrate_admission(sql)
        sql("-1", "-f", FRAMES)
        password_file = work / "clickhouse-credential"
        password_file.write_text(PASSWORD)
        env = dict(BIND_APP_ORIGIN=origin, BIND_LOGS_CLICKHOUSE_URL=endpoint,
                   BIND_LOGS_CLICKHOUSE_PASSWORD_FILE=str(password_file))
        with chat_api(work, binary, url, assembled=True, environment=env) as (port, http):
            yield port, http, url, sql, reads


def main():
    with TemporaryDirectory(prefix="bind-chat-action-wire-") as scratch:
        work = Path(scratch)
        binary, driver = build_fixtures(work)
        with QUERY["clickhouse"]() as ch:
            CONFIRM["seed"](ch)
            with confirmation_fixture(work, binary, ch) as (port, http, url, sql, reads):
                print("PostgreSQL", sql("-c", "SHOW server_version"), "ClickHouse", ch.execute("SELECT version()"),
                      flush=True)
                verify(port, http, driver, url, sql, reads)
    print("PASS stopped fixture processes and removed disposable build and database resources", flush=True)


if __name__ == "__main__":
    main()
