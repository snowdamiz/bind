#!/usr/bin/env python3
"""Run the native confirmation adapter and pending store against disposable databases."""

from copy import deepcopy
from datetime import datetime, timedelta, timezone
from hashlib import sha256
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory
from uuid import uuid4

HERE = Path(__file__).resolve().parent
CHAT = HERE.parents[1]
API = CHAT.parent
ROOT = API.parents[1]
STORE = runpy.run_path(str(CHAT / "actions/fixture/verify.py"))
QUERY = runpy.run_path(str(CHAT / "tools/run_query/fixture/verify.py"))
PROJECT, ORG, USER, THREAD, TOKEN, FOREIGN, HIDDEN_ORG, ASK = (
    STORE[key] for key in ("PROJECT", "VISIBLE_ORG", "USER_ID", "THREAD", "TOKEN", "FOREIGN", "HIDDEN_ORG", "ASK")
)
CHANNEL = "chn_fixture"
PASSWORD = "confirmation-fixture"
PINNED = "itm_Pinned"
LOG = "itm_NewLogs"
PAGE = "pg_Orders"
NOTE = {"id": PINNED, "primitive": "note", "title": "Pinned item", "layout": {"w": 12, "h": 2},
        "config": {"text": "Fixture note"}, "description": "Old description",
        "ownership": {"origin": "agent", "pinned": True, "user_modified": ["title"]},
        "provenance": {"created_by": "dashboard-agent", "run": "run_Initial"}}
BASE = {"spec_version": 1, "pages": [{"id": PAGE, "title": "Orders",
        "ownership": {"origin": "agent", "pinned": True, "user_modified": []}, "sections": [
            {"id": "sec_Overview", "title": "Overview", "items": [PINNED]},
            {"id": "sec_Other", "title": "Other", "items": []},
        ]}], "items": [NOTE]}


def encode(value):
    return json.dumps(value, separators=(",", ":"))


def build(work):
    package = work / "fixture"
    package.mkdir()
    shutil.copyfile(HERE / "main.mpl.in", package / "main.mpl")
    adapter = package / "chat/confirmation"
    adapter.mkdir(parents=True)
    for path in HERE.parent.glob("*.mpl"):
        shutil.copyfile(path, adapter / path.name)
    alerts = package / "alerts"
    alerts.mkdir()
    for filename in ("spec.mpl", "execution.mpl"):
        shutil.copyfile(API / "alerts" / filename, alerts / filename)
    shutil.copyfile(CHAT / "tools/create_alert/chat_create_alert.mpl", package / "chat_create_alert.mpl")
    dependencies = {
        "bind-chat-actions": CHAT / "actions",
        "bind-dashboard-save": API / "dashboard_save",
        "bind-chat-save-item": CHAT / "tools/save_item/.mesh-package",
        "bind-chat-update-item": CHAT / "tools/update_item/.mesh-package",
    }
    (package / "mesh.toml").write_text(
        '[package]\nname = "bind-chat-confirmation-fixture"\nversion = "0.1.0"\n\n[dependencies]\n'
        + "".join(f"{name} = {{ path = {encode(str(path))} }}\n" for name, path in dependencies.items())
    )
    binary = work / "confirmation"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", binary],
                   cwd=work, check=True, timeout=150)
    return binary


def dashboard(sql, project, expected, snapshot):
    return sql("-c", f"""
        BEGIN;
        SET LOCAL bind.project_id = '{project}';
        SELECT dashboard_publish_revision({project}, {expected}, $snapshot${encode(snapshot)}$snapshot$,
          'user', '{USER}', 'manual_edit', 'Fixture dashboard', '[]');
        COMMIT;
    """)


def seed(ch):
    ch.execute(f"CREATE USER bind_dash IDENTIFIED BY '{PASSWORD}' DEFAULT ROLE bind_dash_role")
    ch.execute("CREATE USER logs_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    now = datetime.now(timezone.utc).replace(microsecond=0)
    timestamp = (now - timedelta(minutes=3)).strftime("%Y-%m-%d %H:%M:%S")
    rows = [
        dict(project_id=int(project), ts=timestamp, rec_seq=seq, retention_days=30,
             service="checkout", body=body)
        for project, seq, body in ((PROJECT, 1, "visible"), (PROJECT, 2, "deleted"), (FOREIGN, 3, "foreign"))
    ]
    ch.execute("INSERT INTO bind.logs FORMAT JSONEachRow\n" + "\n".join(map(encode, rows)), user="logs_seed")
    minute = (now - timedelta(minutes=3)).replace(second=0).strftime("%Y-%m-%d %H:%M:%S")
    ch.execute("INSERT INTO bind.template_counts_1m FORMAT JSONEachRow\n" + "\n".join(
        encode(dict(project_id=int(project), minute=minute, env="production", service=service,
                    severity=17, event_id=1, record_count=count))
        for project, service, count in ((PROJECT, "checkout", 4), (FOREIGN, "foreign", 999))))


def setup(sql):
    STORE["setup"](sql)
    sql("-c", "CREATE ROLE bind_gateway LOGIN NOBYPASSRLS")
    for name in ("project_deletion_requests", "alert_incidents"):
        migration, = (ROOT / "db/migrations/postgres").glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)


def verify(binary, url, sql, endpoint, reads, before_reply):
    env = os.environ | dict(CONFIRM_DATABASE=url.replace("//postgres@", "//bind_api@"),
                            CONFIRM_CLICKHOUSE=endpoint, CONFIRM_PASSWORD=PASSWORD, CONFIRM_PROJECT=PROJECT,
                            CONFIRM_ORG=ORG, CONFIRM_USER=USER, CONFIRM_THREAD=THREAD, CONFIRM_TOKEN=TOKEN)

    def call(op, *, ask=ASK, **fields):
        settings = {f"CONFIRM_{key.upper()}": str(value) for key, value in fields.items()}
        process = subprocess.run([binary], env=env | dict(CONFIRM_OP=op, CONFIRM_ASK=ask) | settings,
                                 check=True, capture_output=True, text=True, timeout=20)
        return json.loads(process.stdout)

    def new_turn():
        ask = str(uuid4())
        sql("-c", f"""
            INSERT INTO chat_messages(project_id,user_id,thread_id,ordinal,request_id,content)
            SELECT {PROJECT},'{USER}','{THREAD}',max(ordinal)+1,'{ask}','Fixture confirmation'
            FROM chat_messages WHERE (project_id, user_id, thread_id) = ({PROJECT},'{USER}','{THREAD}')
        """)
        return ask, call("open", ask=ask)

    def stage(turn, index, kind, body, target="", base=""):
        ask, basis = turn
        return call("stage", ask=ask, index=index, kind=kind, target=target,
                    base=base, body=encode(body), **basis)

    def apply(turn, action, **options):
        return call("confirm", ask=turn[0], id=action, **options)

    def census():
        return sql("-c", """
            SELECT (SELECT count(*) FROM dashboard_revisions),
                   (SELECT count(*) FROM dashboard_changelog),
                   (SELECT count(*) FROM alert_rule_versions),
                   (SELECT count(*) FROM chat_pending_actions WHERE status = 'applied')
        """)

    def reject(turn, action, error, **options):
        before = census()
        assert apply(turn, action, **options) == {"error": error}
        assert census() == before
        assert sql("-c", f"SELECT status FROM chat_pending_actions WHERE id = '{action}'") == "pending"

    def snapshot(revision):
        return json.loads(sql("-c", f"SELECT snapshot FROM dashboard_revisions WHERE "
                                    f"(project_id, revision) = ({PROJECT}, {revision})"))

    def changelog(revision, action, effects):
        kind, actor, trigger, changes = sql("-F", "\t", "-c", f"""
            SELECT actor_kind, actor_id, trigger, changes FROM dashboard_changelog
            WHERE (project_id, revision) = ({PROJECT}, {revision})
        """).split("\t")
        assert (kind, actor, trigger) == ("chat", action, "chat_confirmation")
        assert [(entry["op"], entry.get("item", entry.get("page"))) for entry in json.loads(changes)] == effects

    alert = {"rule": {"name": "Checkout errors", "type": "threshold",
                      "query": {"builtin": "error_count", "group_by": ["service"]},
                      "condition": {"op": "gt", "value": 2}},
             "channel_ids": [CHANNEL]}
    turn = (ASK, call("open"))
    staged = stage(turn, 0, "alert_tool", alert)
    assert "id" in staged, staged
    action = staged["id"]
    rule_id = "alr_" + sha256(encode(dict(turn_id=ASK, call_index=0)).encode()).hexdigest()
    assert len(reads) == 0
    reject(turn, action, "action_validation_unavailable", clickhouse="")
    assert apply(turn, action) == {"id": action, "kind": "alert_created", "target": rule_id, "version": 1}
    policy, proof = (json.loads(value) for value in sql("-F", "\t", "-c", f"""
        SELECT spec, validation FROM alert_rule_versions WHERE (project_id, rule_id) = ({PROJECT}, '{rule_id}')
    """).split("\t"))
    assert policy["channels"] == [CHANNEL] and policy["provenance"] == {"created_by": "chat"}
    assert (proof["execution"], proof["source"], proof["statements"], proof["result_rows"]) == ("measured", "rollup", 1, 1)
    assert len(reads) == 1 and reads[-1][3] == 200, reads
    forged = policy | {"id": "alr_Forged", "provenance": {"created_by": "user"}}
    action = stage(turn, 1, "alert", forged, forged["id"])["id"]
    reject(turn, action, "action_validation_rule")
    assert len(reads) == 1, reads
    action = stage(turn, 2, "alert_tool", alert)["id"]
    assert STORE["append_deletion"](sql, 8101, "record_ids", [2]) == "1"
    reject(turn, action, "action_authority_changed")
    turn = new_turn()
    action = stage(turn, 0, "alert_tool", alert)["id"]
    reject(turn, action, "action_validation_unavailable")
    assert len(reads) == 1, reads
    print("PASS canonical chat alert receipt, origin and coverage rejection, deletion epoch and zero extra writes")

    assert dashboard(sql, PROJECT, "NULL", BASE) == "1"
    assert dashboard(sql, FOREIGN, "NULL", BASE) == "1"
    assert dashboard(sql, FOREIGN, 1, BASE) == "2"
    log = json.loads((ROOT / "lib/query/schema/fixtures/valid/item-log-stream.json").read_text())
    log.update(id=LOG, query={"kind": "logs", "source": {"scope": "project"}, "time": {"range": "1h"}, "limit": 10},
               ownership={"origin": "user", "pinned": False, "user_modified": []},
               provenance={"created_by": "chat"})
    proposed = deepcopy(BASE)
    proposed["pages"][0]["sections"][0]["items"].append(LOG)
    proposed["items"].append(log)
    assert stage(turn, 1, "save", proposed, LOG, 2) == {"error": "action_base_changed"}
    forged = deepcopy(proposed)
    forged["items"][0]["ownership"]["pinned"] = False
    action = stage(turn, 1, "save", forged, LOG, 1)["id"]
    reject(turn, action, "action_invalid")
    action = stage(turn, 2, "save", proposed, LOG, 1)["id"]
    reject(turn, action, "action_scope_denied", project=FOREIGN, org=HIDDEN_ORG)
    before = census()
    prepared = call("prepare", ask=turn[0], id=action)
    assert prepared["id"] == action and len(prepared["digest"]) == 64
    assert census() == before
    reject(turn, action, "action_validation_execution", password="invalid-password")
    result = {"id": action, "kind": "saved", "target": LOG, "version": 2}
    assert apply(turn, action) == result and apply(turn, action, clickhouse="") == result
    assert snapshot(2)["pages"] == proposed["pages"] and snapshot(2)["items"][0] == NOTE
    saved = snapshot(2)["items"][1]
    assert saved["ownership"] == log["ownership"] and saved["provenance"] == log["provenance"]
    evidence, = saved["validation"]["queries"]
    assert [row["body"] for row in evidence["sample_rows"]] == ["visible"], evidence
    changelog(2, action, [("change_page", PAGE), ("add_item", LOG)])
    print("PASS existing-page save receipt, fresh scoped samples, unchanged pinned content and failed execution with no writes")

    bad_update = NOTE | {"title": "New title", "ownership": NOTE["ownership"] | {"pinned": False}}
    action = stage(turn, 3, "update", bad_update, PINNED, 2)["id"]
    reject(turn, action, "action_invalid")
    update = NOTE | {"config": {"text": "Edited fixture note"},
                     "ownership": NOTE["ownership"] | {"user_modified": ["title", "description", "config"]}}
    update.pop("description")
    action = stage(turn, 4, "update", update, PINNED, 2)["id"]
    assert apply(turn, action) == {"id": action, "kind": "updated", "target": PINNED, "version": 3}
    assert snapshot(3)["pages"] == proposed["pages"] and snapshot(3)["items"][0] == update
    assert {key: value for key, value in snapshot(3)["items"][1].items() if key != "validation"} == log
    changelog(3, action, [("change_item", PINNED)])
    reject(turn, stage(turn, 5, "update", NOTE, PINNED, 3)["id"], "action_invalid")
    print("PASS exact-head update receipt, optional-field removal, ownership and pin preservation, and no unrelated spec changes")

    new = deepcopy(snapshot(3))
    new["pages"].append({"id": "pg_NewNote", "title": "New page", "order": 1,
                         "filter_bar": {"controls": []},
                         "ownership": {"origin": "user", "pinned": False, "user_modified": []},
                         "sections": [{"id": "sec_NewNote", "title": "Overview", "items": ["itm_NewNote"]}]})
    new["items"].append({"id": "itm_NewNote", "primitive": "note", "title": "New note",
                         "config": {"text": "Fixture new page"}, "layout": {"w": 12, "h": 2},
                         "ownership": {"origin": "user", "pinned": False, "user_modified": []},
                         "provenance": {"created_by": "chat"}})
    action = stage(turn, 6, "save", new, "itm_NewNote", 3)["id"]
    before = census()
    before_reply["select"] = lambda: dashboard(sql, PROJECT, 3, snapshot(3))
    assert apply(turn, action) == {"error": "action_base_changed"}
    assert census() == "|".join(str(int(value) + increment) for value, increment in zip(before.split("|"), (1, 1, 0, 0)))
    assert sql("-c", f"SELECT status FROM chat_pending_actions WHERE id = '{action}'") == "pending"
    action = stage(turn, 7, "save", new, "itm_NewNote", 4)["id"]
    assert apply(turn, action) == {"id": action, "kind": "saved", "target": "itm_NewNote", "version": 5}
    changelog(5, action, [("add_page", "pg_NewNote"), ("add_item", "itm_NewNote")])
    assert snapshot(5)["pages"] == new["pages"]
    assert all(params["SQL_bind_project"] == PROJECT and params["readonly"] == "1" and user == "bind_dash"
               for _, params, user, _ in reads), reads
    print("PASS new-page save and competing head commit during a live read. Every read used the scoped dashboard login.")


def main():
    with TemporaryDirectory(prefix="bind-chat-confirmation-") as scratch:
        work = Path(scratch)
        binary = build(work)
        with STORE["database"](work) as (url, sql), QUERY["clickhouse"]() as ch:
            setup(sql)
            seed(ch)
            with QUERY["traced_clickhouse"](ch) as (endpoint, reads, before_reply):
                print("PostgreSQL", sql("-c", "SHOW server_version"), "ClickHouse", ch.execute("SELECT version()"))
                verify(binary, url, sql, endpoint, reads, before_reply)


if __name__ == "__main__":
    main()
