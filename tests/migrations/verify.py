#!/usr/bin/env python3
"""Run migration checks against disposable PostgreSQL and ClickHouse containers."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
from threading import Event, Thread
import time
from urllib.parse import urlencode
from urllib.request import Request, urlopen


ROOT = Path(__file__).resolve().parents[2]
HISTORY = "bind_schema_migrations"
LOCK = "bind_schema_migration_lock"
CREATE = "20261126090000_create_probe"
EXTEND = "20261126090000_extend_probe"
RETRY = "20261126090100_create_retry.sql"


def run(args, **kwargs):
    return subprocess.run(args, text=True, capture_output=True, **kwargs)


def ok(result):
    assert result.returncode == 0, result.stdout + result.stderr
    return result.stdout.strip()


def fails(result, message):
    assert result.returncode != 0 and message in result.stderr, result.stdout + result.stderr


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


@contextmanager
def database_container(image, port, **environment):
    env_args = [arg for key, value in environment.items() for arg in ("-e", f"{key}={value}")]
    container = ok(run(["docker", "run", "--detach", "--rm", "--publish", f"127.0.0.1::{port}", *env_args, image]))
    try:
        yield ok(run(["docker", "port", container, f"{port}/tcp"]))
    finally:
        ok(run(["docker", "rm", "--force", container]))


def wait_until(probe, timeout=30):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if probe():
            return
        time.sleep(0.05)
    raise AssertionError(f"Timed out waiting for {probe}")


@contextmanager
def interrupt_after_ddl(upstream, sql):
    applied = Event()
    disconnect = Event()

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            request = Request(upstream + self.path, data=body, headers={"Authorization": self.headers["Authorization"]})
            with urlopen(request, timeout=15) as response:
                result = response.read()
                if body == sql:
                    applied.set()
                    disconnect.wait(20)
                    self.close_connection = True
                    return
                self.send_response(response.status)
                self.send_header("X-ClickHouse-Query-Id", response.headers["X-ClickHouse-Query-Id"])
                self.end_headers()
                self.wfile.write(result)

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}", applied, disconnect
        finally:
            disconnect.set()
            server.shutdown()
            thread.join()


def add_fixture_branches(root):
    pg = root / "db/migrations/postgres"
    ch = root / "db/migrations/clickhouse"
    for directory in (pg, ch):
        directory.mkdir(parents=True)
        (directory / ".gitkeep").touch()

    def git(*args):
        return ok(run(["git", "-c", "user.name=Bind migrations fixture", "-c", "user.email=fixture@example.invalid",
                       "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args], cwd=root))

    git("init", "-b", "fixture-base")
    git("add", ".")
    git("commit", "-m", "Fixture base")
    git("switch", "-c", "fixture-create")
    (pg / f"{CREATE}.up.sql").write_text("""
        CREATE TABLE migration_probe (value integer PRIMARY KEY);
        CREATE FUNCTION migration_probe_value() RETURNS integer LANGUAGE SQL AS $$ SELECT 7; $$;
        SELECT pg_sleep(3);
    """)
    (pg / f"{CREATE}.down.sql").write_text("DROP FUNCTION migration_probe_value();\nDROP TABLE migration_probe;\n")
    (ch / f"{CREATE}.sql").write_text(
        "CREATE TABLE IF NOT EXISTS migration_probe (value Int32) ENGINE = MergeTree ORDER BY value;\n"
    )
    git("add", "db")
    git("commit", "-m", "Create probes")

    git("switch", "-c", "fixture-extend", "fixture-base")
    (pg / f"{EXTEND}.up.sql").write_text("INSERT INTO migration_probe VALUES (migration_probe_value());\n")
    (pg / f"{EXTEND}.down.sql").write_text("DELETE FROM migration_probe WHERE value = 7;\n")
    (ch / f"{EXTEND}.sql").write_text("ALTER TABLE migration_probe ADD COLUMN IF NOT EXISTS extended UInt8;\n")
    git("add", "db")
    git("commit", "-m", "Extend probes")
    git("merge", "--no-edit", "fixture-create")
    assert len(list(pg.glob("*.sql"))) == 4 and len(list(ch.glob("*.sql"))) == 2
    print("PASS two branches adding different SQL files merge without conflicts", flush=True)
    return pg, ch


def verify(root, pg_address, ch_address):
    env = {**os.environ, "DATABASE_URL": f"postgresql://bind:fixture@{pg_address}/bind?connect_timeout=2",
           "CLICKHOUSE_URL": f"http://{ch_address}", "CLICKHOUSE_DATABASE": "bind",
           "CLICKHOUSE_USER": "bind", "CLICKHOUSE_PASSWORD": "fixture"}
    pg_command = ["psql", "-X", "-w", "-qAt", "-v", "ON_ERROR_STOP=1", "-d", env["DATABASE_URL"]]

    def pg(sql):
        return ok(run(pg_command, input=sql))

    def ch(sql):
        params = urlencode({"database": "bind", "wait_end_of_query": 1})
        request = Request(f"{env['CLICKHOUSE_URL']}/?{params}", data=sql.encode(),
                          headers={"X-ClickHouse-User": "bind", "X-ClickHouse-Key": "fixture"})
        with urlopen(request, timeout=2) as response:
            return response.read().decode().strip()

    def clickhouse_ready():
        try:
            return ch("SELECT 1") == "1"
        except OSError:
            return False

    def migrate(**overrides):
        return run(["make", "--no-print-directory", "-s", "-C", str(root), "migrate"],
                   env={**env, **overrides}, timeout=30)

    wait_until(lambda: run(pg_command, input="SELECT 1;").stdout.strip() == "1")
    wait_until(clickhouse_ready)
    print(f"PostgreSQL {pg('SHOW server_version;')} | ClickHouse {ch('SELECT version()')}", flush=True)

    pg_files, ch_files = add_fixture_branches(root)
    orphan = pg_files / "20261126085959_orphan.down.sql"
    orphan.write_text("SELECT 1;\n")
    fails(migrate(), "requires a matching 20261126085959_orphan.up.sql")
    orphan.unlink()
    assert pg(f"SELECT to_regclass('public.{HISTORY}') IS NULL;") == "t"
    print("PASS an unmatched down file stops the command before PostgreSQL history is created", flush=True)

    ch("CREATE DATABASE bind_concurrent ENGINE = Atomic")
    with ThreadPoolExecutor(max_workers=2) as pool:
        primary = pool.submit(migrate)
        wait_until(lambda: pg("SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'PgSleep';") == "1")
        contender = pool.submit(migrate, CLICKHOUSE_DATABASE="bind_concurrent")
        wait_until(lambda: pg("SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'advisory';") == "1")
        ok(primary.result())
        assert "Applying PostgreSQL migration" not in contender.result().stderr
        ok(contender.result())

    pg_history_sql = f"SELECT * FROM public.{HISTORY} ORDER BY filename;"
    ch_history_sql = f"SELECT * FROM {HISTORY} ORDER BY filename, phase;"
    pg_history, ch_history = pg(pg_history_sql), ch(ch_history_sql)
    assert pg("SELECT value FROM migration_probe;") == "7"
    assert "extended\tUInt8" in ch("DESCRIBE TABLE migration_probe")
    for stem in (CREATE, EXTEND):
        up, down = pg_files / f"{stem}.up.sql", pg_files / f"{stem}.down.sql"
        assert f"{up.name}|{digest(up)}|{digest(down)}|" in pg_history
        ddl = ch_files / f"{stem}.sql"
        for phase in ("started", "applied"):
            assert f"{ddl.name}\t{digest(ddl)}\t{phase}\t" in ch_history
    assert len(pg_history.splitlines()) == 2 and len(ch_history.splitlines()) == 4
    assert "Applying" not in ok(migrate())
    assert (pg(pg_history_sql), ch(ch_history_sql)) == (pg_history, ch_history)
    assert ch(f"EXISTS TABLE {LOCK}") == "0"
    print("PASS PostgreSQL serialization, timestamp order, exact checksums and second-run no-op on both engines", flush=True)

    downs = "\n".join(path.read_text() for path in sorted(pg_files.glob("*.down.sql"), reverse=True))
    assert pg(f"BEGIN;\n{downs}\n"
              "SELECT to_regclass('migration_probe') IS NULL AND to_regprocedure('migration_probe_value()') IS NULL;\n"
              "ROLLBACK;") == "t"
    assert pg("SELECT value FROM migration_probe;") == "7"
    assert pg(pg_history_sql) == pg_history
    print("PASS PostgreSQL downs reverse the fixture schema inside a rolled-back verification transaction", flush=True)

    pg_pending = pg_files / "20261126090100_create_rollback.up.sql"
    pg_pending.write_text("CREATE TABLE rollback_probe (value integer);\n")
    (pg_files / "20261126090100_create_rollback.down.sql").write_text("DROP TABLE rollback_probe;\n")
    ch_pending = ch_files / RETRY
    ch_pending.write_text("CREATE TABLE IF NOT EXISTS retry_probe (value UInt8) ENGINE = MergeTree ORDER BY value;\n")
    for directory, filename, message in (
        (pg_files, f"{CREATE}.up.sql", "PostgreSQL checksum mismatch"),
        (pg_files, f"{CREATE}.down.sql", "PostgreSQL down checksum mismatch"),
    ):
        path = directory / filename
        original = path.read_bytes()
        path.write_bytes(original + b"\n-- Drift\n")
        fails(migrate(), message)
        path.write_bytes(original)
        assert pg("SELECT to_regclass('rollback_probe') IS NULL;") == "t"
    pg_pending.write_text(pg_pending.read_text() + "COMMIT;\n")
    fails(migrate(), "transaction")
    assert pg("SELECT to_regclass('rollback_probe') IS NULL;") == "t" and pg(pg_history_sql) == pg_history
    pg_pending.write_text("CREATE TABLE rollback_probe (value integer);\nSELECT 1 / 0;\n")
    fails(migrate(), "division by zero")
    assert pg("SELECT to_regclass('rollback_probe') IS NULL;") == "t" and pg(pg_history_sql) == pg_history
    pg_pending.write_text("CREATE TABLE rollback_probe (value integer);\n")
    print("PASS PostgreSQL rejects embedded COMMIT and rolls back DDL and history on SQL errors", flush=True)

    ddl = ch_files / f"{CREATE}.sql"
    original = ddl.read_bytes()
    ddl.write_bytes(original + b"\n-- Drift\n")
    fails(migrate(), "ClickHouse checksum mismatch")
    assert pg("SELECT to_regclass('rollback_probe') IS NOT NULL;") == "t"
    assert ch("EXISTS TABLE retry_probe") == "0"
    ddl.unlink()
    fails(migrate(), f"ClickHouse migration {ddl.name} is missing")
    ddl.write_bytes(original)
    assert ch(ch_history_sql) == ch_history and ch("EXISTS TABLE retry_probe") == "0"
    print("PASS checksum drift and missing SQL stop pending work on the affected engine", flush=True)

    with interrupt_after_ddl(env["CLICKHOUSE_URL"], ch_pending.read_bytes()) as (proxy, applied, disconnect):
        with ThreadPoolExecutor(max_workers=1) as pool:
            interrupted = pool.submit(migrate, CLICKHOUSE_URL=proxy)
            assert applied.wait(10), "ClickHouse never executed the interrupted DDL"
            table_uuid = ch("SELECT uuid FROM system.tables WHERE database = 'bind' AND name = 'retry_probe'")
            assert table_uuid
            fails(migrate(), "ClickHouse migration lock")
            disconnect.set()
            fails(interrupted.result(), "A ClickHouse lock may remain")
    fails(migrate(), "ClickHouse migration lock")
    assert ch(f"SELECT phase FROM {HISTORY} WHERE filename = '{RETRY}'") == "started"
    ch(f"DROP TABLE {LOCK} SYNC")
    original = ch_pending.read_bytes()
    ch_pending.write_bytes(original + b"-- Changed after the interrupted write\n")
    fails(migrate(), "ClickHouse checksum mismatch")
    ch_pending.write_bytes(original)
    ok(migrate())
    assert ch(f"SELECT phase FROM {HISTORY} WHERE filename = '{RETRY}' ORDER BY phase") == "started\napplied"
    assert ch("SELECT uuid FROM system.tables WHERE database = 'bind' AND name = 'retry_probe'") == table_uuid
    assert ch(f"EXISTS TABLE {LOCK}") == "0"
    print("PASS ClickHouse contention, interruption after actual DDL, retained lock, checksum fence and safe replay", flush=True)

    failed_ddl = "20261126090200_alter_prerequisite.sql"
    (ch_files / failed_ddl).write_text("ALTER TABLE prerequisite ADD COLUMN IF NOT EXISTS added UInt8;\n")
    fails(migrate(), "UNKNOWN_TABLE")
    assert ch(f"SELECT phase FROM {HISTORY} WHERE filename = '{failed_ddl}'") == "started"
    assert ch(f"EXISTS TABLE {LOCK}") == "0"
    ch("CREATE TABLE prerequisite (value UInt8) ENGINE = MergeTree ORDER BY value")
    ok(migrate())
    assert ch(f"SELECT phase FROM {HISTORY} WHERE filename = '{failed_ddl}' ORDER BY phase") == "started\napplied"
    assert "added\tUInt8" in ch("DESCRIBE TABLE prerequisite")
    print("PASS ClickHouse SQL errors release the lock and can retry the same file after the cause is fixed", flush=True)


def main():
    with ExitStack() as stack:
        root = Path(stack.enter_context(TemporaryDirectory(prefix="bind-migrate-")))
        (root / "scripts").mkdir()
        shutil.copy2(ROOT / "scripts/migrate", root / "scripts/migrate")
        shutil.copy2(ROOT / "Makefile", root / "Makefile")
        pg_address = stack.enter_context(database_container("postgres:18.7@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328", 5432, POSTGRES_DB="bind",
                                                            POSTGRES_USER="bind", POSTGRES_PASSWORD="fixture"))
        ch_address = stack.enter_context(database_container("clickhouse/clickhouse-server:26.3.72.6@sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7", 8123,
                                                            CLICKHOUSE_DB="bind", CLICKHOUSE_USER="bind",
                                                            CLICKHOUSE_PASSWORD="fixture"))
        verify(root, pg_address, ch_address)

    from verify_parse_origin import verify_parse_origin
    verify_parse_origin()


if __name__ == "__main__":
    main()
