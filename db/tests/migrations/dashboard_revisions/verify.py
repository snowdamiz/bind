#!/usr/bin/env python3
"""Verify T5.4.1 on a disposable PostgreSQL cluster."""

import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
POSTGRES = runpy.run_path(str(HERE.parent / "loader_metadata/verify.py"))["Postgres"]
MIGRATION = "20261127001205_dashboard_revisions"
MIGRATIONS = ROOT / "db/migrations/postgres"
API = "bind_api"
WORKER = "bind_worker"
OWNER = "bind_migrator"
TABLES = ("dashboards", "dashboard_revisions", "dashboard_changelog")


def snapshot(version, title, extra_item=False):
    ownership = {"origin": "user", "pinned": True, "user_modified": ["title"]}
    items = [{
        "id": "itm_sales", "title": title, "primitive": "metric_tile",
        "ownership": ownership, "validation": {"row_count": 1},
    }]
    if extra_item:
        items.append({
            "id": "itm_weekly", "title": "Weekly sales", "primitive": "timeseries",
            "ownership": {"origin": "agent", "pinned": False, "user_modified": []},
            "provenance": {"run": "run_weekly", "reason": "Weekly sales volume is high."},
        })
    return {
        "spec_version": version,
        "pages": [{
            "id": "pg_sales", "title": "Sales", "ownership": ownership,
            "sections": [{"id": "sec_sales", "items": [item["id"] for item in items]}],
        }],
        "items": items,
    }


FIRST = snapshot(1, "Sales")
SECOND = snapshot(2, "Sales", extra_item=True)
THIRD = snapshot(2, "Net sales", extra_item=True)
REVERTED = snapshot(2, "Net sales")


def scoped(project, sql):
    return f"SET LOCAL bind.project_id = '{project}'; {sql}"


def publish(project, head, spec=FIRST, *, actor="user", actor_id="user_sales",
            trigger="manual_edit", changes=(), suggested=0, reverts=None):
    head = "NULL" if head is None else head
    reverts = "NULL" if reverts is None else reverts
    return f"""SELECT public.dashboard_publish_revision(
        {project}, {head}, $spec${json.dumps(spec)}$spec$, '{actor}', '{actor_id}', '{trigger}',
        'Updated sales dashboard', $changes${json.dumps(changes)}$changes$, {suggested}, {reverts})"""


def state(db, project=1, role=API):
    return db.query(scoped(project, """
        SELECT coalesce((SELECT head_revision FROM public.dashboards), 0),
               (SELECT count(*) FROM public.dashboards),
               (SELECT count(*) FROM public.dashboard_revisions),
               (SELECT count(*) FROM public.dashboard_changelog)
    """), role)


def verify_publication(db):
    # Contend on the first publish, then on the existing head with an API and worker session.
    first, _ = db.race(scoped(1, publish(1, None)), scoped(1, publish(1, None)),
                       API, WORKER, second_error="55000")
    assert first == ["1"]
    assert state(db) == "1|1|1|1"
    changes = [{"op": "add_item", "item": "itm_weekly", "reason": "Weekly sales volume is high."}]
    second, _ = db.race(
        scoped(1, publish(1, 1, SECOND, actor="agent", actor_id="run_weekly",
                          trigger="weekly_review", changes=changes, suggested=1)),
        scoped(1, publish(1, 1, THIRD)), WORKER, API, second_error="55000",
    )
    assert second == ["2"]
    assert state(db) == "2|1|2|2"
    db.query(scoped(1, publish(1, 1)), API, error="55000")
    print("PASS concurrent initial publications and edits reject stale heads", flush=True)

    # Invalid changelog data fails after the function has inserted the snapshot.
    db.query(scoped(1, publish(1, 2, THIRD, actor="invalid")), API, error="23514")
    db.query(scoped(1, publish(2, None)), API, error="42501")
    db.query(scoped(2, publish(2, None, actor="invalid")), API, error="23514")
    for spec in ({"spec_version": 2, "pages": []}, FIRST | {"spec_version": "1"},
                 FIRST | {"spec_version": 1.5}, FIRST | {"spec_version": 0}, FIRST | {"pages": None}):
        db.query(scoped(1, publish(1, 2, spec)), WORKER, error="23514")
    assert state(db) == "2|1|2|2"
    assert state(db, 2) == "0|0|0|0"
    assert db.query(f"BEGIN; {scoped(1, publish(1, 2, THIRD))}; ROLLBACK", API) == "3"
    assert state(db) == "2|1|2|2"
    print("PASS invalid publication and caller rollback leave head and history intact", flush=True)

    assert db.query(scoped(1, publish(1, 2, THIRD, actor="chat", actor_id="req_sales")), API) == "3"
    db.query(scoped(1, publish(1, 3, REVERTED, reverts=4)), API, error="23514")
    assert state(db) == "3|1|3|3"
    undo = [{"op": "retire_item", "item": "itm_weekly", "reason": "Reverted the weekly review."}]
    assert db.query(scoped(1, publish(1, 3, REVERTED, trigger="revert",
                                     changes=undo, reverts=2)), API) == "4"
    db.query(scoped(1, publish(1, 3, REVERTED, trigger="revert", changes=undo, reverts=2)),
             API, error="55000")
    assert state(db) == "4|1|4|4"
    snapshots = db.query(scoped(1, """
        SELECT jsonb_agg(snapshot ORDER BY revision) FROM public.dashboard_revisions
    """), WORKER)
    assert json.loads(snapshots) == [FIRST, SECOND, THIRD, REVERTED]
    changelog = db.query(scoped(1, """
        SELECT revision, base_revision, actor_kind, actor_id, trigger, suggested, reverts_revision,
               created_at IS NOT NULL
        FROM public.dashboard_changelog ORDER BY revision
    """), API)
    assert changelog.splitlines() == [
        "1||user|user_sales|manual_edit|0||t", "2|1|agent|run_weekly|weekly_review|1||t",
        "3|2|chat|req_sales|manual_edit|0||t", "4|3|user|user_sales|revert|0|2|t",
    ]
    assert json.loads(db.query(scoped(1, """
        SELECT jsonb_agg(changes ORDER BY revision) FROM public.dashboard_changelog
    """), API)) == [[], changes, [], undo]
    print("PASS complete versioned snapshots and revert metadata retain all prior revisions", flush=True)


def verify_scope(db):
    assert db.query(scoped(2, publish(2, None, snapshot(1, "Private sales"))), WORKER) == "1"
    for role in (API, WORKER):
        for table in TABLES:
            assert db.query(f"SELECT count(*) FROM public.{table}", role) == "0"
            for own, other in ((1, 2), (2, 1)):
                assert db.query(scoped(own, f"SELECT count(*) FROM public.{table} "
                                           f"WHERE project_id = {other}"), role) == "0"
            for write in (f"INSERT INTO public.{table} DEFAULT VALUES",
                          f"UPDATE public.{table} SET project_id = 2",
                          f"DELETE FROM public.{table}"):
                db.query(scoped(1, write), role, error="42501")
        db.query(scoped(1, publish(2, 1)), role, error="42501")
        db.query(publish(1, 4), role, error="42501")
        assert db.query("BEGIN; SET LOCAL bind.project_id = '1'; COMMIT; "
                        "SELECT count(*) FROM public.dashboards", role) == "0"

    for table in TABLES:
        assert db.query(f"SELECT count(*) FROM public.{table}", OWNER) == "0"
        db.query(scoped(1, f"SELECT * FROM public.{table}"), "bind_worker_sandbox", error="42501")
    db.query(scoped(1, publish(1, 4)), "bind_worker_sandbox", error="42501")
    print("PASS forced project RLS, scoped publication, and runtime history immutability", flush=True)

    db.query("DELETE FROM public.projects WHERE id = 1")
    assert state(db) == "0|0|0|0"
    assert state(db, 2) == "1|1|1|1"
    print("PASS project deletion removes only its own dashboard and history", flush=True)


def verify(db):
    print(db.query("SELECT version()", database="postgres"), flush=True)
    roles = ROOT / "infra/config/roles/postgres/templates/init-roles.sql.j2"
    subprocess.run(db.psql("bind_test_admin", "postgres"),
                   input=roles.read_text().replace("{{ postgres_database_name }}", "bind_test"),
                   check=True, text=True, timeout=20)
    db.query("CREATE ROLE bind_load_dispatcher LOGIN NOBYPASSRLS", database="postgres")
    os.environ["PATH"] = f"{db.bin}{os.pathsep}{os.environ['PATH']}"
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = runner["postgres_pairs"]()
    current = f"{MIGRATION}.up.sql"
    assert sum(up.filename == current for up, _ in pairs) == 1
    url = db.url(OWNER, "bind_test")
    runner["migrate_postgres"](url, [pair for pair in pairs if pair[0].filename < current])
    db.query("""
        INSERT INTO public.organizations (slug, name) VALUES ('one', 'One'), ('two', 'Two');
        INSERT INTO public.projects (org_id, slug, name)
        SELECT id, slug, name FROM public.organizations ORDER BY slug;
    """)
    runner["migrate_postgres"](url, pairs)
    verify_publication(db)
    verify_scope(db)

    # A no-op replay preserves existing data. Apply the down as the migrator.
    runner["migrate_postgres"](url, pairs)
    assert state(db, 2) == "1|1|1|1"
    down = MIGRATIONS / f"{MIGRATION}.down.sql"
    subprocess.run([*db.psql(OWNER, "bind_test"), "-1", "-f", down, "-c",
                    f"DELETE FROM public.bind_schema_migrations WHERE filename = '{current}'"],
                   check=True, timeout=20)
    for table in TABLES:
        assert db.query(f"SELECT to_regclass('public.{table}') IS NULL") == "t"
    assert db.query("""
        SELECT count(*) FROM pg_proc
        WHERE pronamespace = 'public'::regnamespace AND proname = 'dashboard_publish_revision'
    """) == "0"
    assert db.query("SELECT slug FROM public.projects WHERE id = 2") == "two"
    runner["migrate_postgres"](url, pairs)
    assert state(db, 2) == "0|0|0|0"
    empty_dashboard = {"spec_version": 1, "pages": [], "items": []}
    assert db.query(scoped(2, publish(2, None, empty_dashboard)), WORKER) == "1"
    assert state(db, 2) == "1|1|1|1"
    print("PASS migration checksum replay, paired down, and fresh publication after reapply", flush=True)


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-dashboard-revisions-") as work, POSTGRES(work) as db:
        verify(db)
