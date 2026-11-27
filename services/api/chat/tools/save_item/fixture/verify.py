#!/usr/bin/env python3
"""Exercise the native save_item draft boundary against disposable PostgreSQL."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[3] / "tests"))
from verify_auth import HIDDEN_ORG
from verify_logs import (
    FOREIGN, PROJECT, ROOT, USER_ID, VISIBLE_ORG, append_deletion, database, provision,
    provision_logs_authority,
)

VIEWER = "80000000-0000-4000-8000-000000000001"
THREAD = "80000000-0000-4000-8000-000000000002"
VIEWER_THREAD = "80000000-0000-4000-8000-000000000003"
OTHER_THREAD = "80000000-0000-4000-8000-000000000004"
TURN = "80000000-0000-4000-8000-000000000005"
PREVIEW = "80000000-0000-4000-8000-000000000006"
SAVE = {"preview_id": PREVIEW, "page_id": "pg_Sales"}
PENDING = {"status": "pending_confirmation"}
OWNERSHIP = {"origin": "user", "pinned": False, "user_modified": []}
NOTE = {
    "id": "itm_Existing", "primitive": "note", "title": "Current edit",
    "config": {"text": "Current snapshot text"}, "layout": {"w": 12, "h": 2},
    "ownership": OWNERSHIP | {"pinned": True, "user_modified": ["config.text"]},
}
CURRENT = {
    "spec_version": 1, "pages": [
        {"id": "pg_Sales", "title": "Renamed since preview", "order": 9, "sections": [
            {"id": "sec_First", "title": "Current section title", "items": [NOTE["id"]]},
            {"id": "sec_Keep", "title": "Unrelated section", "items": []},
        ]},
        {"id": "pg_Elsewhere", "title": "Elsewhere", "order": 12, "sections": []},
    ], "items": [NOTE],
}
TILE = {
    "primitive": "metric_tile", "title": "Private preview title",
    "query": {"kind": "scalar", "source": {"event": "evt_Sales"}, "time": {"range": "7d"},
              "measures": [{"agg": "count", "name": "orders"}]},
    "config": {"format": "integer"}, "layout": {"w": 4, "h": 2},
    "ownership": {"origin": "agent", "pinned": True, "user_modified": ["title"]},
    "provenance": {"created_by": "dashboard-agent", "reason": "Private preview provenance"},
}


def publish_sql(snapshot, expected, *, oversized=False):
    extra = " || jsonb_build_object('padding', repeat('x', 1048576))" if oversized else ""
    return f"""SELECT public.dashboard_publish_revision({PROJECT}, {expected},
        $fixture${json.dumps(snapshot)}$fixture$::jsonb{extra}, 'user', '{USER_ID}',
        'fixture', 'Fixture revision', '[]')"""


def seed(sql):
    provision(sql)
    provision_logs_authority(sql)
    for name in ("chat_threads", "dashboard_revisions", "dashboard_save_authority"):
        migration, = (ROOT / "db/migrations/postgres").glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)
    sql("-c", f"""
        INSERT INTO users(id) VALUES ('{VIEWER}');
        INSERT INTO memberships(org_id, user_id, role) VALUES ('{VISIBLE_ORG}', '{VIEWER}', 'viewer');
        INSERT INTO chat_threads(project_id, user_id, id, first_request_id) VALUES
            ({PROJECT}, '{USER_ID}', '{THREAD}', gen_random_uuid()),
            ({PROJECT}, '{VIEWER}', '{VIEWER_THREAD}', gen_random_uuid()),
            ({PROJECT}, '{USER_ID}', '{OTHER_THREAD}', gen_random_uuid());
        INSERT INTO registry_event_types(project_id, id, name) VALUES
            ({PROJECT}, 'evt_Sales', 'Sales'), ({FOREIGN}, 'evt_Private', 'Foreign');
    """)


def verify(work, binary, url, sql):
    seed(sql)
    env = os.environ | {
        "FIXTURE_DATABASE_URL": url.replace("//postgres@", "//bind_api@"),
        "FIXTURE_ADMIN_URL": url, "FIXTURE_ORG": VISIBLE_ORG, "FIXTURE_PROJECT": PROJECT,
        "FIXTURE_USER": USER_ID, "FIXTURE_THREAD": THREAD, "FIXTURE_TURN": TURN,
    }
    preview_file = work / "preview.json"

    def save(args=SAVE, *, item=TILE, **options):
        if item is not None:
            preview_file.write_text(json.dumps(item))
        invocation = env | {
            "FIXTURE_ARGUMENTS": json.dumps(args),
            "FIXTURE_PREVIEW_FILE": str(preview_file) if item is not None else "",
        } | options
        lines = subprocess.check_output([binary], env=invocation, text=True, timeout=10).splitlines()
        return json.loads(lines[-1]), lines[:-1]

    def reject(code, steps=("lookup",), **kwargs):
        assert save(**kwargs) == ({"model": {"error": f"save_item_{code}"}}, list(steps))

    def history():
        return sql("-c", f"""SELECT head_revision,
            (SELECT count(*) FROM dashboard_revisions), (SELECT count(*) FROM dashboard_changelog)
            FROM dashboards WHERE project_id = {PROJECT}""")

    def publish(snapshot, expected, **options):
        return sql("-c", f"SET LOCAL bind.project_id = '{PROJECT}'; {publish_sql(snapshot, expected, **options)}")

    assert history() == ""
    blank, steps = save({"preview_id": PREVIEW, "new_page_title": "A new page"})
    assert blank["model"] == PENDING and blank["expected_head"] == ""
    assert steps == ["lookup", "compile", "execute 5000"]
    assert history() == ""

    old_query = TILE | {"id": "itm_Previous", "validation": {"evidence": "outdated"}}
    old_section = CURRENT["pages"][0]["sections"][0] | {"items": [NOTE["id"], old_query["id"]]}
    old_page = CURRENT["pages"][0] | {"title": "Old page name", "sections": [old_section]}
    old = CURRENT | {"pages": [old_page], "items": [NOTE, old_query]}
    assert publish(old, "NULL") == "1"
    shared_budget, steps = save(FIXTURE_DURATION="600")
    assert steps == ["lookup", "compile", "compile", "execute 5000", "execute 5000"]
    shared_items = json.loads(shared_budget["snapshot"])["items"]
    assert [item["validation"]["refresh_interval_ms"] for item in shared_items[1:]] == [60000, 60000]
    assert history() == "1|1|1"
    assert publish(CURRENT, 1) == "2"
    unmodified = history()
    draft, steps = save()
    assert draft["model"] == PENDING and steps == ["lookup", "compile", "execute 5000"]
    assert (draft["expected_head"], draft["preview_id"], draft["turn_id"], draft["call_index"]) == ("2", PREVIEW, TURN, 0)
    assert (draft["page_id"], draft["section_id"], draft["deletion_epoch"]) == ("pg_Sales", "sec_First", 0)
    assert save()[0] == draft
    assert save(FIXTURE_CALL_INDEX="9")[0]["item_id"] != draft["item_id"]
    assert save(FIXTURE_TURN=OTHER_THREAD)[0]["item_id"] != draft["item_id"]
    snapshot = json.loads(draft["snapshot"])
    item_id = draft["item_id"]
    assert snapshot["pages"] == [
        CURRENT["pages"][0] | {"sections": [
            CURRENT["pages"][0]["sections"][0] | {"items": [NOTE["id"], item_id]},
            CURRENT["pages"][0]["sections"][1],
        ]},
        CURRENT["pages"][1],
    ]
    assert snapshot["items"][0] == NOTE
    item = snapshot["items"][1]
    evidence = item.pop("validation")
    assert item == TILE | {"id": item_id, "ownership": OWNERSHIP, "provenance": {"created_by": "chat"}}
    assert evidence["refresh_interval_ms"] == 60000
    assert evidence["queries"][0]["sample_rows"] == [{"orders": 7}]
    assert "private compiled SQL" in draft["snapshot"] and "SQL" not in json.dumps(draft["model"])

    title = 'New "Sales" & Ops'
    new, _ = save({"preview_id": PREVIEW, "new_page_title": title})
    new_pages = json.loads(new["snapshot"])["pages"]
    assert new_pages[:-1] == CURRENT["pages"]
    assert new_pages[-1] == {
        "id": new["page_id"], "title": title, "order": 13, "ownership": OWNERSHIP,
        "filter_bar": {"controls": []},
        "sections": [{"id": new["section_id"], "title": "Overview", "items": [new["item_id"]]}],
    }
    empty, _ = save(SAVE | {"page_id": "pg_Elsewhere"})
    assert json.loads(empty["snapshot"])["pages"][1]["sections"] == [
        {"id": empty["section_id"], "title": "Overview", "items": [empty["item_id"]]},
    ]
    print("PASS exact current-head draft, placement, ownership, replay key, and model response")

    reject("preview_unavailable", item=None)
    for key, value in {
        "OWNER_PROJECT": FOREIGN, "OWNER_ORG": HIDDEN_ORG, "OWNER_USER": VIEWER,
        "OWNER_THREAD": OTHER_THREAD, "OWNER_PREVIEW": OTHER_THREAD, "CUTOFF_OFFSET": "1",
        "PREVIEW_EPOCH": "1",
    }.items():
        reject("preview_unavailable", **{f"FIXTURE_{key}": value})
    reject("unavailable", FIXTURE_STORE_ERROR="1")
    reject("page_unavailable", args=SAVE | {"page_id": "pg_Missing"})
    reject("scope_denied", (), FIXTURE_THREAD=VIEWER_THREAD)
    reject("scope_denied", (), FIXTURE_PROJECT=FOREIGN, FIXTURE_ORG=HIDDEN_ORG)
    reject("edit_denied", (), FIXTURE_THREAD=VIEWER_THREAD, FIXTURE_USER=VIEWER)
    for idx in ("-1", "10"):
        reject("invalid_call", (), FIXTURE_CALL_INDEX=idx)
    reject("invalid_call", (), FIXTURE_TURN="")
    reject("invalid_call", (), args={"page_id": "pg_Sales"}, FIXTURE_TOOL="get_dashboard")
    assert save({"preview_id": PREVIEW, "new_page_title": "a" * 161}) == (
        {"input_error": "invalid_argument", "path": "arguments.new_page_title"}, [],
    )
    print("PASS read and edit authority, indistinguishable missing and foreign previews, and call bounds")

    reject("too_large", item=TILE | {"description": "x" * 65536})
    reject("invalid_shape", item=TILE | {"layout": {"w": 13, "h": 2}})
    reject("invalid_shape", item=TILE | {"id": "itm_Existing"})
    reject("invalid_references", item=TILE | {"query": TILE["query"] | {"source": {"event": "evt_Private"}}})
    reject("compilation_failed", ("lookup", "compile"), FIXTURE_COMPILE_ERROR="1")
    reject("execution_failed", ("lookup", "compile", "execute 5000"), FIXTURE_ROWS_READ="500000001")
    reject("execution_failed", ("lookup", "compile", "execute 5000"), FIXTURE_DURATION="5001")
    reject("execution_failed", ("lookup", "compile", "execute 5000"), FIXTURE_DATA="oversized")
    long, steps = save(FIXTURE_LOOKBACK_NS=str(61 * 86400000000000), FIXTURE_DURATION="5001", FIXTURE_DATA="empty")
    assert long["model"] == PENDING and steps == ["lookup", "compile", "execute 15000"]
    validation = json.loads(long["snapshot"])["items"][-1]["validation"]
    assert validation["queries"][0]["long_range"]
    assert any("no display data" in warning for warning in validation["warnings"])
    assert validation["refresh_interval_ms"] == 180000
    assert history() == unmodified == "2|2|2"
    print("PASS Section 7 bounds, failure stages, health warnings, refresh budget, and zero publication")

    execute = ("lookup", "compile", "execute 5000")
    reject("authority_changed", execute, FIXTURE_RACE_SQL=f"""
        UPDATE memberships SET role = 'viewer' WHERE org_id = '{VISIBLE_ORG}' AND user_id = '{USER_ID}'
    """)
    reject("edit_denied", ())
    sql("-c", f"UPDATE memberships SET role = 'member' WHERE org_id = '{VISIBLE_ORG}' AND user_id = '{USER_ID}'")
    reject("authority_changed", execute, FIXTURE_RACE_SQL=f"""
        UPDATE registry_event_types SET name = 'Registry updated'
        WHERE project_id = {PROJECT} AND id = 'evt_Sales'
    """)
    reject("authority_changed", execute, FIXTURE_RACE_SQL=f"""
        SELECT public.deletion_append_request({PROJECT}, '{PREVIEW}', '{{"kind":"record_ids"}}',
            ARRAY[123]::public.event_rec_seq[])
    """)
    reject("preview_unavailable", FIXTURE_EXPECT_EPOCH="1", FIXTURE_PREVIEW_EPOCH="0")
    reject("authority_changed", execute, FIXTURE_EXPECT_EPOCH="1",
           FIXTURE_RACE_SQL=publish_sql(CURRENT, 2))
    assert history() == "3|3|3"
    assert publish(CURRENT, 3, oversized=True) == "4"
    reject("too_large", ())
    assert history() == "4|4|4"
    assert append_deletion(sql, 982, "project") == "2"
    reject("scope_denied", ())
    print("PASS concurrent permission, registry, deletion and head changes, snapshot cap, and tombstone")
    print("PostgreSQL " + sql("-c", "SHOW server_version"))


def main():
    with TemporaryDirectory(prefix="bind-save-item-fixture-") as temp:
        work = Path(temp)
        package = work / "fixture"
        shutil.copytree(HERE / ".mesh-fixture", package)
        manifest = package / "mesh.toml"
        source = HERE.parent / ".mesh-package"
        manifest.write_text(manifest.read_text().replace('"../../.mesh-package"', json.dumps(str(source))))
        binary = work / "save-item-fixture"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", binary],
                       check=True, timeout=120)
        with database(work) as (url, sql):
            verify(work, binary, url, sql)


if __name__ == "__main__":
    main()
