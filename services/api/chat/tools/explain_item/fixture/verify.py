#!/usr/bin/env python3
"""Exercise the explain_item entrypoint as bind_api on disposable PostgreSQL."""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[3] / "tests"))
from verify_auth import HIDDEN_ORG
from verify_logs import (FOREIGN, PROJECT, ROOT, USER_ID, VISIBLE_ORG, append_deletion, database, provision,
                         provision_logs_authority)

OTHER_USER = "80000000-0000-4000-8000-000000000005"
THREAD = "80000000-0000-4000-8000-000000000002"
OTHER_THREAD = "80000000-0000-4000-8000-000000000003"
FOREIGN_THREAD = "80000000-0000-4000-8000-000000000004"
CUTOFF_BASE = int(datetime(2026, 11, 26, tzinfo=timezone.utc).timestamp()) * 10**9
DENIED = {"error": "chat_scope_denied"}
CANARIES = (
    "COMPILED_SQL_CANARY", "PARAMETER_CANARY", "SLOT_CANARY", "SECRET_ROW_CANARY",
    "HISTORY_CANARY", "LATE_ROW_CANARY",
)


def setup(sql):
    provision(sql)
    provision_logs_authority(sql)
    for name in ("chat_threads", "dashboard_revisions", "dashboard_save_authority"):
        migration, = (ROOT / "db/migrations/postgres").glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)
    sql("-c", f"""
      INSERT INTO users(id) VALUES ('{OTHER_USER}');
      INSERT INTO memberships(org_id, user_id, role) VALUES
        ('{HIDDEN_ORG}', '{OTHER_USER}', 'viewer'), ('{VISIBLE_ORG}', '{OTHER_USER}', 'viewer');
      INSERT INTO chat_threads(project_id, user_id, id, first_request_id) VALUES
        ({PROJECT}, '{USER_ID}', '{THREAD}', gen_random_uuid()),
        ({PROJECT}, '{OTHER_USER}', '{OTHER_THREAD}', gen_random_uuid()),
        ({FOREIGN}, '{OTHER_USER}', '{FOREIGN_THREAD}', gen_random_uuid());
      INSERT INTO registry_event_types(project_id, id, name) VALUES
        ({PROJECT}, 'evt_Paid', 'Payment completed'), ({FOREIGN}, 'evt_Paid', 'Foreign registry name');
      INSERT INTO registry_fields(project_id, id, event_type_id, name, field_type, slot) VALUES
        ({PROJECT}, 'fld_Amount', 'evt_Paid', 'Payment amount', 'int', 'i01'),
        ({FOREIGN}, 'fld_Amount', 'evt_Paid', 'Foreign registry field', 'int', 'i01');
    """)


def item(sql, project, title):
    epoch = int(sql("-c", f"SELECT epoch FROM public.dashboard_registry_epochs WHERE project_id = {project}"))
    return dict(
        id="itm_Total", primitive="metric_tile", title=title, description="Completed payments",
        query=dict(kind="scalar", source=dict(event="evt_Paid"), measures=[
            dict(name="revenue", agg="sum", field="fld_Amount")
        ], time=dict(range="7d")),
        config=dict(format="currency_usd", compiled_sql="COMPILED_SQL_CANARY", slots=["SLOT_CANARY"]),
        layout=dict(w=4, h=2), ownership=dict(origin="user", pinned=True, user_modified=["title"]),
        provenance=dict(created_by="dashboard-agent", run="run_Intro", reason="Payment amount is numeric."),
        validation=dict(basis=dict(registry_epoch=epoch, deletion_epoch=0), warnings=["PARAMETER_CANARY"], queries=[
            dict(sql="SELECT i01 FROM COMPILED_SQL_CANARY", parameters=dict(i01="PARAMETER_CANARY"),
                 rows_read=760, row_count=14, duration_ms=12, long_range=False, sample_rows=[
                     dict(m0=str(i), body="SECRET_ROW_CANARY", i01=987654321, slot="SLOT_CANARY",
                          compiled_sql="COMPILED_SQL_CANARY") for i in range(10)
                 ] + [dict(m0="LATE_ROW_CANARY", period=90000)])
        ]),
    )


def publish(sql, project, org, items, changes, count=1):
    snapshot = json.dumps(dict(spec_version=1, pages=[], items=items))
    changes = json.dumps(changes)
    sql("-c", f"""
      BEGIN;
      SET LOCAL ROLE bind_worker;
      SET LOCAL bind.org_id = '{org}';
      SET LOCAL bind.project_id = '{project}';
      DO $$
      DECLARE head bigint;
      BEGIN
        SELECT head_revision INTO head FROM dashboards WHERE project_id = {project};
        FOR i IN 1..{count} LOOP
          head := public.dashboard_publish_revision({project}, head, $snapshot${snapshot}$snapshot$::jsonb,
            'user', '{USER_ID}', 'manual_edit', 'HISTORY_CANARY', $changes${changes}$changes$::jsonb);
        END LOOP;
      END;
      $$;
      COMMIT;
      UPDATE dashboard_changelog SET created_at = timestamptz '2026-11-26 00:00:00Z' + revision * interval '1 second'
      WHERE project_id = {project};
    """)


def verify(work, executable, url, sql):
    setup(sql)
    primary = item(sql, PROJECT, "Payment total")
    legacy = primary | dict(id="itm_TotalLegacy", title="Payment total with legacy evidence",
                            validation={"queries": primary["validation"]["queries"]})
    log = primary | dict(id="itm_Logs", title="Log sample", primitive="log_stream", query=dict(kind="logs"))
    wide = primary | dict(id="itm_Wide", title="🙂" * 150, description="🙂" * 500,
                           config=dict(text="🙂" * 800))
    ancient = primary | dict(id="itm_Ancient", title="Item with old history")
    retired = primary | dict(id="itm_Retired", title="Retired item")
    live_items = [primary, legacy, log, wide, ancient]
    publish(sql, PROJECT, VISIBLE_ORG, live_items + [retired],
            [dict(op="add_item", kind="item", id="itm_Ancient")])
    publish(sql, PROJECT, VISIBLE_ORG, live_items + [retired],
            [dict(op="add_item", kind="item", id="itm_Total")], count=65)
    publish(sql, PROJECT, VISIBLE_ORG, live_items + [retired],
            [dict(op="set_text", item="itm_Total", reason="Clarify payments", patch="HISTORY_CANARY")])
    publish(sql, PROJECT, VISIBLE_ORG, live_items + [retired],
            [dict(op="move_item", item="itm_Other", reason="HISTORY_CANARY")])
    publish(sql, PROJECT, VISIBLE_ORG, live_items + [retired],
            [dict(op="revert", items=["itm_Total"], reason="Undo a change")])
    future = primary | dict(id="itm_Future", title="Future item")
    publish(sql, PROJECT, VISIBLE_ORG, [primary | dict(title="Updated payment title"), *live_items[1:], future],
            [dict(op="change_item", kind="item", id="itm_Total", reason="Future title"),
             dict(op="retire_item", kind="item", id="itm_Retired", reason="Retire this item")])
    publish(sql, FOREIGN, HIDDEN_ORG,
            [item(sql, FOREIGN, "Foreign title"), primary | dict(id="itm_ForeignOnly", title="Foreign-only title")],
            [dict(op="add_item", item="itm_Total", reason="Foreign history")])

    env = os.environ | dict(
        FIXTURE_DATABASE_URL=url.replace("//postgres@", "//bind_api@"), FIXTURE_ORG=VISIBLE_ORG,
        FIXTURE_PROJECT=PROJECT, FIXTURE_USER=USER_ID, FIXTURE_THREAD=THREAD,
        FIXTURE_CUTOFF=str(CUTOFF_BASE + 69_500_000_000),
    )

    def explain(item_id="itm_Total", **options):
        actual = subprocess.check_output([executable], cwd=work, env=env | dict(
            FIXTURE_ARGUMENTS=json.dumps(dict(item_id=item_id))) | options, timeout=8)
        assert len(actual.rstrip(b"\n")) <= 2500, actual
        assert all(canary.encode() not in actual for canary in CANARIES), actual
        assert b'"i01"' not in actual and b'"rows_read"' not in actual, actual
        return json.loads(actual)

    result = explain()
    assert result["status"] == "ok" and result["revision"] == "69", result
    assert result["item"]["title"] == "Payment total" and result["item"]["provenance"]["run"] == "run_Intro", result
    assert result["item"]["config"] == {"format": "currency_usd"}, result
    assert "Payment completed" in result["query_summary"] and "sum of Payment amount" in result["query_summary"], result
    assert "7d" in result["query_summary"] and result["reference_status"] == "current", result
    assert result["validation"] == dict(status="current", query_count=1, warning_count=1,
                                        queries=[dict(row_count=14, duration_ms=12, long_range=False)], truncated=False), result
    assert result["sample_rows"] == [{"m0": str(i)} for i in range(10)], result
    assert [entry["revision"] for entry in result["changelog"]][:3] == ["69", "67", "66"], result
    assert len(result["changelog"]) <= 8 and result["history_truncated"], result
    old_history = explain("itm_Ancient")
    assert old_history["changelog"] == [] and old_history["history_truncated"], old_history
    assert explain(FIXTURE_CUTOFF=str(CUTOFF_BASE + 90 * 10**9))["item"]["title"] == "Updated payment title"
    assert explain("itm_Wide")["item_truncated"]
    assert explain("itm_Logs")["sample_rows"] == []
    legacy_result = explain("itm_TotalLegacy")
    assert legacy_result["sample_rows"] == [] and legacy_result["validation"]["status"] == "historical", legacy_result
    print("PASS cutoff snapshot, bounded spec and history, projected validation and ten safe aggregate rows", flush=True)

    nearest = explain("itm_Tota")
    assert nearest["status"] == "item_not_found" and nearest["nearest"][0]["id"] == "itm_Total", nearest
    assert explain(FIXTURE_CUTOFF=str(CUTOFF_BASE)) == {"status": "item_not_found", "nearest": []}
    hidden_items = ("itm_Retired", "itm_ForeignOnly", "itm_Future")
    for unknown in hidden_items:
        result = explain(unknown)
        assert result["status"] == "item_not_found" and len(result["nearest"]) <= 5, result
        assert all(option["id"] not in hidden_items for option in result["nearest"]), result
    assert explain(FIXTURE_ORG=HIDDEN_ORG) == DENIED
    assert explain(FIXTURE_THREAD=OTHER_THREAD) == DENIED
    assert explain(FIXTURE_PROJECT=FOREIGN, FIXTURE_ORG=HIDDEN_ORG, FIXTURE_THREAD=FOREIGN_THREAD) == DENIED
    foreign = explain(FIXTURE_PROJECT=FOREIGN, FIXTURE_ORG=HIDDEN_ORG, FIXTURE_USER=OTHER_USER,
                      FIXTURE_THREAD=FOREIGN_THREAD)
    assert foreign["item"]["title"] == "Foreign title" and "Foreign registry name" in foreign["query_summary"], foreign
    assert explain(FIXTURE_USER=OTHER_USER, FIXTURE_THREAD=OTHER_THREAD)["item"]["title"] == "Payment total"
    assert explain(FIXTURE_TOOL="get_dashboard", FIXTURE_ARGUMENTS="{}") == {"error": "invalid_explain_item_call"}
    assert explain(FIXTURE_ARGUMENTS='{"item_id":"itm_Total","project_id":4}') == {"error": "invalid_arguments"}
    assert explain(FIXTURE_CUTOFF="0") == DENIED
    print("PASS two tenants, authorized nearest titles, thread ownership and checked tool arguments", flush=True)

    sql("-c", f"UPDATE registry_fields SET description = 'Changed field' WHERE project_id = {PROJECT}")
    stale = explain()
    assert stale["reference_status"] == "current" and stale["sample_rows"] == [], stale
    sql("-c", f"UPDATE registry_fields SET retired_at = now() WHERE project_id = {PROJECT}")
    broken = explain()
    assert broken["reference_status"] == "unavailable" and broken["sample_rows"] == [], broken
    assert append_deletion(sql, 981, "record_ids", [100]) == "1"
    for known in ("itm_Total", "itm_TotalLegacy"):
        stale = explain(known)
        assert stale["sample_rows"] == [] and stale["validation"] == dict(
            status="unverified_deletion_basis", query_count=None, warning_count=None, queries=[], truncated=False), stale
    sql("-c", f"DELETE FROM memberships WHERE org_id = '{VISIBLE_ORG}' AND user_id = '{OTHER_USER}'")
    assert explain(FIXTURE_USER=OTHER_USER, FIXTURE_THREAD=OTHER_THREAD) == DENIED
    assert append_deletion(sql, 982, "actor", value_digest="a" * 64) == "2"
    assert explain() == DENIED
    assert append_deletion(sql, 983, "project") == "3"
    assert explain() == DENIED
    assert explain(FIXTURE_PROJECT=FOREIGN, FIXTURE_ORG=HIDDEN_ORG, FIXTURE_USER=OTHER_USER,
                   FIXTURE_THREAD=FOREIGN_THREAD)["status"] == "ok"
    print("PASS registry drift and retirement, deletion fence, pending journal and project tombstone on "
          + sql("-c", "SHOW server_version"), flush=True)
    sql("-c", "REVOKE SELECT ON public.dashboard_revisions FROM bind_api")
    assert explain(FIXTURE_PROJECT=FOREIGN, FIXTURE_ORG=HIDDEN_ORG, FIXTURE_USER=OTHER_USER,
                   FIXTURE_THREAD=FOREIGN_THREAD) == {"error": "explain_item_unavailable"}
    print("PASS fixed error on database read failure", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-explain-item-") as scratch:
        work = Path(scratch)
        fixture = work / "fixture"
        fixture.mkdir()
        # meshc test copies nested .mpl files into the parent package's test module tree.
        (fixture / "main.mpl").write_bytes((HERE / "main.mpl.in").read_bytes())
        manifest = (HERE / "mesh.toml").read_text()
        for relative in ("..", "../.."):
            manifest = manifest.replace(json.dumps(relative), json.dumps(str((HERE / relative).resolve())))
        (fixture / "mesh.toml").write_text(manifest)
        executable = work / "explain_item"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", fixture, "-o", executable], check=True, timeout=120)
        with database(work) as (url, sql):
            verify(work, executable, url, sql)


if __name__ == "__main__":
    main()
