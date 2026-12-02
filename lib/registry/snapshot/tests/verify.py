#!/usr/bin/env python3
"""Standalone registry snapshot gate against the canonical PostgreSQL schema."""

import argparse
import json
import os
from pathlib import Path
import runpy
import socket
import subprocess
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
MIGRATION = ROOT / "db/migrations/postgres/20261126223857_registry_snapshot_read"
BASE = "20261126204539_registry"
REQUIRED = (
    "20261126193942_accounts",
    "20261126193943_projects_and_ingest",
    "20261126193944_audit_log",
    BASE,
    MIGRATION.name,
)
HISTORICAL_DIGESTS = {
    BASE: (
        "4a38d1e57121bdb2c2066048895e966aba03c3d42e092d101089a9f8a47cb33a",
        "ae91d8ca4be1dd0e714f75836b1ee9aa4ad1d7e7629a7fd8c04abb78d9feb649",
    ),
    MIGRATION.name: (
        "42e70b556467234d7b9c4c0432edf9f84034c16cff18f38e8d54194f3d753c4b",
        "8a2b0cecf7b98f0d10c9eaf3ab4d143bcfeba33bc55fad5ec704c574ef540e68",
    ),
}


class Postgres:
    """Disposable loopback cluster, extracted from the historical loader fixture."""

    def __init__(self, work):
        self.work = Path(work)
        self.data = self.work / "data"
        self.bin = Path(os.environ.get("PG_BINDIR") or subprocess.check_output(
            ["pg_config", "--bindir"], text=True).strip())
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            self.port = sock.getsockname()[1]

    def __enter__(self):
        self.run("initdb", "-D", self.data, "-U", "bind_test_admin", "-A", "trust",
                 "--no-locale", "--encoding=UTF8")
        log = self.work / "postgres.log"
        try:
            self.run("pg_ctl", "-D", self.data, "-l", log, "-w", "-t", "15", "-o",
                     f"-p {self.port} -h 127.0.0.1 -k '' -c statement_timeout=15000", "start")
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
        return f"postgresql://{role}@127.0.0.1:{self.port}/{database}?sslmode=disable"

    def psql(self, role, database):
        return [self.bin / "psql", "-XAtqw", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=verbose",
                self.url(role, database)]

    def query(self, sql, role="bind_test_admin", database="bind_test", error=None):
        proc = subprocess.run([*self.psql(role, database), "-c", sql], capture_output=True,
                              text=True, timeout=20)
        if error:
            if proc.returncode == 0 or f"ERROR:  {error}:" not in proc.stderr:
                raise AssertionError(f"Expected SQLSTATE {error} for {sql}: {proc}")
        elif proc.returncode:
            raise AssertionError(f"{sql}\n{proc.stderr}")
        return proc.stdout.strip()


def setup(db):
    for role in ("bind_migrator", "bind_api", "bind_gateway", "bind_loader",
                 "bind_load_dispatcher", "bind_worker", "bind_worker_sandbox"):
        db.query(f"CREATE ROLE {role} LOGIN NOBYPASSRLS", database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    os.environ["PATH"] = os.pathsep.join((str(db.bin), os.environ["PATH"]))
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename.removesuffix(".up.sql") in REQUIRED]
    assert tuple(up.filename.removesuffix(".up.sql") for up, _ in pairs) == REQUIRED
    for up, down in pairs:
        stem = up.filename.removesuffix(".up.sql")
        if stem in HISTORICAL_DIGESTS:
            assert (up.sha256, down.sha256) == HISTORICAL_DIGESTS[stem]
    url = db.url("bind_migrator", "bind_test")
    runner["migrate_postgres"](url, pairs)
    history_sql = "SELECT * FROM public.bind_schema_migrations ORDER BY filename"
    history = db.query(history_sql)
    runner["migrate_postgres"](url, pairs)
    assert db.query(history_sql) == history
    for stem, (up, down) in HISTORICAL_DIGESTS.items():
        assert f"{stem}.up.sql|{up}|{down}|" in history
    print("PASS exact canonical registry and snapshot-read pairs, unchanged migration replay", flush=True)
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


def verify_sql_reads(db):
    """Exercise the real SQL read function without pretending to run Mesh or loader claims."""
    def clock():
        return int(db.query("SELECT version FROM registry_snapshot_clock WHERE singleton", "bind_loader"))

    def read(project, as_of, cached="NULL", error=None):
        return db.query(
            f"SET bind.project_id = '{project}'; SELECT * FROM loader_registry_snapshot({project}, {as_of}, {cached})",
            "bind_loader", error=error)

    def expect_body(response, version, body):
        actual_version, content = response.split("|", 1)
        assert int(actual_version) == version and json.loads(content) == body

    assert clock() == 1
    assert read(1, 1) == "|" and read(2, 1) == "|"
    assert db.query("""
        BEGIN;
        SET LOCAL bind.project_id = '1';
        INSERT INTO registry_project_snapshots (project_id, bundle)
        VALUES (1, '{"status":"active","versions":[1,2]}') RETURNING snapshot_version;
        INSERT INTO registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
        SELECT project_id, template_id, version, 2 FROM registry_parser_specs;
        COMMIT;
    """, "bind_worker") == "2"
    assert clock() == 2
    active = {"status": "active", "versions": [1, 2]}
    expect_body(read(1, 2), 2, active)
    assert read(1, 2, 2) == "2|"
    assert read(2, 2, 2) == "|"
    assert db.query("SET bind.project_id = '1'; SELECT count(*) FROM registry_live_versions",
                    "bind_loader") == "2"
    assert db.query("""
        SET bind.project_id = '2';
        INSERT INTO registry_project_snapshots (project_id, bundle)
        VALUES (2, '{"versions":[1]}') RETURNING snapshot_version;
    """, "bind_worker") == "3"
    assert clock() == 3
    # An unrelated publication advances the global clock but not project 1's key.
    assert read(1, 3, 2) == "2|"
    expect_body(read(2, 3, 2), 3, {"versions": [1]})

    # Hold the real publication transaction open in a second connection.
    with subprocess.Popen(db.psql("bind_worker", "bind_test"), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as writer:
        try:
            writer.stdin.write("""
                BEGIN;
                SET LOCAL bind.project_id = '1';
                INSERT INTO registry_project_snapshots (project_id, bundle)
                VALUES (1, '{"uncommitted":true}') RETURNING snapshot_version;
            """)
            writer.stdin.flush()
            assert writer.stdout.readline().strip() == "4"
            assert clock() == 3
            read(1, 4, error="P0002")
            assert read(1, 3, 2) == "2|"
            writer.stdin.write("ROLLBACK;\n\\q\n")
            writer.stdin.flush()
            assert writer.wait(timeout=15) == 0
        finally:
            if writer.poll() is None:
                writer.kill()
    assert clock() == 3
    read(1, 4, error="P0002")
    print("PASS uncommitted and rolled-back publications do not advance the visible clock", flush=True)

    assert db.query("""
        BEGIN;
        SET LOCAL bind.project_id = '1';
        INSERT INTO registry_project_snapshots (project_id, bundle)
        VALUES (1, '{"status":"retired","versions":[]}') RETURNING snapshot_version;
        UPDATE registry_templates SET status = 'retired';
        DELETE FROM registry_live_versions;
        COMMIT;
    """, "bind_worker") == "4"
    assert clock() == 4
    expect_body(read(1, 4, 2), 4, {"status": "retired", "versions": []})
    assert read(1, 4, 4) == "4|"
    expect_body(read(1, 4), 4, {"status": "retired", "versions": []})
    assert read(2, 4, 3) == "3|"
    assert db.query("SET bind.project_id = '1'; SELECT count(*) FROM registry_live_versions",
                    "bind_loader") == "0"
    # Read a historical committed pin even if the caller has a newer cache key.
    expect_body(read(1, 2, 4), 2, active)
    assert read(2, 2, 3) == "|"
    print("PASS scoped project keys, retirement, changed publications and historical pin reads", flush=True)


def verify_scope_and_fetch(db):
    read = "SELECT * FROM public.loader_registry_snapshot"
    db.query(f"{read}(1, 4, NULL)", "bind_loader", error="42501")
    db.query(f"SET bind.project_id = '2'; {read}(1, 4, NULL)", "bind_loader", error="42501")
    db.query(f"SET bind.project_id = '1'; {read}(1, 4, NULL)", "bind_api", error="42501")
    db.query(f"SET bind.project_id = '1'; {read}(1, 4, NULL)", error="42501")
    assert db.query("SELECT count(*) FROM registry_project_snapshots", "bind_loader") == "0"
    assert db.query("SET bind.project_id = '2'; SELECT snapshot_version FROM registry_project_snapshots",
                    "bind_loader") == "3"
    assert db.query(f"""
        BEGIN;
        SELECT set_config('bind.project_id', '1', true);
        {read}(1, 4, 4);
        COMMIT;
        SELECT coalesce(nullif(current_setting('bind.project_id', true), ''), 'unscoped');
    """, "bind_loader") == "1\n4|\nunscoped"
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
    assert db.query(f"{probe} {read}(1, 1, NULL); {read}(1, 2, 2); {read}(1, 3, 2); "
                    f"{read}(1, 4, 4); ROLLBACK;") == "|\n2|\n2|\n4|"
    db.query(f"{probe} {read}(1, 3, NULL);", error="42501")
    db.query(f"{probe} {read}(1, 4, 2);", error="42501")
    print("PASS empty and unchanged reads never select the bundle payload", flush=True)


def verify_migration_pair(db):
    owner = db.psql("bind_migrator", "bind_test")
    signature = "public.loader_registry_snapshot(bigint,bigint,bigint)"
    historical_read = "SET bind.project_id = '1'; SELECT * FROM public.loader_registry_snapshot(1, 2, NULL)"
    before = db.query(historical_read, "bind_loader")
    subprocess.run([*owner, "-1", "-f", f"{MIGRATION}.down.sql"], check=True, timeout=30)
    assert db.query(f"SELECT to_regprocedure('{signature}') IS NULL") == "t"
    subprocess.run([*owner, "-1", "-f", f"{MIGRATION}.up.sql"], check=True, timeout=30)
    assert db.query(historical_read, "bind_loader") == before
    db.query("DELETE FROM public.registry_snapshots WHERE version = 1", "bind_migrator")
    db.query("SET bind.project_id = '1'; SELECT * FROM public.loader_registry_snapshot(1, 1, NULL)",
             "bind_loader", error="P0002")
    print("PASS migration rollback/reapply preserves bundles and removed pins fail explicitly", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sql-only", action="store_true",
                        help="run the standalone SQL gate without claiming Mesh test/law evidence")
    args = parser.parse_args()
    with TemporaryDirectory(prefix="bind-registry-snapshot-") as work, Postgres(work) as postgres:
        print(postgres.run("postgres", "--version").strip(), flush=True)
        setup(postgres)
        if args.sql_only:
            verify_sql_reads(postgres)
        else:
            env = {**os.environ, "BIND_TEST_LOADER_URL": postgres.url("bind_loader", "bind_test"),
                   "BIND_TEST_WRITER_URL": postgres.url("bind_worker", "bind_test")}
            compiler = os.environ.get("MESHC_BIN", "meshc")
            subprocess.run([compiler, "verify", ".", "--json"], cwd=HERE.parent,
                           check=True, timeout=90)
            # The database-required integration case is deliberately outside the
            # hermetic recursive regression discovery; execute it explicitly.
            subprocess.run([compiler, "test", HERE / "cache.test.mpl"], env=env,
                           check=True, timeout=90)
            subprocess.run([compiler, "test", HERE.parent / ".integration/registry_snapshot.test.mpl"],
                           env=env, check=True, timeout=90)
        verify_scope_and_fetch(postgres)
        verify_migration_pair(postgres)
