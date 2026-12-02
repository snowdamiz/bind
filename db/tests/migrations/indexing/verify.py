#!/usr/bin/env python3
"""Verify T3.4.1 on a disposable PostgreSQL instance."""

import json
import os
from pathlib import Path
import runpy
import shlex
import subprocess
import time
from tempfile import TemporaryDirectory
from urllib.parse import urlencode


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
MIGRATION = "20261126234527_callsite_index"
TABLES = ("project_repositories", "repo_file_indexes", "callsites", "repo_snapshots", "services", "releases")
SITE_ID = 18446744073709551615
SKELETON_HASH = 9223372036854775808
COMMIT = "a" * 40
NEXT_COMMIT = "b" * 40
PENDING_COMMIT = "c" * 40
BLOB = "d" * 40
CALL = {
    "site_id": str(SITE_ID), "line": 12, "end_line": 13, "column": 7, "symbol": "Checkout.pay",
    "logger": "pino.info", "sink_chain": ["Checkout.log"], "recognized_by": "wrapper", "level": 9,
    "kind": "object", "skeleton": [{"lit": "paid "}, {"hole": 0}],
    "holes": [{"n": 0, "expr": "order.id", "name_hint": "order_id", "type_hint": "string",
               "class_hint": "word", "origin": "interpolation", "privacy": "public"}],
    "payload_keys": [{"key": "orderId", "expr": "order.id", "type_hint": "string"}],
    "skeleton_hash": SKELETON_HASH, "completeness": "full", "flags": ["test_path"],
    "variant_of": "0",
}


class Postgres:
    """Private Unix-socket cluster with no runtime or external service dependencies."""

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

    def query(self, sql, role="bind_test_admin", database="bind_test", error=None):
        proc = subprocess.run([*self.psql(role, database), "-c", sql], capture_output=True,
                              text=True, timeout=20)
        if error:
            if proc.returncode == 0 or f"ERROR:  {error}:" not in proc.stderr:
                raise AssertionError(f"Expected SQLSTATE {error} for {sql}: {proc}")
        elif proc.returncode:
            raise AssertionError(f"{sql}\n{proc.stderr}")
        return proc.stdout.strip()

    def race(self, first, second, first_role="bind_loader", second_role="bind_loader",
             second_error=None):
        with subprocess.Popen(self.psql(first_role, "bind_test"), stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as owner:
            owner.stdin.write(f"BEGIN;\n{first};\n\\echo LOCKED\n")
            owner.stdin.flush()
            results = []
            for line in owner.stdout:
                if line == "LOCKED\n":
                    break
                results.append(line.strip())
            else:
                raise AssertionError(f"first session did not acquire lock: {first}")

            with subprocess.Popen([*self.psql(second_role, "bind_test"), "-c", second],
                                  env={**os.environ, "PGAPPNAME": "bind-test-blocked"},
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as waiter:
                try:
                    deadline = time.monotonic() + 5
                    while time.monotonic() < deadline:
                        if self.query("SELECT EXISTS (SELECT 1 FROM pg_stat_activity "
                                      "WHERE application_name = 'bind-test-blocked' "
                                      "AND cardinality(pg_blocking_pids(pid)) > 0)") == "t":
                            break
                        if waiter.poll() is not None:
                            raise AssertionError(f"second session finished without waiting: {second}")
                        time.sleep(0.01)
                    else:
                        raise AssertionError(f"second session did not wait for the first: {second}")

                    owner.stdin.write("COMMIT;\n\\q\n")
                    owner.stdin.flush()
                    if owner.wait(timeout=5):
                        raise AssertionError(f"first session failed to commit: {first}")
                    output, stderr = waiter.communicate(timeout=5)
                    if second_error:
                        if not waiter.returncode or f"ERROR:  {second_error}:" not in stderr:
                            raise AssertionError(f"Expected waiting request to fail with {second_error}: {stderr}")
                    elif waiter.returncode:
                        raise AssertionError(stderr)
                    return results, output.strip()
                finally:
                    if waiter.poll() is None:
                        waiter.kill()
                    if owner.poll() is None:
                        owner.kill()


def scoped(project, sql):
    return f"SET LOCAL bind.project_id TO '{project}'; {sql}"


def record_file(project, repo, path, calls, resolve_hash="01", version=1):
    return (f"SELECT record_repo_file_index({project}, {repo}, '{path}', '{BLOB}', "
            f"decode('{resolve_hash}', 'hex'), {version}, 'ts', $payload${json.dumps(calls)}$payload$::jsonb)")


def stored_schema(db):
    dump = db.run("pg_dump", "--schema-only", db.url("bind_migrator", "bind_test"))
    # Newer pg_dump versions generate a fresh psql restrict key for every dump.
    return [line for line in dump.splitlines() if not line.startswith(("\\restrict ", "\\unrestrict "))]


def verify_index(db):
    def worker(sql, project=1, error=None):
        return db.query(scoped(project, sql), "bind_worker", error=error)

    def api(sql, project=1, error=None):
        return db.query(scoped(project, sql), "bind_api", error=error)

    for project, repos in ((1, (101, 102, 103)), (2, (101, 201))):
        values = ", ".join(f"({project}, {repo})" for repo in repos)
        db.query(scoped(project, f"INSERT INTO project_repositories VALUES {values}"), "bind_migrator")

    payload = [CALL | {"project_id": 2, "repo_id": 201, "commit_sha": NEXT_COMMIT, "service": "injected"}]
    first = record_file(1, 101, "src/pay.ts", payload)
    left, file_id = db.race(scoped(1, first), scoped(1, first), "bind_worker", "bind_worker")
    assert left == [file_id]
    assert worker(f"""
        SELECT project_id, repo_id, site_id, skeleton_hash, variant_of, "column",
            sink_chain[1], holes->0->>'expr', payload_keys->0->>'key', skeleton->1->>'hole', flags[1]
        FROM callsites WHERE file_index_id = {file_id}
    """) == f"1|101|{SITE_ID}|{SKELETON_HASH}|0|7|Checkout.log|order.id|orderId|0|test_path"
    changed = worker(record_file(1, 101, "src/pay.ts", [CALL | {"line": 13}], "02"))
    newer = worker(record_file(1, 101, "src/pay.ts", [CALL], "03", version=2))
    empty = worker(record_file(1, 101, "src/empty.ts", []))
    other_repo = worker(record_file(1, 102, "src/foreign.ts", [CALL]))
    other_tenant = worker(record_file(2, 101, "private/tenant.ts", [CALL]), project=2)
    assert len({file_id, changed, newer, empty, other_repo, other_tenant}) == 6
    worker(record_file(1, 101, "src/pay.ts", [CALL], version=2), error="23514")

    def snapshot(sha, ids, *, repo=101, version=1, project=1, error=None):
        worker(f"INSERT INTO repo_snapshots VALUES ({project}, {repo}, '{sha}', {version}, {ids})",
               project=project, error=error)

    snapshot(COMMIT, f"ARRAY[{file_id},{empty}]")
    snapshot(NEXT_COMMIT, f"ARRAY[{file_id},{empty}]")
    snapshot(COMMIT, f"ARRAY[{newer}]", version=2)
    snapshot(COMMIT, f"ARRAY[{other_tenant}]", project=2)
    snapshot(COMMIT, "'{}'", repo=103)
    assert worker(f"""
        SELECT count(*), count(DISTINCT s.file_index_id), count(DISTINCT s.site_id)
        FROM repo_snapshots m JOIN callsites s ON (s.project_id, s.repo_id) = (m.project_id, m.repo_id)
        AND s.file_index_id = ANY(m.file_index_ids) WHERE m.repo_id = 101 AND m.extractor_version = 1
    """) == "2|1|1"
    assert worker(f"SELECT line FROM callsites WHERE file_index_id IN ({file_id}, {changed}) ORDER BY line") == "12\n13"
    for ids in (f"{file_id},{file_id}", f"{file_id},{changed}", other_repo, other_tenant, newer, "0", "NULL"):
        snapshot(PENDING_COMMIT, f"ARRAY[{ids}]::bigint[]", error="23514")
    snapshot(COMMIT, f"ARRAY[{changed}]", error="23505")
    snapshot(PENDING_COMMIT, "'{}'", repo=201, error="23503")
    worker("UPDATE repo_snapshots SET file_index_ids = '{}'", error="42501")
    worker("DELETE FROM repo_snapshots", error="42501")
    worker("UPDATE callsites SET line = 1", error="42501")
    worker(f"""
        INSERT INTO callsites SELECT project_id, repo_id, file_index_id, 1, line, end_line, "column",
            symbol, logger, sink_chain, recognized_by, level, kind, skeleton, holes, payload_keys,
            skeleton_hash, completeness, flags, variant_of FROM callsites WHERE file_index_id = {file_id}
    """, error="42501")
    db.query(scoped(1, f"DELETE FROM repo_file_indexes WHERE id = {file_id}"), "bind_migrator", error="23514")
    db.query(scoped(1, "UPDATE repo_snapshots SET file_index_ids = '{}'"), "bind_migrator", error="23514")
    for key, invalid in (("site_id", -1), ("site_id", "1.25"), ("site_id", str(SITE_ID + 1)),
                         ("skeleton_hash", str(SITE_ID + 1)), ("variant_of", -1), ("skeleton", {}), ("end_line", 11)):
        worker(record_file(1, 101, "src/invalid.ts", [CALL, CALL | {key: invalid}]), error="23514")
    worker(record_file(1, 101, "src/invalid.ts", [CALL, CALL]), error="23505")
    worker(record_file(1, 101, "../outside.ts", [CALL]), error="23514")
    assert worker("SELECT count(*) FROM repo_file_indexes WHERE path = 'src/invalid.ts'") == "0"
    print("PASS complete file publication, replay, UInt64, and immutable scoped commit manifests", flush=True)

    api("""
        INSERT INTO services VALUES
            (1, 'api', 101, '{src/**}', '{src/test/**}'),
            (1, 'api-v2', 102, '{packages/api/**}', '{}'),
            (1, 'API', 101, '{caps/**}', '{}');
    """)
    api("INSERT INTO services VALUES (2, 'api', 101, '{private/**}', '{}')", project=2)
    api("INSERT INTO services VALUES (1, 'invalid', 201, '{**}', '{}')", error="23503")
    api("INSERT INTO services VALUES (1, 'invalid', 101, '{../**}', '{}')", error="23514")
    api("INSERT INTO services VALUES (1, 'invalid', 101, '{}', '{}')", error="23514")
    api("INSERT INTO services VALUES (1, 'api', 102, '{**}', '{}')", error="23505")
    for project, service, repo, commit in ((1, "api", 101, COMMIT), (1, "api-v2", 102, NEXT_COMMIT),
                                          (1, "API", 101, PENDING_COMMIT), (2, "api", 101, NEXT_COMMIT)):
        worker(f"INSERT INTO releases VALUES ({project}, '{service}', 'v1', {repo}, '{commit}')", project=project)
    assert worker("SELECT repo_id, commit_sha FROM releases WHERE service_id = 'api' AND release = 'v1'") == f"101|{COMMIT}"
    assert worker("SELECT repo_id, commit_sha FROM releases WHERE service_id = 'api' AND release = 'v1'", project=2) == f"101|{NEXT_COMMIT}"
    assert worker("SELECT repo_id, commit_sha FROM releases WHERE service_id = 'api-v2' AND release = 'v1'") == f"102|{NEXT_COMMIT}"
    assert worker(f"""
        SELECT m.commit_sha IS NULL FROM releases r LEFT JOIN repo_snapshots m
            ON (m.project_id, m.repo_id, m.commit_sha, m.extractor_version) = (r.project_id, r.repo_id, r.commit_sha, 1)
        WHERE r.service_id = 'API' AND r.release = 'v1' AND r.commit_sha = '{PENDING_COMMIT}'
    """) == "t"
    worker(f"INSERT INTO releases VALUES (1, 'api', 'v2', 102, '{COMMIT}')", error="23503")
    worker(f"INSERT INTO releases VALUES (2, 'api', 'v2', 101, '{COMMIT}')", error="42501")
    worker("INSERT INTO releases VALUES (1, 'api', 'v2', NULL, NULL)", error="23514")
    worker(f"UPDATE releases SET commit_sha = '{NEXT_COMMIT}' WHERE service_id = 'api'", error="23514")
    worker("UPDATE services SET repo_id = 102 WHERE service_id = 'api'", error="23503")
    worker("DELETE FROM project_repositories WHERE repo_id = 101", error="23503")
    worker("""
        UPDATE releases SET repo_id = NULL, commit_sha = NULL WHERE repo_id = 101;
        UPDATE services SET repo_id = CASE service_id WHEN 'api' THEN 102 ELSE NULL END WHERE repo_id = 101;
        DELETE FROM project_repositories WHERE repo_id = 101;
    """)
    assert worker("SELECT repo_id IS NULL AND commit_sha IS NULL FROM releases WHERE service_id = 'api' AND release = 'v1'") == "t"
    assert worker("SELECT commit_sha FROM releases WHERE service_id = 'api-v2' AND release = 'v1'") == NEXT_COMMIT
    assert worker("SELECT commit_sha FROM releases WHERE service_id = 'api' AND release = 'v1'", project=2) == NEXT_COMMIT
    assert worker(f"""
        INSERT INTO releases VALUES (1, 'api', 'v1', 102, '{NEXT_COMMIT}')
        ON CONFLICT DO NOTHING RETURNING release
    """) == ""
    worker(f"UPDATE releases SET repo_id = 102, commit_sha = '{NEXT_COMMIT}' WHERE service_id = 'api'", error="23514")
    worker("DELETE FROM releases", error="42501")
    for table in ("repo_file_indexes", "callsites", "repo_snapshots"):
        assert worker(f"SELECT count(*) FROM {table} WHERE repo_id = 101") == "0"
        assert worker(f"SELECT count(*) FROM {table} WHERE repo_id = 101", project=2) == "1"
    print("PASS exact service/release scope, pending manifests, and stale transition before remap and unlink", flush=True)

    for table in TABLES:
        assert worker(f"SELECT count(*) FROM {table} WHERE project_id = 2") == "0"
        assert db.query(f"SELECT count(*) FROM {table}", "bind_worker") == "0"
        assert db.query(f"SELECT count(*) FROM {table}", "bind_migrator") == "0"
    assert api("SELECT count(*) FROM project_repositories WHERE project_id = 2 OR repo_id = 201") == "0"
    worker("INSERT INTO project_repositories VALUES (1, 400)", error="42501")
    api("INSERT INTO project_repositories VALUES (1, 400)", error="42501")
    worker(record_file(2, 101, "private/tenant.ts", [CALL]), error="42501")
    worker(record_file(1, 201, "src/pay.ts", [CALL]), error="23503")
    for role in ("bind_api", "bind_gateway", "bind_loader", "bind_load_dispatcher", "bind_worker_sandbox", "ops_agent"):
        db.query(scoped(1, "SELECT * FROM callsites"), role, error="42501")
        db.query(scoped(2, record_file(2, 101, "private/tenant.ts", [])), role, error="42501")
        assert db.query(f"SELECT has_function_privilege('{role}', 'check_repo_snapshot_files()', 'EXECUTE')") == "f"
    print("PASS forced project RLS and runtime role privilege boundaries", flush=True)

    db.race(scoped(1, "DELETE FROM project_repositories WHERE repo_id = 103"),
            scoped(1, f"INSERT INTO repo_snapshots VALUES (1, 103, '{NEXT_COMMIT}', 1, '{{}}')"),
            "bind_worker", "bind_worker", second_error="23503")
    db.query("DELETE FROM projects WHERE id = 2")
    for table in TABLES:
        assert db.query(f"SELECT count(*) FROM {table} WHERE project_id = 2") == "0"
    print("PASS concurrent unlink and snapshot publication, plus project deletion cascades", flush=True)


def verify(db):
    roles = ("bind_migrator", "bind_api", "bind_gateway", "bind_loader", "bind_load_dispatcher",
             "bind_worker", "bind_worker_sandbox", "ops_agent")
    for role in roles:
        db.query(f"CREATE ROLE {role} LOGIN NOBYPASSRLS", database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    os.environ["PATH"] = os.pathsep.join((str(db.bin), os.environ["PATH"]))
    migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
    # Isolate this migration's rollback; later dependent migrations have their
    # own gates. Reuse the canonical earlier pairs, not a duplicate schema.
    prior = [pair for pair in migrate["postgres_pairs"]() if pair[0].filename < f"{MIGRATION}.up.sql"]
    current = [pair for pair in migrate["postgres_pairs"]() if pair[0].filename == f"{MIGRATION}.up.sql"]
    assert len(current) == 1
    up, down = current[0]
    assert up.sha256 == "b70b1705ef0bc6f18c9e0a3ebb7723171afe4cef8131d7c89de71e3642340d0b"
    assert down.sha256 == "28f458026127072735e5eaaa0d5c75f4ec41884782a62765eb8a6d18654636bc"
    url = db.url("bind_migrator", "bind_test")
    migrate["migrate_postgres"](url, prior)
    db.query("""
        INSERT INTO organizations (slug, name) VALUES ('one', 'One'), ('two', 'Two');
        INSERT INTO projects (org_id, slug, name) SELECT id, slug, name FROM organizations ORDER BY slug;
        INSERT INTO registry_templates (project_id, id, source, match_pattern)
        VALUES (1, 'tpl_Existing', '{"kind":"mined"}', '{"kind":"text","segments":[{"lit":"paid"}]}');
    """)
    baseline = stored_schema(db)
    migrate["migrate_postgres"](url, prior + current)
    history_sql = "SELECT * FROM public.bind_schema_migrations ORDER BY filename"
    history = db.query(history_sql)
    assert f"{up.filename}|{up.sha256}|{down.sha256}|" in history
    migrate["migrate_postgres"](url, prior + current)
    assert db.query(history_sql) == history, "migration replay changed history"
    verify_index(db)

    down_path = ROOT / "db/migrations/postgres" / f"{MIGRATION}.down.sql"
    owner = db.psql("bind_migrator", "bind_test")
    subprocess.run([*owner, "-1", "-f", down_path, "-c",
                    f"DELETE FROM bind_schema_migrations WHERE filename = '{MIGRATION}.up.sql'"],
                   check=True, timeout=20)
    assert stored_schema(db) == baseline
    assert db.query("SELECT id FROM registry_templates WHERE project_id = 1") == "tpl_Existing"
    assert db.query("SELECT slug FROM projects WHERE id = 1") == "one"
    migrate["migrate_postgres"](url, prior + current)
    assert db.query(scoped(1, "SELECT count(*) FROM repo_snapshots"), "bind_worker") == "0"
    db.query(scoped(1, "INSERT INTO project_repositories VALUES (1, 101)"), "bind_migrator")
    assert db.query(scoped(1, record_file(1, 101, "src/pay.ts", [CALL])), "bind_worker") == "1"
    print("PASS checksum replay, down schema equivalence, prior registry data, and reapply", flush=True)


if __name__ == "__main__":
    # Do not inherit libpq connection settings or consult user credential files.
    # PG_BINDIR is only a local executable-path override.
    for key in tuple(os.environ):
        if key.startswith("PG") and key != "PG_BINDIR":
            del os.environ[key]
    with TemporaryDirectory(prefix="bind-callsite-index-") as work:
        empty_config = Path(work) / "empty-config"
        empty_config.touch(mode=0o600)
        os.environ["PGPASSFILE"] = str(empty_config)
        os.environ["PGSERVICEFILE"] = str(empty_config)
        with Postgres(work) as postgres:
            print(postgres.run("postgres", "--version").strip(), flush=True)
            verify(postgres)
