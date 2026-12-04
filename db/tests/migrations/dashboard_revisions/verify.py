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
FIXTURE = runpy.run_path(str(HERE.parent / "indexing/verify.py"))
POSTGRES = FIXTURE["Postgres"]
STORED_SCHEMA = FIXTURE["stored_schema"]
ITEM_FIXTURES = ROOT / "lib/query/schema/fixtures/valid"
MIGRATION = "20261127001205_dashboard_revisions"
MIGRATIONS = ROOT / "db/migrations/postgres"
API = "bind_api"
WORKER = "bind_worker"
OWNER = "bind_migrator"
TABLES = ("dashboards", "dashboard_revisions", "dashboard_changelog")


def snapshot(version, title, extra_item=False):
    ownership = {"origin": "user", "pinned": True, "user_modified": ["title"]}
    metric = json.loads((ITEM_FIXTURES / "item-metric-tile-scalar.json").read_text())
    items = [metric | {"title": title, "ownership": ownership}]
    if extra_item:
        series = json.loads((ITEM_FIXTURES / "item-section7-timeseries.json").read_text())
        items.append(series | {"spec_version": 1, "title": "Weekly sales"})
    return {
        "spec_version": version,
        "pages": [{
            "id": "pg_01JDA0V001", "title": "Sales", "icon": "currency", "order": 1,
            "ownership": ownership, "filter_bar": {"controls": []},
            "sections": [{"id": "sec_1", "title": "Overview",
                          "items": [item["id"] for item in items]}],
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
    changes = [{"op": "add_item", "item": SECOND["items"][1]["id"], "reason": "Weekly sales volume is high."}]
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
    undo = [{"op": "retire_item", "item": SECOND["items"][1]["id"], "reason": "Reverted the weekly review."}]
    assert db.query(scoped(1, publish(1, 3, REVERTED, trigger="revert",
                                     changes=undo, reverts=2)), API) == "4"
    db.query(scoped(1, publish(1, 3, REVERTED, trigger="revert", changes=undo, reverts=2)),
             API, error="55000")
    assert state(db) == "4|1|4|4"
    snapshots = db.query(scoped(1, """
        SELECT jsonb_agg(snapshot ORDER BY revision) FROM public.dashboard_revisions
    """), WORKER)
    assert json.loads(snapshots) == [FIRST, SECOND, THIRD, REVERTED]
    live = db.query(scoped(1, """
        SELECT r.snapshot FROM public.dashboards d
        JOIN public.dashboard_revisions r ON (r.project_id, r.revision) = (d.project_id, d.head_revision)
    """), API)
    assert json.loads(live) == REVERTED
    changelog = db.query(scoped(1, """
        SELECT revision, base_revision, actor_kind, actor_id, trigger, suggested, reverts_revision,
               created_at IS NOT NULL, summary
        FROM public.dashboard_changelog ORDER BY revision
    """), API)
    assert changelog.splitlines() == [
        "1||user|user_sales|manual_edit|0||t|Updated sales dashboard",
        "2|1|agent|run_weekly|weekly_review|1||t|Updated sales dashboard",
        "3|2|chat|req_sales|manual_edit|0||t|Updated sales dashboard",
        "4|3|user|user_sales|revert|0|2|t|Updated sales dashboard",
    ]
    assert json.loads(db.query(scoped(1, """
        SELECT jsonb_agg(changes ORDER BY revision) FROM public.dashboard_changelog
    """), API)) == [[], changes, [], undo]
    print("PASS complete versioned snapshots and revert metadata retain all prior revisions", flush=True)


def verify_scope(db):
    assert db.query(scoped(2, publish(2, None, snapshot(1, "Private sales"))), WORKER) == "1"
    for role in (API, WORKER):
        for project, expected in ((1, "4|1|4|4"), (2, "1|1|1|1")):
            assert state(db, project, role) == expected
            for table in TABLES:
                assert db.query(scoped(project, f"SELECT DISTINCT project_id FROM public.{table}"),
                                role) == str(project)

    # Inspect the effective table ACLs and ownership; do not attempt forbidden writes.
    for table in TABLES:
        assert db.query(f"""
            SELECT relowner = 'bind_migrator'::regrole AND relrowsecurity AND relforcerowsecurity
            FROM pg_class WHERE oid = 'public.{table}'::regclass
        """) == "t"
        for role in (API, WORKER):
            assert db.query(f"""
                SELECT has_table_privilege('{role}', 'public.{table}', 'SELECT')
                    AND NOT has_table_privilege('{role}', 'public.{table}', 'INSERT, UPDATE, DELETE, TRUNCATE')
                    AND NOT has_any_column_privilege('{role}', 'public.{table}', 'INSERT, UPDATE')
            """) == "t"
        for role in ("bind_gateway", "bind_loader", "bind_load_dispatcher", "bind_worker_sandbox", "ops_agent"):
            assert db.query(f"""
                SELECT NOT has_table_privilege('{role}', 'public.{table}', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')
            """) == "t"
    assert db.query("""
        SELECT p.proowner = 'bind_migrator'::regrole AND p.prosecdef
            AND NOT r.rolsuper AND NOT r.rolbypassrls
            AND NOT EXISTS (SELECT FROM aclexplode(p.proacl) WHERE grantee = 0)
        FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
        WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'dashboard_publish_revision'
    """) == "t"
    signature = "public.dashboard_publish_revision(bigint,bigint,jsonb,text,text,text,text,jsonb,integer,bigint)"
    for role in (API, WORKER):
        assert db.query(f"SELECT has_function_privilege('{role}', '{signature}', 'EXECUTE')") == "t"
    for role in ("bind_gateway", "bind_loader", "bind_load_dispatcher", "bind_worker_sandbox", "ops_agent"):
        assert db.query(f"SELECT NOT has_function_privilege('{role}', '{signature}', 'EXECUTE')") == "t"
    print("PASS scoped reads, forced RLS ownership, and read-only runtime history ACLs", flush=True)

    # Exercise the declared cascade in the private fixture, not a deletion API.
    db.query("DELETE FROM public.projects WHERE id = 1")
    assert state(db) == "0|0|0|0"
    assert state(db, 2) == "1|1|1|1"
    print("PASS project deletion cascade preserves the other project's history", flush=True)


def seed_projects(db, database="bind_test"):
    db.query("""
        INSERT INTO public.organizations (slug, name) VALUES ('one', 'One'), ('two', 'Two');
        INSERT INTO public.projects (org_id, slug, name)
        SELECT id, slug, name FROM public.organizations ORDER BY slug;
    """, database=database)


def verify(db):
    print(db.query("SELECT version()", database="postgres"), flush=True)
    roles = ROOT / "infra/config/roles/postgres/templates/init-roles.sql.j2"
    subprocess.run(db.psql("bind_test_admin", "postgres"),
                   input=roles.read_text().replace("{{ postgres_database_name }}", "bind_test"),
                   check=True, text=True, timeout=20)
    os.environ["PATH"] = f"{db.bin}{os.pathsep}{os.environ['PATH']}"
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = runner["postgres_pairs"]()
    current = f"{MIGRATION}.up.sql"
    candidate = [pair for pair in pairs if pair[0].filename == current]
    assert len(candidate) == 1
    up, down = candidate[0]
    existing = [pair for pair in pairs if pair[0].filename != current]
    history_sql = "SELECT * FROM public.bind_schema_migrations ORDER BY filename"

    # A fresh full apply and replay in a separate, empty database.
    db.query("CREATE DATABASE bind_clean OWNER bind_migrator", database="postgres")
    clean_url = db.url(OWNER, "bind_clean")
    runner["migrate_postgres"](clean_url, pairs)
    clean_history = db.query(history_sql, database="bind_clean")
    assert len(clean_history.splitlines()) == len(pairs)
    assert f"{current}|{up.sha256}|{down.sha256}|" in clean_history
    seed_projects(db, "bind_clean")
    assert db.query(scoped(1, publish(1, None)), API, database="bind_clean") == "1"
    runner["migrate_postgres"](clean_url, pairs)
    assert db.query(history_sql, database="bind_clean") == clean_history
    assert db.query(scoped(1, "SELECT head_revision FROM public.dashboards"),
                    WORKER, database="bind_clean") == "1"
    print("PASS clean full canonical apply, publish and no-op replay", flush=True)

    # Upgrade every landed pair, including any later-timestamped independent pair.
    url = db.url(OWNER, "bind_test")
    runner["migrate_postgres"](url, existing)
    seed_projects(db)
    baseline = STORED_SCHEMA(db)
    prior_history = db.query(history_sql)
    runner["migrate_postgres"](url, pairs)
    history = db.query(history_sql)
    assert f"{current}|{up.sha256}|{down.sha256}|" in history
    assert "\n".join(line for line in history.splitlines() if not line.startswith(current + "|")) == prior_history
    print("PASS upgrade from all earlier landed migration pairs without changing their history", flush=True)
    verify_publication(db)
    verify_scope(db)

    # A no-op replay preserves history and data. Apply the down as the migrator.
    runner["migrate_postgres"](url, pairs)
    assert db.query(history_sql) == history
    assert state(db, 2) == "1|1|1|1"
    down_path = MIGRATIONS / f"{MIGRATION}.down.sql"
    subprocess.run([*db.psql(OWNER, "bind_test"), "-1", "-f", down_path, "-c",
                    f"DELETE FROM public.bind_schema_migrations WHERE filename = '{current}'"],
                   check=True, timeout=20)
    assert STORED_SCHEMA(db) == baseline
    assert db.query(history_sql) == prior_history
    assert db.query("SELECT slug FROM public.projects WHERE id = 2") == "two"
    runner["migrate_postgres"](url, pairs)
    assert state(db, 2) == "0|0|0|0"
    empty_dashboard = {"spec_version": 1, "pages": [], "items": []}
    assert db.query(scoped(2, publish(2, None, empty_dashboard)), WORKER) == "1"
    assert state(db, 2) == "1|1|1|1"
    print("PASS migration checksum replay, paired down schema equivalence, and reapply", flush=True)


if __name__ == "__main__":
    # Use only the fixture's private Unix socket and explicit local executable override.
    for key in tuple(os.environ):
        if key.startswith("PG") and key != "PG_BINDIR":
            del os.environ[key]
    with TemporaryDirectory(prefix="bind-dashboard-revisions-") as work:
        empty_config = Path(work) / "empty-config"
        empty_config.touch(mode=0o600)
        os.environ["PGPASSFILE"] = str(empty_config)
        os.environ["PGSERVICEFILE"] = str(empty_config)
        with POSTGRES(work) as db:
            verify(db)
