#!/usr/bin/env python3
"""Exercise registry migrations and tenant policies on disposable PostgreSQL."""

import os
from pathlib import Path
import runpy
import shlex
import subprocess
from tempfile import TemporaryDirectory
from urllib.parse import urlencode


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
MIGRATIONS = ROOT / "db/migrations/postgres"
REGISTRY = "20261126204539_registry"


class Postgres:
    """Private local cluster; no dependency on the unrecovered loader fixture."""

    def __init__(self, work):
        self.work = Path(work)
        self.data = self.work / "data"
        self.bin = Path(os.environ.get("PG_BINDIR") or subprocess.check_output(
            ["pg_config", "--bindir"], text=True).strip())

    def __enter__(self):
        self.run("initdb", "-D", self.data, "-U", "bind_test_admin", "-A", "trust",
                 "--no-locale", "--encoding=UTF8")
        log = self.work / "postgres.log"
        try:
            self.run("pg_ctl", "-D", self.data, "-l", log, "-w", "-t", "15", "-o",
                     "-c listen_addresses='' -c statement_timeout=15000 "
                     f"-c unix_socket_directories={shlex.quote(str(self.work))}", "start")
        except subprocess.CalledProcessError:
            if log.exists():
                print(log.read_text(), flush=True)
            if (self.data / "postmaster.pid").exists():
                self.run("pg_ctl", "-D", self.data, "-w", "-m", "immediate", "stop")
            raise
        return self

    def __exit__(self, *_):
        self.run("pg_ctl", "-D", self.data, "-w", "-m", "immediate", "stop")

    def run(self, command, *args):
        return subprocess.check_output([self.bin / command, *args], text=True, timeout=30)

    def url(self, role, database="postgres"):
        params = urlencode({"host": str(self.work), "port": 5432})
        return f"postgresql://{role}@/{database}?{params}"

    def psql(self, role, database):
        return [self.bin / "psql", "-XAtqw", "-v", "ON_ERROR_STOP=1",
                "-v", "VERBOSITY=verbose", self.url(role, database)]

    def query(self, sql, role="bind_test_admin", database="bind_test"):
        return subprocess.check_output([*self.psql(role, database), "-c", sql],
                                       text=True, timeout=30).strip()


def verify(db):
    roles = ("bind_migrator", "bind_api", "bind_gateway", "bind_loader",
             "bind_load_dispatcher", "bind_worker", "bind_worker_sandbox")
    for role in roles:
        db.query(f"CREATE ROLE {role} LOGIN NOBYPASSRLS", database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")

    os.environ["PATH"] = os.pathsep.join((str(db.bin), os.environ["PATH"]))
    migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
    # As in the integrated historical fixture, roll back only the base registry.
    # Later migrations that depend on registry objects need their own gates.
    pairs = [pair for pair in migrate["postgres_pairs"]() if pair[0].filename <= f"{REGISTRY}.up.sql"]
    assert pairs[-1][0].filename == f"{REGISTRY}.up.sql"
    url = db.url("bind_migrator", "bind_test")
    migrate["migrate_postgres"](url, pairs)
    history_sql = "SELECT * FROM public.bind_schema_migrations ORDER BY filename"
    history = db.query(history_sql)
    migrate["migrate_postgres"](url, pairs)
    assert db.query(history_sql) == history, "migration replay changed history"
    up, down = pairs[-1]
    assert up.sha256 == "4a38d1e57121bdb2c2066048895e966aba03c3d42e092d101089a9f8a47cb33a"
    assert down.sha256 == "ae91d8ca4be1dd0e714f75836b1ee9aa4ad1d7e7629a7fd8c04abb78d9feb649"
    assert f"{up.filename}|{up.sha256}|{down.sha256}|" in history
    print("PASS canonical migration checksums recorded and second run unchanged", flush=True)

    db.query("""
        INSERT INTO organizations (slug, name) VALUES ('one', 'One'), ('two', 'Two');
        INSERT INTO projects (org_id, slug, name)
            SELECT id, slug, name FROM organizations ORDER BY slug;
    """)
    fixture = HERE / "verify.sql"
    subprocess.run([*db.psql("bind_test_admin", "bind_test"), "-1", "-f", fixture], check=True, timeout=30)
    print("PASS forced tenant isolation, immutable field/template/spec history, "
          "live versions, reserved slots, clusters, scoped grants and project cascades", flush=True)

    owner = db.psql("bind_migrator", "bind_test")
    subprocess.run([*owner, "-1", "-f", MIGRATIONS / f"{REGISTRY}.down.sql"], check=True, timeout=30)
    assert db.query("""
        SELECT NOT EXISTS (
            SELECT FROM pg_class WHERE relnamespace = 'public'::regnamespace AND left(relname, 9) = 'registry_'
        ) AND NOT EXISTS (
            SELECT FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND left(proname, 9) = 'registry_'
        )
    """) == "t", "registry rollback left schema objects"
    subprocess.run([*owner, "-1", "-f", MIGRATIONS / f"{REGISTRY}.up.sql"], check=True, timeout=30)
    subprocess.run([*db.psql("bind_test_admin", "bind_test"), "-1", "-f", fixture], check=True, timeout=30)
    print("PASS rollback and reapply preserves registry behavior", flush=True)


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-registry-") as work, Postgres(work) as postgres:
        print(postgres.run("postgres", "--version").strip(), flush=True)
        verify(postgres)
