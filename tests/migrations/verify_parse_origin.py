"""T1.1.3: qualify the canonical logs provenance migration on fresh local databases."""

from contextlib import contextmanager
from functools import partial
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import Request, urlopen
from uuid import uuid4


ROOT = Path(__file__).resolve().parents[2]
MIGRATION = "20261204075327_add_logs_parse_origin.sql"
HISTORY = "bind_schema_migrations"
TABLES = ("logs", "template_counts_1m", "events", "template_counts_1m_mv")


def command(args, env, *, timeout=120, input=None):
    result = subprocess.run(args, env=env, text=True, input=input, capture_output=True, timeout=timeout)
    assert result.returncode == 0, result.stdout + result.stderr
    return result.stdout.strip()


@contextmanager
def canonical_databases():
    # Use exactly the local Compose images, bootstrap roles, Keeper, and storage
    # configuration in a per-run project. Ignore real database/Compose overrides.
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("PG", "POSTGRES_", "CLICKHOUSE_", "BIND_", "COMPOSE_"))}
    env.update(POSTGRES_DB="bind", POSTGRES_USER="bind", POSTGRES_PASSWORD="fixture",
               BIND_MIGRATOR_PASSWORD="fixture-migrator", CLICKHOUSE_DB="bind",
               CLICKHOUSE_USER="bind", CLICKHOUSE_PASSWORD="fixture",
               BIND_POSTGRES_PORT="0", BIND_CLICKHOUSE_HTTP_PORT="0", BIND_CLICKHOUSE_NATIVE_PORT="0")
    command([str(ROOT / "infra/local/require-local-docker")], env)
    project = f"bind-migrate-origin-{uuid4().hex}"
    compose = ["docker", "compose", "--env-file", os.devnull, "-p", project,
               "-f", str(ROOT / "infra/local/compose.yml")]
    try:
        command(compose + ["up", "-d", "--wait", "--wait-timeout", "180", "postgres", "clickhouse"],
                env, timeout=240)
        pg_address = command(compose + ["port", "postgres", "5432"], env)
        ch_address = command(compose + ["port", "clickhouse", "8123"], env)
        assert pg_address.startswith("127.0.0.1:") and ch_address.startswith("127.0.0.1:")
        env.update(DATABASE_URL=f"postgresql://bind_migrator@{pg_address}/bind?sslmode=disable&connect_timeout=5",
                   PGPASSWORD="fixture-migrator", CLICKHOUSE_URL=f"http://{ch_address}",
                   CLICKHOUSE_DATABASE="bind")

        def pg(sql):
            return command(["psql", "-X", "-w", "-qAt", "-v", "ON_ERROR_STOP=1",
                            "-d", env["DATABASE_URL"]], env, input=sql)

        def ch(sql, *, user="bind"):
            params = urlencode({"database": "bind", "wait_end_of_query": 1, "async_insert": 0})
            request = Request(f"{env['CLICKHOUSE_URL']}/?{params}", data=sql.encode(),
                              headers={"X-ClickHouse-User": user, "X-ClickHouse-Key": "fixture"})
            try:
                with urlopen(request, timeout=30) as response:
                    return response.read().decode().rstrip("\n")
            except HTTPError as error:
                raise AssertionError(error.read().decode()) from error

        def migrate(root):
            result = subprocess.run(["make", "--no-print-directory", "-C", str(root), "migrate"],
                                    env=env, capture_output=True, text=True, timeout=120)
            print(result.stdout + result.stderr, end="", flush=True)
            assert result.returncode == 0, result.stdout + result.stderr
            assert ch("EXISTS TABLE bind_schema_migration_lock") == "0"
            return result.stdout + result.stderr

        print(f"Canonical {project}: PostgreSQL {pg('SHOW server_version;')} | "
              f"ClickHouse {ch('SELECT version()')}", flush=True)
        yield pg, ch, migrate
    finally:
        command(compose + ["down", "--volumes", "--remove-orphans"], env)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def history(pg, ch, root):
    pg_files = sorted((root / "db/migrations/postgres").glob("*.up.sql"))
    ch_files = sorted((root / "db/migrations/clickhouse").glob("*.sql"))
    expected_pg = "\n".join(f"{p.name}|{digest(p)}|{digest(p.with_name(p.name.replace('.up.sql', '.down.sql')))}"
                            for p in pg_files)
    expected_ch = "\n".join(f"{p.name}\t{digest(p)}\t{phase}"
                            for p in ch_files for phase in ("started", "applied"))
    assert pg(f'SELECT filename, sha256, down_sha256 FROM {HISTORY} ORDER BY filename COLLATE "C";') == expected_pg
    assert ch(f"SELECT filename, sha256, phase FROM {HISTORY} ORDER BY filename, phase FORMAT TSVRaw") == expected_ch
    print(f"PASS canonical history: {len(pg_files)} PostgreSQL pairs, {len(ch_files)} ClickHouse files "
          f"({len(ch_files) * 2} phase rows)", flush=True)
    return (pg(f'SELECT * FROM {HISTORY} ORDER BY filename COLLATE "C";'),
            ch(f"SELECT * FROM {HISTORY} ORDER BY filename, phase FORMAT TSVRaw"))


def schema(ch, *, migrated):
    for table in TABLES:
        assert ch(f"EXISTS TABLE {table}") == "1", table
    columns = ch("SELECT name FROM system.columns WHERE database = currentDatabase() "
                 "AND table = 'logs' ORDER BY position").splitlines()
    if migrated:
        assert columns[columns.index("src") + 1:columns.index("src") + 3] == ["parse_origin", "attrs"]
        assert ch("SELECT type, default_kind, default_expression FROM system.columns "
                  "WHERE database = currentDatabase() AND table = 'logs' AND name = 'parse_origin'") == "UInt8\tDEFAULT\t0"
    else:
        assert "parse_origin" not in columns
    return tuple(ch(f"SHOW CREATE TABLE {table}") for table in TABLES)


def rows_for(start, cases):
    """Cases are (src, verified origin or None, actual event edge flag or None)."""
    return [(seq, src, f"fixture body {seq}" if src != 2 else "",
             json.dumps([f"arg {seq}"]) if src == 1 else "", origin, event_edge)
            for seq, (src, origin, event_edge) in enumerate(cases, start)]


def insert_rows(ch, rows):
    ts = ch("SELECT formatDateTime(now(), '%Y-%m-%d %H:%i:%S', 'UTC')")
    for seq, src, body, args, origin, edge in rows:
        common = dict(project_id=1, rec_seq=seq, ts=ts, ingest_ts=ts, retention_days=7,
                      event_id=7 if edge is not None or src == 1 else 0, template_id=11)
        log = dict(common, src=src, body=body, args=args)
        if origin is not None:
            log["parse_origin"] = origin
        ch(f"INSERT INTO logs ({', '.join(log)}) FORMAT JSONEachRow\n" + json.dumps(log))
        if edge is not None:
            event = dict(common, event_id=7, edge=edge)
            ch(f"INSERT INTO events ({', '.join(event)}) FORMAT JSONEachRow\n" + json.dumps(event))


def verify_rows(ch, rows, *, migrated):
    columns = "rec_seq, src, body, args" + (", parse_origin" if migrated else "")
    expected = [tuple(row[:4]) + ((row[4] or 0,) if migrated else ()) for row in rows]
    assert ch(f"SELECT {columns} FROM logs ORDER BY rec_seq FORMAT TSVRaw") == "\n".join(
        "\t".join(map(str, row)) for row in expected)
    expected_events = [(row[0], row[5]) for row in rows if row[5] is not None]
    assert ch("SELECT rec_seq, edge FROM events ORDER BY rec_seq FORMAT TSVRaw") == "\n".join(
        "\t".join(map(str, row)) for row in expected_events)
    raw_bytes = sum(len(row[2].encode()) + len(row[3].encode()) for row in rows)
    assert ch("SELECT sum(record_count), sum(raw_bytes) FROM template_counts_1m") == f"{len(rows)}\t{raw_bytes}"
    print(f"PASS {len(rows)} exact logs, {len(expected_events)} actual events, "
          f"rollup {len(rows)} records/{raw_bytes} bytes; "
          f"provenance {'checked' if migrated else 'not yet present'}", flush=True)


def data(ch):
    return (ch("SELECT * FROM logs ORDER BY rec_seq FORMAT TSVRaw"),
            ch("SELECT * FROM events ORDER BY rec_seq FORMAT TSVRaw"),
            ch("SELECT project_id, env, service, template_id, event_id, severity, minute, "
               "sum(record_count), sum(raw_bytes) FROM template_counts_1m GROUP BY "
               "project_id, env, service, template_id, event_id, severity, minute ORDER BY ALL FORMAT TSVRaw"))


def replay(pg, ch, fixture, migrate):
    before = (history(pg, ch, ROOT), schema(ch, migrated=True), data(fixture))
    assert "Applying " not in migrate(ROOT)
    # Also exercise the exact statement again, not only the runner's history skip.
    ch((ROOT / "db/migrations/clickhouse" / MIGRATION).read_text())
    assert "Applying " not in migrate(ROOT)
    assert (history(pg, ch, ROOT), schema(ch, migrated=True), data(fixture)) == before
    print("PASS make migrate replay and direct DDL replay: unchanged schema, data and history", flush=True)


def fixture_user(ch):
    # The Compose bootstrap user is configured in XML. Use a separate SQL
    # fixture principal with the existing permissive database role for row I/O.
    ch("CREATE USER bind_origin_fixture IDENTIFIED WITH sha256_password BY 'fixture' "
       "DEFAULT ROLE bind_admin_role")
    return partial(ch, user="bind_origin_fixture")


def verify_parse_origin():
    historical = rows_for(1, [(0, None, 0), (1, None, None), (2, None, 1)])
    omitted = rows_for(4, [(0, None, None), (1, None, 0), (2, None, None)])
    known = rows_for(7, [(src, origin, edge)
                         for origin, sources in ((1, (0, 1)), (2, (0, 1, 2)))
                         for src in sources for edge in (None, origin - 1)])

    with canonical_databases() as (pg, ch, migrate):
        print("Clean canonical make migrate", flush=True)
        migrate(ROOT)
        schema(ch, migrated=True)
        fixture = fixture_user(ch)
        insert_rows(fixture, omitted + known)
        verify_rows(fixture, omitted + known, migrated=True)
        replay(pg, ch, fixture, migrate)

    # The historical schema is the actual immutable migration prefix, not an
    # imitation table. The same real runner and Makefile apply both versions.
    with TemporaryDirectory(prefix="bind-origin-base-") as tmp:
        base = Path(tmp)
        (base / "scripts").mkdir()
        shutil.copy2(ROOT / "scripts/migrate", base / "scripts/migrate")
        shutil.copy2(ROOT / "Makefile", base / "Makefile")
        shutil.copytree(ROOT / "db/migrations", base / "db/migrations")
        for path in (base / "db/migrations/clickhouse").glob("*.sql"):
            if path.name >= MIGRATION:
                path.unlink()
        with canonical_databases() as (pg, ch, migrate):
            print("Historical canonical make migrate", flush=True)
            migrate(base)
            old_pg, old_ch = history(pg, ch, base)
            old_schema = schema(ch, migrated=False)
            fixture = fixture_user(ch)
            insert_rows(fixture, historical)
            verify_rows(fixture, historical, migrated=False)
            original_logs, original_events, original_rollup = data(fixture)
            print("Upgrade canonical make migrate", flush=True)
            migrate(ROOT)
            new_pg, new_ch = history(pg, ch, ROOT)
            assert new_pg == old_pg
            assert new_ch.splitlines()[:len(old_ch.splitlines())] == old_ch.splitlines()
            new_schema = schema(ch, migrated=True)
            assert new_schema[1:] == old_schema[1:]
            assert fixture("SELECT * EXCEPT(parse_origin) FROM logs ORDER BY rec_seq FORMAT TSVRaw") == original_logs
            assert data(fixture)[1:] == (original_events, original_rollup)
            verify_rows(fixture, historical, migrated=True)
            insert_rows(fixture, omitted + known)
            verify_rows(fixture, historical + omitted + known, migrated=True)
            replay(pg, ch, fixture, migrate)


if __name__ == "__main__":
    verify_parse_origin()
