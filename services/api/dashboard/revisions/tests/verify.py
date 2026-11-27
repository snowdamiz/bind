#!/usr/bin/env python3
"""Verify the Mesh revert against the T5.4.1 migrations and deployed API role."""

from copy import deepcopy
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
STORAGE = runpy.run_path(str(ROOT / "db/tests/migrations/dashboard_revisions/verify.py"))
API = STORAGE["API"]
scoped = STORAGE["scoped"]


def section(id_, *items):
    return {"id": id_, "title": id_, "items": list(items)}


def snapshot(version, items, *sections):
    return {"spec_version": version, "pages": [{"id": "sales", "sections": list(sections)}], "items": items}


def apply_schema(db):
    roles = ROOT / "infra/config/roles/postgres/templates/init-roles.sql.j2"
    subprocess.run(db.psql("bind_test_admin", "postgres"),
                   input=roles.read_text().replace("{{ postgres_database_name }}", "bind_test"),
                   check=True, text=True, timeout=20)
    db.query("CREATE ROLE bind_load_dispatcher LOGIN NOBYPASSRLS", database="postgres")
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    current = STORAGE["MIGRATION"] + ".up.sql"
    pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= current]
    runner["migrate_postgres"](db.url(STORAGE["OWNER"], "bind_test"), pairs)
    db.query("INSERT INTO public.organizations (slug, name) VALUES ('sales', 'Sales'); "
             "INSERT INTO public.projects (org_id, slug, name) "
             "SELECT o.id, 'sales-' || n, 'Sales ' || n FROM public.organizations o, "
             "generate_series(1, 7) AS n WHERE o.slug = 'sales' ORDER BY n")


def publish(db, project, head, spec, **kwargs):
    sql = STORAGE["publish"](project, head, spec, **kwargs)
    assert db.query(scoped(project, sql), API) == str((head or 0) + 1)


def history(db, project):
    return json.loads(db.query(scoped(project, """
        SELECT jsonb_agg(snapshot ORDER BY revision) FROM public.dashboard_revisions
    """), API))


def run_mesh_tests(db, meshc):
    # Compile the actual revision modules without scanning unrelated API fixtures.
    with TemporaryDirectory(prefix="bind-revert-mesh-tests-") as scratch:
        project = Path(scratch)
        manifest = project / "mesh.toml"
        manifest.write_text("[package]\nname = 'revert-gate'\nversion = '0.1.0'\n"
                            f"[dependencies]\nbind-record = {{ path = {json.dumps(str(ROOT / 'lib/record'))} }}\n")
        destination = project / "dashboard/revisions"
        destination.mkdir(parents=True)
        for source in HERE.parent.glob("*.mpl"):
            shutil.copyfile(source, destination / source.name)
        tests = project / "tests"
        tests.mkdir()
        shutil.copyfile(HERE / "revert.test.mpl", tests / "revert.test.mpl")
        subprocess.run([meshc, "test", tests], check=True, timeout=120,
                       env={**os.environ, "BIND_DASHBOARD_REVERT_TEST_URL": db.url(API, "bind_test")})


def verify(db):
    a = {"id": "a", "title": "Gross sales", "description": "Original",
         "ownership": {"origin": "agent", "user_modified": []},
         "config": {"threshold": 1.25}, "validation": {"row_count": 9007199254740995}}
    b = {"id": "b", "title": "Point of sale", "ownership": {"pinned": True},
         "provenance": {"reason": "Store sales"}}
    c, d = {"id": "c"}, {"id": "d"}
    added = {"id": "new", "provenance": {"candidate_key": "weekly_sales"}}
    later = {"id": "later", "title": "New user item"}
    changed = a | {"title": "Revenue", "config": {"threshold": 2.5, "optional": None},
                   "ownership": a["ownership"] | {"user_modified": ["title"]}}
    changes = [
        {"op": "add_item", "item": "new", "candidate": "weekly_sales", "reason": "Weekly review"},
        {"op": "set_text", "item": "a", "reason": "Rename for clarity"},
        {"op": "retire_item", "item": "b", "reason": "Low traffic"},
    ]
    before = snapshot(1, [a, b, c, d], section("main", "a", "b", "c", "d"))
    target = snapshot(2, [changed, c, added, d], section("main", "c", "a", "new", "d"))
    live_a = changed | {"description": "Later user edit", "config": changed["config"] | {"color": "blue"},
                        "ownership": a["ownership"] | {"user_modified": ["title", "description"]}}
    live = snapshot(3, [live_a, c, added, d, later], section("main", "c", "a", "new", "d", "later"),
                    section("secondary", "later"))
    live["view_settings"] = {"theme": "light"}
    restored_a = a | {"description": "Later user edit", "config": a["config"] | {"color": "blue"},
                       "ownership": a["ownership"] | {"user_modified": ["description"]}}
    restored_a.pop("validation")
    restored = snapshot(3, [restored_a, b, c, d, later], section("main", "a", "b", "c", "d", "later"),
                        section("secondary", "later")) | {"view_settings": {"theme": "light"}}

    publish(db, 1, None, before)
    sql = STORAGE["publish"](1, 1, target, actor="agent", actor_id="run_weekly", changes=changes)
    assert db.query(scoped(1, sql.replace('"threshold": 2.5', '"threshold": 2.500')), API) == "2"
    publish(db, 1, 2, live)
    foreign = snapshot(1, [], section("private"))
    for head in (None, 1, 2, 3):
        publish(db, 2, head, foreign)

    for project in (3, 4, 6, 7):
        publish(db, project, None, before)
        publish(db, project, 1, target)
    overlap = deepcopy(live)
    overlap["items"][0]["title"] = "A later rename"
    publish(db, 3, 2, overlap)
    removed = snapshot(2, [c, added, d], section("main", "c", "new", "d"))
    publish(db, 4, 2, removed)
    publish(db, 5, None, before)
    dependent = snapshot(2, target["items"], *target["pages"][0]["sections"], section("late", "new"))
    publish(db, 7, 2, dependent)

    meshc = os.environ.get("MESHC", "meshc")
    run_mesh_tests(db, meshc)

    saved = history(db, 1)
    assert saved[:3] == [before, target, live], saved[:3]
    assert saved[3:] == [restored], saved[3:]
    assert db.query(scoped(1, "SELECT head_revision FROM public.dashboards"), API) == "4"
    assert db.query(scoped(1, """
        SELECT base_revision, actor_kind, actor_id, trigger, suggested, reverts_revision
        FROM public.dashboard_changelog WHERE revision = 4
    """), API) == "3|user|user_revert|revert|0|2"
    metadata = json.loads(db.query(scoped(1, """
        SELECT changes FROM public.dashboard_changelog WHERE revision = 4
    """), API))
    assert metadata == [{"op": "revert", "pages": ["sales"], "items": ["a", "new", "b"],
                         "reason": "Reverted dashboard revision 2."}]
    signal = db.query(scoped(1, """
        SELECT source.actor_id, source.changes
        FROM public.dashboard_changelog undo
        JOIN public.dashboard_changelog source
          ON (source.project_id, source.revision) = (undo.project_id, undo.reverts_revision)
        WHERE undo.revision = 4 AND source.actor_kind = 'agent'
    """), STORAGE["WORKER"])
    run, original_changes = signal.split("|", 1)
    assert run == "run_weekly" and json.loads(original_changes) == changes
    db.query(scoped(1, "UPDATE public.dashboard_revisions SET snapshot = '{}' WHERE revision = 2"),
             API, error="42501")
    print("PASS published inverse, immutable history, and durable agent signal", flush=True)

    assert history(db, 2) == [foreign] * 4
    assert history(db, 3) == [before, target, overlap]
    assert history(db, 4) == [before, target, removed]
    assert history(db, 5) == [before, {"spec_version": 1, "pages": [], "items": []}]
    assert history(db, 6) == [before, target, target | {"concurrent": True}]
    assert history(db, 7) == [before, target, dependent]
    assert db.query(scoped(6, "SELECT count(*) FROM public.dashboard_changelog WHERE trigger = 'revert'"), API) == "0"
    print("PASS stale, foreign, validation and overlap rejection leave history intact", flush=True)


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-dashboard-revert-") as work, STORAGE["POSTGRES"](work) as db:
        os.environ["PATH"] = f"{db.bin}{os.pathsep}{os.environ['PATH']}"
        print(db.query("SELECT version()", database="postgres"), flush=True)
        apply_schema(db)
        verify(db)
