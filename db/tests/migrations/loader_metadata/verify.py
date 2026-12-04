#!/usr/bin/env python3
"""Exercise owner-only local loader metadata transactions on disposable PostgreSQL."""

import argparse
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
FIXTURE = runpy.run_path(str(HERE.parent / "indexing/verify.py"))
Postgres = FIXTURE["Postgres"]
stored_schema = FIXTURE["stored_schema"]
MIGRATION = "20261204213828_loader_metadata"
OWNER = "bind_migrator"
ROLES = ("bind_api", "bind_gateway", "bind_loader", "bind_load_dispatcher",
         "bind_worker", "bind_worker_sandbox", "ops_agent")
TABLES = ("loader_shards", "loader_streams", "loader_segments")
FUNCTIONS = (
    "loader_lock_lease(integer,bigint)",
    "loader_refresh_local_watermark(integer)",
    "loader_register_stream(integer,text,text)",
    "loader_acquire_lease(integer,text,integer)",
    "loader_renew_lease(integer,bigint,text,integer)",
    "loader_claim_segment(integer,bigint,text,text,bigint)",
    "loader_mark_segment_loaded(integer,bigint,bigint,bigint,boolean)",
    "loader_retire_stream(integer,bigint,text,text,bigint,text,text)",
)
TTL_MS = 120000
HOUR_NS = 3600 * 1_000_000_000
ORG_ID = "00000000-0000-0000-0000-000000000011"


def owner(db, sql, error=None):
    return db.query(sql, OWNER, error=error)


def call(db, expression, error=None):
    return owner(db, f"SELECT public.loader_{expression}", error)


def register(db, shard, gateway="gw-a", boot="boot-01"):
    return int(call(db, f"register_stream({shard}, '{gateway}', '{boot}')"))


def clock_ns(db):
    return int(owner(db, "SELECT (extract(epoch FROM clock_timestamp()) * 1000000000)::bigint"))


def watermark(db, shard):
    return int(owner(db, f"SELECT watermark_ns FROM public.loader_shards WHERE shard_id = {shard}"))


def open_streams(db, shard):
    return owner(db, f"""
        SELECT gateway_id, boot_id, claimed_through, loaded_through, flush_floor_ns,
               closed_segment_no
        FROM public.loader_streams
        WHERE shard_id = {shard} AND retirement_kind IS NULL ORDER BY gateway_id, boot_id
    """).splitlines()


def verify_private_objects(db):
    # Inspect actual owner, invoker status, and provisioned roles' effective ACLs.
    # No service calls or privileged service-role mutation attempts are made.
    for role in ROLES:
        for table in TABLES:
            assert db.query(f"""
                SELECT c.relowner = '{OWNER}'::regrole
                    AND NOT has_table_privilege('{role}', c.oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
                    AND NOT has_any_column_privilege('{role}', c.oid, 'SELECT, INSERT, UPDATE, REFERENCES')
                    AND NOT EXISTS (SELECT FROM aclexplode(coalesce(c.relacl, acldefault('r', c.relowner)))
                                    WHERE grantee = 0)
                FROM pg_class c WHERE c.oid = 'public.{table}'::regclass
            """) == "t", (role, table)
        assert db.query(f"""
            SELECT s.relowner = '{OWNER}'::regrole
                AND NOT has_sequence_privilege('{role}', s.oid, 'USAGE, SELECT, UPDATE')
                AND NOT EXISTS (SELECT FROM aclexplode(coalesce(s.relacl, acldefault('s', s.relowner)))
                                WHERE grantee = 0)
            FROM pg_class s WHERE s.oid = 'public.loader_segment_ordinal'::regclass
        """) == "t", role
        for signature in FUNCTIONS:
            assert db.query(f"""
                SELECT p.proowner = '{OWNER}'::regrole AND NOT p.prosecdef
                    AND NOT has_function_privilege('{role}', p.oid, 'EXECUTE')
                    AND NOT EXISTS (SELECT FROM aclexplode(coalesce(p.proacl, acldefault('f', p.proowner)))
                                    WHERE grantee = 0)
                FROM pg_proc p WHERE p.oid = 'public.{signature}'::regprocedure
            """) == "t", (role, signature)
    assert owner(db, """
        SELECT seqmin, seqmax, seqincrement, seqcache, seqcycle FROM pg_sequence
        WHERE seqrelid = 'public.loader_segment_ordinal'::regclass
    """) == "1|1099511627775|1|1|f"
    print("PASS owner-only objects, no runtime grants, one noncycling 40-bit sequence", flush=True)


def verify_transactions(db):
    before = clock_ns(db)
    a_floor = register(db, 11)
    after = clock_ns(db)
    assert before <= a_floor <= after
    assert watermark(db, 11) == a_floor
    b_floor = register(db, 11, "gw-b")
    assert b_floor >= a_floor
    assert register(db, 11) == a_floor
    assert open_streams(db, 11) == [
        f"gw-a|boot-01|0|0|{a_floor}|", f"gw-b|boot-01|0|0|{b_floor}|",
    ]
    other_floor = register(db, 12)
    assert owner(db, "SELECT count(*) FROM public.loader_streams") == "3"
    print(f"PASS registration and exact identity retry; shard 11 floors {a_floor}, {b_floor}; shard 12 floor {other_floor}",
          flush=True)

    for shard, holder in ((11, "holder-11"), (12, "holder-12")):
        assert call(db, f"acquire_lease({shard}, '{holder}', {TTL_MS})") == "1"
        assert call(db, f"acquire_lease({shard}, '{holder}', {TTL_MS})") == "1"
    assert call(db, f"acquire_lease(11, 'waiting-11', {TTL_MS})") == ""
    initial_lease = owner(db, "SELECT lease_until FROM public.loader_shards WHERE shard_id = 11")
    call(db, f"renew_lease(11, 1, 'holder-11', {TTL_MS})")
    assert owner(db, f"SELECT lease_until >= '{initial_lease}'::timestamptz FROM public.loader_shards WHERE shard_id = 11") == "t"

    # The second normal claim of the same stream slot must wait on the shard
    # row and return the very same committed ordinal.
    first, retry = db.race(
        "SELECT public.loader_claim_segment(11, 1, 'gw-a', 'boot-01', 1)",
        "SELECT public.loader_claim_segment(11, 1, 'gw-a', 'boot-01', 1)",
        OWNER, OWNER,
    )
    assert first == [retry] == ["1"]
    assert call(db, "claim_segment(12, 1, 'gw-a', 'boot-01', 1)") == "2"
    call(db, "claim_segment(11, 1, 'gw-a', 'boot-01', 3)", "55000")
    assert call(db, "claim_segment(11, 1, 'gw-a', 'boot-01', 2)") == "3"
    assert call(db, "claim_segment(11, 1, 'gw-b', 'boot-01', 1)") == "4"
    assert call(db, "claim_segment(11, 1, 'gw-a', 'boot-01', 2)") == "3"
    assert owner(db, """
        SELECT shard_id, gateway_id, boot_id, segment_no, ordinal
        FROM public.loader_segments ORDER BY ordinal
    """).splitlines() == [
        "11|gw-a|boot-01|1|1", "12|gw-a|boot-01|1|2",
        "11|gw-a|boot-01|2|3", "11|gw-b|boot-01|1|4",
    ]
    print("PASS concurrent claim/replay, consecutive stream positions and global ordinals 1,2,3,4", flush=True)

    # Loaded trailers below the current floor or ahead of the loaded prefix
    # are invalid ordinary transitions. A trailer at the floor is permitted.
    future = max(a_floor, b_floor, clock_ns(db)) + HOUR_NS
    call(db, f"mark_segment_loaded(11, 1, 3, {future}, false)", "55000")
    call(db, f"mark_segment_loaded(11, 1, 1, {a_floor - 1}, false)", "22023")
    assert watermark(db, 11) == a_floor
    call(db, f"mark_segment_loaded(11, 1, 1, {future}, false)")
    assert watermark(db, 11) == b_floor
    assert owner(db, "SELECT flush_ns IS NULL FROM public.loader_segments WHERE ordinal = 4") == "t"
    call(db, f"mark_segment_loaded(11, 1, 4, {b_floor}, false)")
    call(db, f"mark_segment_loaded(11, 1, 4, {b_floor}, false)")
    call(db, f"mark_segment_loaded(11, 1, 3, {future}, true)")
    assert watermark(db, 11) == b_floor
    assert open_streams(db, 11) == [
        f"gw-a|boot-01|2|2|{future}|2", f"gw-b|boot-01|1|1|{b_floor}|",
    ]
    print("PASS loaded prefixes, equal flush timestamps, closed but unretired stream, exclusive local bound", flush=True)

    # The reference is synthetic local input, not evidence of a provider fence.
    retire_b = "SELECT public.loader_retire_stream(11, 1, 'gw-b', 'boot-01', 1, 'terminal', 'fixture-only:b-1')"
    assert owner(db, f"BEGIN; {retire_b}; SELECT watermark_ns FROM public.loader_shards WHERE shard_id = 11; ROLLBACK") == str(future)
    assert watermark(db, 11) == b_floor
    assert len(open_streams(db, 11)) == 2
    owner(db, retire_b)
    owner(db, retire_b)
    assert watermark(db, 11) == future
    assert owner(db, """
        SELECT retirement_kind, terminal_evidence, loaded_through FROM public.loader_streams
        WHERE shard_id = 11 AND gateway_id = 'gw-b'
    """) == "terminal|fixture-only:b-1|1"
    call(db, "retire_stream(11, 1, 'gw-a', 'boot-01', 2, 'clean', NULL)")
    assert watermark(db, 11) == future
    assert open_streams(db, 11) == []
    assert call(db, "claim_segment(11, 1, 'gw-a', 'boot-01', 2)") == "3"
    assert register(db, 11, boot="boot-02") == future
    assert open_streams(db, 11) == [f"gw-a|boot-02|0|0|{future}|"]
    call(db, "retire_stream(11, 1, 'gw-a', 'boot-02', 0, 'terminal', 'fixture-only:empty')")
    assert watermark(db, 11) == future
    assert open_streams(db, 11) == []
    assert owner(db, """
        SELECT gateway_id, boot_id, retirement_kind, loaded_through, terminal_evidence
        FROM public.loader_streams WHERE shard_id = 11 ORDER BY gateway_id, boot_id
    """).splitlines() == [
        "gw-a|boot-01|clean|2|", "gw-a|boot-02|terminal|0|fixture-only:empty",
        "gw-b|boot-01|terminal|1|fixture-only:b-1",
    ]
    print("PASS local retirement commit/rollback, clean/terminal/empty states, retained last bound", flush=True)

    # A registration on the same shard waits behind a loaded-trailer update
    # whose resulting bound is ahead of the database clock.
    other_future = max(other_floor, clock_ns(db)) + HOUR_NS
    owner(db, f"BEGIN; SELECT public.loader_mark_segment_loaded(12, 1, 2, {other_future}, false); ROLLBACK")
    assert watermark(db, 12) == other_floor
    assert owner(db, "SELECT flush_ns IS NULL FROM public.loader_segments WHERE ordinal = 2") == "t"
    _, new_floor = db.race(
        f"SELECT public.loader_mark_segment_loaded(12, 1, 2, {other_future}, false)",
        "SELECT public.loader_register_stream(12, 'gw-a', 'boot-02')", OWNER, OWNER,
    )
    assert int(new_floor) == other_future
    assert other_future > clock_ns(db)
    assert watermark(db, 12) == other_future
    assert register(db, 12) == other_floor  # Same registration, not a new append authority.
    assert open_streams(db, 12) == [
        f"gw-a|boot-01|1|1|{other_future}|", f"gw-a|boot-02|0|0|{other_future}|",
    ]
    assert owner(db, "BEGIN; SELECT public.loader_claim_segment(12, 1, 'gw-a', 'boot-01', 2); ROLLBACK") == "5"
    assert owner(db, "SELECT count(*) FROM public.loader_segments WHERE ordinal = 5") == "0"
    assert open_streams(db, 12)[0] == f"gw-a|boot-01|1|1|{other_future}|"
    assert call(db, "claim_segment(12, 1, 'gw-a', 'boot-01', 2)") == "6"
    print("PASS registration serialized behind local bound; transaction abort restores cursor (sequence gap 5)", flush=True)

    # Local lease expiry and epoch change, not a database failover test.
    epoch_floor = register(db, 13)
    assert call(db, "acquire_lease(13, 'holder-13', 50)") == "1"
    owner(db, "SELECT pg_sleep(0.1)")
    assert owner(db, "SELECT lease_until <= clock_timestamp() FROM public.loader_shards WHERE shard_id = 13") == "t"
    assert call(db, f"acquire_lease(13, 'next-13', {TTL_MS})") == "2"
    call(db, "claim_segment(13, 1, 'gw-a', 'boot-01', 1)", "55000")
    assert call(db, "claim_segment(13, 2, 'gw-a', 'boot-01', 1)") == "7"
    assert call(db, "claim_segment(13, 2, 'gw-a', 'boot-01', 1)") == "7"
    call(db, f"mark_segment_loaded(13, 1, 7, {epoch_floor}, false)", "55000")
    assert owner(db, "SELECT flush_ns IS NULL FROM public.loader_segments WHERE ordinal = 7") == "t"
    call(db, f"mark_segment_loaded(13, 2, 7, {epoch_floor}, false)")
    assert watermark(db, 13) == epoch_floor
    assert owner(db, "SELECT shard_id, lease_epoch FROM public.loader_shards ORDER BY shard_id").splitlines() == [
        "11|1", "12|1", "13|2",
    ]
    print("PASS ordinary local expiry and lease-epoch transition; stale transaction cannot record progress", flush=True)


def migration_history(db):
    return owner(db, "SELECT * FROM public.bind_schema_migrations ORDER BY filename")


def run_down(db, paths, last_sql):
    command = db.psql(OWNER, "bind_test") + ["-1"]
    for path in paths:
        command += ["-f", path]
    subprocess.run([*command, "-c", last_sql], check=True, timeout=30)


def verify(db):
    version = db.query("SELECT version()", database="postgres")
    assert version.startswith(("PostgreSQL 17.11 ", "PostgreSQL 18.7 ")), version
    print(version, flush=True)
    observed = db.query("""
        SELECT current_setting('listen_addresses') = '', inet_server_addr() IS NULL,
               datcollate, datctype FROM pg_database WHERE datname = current_database()
    """, database="postgres")
    assert observed == "t|t|C|C", observed
    print("PASS actual Unix-socket connection, TCP listening disabled, C/C cluster locale", flush=True)
    role_template = ROOT / "infra/config/roles/postgres/templates/init-roles.sql.j2"
    subprocess.run(db.psql("bind_test_admin", "postgres"),
                   input=role_template.read_text().replace("{{ postgres_database_name }}", "bind_test"),
                   check=True, text=True, timeout=20)
    os.environ["PATH"] = f"{db.bin}{os.pathsep}{os.environ['PATH']}"
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = runner["postgres_pairs"]()
    current = f"{MIGRATION}.up.sql"
    assert pairs[-1][0].filename == current
    up, down = pairs[-1]
    prior = pairs[:-1]
    url = db.url(OWNER, "bind_test")
    empty_schema = stored_schema(db)
    runner["migrate_postgres"](url, prior)
    db.query(f"""
        INSERT INTO public.organizations (id, slug, name)
        VALUES ('{ORG_ID}', 'fixture-org', 'Fixture Org');
        INSERT INTO public.projects (id, org_id, slug, name) OVERRIDING SYSTEM VALUE
        VALUES (11, '{ORG_ID}', 'fixture-project', 'Fixture Project');
    """)
    prior_schema, prior_history = stored_schema(db), migration_history(db)
    runner["migrate_postgres"](url, pairs)
    history = migration_history(db)
    assert len(history.splitlines()) == len(pairs)
    assert f"{current}|{up.sha256}|{down.sha256}|" in history
    assert "\n".join(history.splitlines()[:-1]) == prior_history
    full_schema = stored_schema(db)
    print(f"PASS canonical upgrade {len(prior)} -> {len(pairs)} pairs; recorded hashes {up.sha256} {down.sha256}", flush=True)

    verify_private_objects(db)
    verify_transactions(db)
    state = owner(db, """
        SELECT shard_id, watermark_ns, lease_epoch FROM public.loader_shards ORDER BY shard_id
    """)
    runner["migrate_postgres"](url, pairs)
    assert migration_history(db) == history
    assert owner(db, "SELECT shard_id, watermark_ns, lease_epoch FROM public.loader_shards ORDER BY shard_id") == state
    assert owner(db, "SELECT count(*) FROM public.loader_segments") == "6"
    assert stored_schema(db) == full_schema
    print("PASS canonical no-op replay preserves history, schema and local data", flush=True)

    paths = ROOT / "db/migrations/postgres"
    run_down(db, [paths / down.filename],
             f"DELETE FROM public.bind_schema_migrations WHERE filename = '{current}'")
    assert stored_schema(db) == prior_schema
    assert migration_history(db) == prior_history
    assert db.query("SELECT id, slug FROM public.projects") == "11|fixture-project"
    runner["migrate_postgres"](url, pairs)
    assert stored_schema(db) == full_schema
    assert owner(db, "SELECT count(*) FROM public.loader_streams") == "0"
    assert len(migration_history(db).splitlines()) == len(pairs)
    print("PASS candidate down restores prior schema/history/seed project; reapply starts empty", flush=True)

    # Reverse every current pair in canonical reverse order on this disposable
    # cluster, then remove only the fixture runner history and reapply all.
    run_down(db, [paths / pair[1].filename for pair in reversed(pairs)],
             "DROP TABLE public.bind_schema_migrations")
    assert stored_schema(db) == empty_schema
    runner["migrate_postgres"](url, pairs)
    assert stored_schema(db) == full_schema
    fresh_history = migration_history(db)
    assert len(fresh_history.splitlines()) == len(pairs)
    assert [line.split("|")[:3] for line in fresh_history.splitlines()] == [
        line.split("|")[:3] for line in history.splitlines()
    ]
    fresh_floor = register(db, 11)
    assert watermark(db, 11) == fresh_floor
    assert call(db, f"acquire_lease(11, 'holder-11', {TTL_MS})") == "1"
    assert call(db, "claim_segment(11, 1, 'gw-a', 'boot-01', 1)") == "1"
    runner["migrate_postgres"](url, pairs)
    assert migration_history(db) == fresh_history
    assert call(db, "claim_segment(11, 1, 'gw-a', 'boot-01', 1)") == "1"
    verify_private_objects(db)
    print(f"PASS all {len(pairs)} canonical downs -> empty schema -> full reapply and ordinary claim/replay", flush=True)
    print("PASS local atomic metadata foundation ONLY (no external authority or failover qualification)", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--diagnostics-dir", type=Path)
    args = parser.parse_args()
    if args.diagnostics_dir is not None:
        args.diagnostics_dir.mkdir(parents=True, exist_ok=True)
    assert __debug__, "fixture assertions must be enabled"
    os.environ["LC_ALL"] = "C"
    # Ignore libpq connection settings and user credential files. PG_BINDIR
    # names the local binaries, not a connection.
    for key in tuple(os.environ):
        if key.startswith("PG") and key != "PG_BINDIR":
            del os.environ[key]
    with TemporaryDirectory(prefix="bind-lmeta-") as work:
        empty_config = Path(work) / "empty-config"
        empty_config.touch(mode=0o600)
        os.environ["PGPASSFILE"] = str(empty_config)
        os.environ["PGSERVICEFILE"] = str(empty_config)
        try:
            with Postgres(work) as db:
                verify(db)
        finally:
            log = Path(work) / "postgres.log"
            if args.diagnostics_dir is not None and log.exists():
                shutil.copyfile(log, args.diagnostics_dir / "postgres.log")


if __name__ == "__main__":
    main()
