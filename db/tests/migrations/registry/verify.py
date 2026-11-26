#!/usr/bin/env python3
"""Exercise registry migrations and tenant policies on disposable PostgreSQL."""

import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
MIGRATIONS = ROOT / "db/migrations/postgres"
REGISTRY = "20261126204539_registry"
POSTGRES = runpy.run_path(str(HERE.parent / "loader_metadata/verify.py"))["Postgres"]


def verify(db):
    roles = ("bind_migrator", "bind_api", "bind_gateway", "bind_loader",
             "bind_load_dispatcher", "bind_worker", "bind_worker_sandbox")
    for role in roles:
        db.query(f"CREATE ROLE {role} LOGIN NOBYPASSRLS", database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")

    os.environ["PATH"] = os.pathsep.join((str(db.bin), os.environ["PATH"]))
    migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
    # This gate rolls back the base registry in isolation. Dependent migrations have their own gates.
    pairs = [pair for pair in migrate["postgres_pairs"]() if pair[0].filename <= f"{REGISTRY}.up.sql"]
    url = db.url("bind_migrator", "bind_test")
    migrate["migrate_postgres"](url, pairs)
    migrate["migrate_postgres"](url, pairs)

    db.query("""
        INSERT INTO organizations (slug, name) VALUES ('one', 'One'), ('two', 'Two');
        INSERT INTO projects (org_id, slug, name)
            SELECT id, slug, name FROM organizations ORDER BY slug;
    """)
    fixture = HERE / "verify.sql"
    subprocess.run([*db.psql("bind_test_admin", "bind_test"), "-1", "-f", fixture], check=True, timeout=30)
    print("PASS forced tenant isolation, non-reused slots, immutable versions, and scoped grants", flush=True)

    owner = db.psql("bind_migrator", "bind_test")
    subprocess.run([*owner, "-1", "-f", MIGRATIONS / f"{REGISTRY}.down.sql"], check=True, timeout=30)
    assert db.query("SELECT to_regclass('public.registry_templates') IS NULL") == "t"
    subprocess.run([*owner, "-1", "-f", MIGRATIONS / f"{REGISTRY}.up.sql"], check=True, timeout=30)
    subprocess.run([*db.psql("bind_test_admin", "bind_test"), "-1", "-f", fixture], check=True, timeout=30)
    print("PASS rollback and reapply preserves registry behavior", flush=True)


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-registry-") as work, POSTGRES(work) as postgres:
        print(postgres.run("postgres", "--version").strip(), flush=True)
        verify(postgres)
