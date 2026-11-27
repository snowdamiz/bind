#!/usr/bin/env python3
"""Run the assembled chat dispatcher against scoped PostgreSQL and ClickHouse."""

import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from uuid import uuid4

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.path.insert(0, str(ROOT))
QUERY = runpy.run_path(str(HERE.parent / "tools/run_query/fixture/verify.py"))
PROJECT, ORG, USER, THREAD = (QUERY[key] for key in ("PROJECT", "VISIBLE_ORG", "USER_ID", "THREAD"))
NOTE = {"primitive": "note", "title": "Order context", "config": {"text": "Review settled orders."},
        "layout": {"w": 12, "h": 2}, "ownership": {"origin": "user", "pinned": False, "user_modified": []}}
SNAPSHOT = {"spec_version": 1, "pages": [{"id": "pg_Orders", "title": "Orders", "sections": [
    {"id": "sec_Overview", "title": "Overview", "items": ["itm_Note"]},
]}], "items": [NOTE | {"id": "itm_Note"}]}


def build(work):
    source = work / "composition"
    source.mkdir()
    shutil.copyfile(HERE / "dispatch.mpl.fixture", source / "main.mpl")
    (source / "mesh.toml").write_text(f'''[package]
name = "bind-chat-dispatch-fixture"
version = "0.1.0"

[dependencies]
bind-api = {{ path = {json.dumps(str(ROOT / "services/api"))} }}
''')
    executable = work / "dispatch"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", source, "-o", executable], check=True, timeout=150)
    return executable


def prepare(sql, ch):
    for name in ("dashboard_revisions", "chat_result_store"):
        migration, = (ROOT / "db/migrations/postgres").glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)
    sql("-c", f"""
      SET LOCAL ROLE bind_worker;
      SET LOCAL bind.org_id = '{ORG}';
      SET LOCAL bind.project_id = '{PROJECT}';
      SELECT dashboard_publish_revision({PROJECT}, NULL, $snapshot${json.dumps(SNAPSHOT)}$snapshot$,
        'user', '{USER}', 'manual', 'Initial dashboard', '[]');
    """)
    ch.execute(f"CREATE USER bind_dash IDENTIFIED BY '{QUERY['PASSWORD']}' DEFAULT ROLE bind_dash_role")


def add_ask(sql):
    identifier = str(uuid4())
    sql("-c", f"""
      UPDATE chat_threads SET message_count = message_count + 1, content_bytes = content_bytes + 7
      WHERE (project_id, user_id, id) = ({PROJECT}, '{USER}', '{THREAD}');
      INSERT INTO chat_messages (project_id, user_id, thread_id, ordinal, request_id, content)
      SELECT project_id, user_id, id, message_count, '{identifier}', 'Fixture'
      FROM chat_threads WHERE (project_id, user_id, id) = ({PROJECT}, '{USER}', '{THREAD}');
    """)
    return identifier


def tool(name, **args):
    return dict(name=name, args=args)


def verify(executable, sql, url, ch, cutoff):
    ir = {"kind": "scalar", "source": {"event": QUERY["EVENT"]},
          "time": {"from_ns": str(cutoff - 3_600_000_000_000), "until_ns": str(cutoff)},
          "measures": [{"name": "sales", "agg": "sum", "field": QUERY["PRICE"]}],
          "filters": [{"field": "env", "op": "eq", "value": "production"}]}
    query = tool("run_query", ir=ir, purpose="Fixture totals")
    malformed = tool("run_query", ir=ir | {"source": {"event": "evt_Missing"}}, purpose="Fixture totals")
    preview_note = NOTE | {"title": "Settled order context"}
    metric = json.loads((ROOT / "lib/query/schema/fixtures/valid/item-metric-tile-scalar.json").read_text())
    metric.pop("id")
    metric["query"] = ir
    metric["config"].pop("compare")
    with QUERY["traced_clickhouse"](ch) as (endpoint, reads, hold):
        base_env = os.environ | dict(FIXTURE_DATABASE_URL=url.replace("//postgres@", "//bind_api@"),
                                      FIXTURE_PROJECT=PROJECT, FIXTURE_ORG=ORG, FIXTURE_USER=USER,
                                      FIXTURE_THREAD=THREAD, FIXTURE_CLICKHOUSE=endpoint,
                                      FIXTURE_PASSWORD=QUERY["PASSWORD"])

        def dispatch(*operations, request=None, expected_reads=0, **overrides):
            identifier = request or add_ask(sql)
            reads.clear()
            env = base_env | dict(FIXTURE_REQUEST=identifier, FIXTURE_OPERATIONS=json.dumps(operations)) | overrides
            process = subprocess.run([executable], check=True, env=env, capture_output=True, text=True, timeout=25)
            output = json.loads(process.stdout)
            assert isinstance(output, list), (output, process.stderr)
            assert len(reads) == expected_reads, (len(reads), output)
            assert all(params["SQL_bind_project"] == PROJECT and params["readonly"] == "1"
                       for _, params, _, _ in reads), reads
            return [row | {"model": json.loads(row["model"])} for row in output]

        ask = add_ask(sql)
        first, = dispatch(query, request=ask, expected_reads=1)
        assert first["kind"] == "query" and first["result_id"] == "r1", first
        assert first["model"]["rows"] == [["63"]] and first["queries"] == 5 and first["rows"] > 2_999_000_000, first
        assert "compiled_sql" not in first["model"] and json.loads(first["web"])["compiled_sql"], first
        again, = dispatch(query, request=ask)
        assert again["model"] == first["model"] and again["queries"] == 6, again
        changed, = dispatch(query | {"args": query["args"] | {"purpose": "Changed"}}, request=ask)
        assert changed["model"] == {"error": "result_call_conflict"}, changed
        assert sql("-c", f"SELECT until_ns FROM chat_result_calls WHERE project_id={PROJECT} AND result_number=1") == str(cutoff)

        preview, = dispatch(tool("preview_item", item=preview_note))
        assert preview["kind"] == "preview" and preview["model"]["preview_id"] == preview["preview_id"], preview
        save, = dispatch(tool("save_item", preview_id=preview["preview_id"], page_id="pg_Orders"))
        assert save["kind"] == "save" and save["model"] == {"status": "pending_confirmation"}, save
        assert json.loads(save["web"])["items"][-1]["title"] == "Settled order context", save
        update, = dispatch(tool("update_item", item_id="itm_Note", patch={"title": "Refined title"}))
        assert update["kind"] == "update" and update["model"] == {"status": "pending_confirmation"}, update
        assert sql("-c", f"SELECT count(*) FROM dashboard_revisions WHERE project_id={PROJECT}") == "1"

        chart, = dispatch(tool("preview_item", item=metric), expected_reads=1)
        assert chart["kind"] == "preview" and chart["queries"] == 5 and reads[0][2] == "bind_chat", chart
        save_chart = tool("save_item", preview_id=chart["preview_id"], page_id="pg_Orders")
        chart_draft, = dispatch(save_chart, expected_reads=1)
        assert chart_draft["kind"] == "save" and chart_draft["queries"] == 5 and reads[0][2] == "bind_dash", chart_draft
        assert chart_draft["model"] == {"status": "pending_confirmation"}, chart_draft
        assert sql("-c", f"SELECT count(*) FROM dashboard_revisions WHERE project_id={PROJECT}") == "1"

        logs, = dispatch(tool("search_logs", text="visible"), expected_reads=1)
        assert logs["kind"] == "logs" and logs["queries"] == 5, logs
        empty, = dispatch(tool("search_logs", text="unmatched operation text"), expected_reads=2)
        assert empty["model"]["rows"] == [] and empty["model"]["count_scanned"] > 0 and empty["queries"] == 4, empty
        print("PASS persisted query, exact window, durable replay, scoped logs and confirmation-only preview/save/update", flush=True)

        result = dispatch(*([query] * 7), expected_reads=6)
        assert [row["queries"] for row in result] == [5, 4, 3, 2, 1, 0, 0], result
        assert result[-1]["model"] == {"error": "query_budget_exhausted"}, result[-1]
        exhausted = dispatch(*([query] * 6), save_chart, expected_reads=6)[-1]
        assert exhausted["model"] == {"error": "save_item_execution_failed"} and exhausted["kind"] == "none", exhausted
        repairs = dispatch(malformed, malformed, malformed, query)
        assert [row["repairs"] for row in repairs] == [2, 1, 0, 0] and repairs[1]["strong"], repairs
        assert repairs[-1]["model"] == {"error": "chat_repair_budget"}, repairs[-1]
        tools = dispatch(*([tool("none")] * 11))
        assert tools[-1]["model"] == {"error": "chat_tool_budget"}, tools[-1]
        deadline, = dispatch(query, FIXTURE_EXPIRED="1")
        assert deadline["model"] == {"error": "chat_turn_deadline"}, deadline
        foreign, = dispatch(query, FIXTURE_FORGE_SCOPE="1")
        assert foreign["model"] == {"error": "chat_scope_denied"}, foreign
        print("PASS model, tool, query, repair, deadline and tenant fences", flush=True)

        hold["select"] = lambda: QUERY["append_deletion"](sql, 701, "record_ids", [2])
        stale, = dispatch(query, expected_reads=1)
        assert stale["kind"] == "none" and stale["model"] == {"error": "chat_scope_denied"}, stale
        print("PASS deletion during a live read withholds both model and web evidence", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-chat-dispatch-") as directory:
        work = Path(directory)
        executable = build(work)
        with QUERY["postgres"](work) as (url, sql), QUERY["clickhouse"]() as ch:
            print(f"PostgreSQL {sql('-c', 'SHOW server_version')} / ClickHouse {ch.execute('SELECT version()')}", flush=True)
            cutoff = QUERY["seed"](ch, sql)
            prepare(sql, ch)
            verify(executable, sql, url, ch, cutoff)


if __name__ == "__main__":
    main()
