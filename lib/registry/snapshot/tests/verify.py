#!/usr/bin/env python3
"""Verify the loader's registry snapshot API against disposable PostgreSQL."""

import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
MIGRATION = ROOT / "db/migrations/postgres/20261126223857_registry_snapshot_read"
POSTGRES = runpy.run_path(
    str(ROOT / "db/tests/migrations/loader_metadata/verify.py")
)["Postgres"]


def setup(db):
    for role in ("bind_migrator", "bind_api", "bind_gateway", "bind_loader",
                 "bind_load_dispatcher", "bind_worker", "bind_worker_sandbox"):
        db.query(f"CREATE ROLE {role} LOGIN NOBYPASSRLS", database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    os.environ["PATH"] = os.pathsep.join((str(db.bin), os.environ["PATH"]))
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    for _ in range(2):
        runner["migrate_postgres"](db.url("bind_migrator", "bind_test"), runner["postgres_pairs"]())
    db.query("""
        INSERT INTO organizations (slug, name) VALUES ('one', 'One'), ('two', 'Two');
        INSERT INTO projects (org_id, slug, name)
            SELECT id, slug, name FROM organizations ORDER BY slug;
    """)
    db.query("""
        BEGIN;
        SET LOCAL bind.project_id = '1';
        INSERT INTO registry_event_types (project_id, id, name) VALUES (1, 'evt_Paid', 'paid');
        INSERT INTO registry_templates (project_id, id, event_type_id, status, source, match_pattern)
        VALUES (1, 'tpl_Paid', 'evt_Paid', 'active', '{"kind":"mined"}', '{"kind":"text"}');
        INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
        SELECT 1, 'tpl_Paid', 'evt_Paid', version,
            jsonb_build_object('template', 'tpl_Paid', 'version', version, 'origin', 'user',
                'status', 'active', 'match', '{"kind":"text"}'::jsonb, 'fields', '[]'::jsonb,
                'tests', '[]'::jsonb, 'source', jsonb_build_object('valid_from_commit', commit))
        FROM (VALUES (1, NULL), (2, 'release-2')) AS versions(version, commit);
        COMMIT;
    """, "bind_worker")
    floor = db.query("SELECT public.loader_register_stream(1, 'snapshot', 'boot')", "bind_gateway")
    assert db.query("SELECT public.loader_acquire_lease(1, 'snapshot', 120000)", "bind_loader") == "1"
    return floor


def verify_scope_and_fetch(db):
    read = "SELECT * FROM public.loader_registry_snapshot"
    db.query(f"{read}(1, 4, NULL)", "bind_loader", error="42501")
    db.query(f"SET bind.project_id = '2'; {read}(1, 4, NULL)", "bind_loader", error="42501")
    db.query(f"SET bind.project_id = '1'; {read}(1, 4, NULL)", "bind_api", error="42501")
    db.query(f"SET bind.project_id = '1'; {read}(1, 4, NULL)", error="42501")
    assert db.query("SELECT count(*) FROM registry_project_snapshots", "bind_loader") == "0"
    assert db.query("SET bind.project_id = '2'; SELECT snapshot_version FROM registry_project_snapshots",
                    "bind_loader") == "3"
    print("PASS loader-only function and enforced project RLS", flush=True)

    # Remove the payload column grant inside the probe transaction. PostgreSQL
    # rejects the fetch statement if execution ever reaches it without that grant.
    probe = """
        BEGIN;
        REVOKE SELECT ON public.registry_project_snapshots FROM bind_loader;
        GRANT SELECT (project_id, snapshot_version) ON public.registry_project_snapshots TO bind_loader;
        SET LOCAL ROLE bind_loader;
        SET LOCAL bind.project_id = '1';
    """
    assert db.query(f"{probe} {read}(1, 1, NULL); {read}(1, 3, 2); ROLLBACK;") == "|\n2|"
    db.query(f"{probe} {read}(1, 3, NULL);", error="42501")
    db.query(f"{probe} {read}(1, 4, 2);", error="42501")
    print("PASS empty and unchanged reads never select the bundle payload", flush=True)


def verify_migration_pair(db):
    owner = db.psql("bind_migrator", "bind_test")
    signature = "public.loader_registry_snapshot(bigint,bigint,bigint)"
    subprocess.run([*owner, "-1", "-f", f"{MIGRATION}.down.sql"], check=True, timeout=30)
    assert db.query(f"SELECT to_regprocedure('{signature}') IS NULL") == "t"
    subprocess.run([*owner, "-1", "-f", f"{MIGRATION}.up.sql"], check=True, timeout=30)
    assert db.query(
        "SET bind.project_id = '1'; "
        "SELECT bundle_version FROM public.loader_registry_snapshot(1, 2, NULL)", "bind_loader"
    ) == "2"
    db.query("DELETE FROM public.registry_snapshots WHERE version = 1", "bind_migrator")
    db.query("SET bind.project_id = '1'; SELECT * FROM public.loader_registry_snapshot(1, 1, NULL)",
             "bind_loader", error="P0002")
    print("PASS migration rollback/reapply preserves bundles and removed pins fail explicitly", flush=True)


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-registry-snapshot-") as work, POSTGRES(work) as postgres:
        print(postgres.run("postgres", "--version").strip(), flush=True)
        floor = setup(postgres)
        env = {**os.environ, "BIND_TEST_LOADER_URL": postgres.url("bind_loader", "bind_test"),
               "BIND_TEST_WRITER_URL": postgres.url("bind_worker", "bind_test"),
               "BIND_TEST_FLUSH_NS": floor}
        subprocess.run([os.environ.get("MESHC_BIN", "meshc"), "test", HERE.parent],
                       env=env, check=True, timeout=90)
        verify_scope_and_fetch(postgres)
        verify_migration_pair(postgres)
