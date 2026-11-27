#!/usr/bin/env python3
"""Exercise update_item preparation with native Mesh and scoped disposable stores."""

from contextlib import contextmanager
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[5]
sys.dont_write_bytecode = True
EXECUTION = runpy.run_path(str(ROOT / "services/worker/dashboard/execution/tests/verify.py"))
SAVE = EXECUTION["SAVE"]
EDITOR = "80000000-0000-4000-8000-000000000001"
VIEWER = "80000000-0000-4000-8000-000000000002"
THREAD = "80000000-0000-4000-8000-000000000003"
TURN = "80000000-0000-4000-8000-000000000004"
OTHER_THREAD = "80000000-0000-4000-8000-000000000005"
ITEM = "itm_AAAA"


def publish(db, snapshot, project=1, head=None):
    previous = "NULL" if head is None else str(head)
    return int(SAVE["scoped"](db, f"""
        SELECT public.dashboard_publish_revision({project}, {previous}, $snapshot${json.dumps(snapshot)}$snapshot$,
            'user', '{EDITOR}', 'manual_edit', 'Fixture snapshot', '[]');
    """, project))


def seed(db):
    SAVE["seed_registry"](db)
    org, foreign = db.query("SELECT org_id FROM projects ORDER BY id").splitlines()
    db.query(f"""
        GRANT SELECT ON public.memberships, public.projects TO bind_api;
        INSERT INTO users(id) VALUES ('{EDITOR}'), ('{VIEWER}');
        INSERT INTO memberships(org_id, user_id, role) VALUES
          ('{org}', '{EDITOR}', 'member'), ('{org}', '{VIEWER}', 'viewer');
        INSERT INTO chat_threads(project_id, user_id, id, first_request_id) VALUES
          (1, '{EDITOR}', '{THREAD}', gen_random_uuid()), (1, '{VIEWER}', '{OTHER_THREAD}', gen_random_uuid());
    """)
    ids = EXECUTION["seed_parser"](db)
    assert EXECUTION["exclude"](db, org, 11) == "1"
    return org, foreign, ids


def verify(work, binary, db, ch, org, foreign, cutoff):
    query = EXECUTION["candidate"]("fixture")["query"]
    item = SAVE["series"]() | {
        "description": "Original subtitle", "link": {"to": "logs", "filters_from": ["time"]},
        "ownership": {"origin": "agent", "pinned": True, "user_modified": ["query.filters", "config"]},
        "provenance": {"created_by": "dashboard-agent", "run": "run_Fixture", "reason": "Original source"},
        "validation": {"queries": [{"sql": "SELECT stored_internal_sql", "sample_rows": ["private sample"]}]},
    }
    snapshot = SAVE["snapshot"](item)
    snapshot["pages"].append({"id": "pg_Future", "title": "Other page", "sections": []})
    assert publish(db, snapshot) == 1
    assert publish(db, SAVE["snapshot"](SAVE["series"](item_id="itm_Foreign")), project=2) == 1
    read_snapshot = "SELECT snapshot::text FROM dashboard_revisions WHERE revision = 1"
    initial = SAVE["scoped"](db, read_snapshot)
    path = work / "arguments.json"

    @contextmanager
    def launch(endpoint, patch, item_id=ITEM, *, raw=None, **options):
        path.write_text(raw if raw is not None else json.dumps({"item_id": item_id, "patch": patch}))
        env = os.environ | dict(UPDATE_PG=db.url("bind_api", "bind_test"), UPDATE_ORG=org,
                                UPDATE_USER=EDITOR, UPDATE_THREAD=THREAD, UPDATE_CUTOFF=str(cutoff),
                                UPDATE_READER=endpoint, UPDATE_INPUT=str(path)) | options
        with subprocess.Popen([binary], cwd=work, env=env, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
            try:
                yield process
            finally:
                if process.poll() is None:
                    process.kill()
                    process.communicate(timeout=3)

    def finish(process):
        out, err = process.communicate(timeout=12)
        assert process.returncode == 0, (out, err)
        return json.loads(out)

    def invoke(endpoint, patch, **options):
        with launch(endpoint, patch, **options) as process:
            return finish(process)

    witness = EXECUTION["ReaderWitness"](ch)
    witness.release(3)
    with witness.serve() as endpoint:
        def reject(patch, code, **options):
            result = invoke(endpoint, patch, **options)
            assert result == {"error": code}, result

        for patch in ({"ownership": {"pinned": False}}, {"provenance": {}}, {"primitive": "note"}, {}):
            result = invoke(endpoint, patch)
            assert result == {"error": "invalid_argument", "path": "arguments.patch"}, result
        result = invoke(endpoint, {"title": "é" * 81})
        assert result == {"error": "invalid_argument", "path": "arguments.patch"}, result
        result = invoke(endpoint, {}, raw='{"item_id":"itm_AAAA","patch":{"title":"one","title":"two"}}')
        assert result == {"error": "invalid_arguments", "path": "arguments"}, result
        reject({"title": "New"}, "update_item_stale_head", UPDATE_HEAD="2")
        reject({"title": "New"}, "update_item_not_found", item_id="itm_Absent")
        reject({"title": "New"}, "update_item_not_found", item_id="itm_Foreign")
        reject({"title": "New"}, "chat_scope_denied", UPDATE_PROJECT="2", UPDATE_ORG=foreign)
        reject({"title": "New"}, "chat_scope_denied", UPDATE_THREAD=OTHER_THREAD)
        reject({"title": "New"}, "update_item_edit_denied", UPDATE_USER=VIEWER, UPDATE_THREAD=OTHER_THREAD)
        reject({"title": "Sales", "layout": {"h": 4, "w": 8}}, "update_item_no_changes")
        reject({"title": "New"}, "update_item_query_limit", UPDATE_SLOTS="0")
        reject({"title": "New"}, "update_item_invalid_context", UPDATE_SLOTS="7")
        reject({"title": "New"}, "update_item_invalid_context", UPDATE_INDEX="10")
        reject({"title": "New"}, "update_item_deadline", UPDATE_DEADLINE_MS="0")
        reject({"layout": {"w": 13, "h": 4}}, "update_item_validation_shape")
        reject({"config": {"style": "line", "unknown": "intercept-canary"}}, "update_item_validation_shape")
        reject({"link": {"to": "page", "page": "pg_Absent"}}, "update_item_validation_references")
        reject({"query": EXECUTION["candidate"]("foreign", field="fld_Private")["query"]},
               "update_item_validation_references")
        reject({"query": EXECUTION["candidate"]("future", until=cutoff + 1_000_000)["query"]},
               "update_item_validation_compilation")
        assert witness.started == 0, witness.responses

        patch = {"layout": {"w": 12, "h": 4}, "title": "Confirmed title", "config": {"style": "area"},
                 "description": None, "query": query, "link": None}
        result = invoke(endpoint, patch)
        assert result["expected_head"] == "1" and result["deletion_epoch"] == 1, result
        assert result["idempotency_key"] == f"{TURN}:2" and result["page_id"] == "pg_Sales", result
        paths = ["title", "description", "query", "config", "link", "layout"]
        assert result["model"] == {"status": "pending_confirmation", "item_id": ITEM, "changes": [
            {"path": key, "before": item[key], "after": patch[key]} for key in paths
        ]}, result
        expected = {key: value for key, value in (item | patch).items() if value is not None and key != "validation"}
        added = [path for path in paths if path != "config"]
        expected["ownership"] = item["ownership"] | {"user_modified": ["query.filters", "config"] + added}
        assert result["replacement"] == expected and result["user_modified_added"] == added, result
        reordered = invoke(endpoint, dict(reversed(list(patch.items()))))
        assert reordered == result, reordered
        linked = invoke(endpoint, {"link": {"to": "page", "page": "pg_Future"},
                                   "query": EXECUTION["candidate"]("empty", env="empty")["query"]})
        assert linked["replacement"]["link"] == {"to": "page", "page": "pg_Future"}, linked

    assert witness.started == 3, witness.responses
    totals = []
    for user, params, code, body in witness.responses:
        assert (user, params["SQL_bind_project"], params["readonly"], code) == ("save_dash", "1", "1", 200)
        assert int(params["param_read_until"]) == cutoff // 1_000_000, params
        totals.append(sum(int(row["m0"]) for row in body["data"]))
    assert totals == [42, 42, 0], totals
    assert SAVE["scoped"](db, read_snapshot) == initial
    assert SAVE["state"](db) == SAVE["state"](db, 2) == "1|1|1|1"
    print("PASS exact six-path diff, preserved ownership/provenance, editor and thread scope, foreign/missing/stale refusal, and no writes")

    class OverLimitReader:
        def raw(self, sql, **kwargs):
            code, body, headers = ch.raw(sql, **kwargs)
            assert code == 200, body
            data = json.loads(body)
            data["statistics"]["rows_read"] = 500_000_001
            return code, json.dumps(data), headers

    witness = EXECUTION["ReaderWitness"](OverLimitReader())
    witness.release(1)
    with witness.serve() as endpoint:
        refuse = invoke(endpoint, {"query": query})
        assert refuse == {"error": "update_item_validation_execution"}, refuse
    assert witness.started == 1 and SAVE["state"](db) == "1|1|1|1"

    cold = EXECUTION["candidate"]("cold", env="cold")["query"]
    cold["time"] = {"range": "62d", "interval": "1d"}
    witness = EXECUTION["ReaderWitness"](ch)
    witness.release(1)
    with witness.serve() as endpoint:
        result = invoke(endpoint, {"query": cold})
        assert result["replacement"]["query"] == cold, result
    [(user, params, code, body)] = witness.responses
    assert (user, params["SQL_bind_project"], code) == ("save_dash_long", "1", 200)
    assert sum(int(row["m0"]) for row in body["data"]) == 43

    for mutate, code in (
        (lambda: EXECUTION["exclude"](db, org, 10), "update_item_authority_changed"),
        (lambda: db.query("UPDATE registry_event_types SET description = 'changed' WHERE project_id = 1"),
         "update_item_authority_changed"),
        (lambda: publish(db, snapshot, head=1), "update_item_stale_head"),
    ):
        witness = EXECUTION["ReaderWitness"](ch)
        with witness.serve() as endpoint, launch(endpoint, {"query": query}) as process:
            witness.wait_for(1)
            mutate()
            witness.release(1)
            result = finish(process)
            assert result == {"error": code}, result
        assert witness.started == 1
    assert SAVE["state"](db) == "2|1|2|2"

    saturated = item | {"ownership": item["ownership"] | {"user_modified": [f"path{i}" for i in range(64)]}}
    assert publish(db, SAVE["snapshot"](saturated), head=2) == 3
    result = invoke("", {"title": "New"}, UPDATE_HEAD="3")
    assert result == {"error": "update_item_ownership_limit"}, result
    crowded = SAVE["snapshot"](item, *(SAVE["series"](item_id=f"itm_Test{i}") for i in range(6)))
    assert publish(db, crowded, head=3) == 4
    result = invoke("", {"title": "New"}, UPDATE_HEAD="4")
    assert result == {"error": "update_item_query_limit"}, result
    note = {key: value for key, value in item.items() if key not in {"query", "link", "validation"}}
    note |= {"primitive": "note", "config": {"text": "Plain note"}}
    assert publish(db, SAVE["snapshot"](note), head=4) == 5
    result = invoke("", {"title": "Edited note"}, UPDATE_HEAD="5", UPDATE_SLOTS="0")
    assert result["replacement"]["title"] == "Edited note", result
    assert SAVE["state"](db) == "5|1|5|5" and SAVE["state"](db, 2) == "1|1|1|1"
    print("PASS execution and page query limits, ownership capacity, and held reads fenced by deletion, registry, and head changes")


def main():
    cutoff = ((time.time_ns() - 120 * 10**9) // (3600 * 10**9) * 3600 + 19) * 10**9 + 137_000_000
    anchor = datetime.fromtimestamp(cutoff // 10**9, timezone.utc)
    with TemporaryDirectory(prefix="bind-chat-update-item-") as tmp:
        work = Path(tmp)
        binary = work / "fixture"
        fixture = HERE.parent / ".mesh-package/tests/mesh"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", fixture, "-o", binary],
                       cwd=work, check=True, timeout=120)
        with SAVE["POSTGRES"](work) as db, SAVE["clickhouse"](anchor) as endpoint:
            print("PostgreSQL " + db.query("SHOW server_version", database="postgres"), flush=True)
            org, foreign, ids = seed(db)
            ch = SAVE["CHClient"](endpoint, user="default", password="")
            EXECUTION["seed_events"](ch, ids, cutoff)
            verify(work, binary, db, ch, org, foreign, cutoff)


if __name__ == "__main__":
    main()
