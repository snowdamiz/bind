#!/usr/bin/env python3
"""Exercise get_dashboard through its native caller and disposable PostgreSQL."""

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

THREAD = "80000000-0000-4000-8000-000000000001"
PEER = "80000000-0000-4000-8000-000000000002"
PEER_THREAD = "80000000-0000-4000-8000-000000000003"
DENIED = {"error": "chat_scope_denied"}
USER = {"origin": "user", "pinned": True, "user_modified": ["title", "query.filters"]}
AGENT = {"origin": "agent", "pinned": False, "user_modified": []}


def page(id, title, order, *sections):
    return dict(id=id, title=title, order=order, sections=sections, ownership=AGENT,
                filter_bar={"default": "filter-canary"})


def section(id, title, *items):
    return dict(id=id, title=title, items=items)


def item(id, title, **fields):
    return dict(id=id, title=title, primitive="note", ownership=USER) | fields


def publish(sql, project, head, pages, items):
    snapshot = json.dumps(dict(spec_version=1, pages=pages, items=items))
    assert sql("-c", f"""
      BEGIN;
      SET LOCAL ROLE bind_api;
      SET LOCAL bind.project_id = '{project}';
      SELECT public.dashboard_publish_revision({project}, {head}, $snapshot${snapshot}$snapshot$,
        'user', 'fixture', 'fixture', 'fixture', '[]');
      COMMIT;
    """) == str(1 if head == "NULL" else head + 1)


def verify(executable, url, sql):
    provision(sql)
    provision_logs_authority(sql)
    for name in ("chat_threads", "dashboard_revisions"):
        migration, = (ROOT / "db/migrations/postgres").glob(f"*_{name}.up.sql")
        sql("-1", "-f", migration)
    sql("-c", f"""
      INSERT INTO users(id) VALUES ('{PEER}');
      INSERT INTO memberships(org_id, user_id, role) VALUES ('{HIDDEN_ORG}', '{PEER}', 'viewer');
      INSERT INTO chat_threads(project_id, user_id, id, first_request_id) VALUES
        ({PROJECT}, '{USER_ID}', '{THREAD}', gen_random_uuid()),
        ({FOREIGN}, '{PEER}', '{PEER_THREAD}', gen_random_uuid());
    """)
    env = os.environ | dict(FIXTURE_DATABASE_URL=url.replace("//postgres@", "//bind_api@"),
                            FIXTURE_ORG=VISIBLE_ORG, FIXTURE_PROJECT=PROJECT,
                            FIXTURE_USER=USER_ID, FIXTURE_THREAD=THREAD)
    peer = dict(FIXTURE_PROJECT=FOREIGN, FIXTURE_ORG=HIDDEN_ORG,
                FIXTURE_USER=PEER, FIXTURE_THREAD=PEER_THREAD)

    def read(args=None, **scope):
        raw = subprocess.check_output([executable], cwd=executable.parent,
                                      env=env | dict(FIXTURE_ARGS=json.dumps(args or {})) | scope,
                                      text=True, timeout=8)
        response = json.loads(raw)
        if "error" in response:
            return response
        payload = response.get("dashboard", raw.rstrip("\n"))
        assert len(payload.encode()) <= 3000, len(payload.encode())
        assert "-canary" not in payload, payload
        return json.loads(payload)

    assert read() == dict(pages=[], sections=[], items=[], truncated=False)
    publish(sql, PROJECT, "NULL", [page("pg_Obsolete", "Obsolete", 0)], [])
    publish(sql, PROJECT, 1, [
        page("pg_Secondary", "Secondary", 2, section("sec_main", "Empty")),
        page("pg_Overview", 'Overview "é"', 1, section("sec_main", "Today", "itm_Second", "itm_First")),
    ], [
        item("itm_First", "Revenue", primitive="timeseries", description="Paid orders",
             query={"sql": "logical-sql-canary"}, config={"sample": "config-canary"},
             validation={"queries": [{"sql": "compiled-sql-canary",
                                      "parameters": {"value": "parameter-canary"},
                                      "sample_rows": [["sample-row-canary"]]}],
                         "warnings": ["validation-warning-canary"]},
             provenance={"archetype": "revenue_over_time", "reason": "reason-canary"},
             ownership=USER | {"private": "owner-canary"}),
        item("itm_Second", "Status", description={"sample": "object-description-canary"},
             ownership=AGENT | {"user_modified": [{"sample": "object-path-canary"}, "bad path-canary"]}),
    ])
    publish(sql, FOREIGN, "NULL", [
        page("pg_Overview", "Other overview", 0, section("sec_main", "Other section", "itm_First")),
        page("pg_Foreign", "Other page", 1),
    ], [item("itm_First", "Other item")])

    overview = dict(id="pg_Overview", title='Overview "é"', ownership=AGENT)
    secondary = dict(id="pg_Secondary", title="Secondary", ownership=AGENT)
    today = dict(id="sec_main", title="Today", page_id="pg_Overview")
    empty = dict(id="sec_main", title="Empty", page_id="pg_Secondary")
    placement = dict(page_id="pg_Overview", section_id="sec_main")
    expected_items = [
        item("itm_Second", "Status", ownership=AGENT) | placement,
        item("itm_First", "Revenue", primitive="timeseries", description="Paid orders",
             archetype="revenue_over_time") | placement,
    ]
    assert read() == dict(pages=[overview, secondary], sections=[today, empty],
                          items=expected_items, truncated=False)
    assert read({"page_id": "pg_Overview"}) == dict(pages=[overview], sections=[today],
                                                   items=expected_items, truncated=False)
    assert read({"page_id": "pg_Secondary"}) == dict(pages=[secondary], sections=[empty],
                                                    items=[], truncated=False)
    for unknown in ("pg_Missing", "pg_Obsolete", "pg_Foreign"):
        assert read({"page_id": unknown}) == dict(pages=[overview, secondary], truncated=False)
    assert read({"page_id": "pg_Overview"}, **peer) == dict(
        pages=[overview | {"title": "Other overview"}],
        sections=[today | {"title": "Other section"}],
        items=[item("itm_First", "Other item") | placement], truncated=False)
    assert read(FIXTURE_PROJECT=FOREIGN, FIXTURE_ORG=HIDDEN_ORG) == DENIED
    assert read(FIXTURE_THREAD=PEER_THREAD) == DENIED
    assert read({"project_id": int(FOREIGN)}) == {"error": "invalid_arguments"}
    assert read({"page_id": "pg_bad-id"}) == {"error": "invalid_argument"}
    assert read(FIXTURE_TOOL="get_schema", FIXTURE_ARGS='{"event_id":"evt_Valid"}') == {
        "error": "invalid_dashboard_call"}

    large = [item(f"itm_Bulk{i:03}", "Queued") for i in range(75)]
    ids = [entry["id"] for entry in large]
    publish(sql, PROJECT, 2, [page("pg_Overview", "Overview", 1, section("sec_main", "Today", *ids))], large)
    result = read()
    count = len(result["items"])
    assert result["truncated"] is True and 0 < count <= 60
    assert result["items"] == [entry | placement for entry in large[:count]]

    wide = [entry | {"description": "界" * 450 + '"\\t' * 15} for entry in large[:3]]
    publish(sql, PROJECT, 3, [page("pg_Overview", "Overview", 1, section("sec_main", "Today", *ids[:3]))], wide)
    wide_result = read()
    assert wide_result["truncated"] is True
    assert wide_result["items"] == [wide[0] | placement]

    publish(sql, PROJECT, 4, [page("pg_Overview", "Owner fixture@example.test", 1)], [])
    assert read()["pages"][0]["title"] == "Owner fixture@example.test"
    assert read(FIXTURE_MODEL_GUARD="1")["pages"][0]["title"] == "Owner <email>"
    assert append_deletion(sql, 981, "record_ids", [100]) == "1"
    assert read()["pages"][0]["title"] == "Owner fixture@example.test"
    sql("-c", "REVOKE SELECT ON dashboard_revisions FROM bind_api")
    assert read() == {"error": "dashboard_read_unavailable"}
    sql("-c", "GRANT SELECT ON dashboard_revisions TO bind_api")
    sql("-c", f"DELETE FROM memberships WHERE org_id = '{HIDDEN_ORG}' AND user_id = '{PEER}'")
    assert read(**peer) == DENIED
    assert append_deletion(sql, 982, "project") == "2"
    assert read() == DENIED
    assert sql("-c", f"SELECT head_revision FROM dashboards WHERE project_id = {PROJECT}") == "5"
    print("PASS get_dashboard exact projection, current head, two tenants, stale scope, tombstone, "
          "fixed errors, both output limits, and model guard on PostgreSQL " + sql("-c", "SHOW server_version"))


def main():
    with TemporaryDirectory(prefix="bind-get-dashboard-") as tmp:
        work = Path(tmp)
        package = work / "driver"
        shutil.copytree(HERE / "driver", package)
        (package / "main.mpl.fixture").rename(package / "main.mpl")
        manifest = package / "mesh.toml"
        manifest.write_text(manifest.read_text()
                            .replace('"../.."', json.dumps(str(HERE.parent)))
                            .replace('"../../../../../../../lib/llm/guard"',
                                     json.dumps(str(ROOT / "lib/llm/guard"))))
        executable = work / "gate"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", executable],
                       cwd=work, check=True, timeout=120)
        with database(work) as (url, sql):
            verify(executable, url, sql)


if __name__ == "__main__":
    main()
