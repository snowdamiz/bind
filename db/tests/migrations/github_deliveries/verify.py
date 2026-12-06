#!/usr/bin/env python3
"""One finite, ordinary PostgreSQL receipt-storage fixture."""
import argparse
import datetime
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
from urllib.parse import urlencode

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
MIG = "20261205075547_github_deliveries"
STAMP = MIG.split("_", 1)[0]
RECEIPT = None
BIN = None
OWNER = "bind_migrator"
ADMIN = "bind_fixture_admin"
UPGRADE = "receipt_upgrade"
CLEAN = "receipt_clean"
LIMIT = 1024**3
FLOOR = 12 * LIMIT
WORK = None
PEAK = 0
MIN_FREE = None


def check(label, actual, expected):
    print(f"{label}: {'PASS' if actual == expected else 'FAIL'}", flush=True)
    if actual != expected:
        raise AssertionError((label, actual, expected))


def run(argv, *, input=None, cwd=ROOT, accepted=0, timeout=60):
    result = subprocess.run([str(x) for x in argv], text=True, input=input,
                            capture_output=True, cwd=cwd, timeout=timeout)
    if result.returncode != accepted:
        print(f"Command failed ({result.returncode}): {argv}\n{result.stdout}\n{result.stderr}", flush=True)
        raise RuntimeError("command failed")
    return result.stdout.strip()


def bounds(label, *, scratch_removed=False):
    global PEAK, MIN_FREE
    directories = (RECEIPT,) if scratch_removed else (WORK, RECEIPT)
    size = sum(p.stat().st_size for directory in directories if directory
               for p in directory.rglob("*") if p.is_file() and not p.is_symlink())
    disk_path = WORK.parent if scratch_removed else (WORK or RECEIPT)
    free = min(shutil.disk_usage(p).free for p in (disk_path, RECEIPT, ROOT))
    PEAK = max(PEAK, size)
    MIN_FREE = free if MIN_FREE is None else min(MIN_FREE, free)
    print(f"bounds {label}: scratch+receipt={size} bytes; free={free} bytes", flush=True)
    if scratch_removed:
        print(f"final bounds: retained receipt={size} bytes; owned scratch absent={not WORK.exists()}; "
              f"scratch filesystem parent={disk_path}; cap={LIMIT} bytes; floor={FLOOR} bytes", flush=True)
    if size > LIMIT or free < FLOOR:
        raise RuntimeError("scratch cap or free-space floor violated")


def command(name, *args, **kwargs):
    return run([BIN / name, *args], **kwargs)


def url(db, role=OWNER):
    return f"postgresql://{role}@/{db}?" + urlencode({"host": str(WORK), "port": 5432})


def psql(db, sql, role=OWNER):
    result = command("psql", "-X", "-A", "-t", "-q", "-w", "-v", "ON_ERROR_STOP=1",
                     "-d", url(db, role), "-f", "-", input=sql)
    bounds(f"SQL {db}")
    return result


def schema(db):
    result = command("pg_dump", "--schema-only", "--no-password", url(db))
    return "\n".join(line for line in result.splitlines()
                     if not line.startswith(("\\restrict ", "\\unrestrict ")))


def history(db):
    return psql(db, "SELECT filename,sha256,down_sha256,applied_at FROM public.bind_schema_migrations ORDER BY filename;")


def checksum_history(value):
    return [line.split("|")[:3] for line in value.splitlines()]


def receipt_rows(db):
    return psql(db, "SELECT delivery_id,event_name,received_at FROM public.github_deliveries ORDER BY delivery_id;")


def catalog(db):
    columns = psql(db, """
        SELECT a.attname,format_type(a.atttypid,a.atttypmod),a.attnotnull,
               coalesce(co.collname,''),coalesce(pg_get_expr(d.adbin,d.adrelid),'')
        FROM pg_attribute a LEFT JOIN pg_attrdef d
            ON d.adrelid=a.attrelid AND d.adnum=a.attnum
        LEFT JOIN pg_collation co ON co.oid=a.attcollation
        WHERE a.attrelid='public.github_deliveries'::regclass AND a.attnum>0 AND NOT a.attisdropped
        ORDER BY a.attnum;
    """)
    print("columns:\n" + columns, flush=True)
    check("three exact metadata columns, types, collation, nullability, default", columns,
          "delivery_id|text|t|C|\nevent_name|text|t|C|\n"
          "received_at|timestamp with time zone|t||statement_timestamp()")
    constraints = psql(db, """
        SELECT conname,contype,convalidated,condeferrable,pg_get_constraintdef(oid)
        FROM pg_constraint WHERE conrelid='public.github_deliveries'::regclass ORDER BY conname;
    """)
    print("constraints:\n" + constraints, flush=True)
    check("historical three constraints preserved", constraints,
          "github_deliveries_delivery_id_check|c|t|f|CHECK ((delivery_id ~ '^[A-Za-z0-9-]{1,128}$'::text))\n"
          "github_deliveries_event_name_check|c|t|f|CHECK ((event_name ~ '^[a-z0-9_]{1,64}$'::text))\n"
          "github_deliveries_pkey|p|t|f|PRIMARY KEY (delivery_id)")
    index = psql(db, """
        SELECT i.indisprimary,i.indisunique,i.indisvalid,i.indisready,i.indimmediate,
               i.indnkeyatts,a.attname
        FROM pg_index i JOIN pg_attribute a ON a.attrelid=i.indrelid AND a.attnum=i.indkey[0]
        WHERE i.indrelid='public.github_deliveries'::regclass;
    """)
    print("index: " + index, flush=True)
    check("real unique delivery identity", index, "t|t|t|t|t|1|delivery_id")
    access = psql(db, """
        SELECT pg_get_userbyid(relowner),relkind,relrowsecurity,relforcerowsecurity,
               relacl IS NULL,
               (SELECT count(*) FROM pg_policy WHERE polrelid=c.oid),
               (SELECT count(*) FROM pg_attribute WHERE attrelid=c.oid AND attacl IS NOT NULL),
               (SELECT bool_and(grantee=c.relowner AND grantor=c.relowner)
                FROM aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))))
        FROM pg_class c WHERE oid='public.github_deliveries'::regclass;
    """)
    print("owner, kind, RLS, force RLS, default ACL, policies, column ACLs, owner-only effective ACL: " + access, flush=True)
    check("global non-tenant relation with owner-only ordinary ACL", access, "bind_migrator|r|f|f|t|0|0|t")
    acl = psql(db, """
        SELECT pg_get_userbyid(grantee), privilege_type, is_grantable
        FROM pg_class c CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner)))
        WHERE c.oid='public.github_deliveries'::regclass ORDER BY privilege_type;
    """)
    print("expanded relation ACL:\n" + acl, flush=True)


def behavior(db):
    check("new receipt table empty", receipt_rows(db), "")
    insert = """
        WITH ins AS (
            INSERT INTO public.github_deliveries(delivery_id,event_name)
            VALUES ('ordinary-delivery-001','push')
            ON CONFLICT (delivery_id) DO NOTHING RETURNING *
        )
        SELECT delivery_id,event_name,received_at=statement_timestamp() FROM ins;
    """
    check("first ordinary receipt gets statement timestamp", psql(db, insert),
          "ordinary-delivery-001|push|t")
    first = receipt_rows(db)
    print("first stored row: " + first, flush=True)
    check("same delivery returns no inserted row", psql(db, insert), "")
    check("duplicate preserves entire first receipt", receipt_rows(db), first)
    tx_insert = """
        WITH ins AS (
            INSERT INTO public.github_deliveries(delivery_id,event_name)
            VALUES ('ordinary-delivery-002','installation_repositories')
            ON CONFLICT (delivery_id) DO NOTHING RETURNING *
        )
        SELECT delivery_id,event_name,received_at=statement_timestamp() FROM ins;
    """
    expected_second = "ordinary-delivery-002|installation_repositories|t"
    check("ordinary insert inside rollback transaction", psql(db, "BEGIN;\n" + tx_insert + "\nROLLBACK;"), expected_second)
    check("rollback leaves prior receipt only", receipt_rows(db), first)
    check("same receipt inside committed transaction", psql(db, "BEGIN;\n" + tx_insert + "\nCOMMIT;"), expected_second)
    committed = receipt_rows(db)
    print("committed rows:\n" + committed, flush=True)
    check("commit preserves first and adds exactly one", len(committed.splitlines()), 2)
    check("first receipt unchanged through transaction", committed.splitlines()[0], first)
    check("replay committed transaction inserts no row", psql(db, "BEGIN;\n" + tx_insert + "\nCOMMIT;"), "")
    check("replay preserves both receipts", receipt_rows(db), committed)
    return committed


def verify():
    global WORK
    bounds("preflight")
    check("timestamp valid UTC canonical", datetime.datetime.strptime(STAMP, "%Y%m%d%H%M%S").strftime("%Y%m%d%H%M%S"), STAMP)

    os.environ["PATH"] = f"{BIN}{os.pathsep}{os.environ.get('PATH', os.defpath)}"
    check("local PostgreSQL executable version", command("postgres", "--version").split()[:3],
          ["postgres", "(PostgreSQL)", "17.11"])
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= MIG+".up.sql"]
    check("canonical migration count", len(pairs), 17)
    up, down = pairs[-1]
    check("new pair is final", (up.filename, down.filename), (MIG+".up.sql", MIG+".down.sql"))
    print(f"candidate pair digests: {up.sha256} {down.sha256}", flush=True)
    check("predecessor count", len(pairs[:-1]), 16)

    WORK = Path(tempfile.mkdtemp(prefix="bind314-", dir="/tmp")).resolve()
    print(f"owned scratch: {WORK}", flush=True)
    os.environ["HOME"] = str(WORK)
    os.environ["PGPASSFILE"] = str(WORK / "empty-config")
    os.environ["PGSERVICEFILE"] = str(WORK / "empty-config")
    (WORK / "empty-config").touch(mode=0o600)
    data = WORK / "data"
    log = WORK / "postgres.log"
    started = False
    try:
        print(command("initdb", "-D", data, "-U", ADMIN, "-A", "trust",
                      "--locale=C", "--encoding=UTF8"), flush=True)
        bounds("initdb")
        print(command("pg_ctl", "-D", data, "-l", log, "-w", "-t", "20", "-o",
                      f"-c listen_addresses='' -c unix_socket_directories={WORK} "
                      "-c unix_socket_permissions=0700 -c statement_timeout=15000 "
                      "-c max_wal_size=64MB -c temp_file_limit=64MB", "start"), flush=True)
        started = True
        bounds("started")
        check("actual server PostgreSQL 17.11", psql("postgres", "SHOW server_version_num;", ADMIN), "170011")
        check("C locale and isolated Unix socket", psql("postgres", """
            SELECT datcollate,datctype,current_setting('listen_addresses')='',inet_server_addr() IS NULL
            FROM pg_database WHERE datname=current_database();
        """, ADMIN), "C|C|t|t")

        # Local empty-cluster fixture roles only. Existing migrations contain their own grants.
        roles = ["bind_migrator", "bind_api", "bind_gateway", "bind_loader", "bind_load_dispatcher",
                 "bind_worker", "bind_worker_sandbox", "ops_agent"]
        psql("postgres", "\n".join(f"CREATE ROLE {role} LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;" for role in roles), ADMIN)
        for db in (UPGRADE, CLEAN):
            psql("postgres", f"CREATE DATABASE {db} OWNER {OWNER};", ADMIN)
        migrate = runner["migrate_postgres"]
        migrate(url(UPGRADE), pairs[:-1])
        bounds("baseline 16")
        h16 = history(UPGRADE)
        s16 = schema(UPGRADE)
        check("canonical 16 history rows", len(h16.splitlines()), 16)
        check("baseline has no delivery relation", psql(UPGRADE, "SELECT to_regclass('public.github_deliveries') IS NULL;"), "t")
        migrate(url(UPGRADE), pairs)
        bounds("upgrade 17")
        h17 = history(UPGRADE)
        s17 = schema(UPGRADE)
        check("prior history unchanged", h17.rsplit("\n", 1)[0], h16)
        check("17 history rows and exact new digests", (len(h17.splitlines()), checksum_history(h17)[-1]),
              (17, [up.filename, up.sha256, down.sha256]))
        catalog(UPGRADE)
        saved = behavior(UPGRADE)
        migrate(url(UPGRADE), pairs)
        check("migration replay keeps history, schema, receipts", (history(UPGRADE), schema(UPGRADE), receipt_rows(UPGRADE)), (h17,s17,saved))
        psql(UPGRADE, "BEGIN;\n" + down.sql.decode() +
             f"\nDELETE FROM public.bind_schema_migrations WHERE filename='{up.filename}';\nCOMMIT;")
        check("down removes only receipt and restores original schema/history", (schema(UPGRADE),history(UPGRADE)), (s16,h16))
        check("receipt absent after down", psql(UPGRADE, "SELECT to_regclass('public.github_deliveries') IS NULL;"), "t")
        migrate(url(UPGRADE), pairs)
        check("reapply restores schema, checksum history and empty receipt table",
              (schema(UPGRADE),checksum_history(history(UPGRADE)),receipt_rows(UPGRADE)),
              (s17,checksum_history(h17),""))
        catalog(UPGRADE)

        migrate(url(CLEAN), pairs)
        bounds("clean 17")
        check("clean 17 schema and checksum history match upgraded",
              (schema(CLEAN),checksum_history(history(CLEAN))), (s17,checksum_history(h17)))
        catalog(CLEAN)
        clean_rows = behavior(CLEAN)
        clean_history = history(CLEAN)
        migrate(url(CLEAN), pairs)
        check("clean no-op replay", (schema(CLEAN),history(CLEAN),receipt_rows(CLEAN)), (s17,clean_history,clean_rows))
        bounds("all checks")
        print("PASS scoped schema and ordinary receipt transactions only", flush=True)
    finally:
        try:
            if started or (data / "postmaster.pid").exists():
                print(command("pg_ctl", "-D", data, "-w", "-t", "20", "-m", "fast", "stop"), flush=True)
                print(command("pg_ctl", "-D", data, "status", accepted=3), flush=True)
                check("shutdown observed: pid and socket absent",
                      ((data / "postmaster.pid").exists(), (WORK / ".s.PGSQL.5432").exists()), (False,False))
            if log.exists():
                shutil.copyfile(log, RECEIPT / "postgres.log")
            bounds("after shutdown")
        finally:
            if not (data / "postmaster.pid").exists() and not (WORK / ".s.PGSQL.5432").exists():
                shutil.rmtree(WORK)
                check("owned scratch removed", WORK.exists(), False)
                bounds("after scratch removal", scratch_removed=True)
            else:
                print("HOLD scratch retained because shutdown not established", flush=True)
            print(f"sampled peak scratch+receipt bytes={PEAK}; minimum free bytes={MIN_FREE}", flush=True)


def main():
    global RECEIPT, BIN
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--diagnostics-dir", type=Path, required=True,
                        help="dedicated private directory for this invocation's evidence")
    args = parser.parse_args()
    RECEIPT = args.diagnostics_dir.absolute()
    RECEIPT.mkdir(mode=0o700, exist_ok=True)
    if (RECEIPT.is_symlink() or RECEIPT.stat().st_uid != os.getuid()
            or RECEIPT.stat().st_mode & 0o077 or os.path.lexists(RECEIPT / "postgres.log")):
        raise RuntimeError("diagnostics must be owner-only and have no previous postgres.log")
    RECEIPT = RECEIPT.resolve()
    os.environ["LC_ALL"] = "C"
    for key in tuple(os.environ):
        if key.startswith("PG") and key != "PG_BINDIR":
            del os.environ[key]
    BIN = Path(os.environ.get("PG_BINDIR") or run(["pg_config", "--bindir"])).resolve()
    verify()


if __name__ == "__main__":
    main()
