#!/usr/bin/env python3
"""Verify API-token metadata storage with synthetic digest bytes only."""

import argparse
import os
from pathlib import Path
import re
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
FIXTURE = runpy.run_path(str(HERE.parent / "indexing/verify.py"))
stored_schema = FIXTURE["stored_schema"]
MIGRATION = "20261205065115_api_token_metadata"
OWNER = "bind_migrator"
ORG = "10000000-0000-0000-0000-000000000001"
MEMBER = "20000000-0000-0000-0000-000000000001"
OTHER_MEMBER = "20000000-0000-0000-0000-000000000002"
TABLES = ("personal_api_tokens", "project_api_tokens")
SCOPES = (
    "registry:read", "registry:write", "drift:read", "suggest:read",
    "logs:read", "query:run", "dashboards:read", "dashboards:write",
    "alerts:read", "alerts:write",
)
SCOPE_SQL = "ARRAY[" + ", ".join(f"'{scope}'" for scope in SCOPES) + "]"


class Postgres(FIXTURE["Postgres"]):
    def __exit__(self, *_):
        result = subprocess.run(
            [self.bin / "pg_ctl", "-D", self.data, "-w", "-t", "15", "-m", "fast", "stop"],
            timeout=30, text=True,
        )
        print(f"pg_ctl stop exit={result.returncode}", flush=True)
        result.check_returncode()
        assert not (self.data / "postmaster.pid").exists()
        assert not (self.work / ".s.PGSQL.5432").exists()


def check(label, actual, expected):
    assert actual == expected, (label, actual, expected)
    print(f"PASS {label}", flush=True)


def scoped(db, sql, project=101):
    return db.query(f"SET LOCAL bind.org_id = '{ORG}'; "
                    f"SET LOCAL bind.project_id = '{project}'; {sql}", OWNER)


def seed(db):
    db.query(f"""
        INSERT INTO public.users (id, display_name)
        VALUES ('{MEMBER}', 'Member'), ('{OTHER_MEMBER}', 'Owner')
    """)
    scoped(db, f"""
        INSERT INTO public.organizations (id, slug, name)
        VALUES ('{ORG}', 'fixture-org', 'Fixture Org');
        INSERT INTO public.memberships (org_id, user_id, role)
        VALUES ('{ORG}', '{MEMBER}', 'member'), ('{ORG}', '{OTHER_MEMBER}', 'owner');
        INSERT INTO public.projects (id, org_id, slug, name, access) OVERRIDING SYSTEM VALUE
        VALUES (101, '{ORG}', 'first-project', 'First', 'restricted'),
               (102, '{ORG}', 'second-project', 'Second', 'org');
    """)


def base_rows(db):
    return scoped(db, """
        SELECT id, slug, name FROM public.organizations ORDER BY id;
        SELECT org_id, user_id, role FROM public.memberships ORDER BY org_id, user_id;
        SELECT id, org_id, slug, name, access FROM public.projects ORDER BY id;
        SELECT id, display_name FROM public.users ORDER BY id;
    """)


def personal_rows(db):
    return scoped(db, "SELECT * FROM public.personal_api_tokens ORDER BY key_id")


def project_rows(db, project):
    return scoped(db, "SELECT * FROM public.project_api_tokens ORDER BY key_id", project)


def rows(db):
    return personal_rows(db), project_rows(db, 101), project_rows(db, 102)


def populate(db):
    # Fixed byte patterns stand in for digests; no credential values exist in the fixture.
    scoped(db, f"""
        INSERT INTO public.personal_api_tokens (key_id, key_hash, org_id, user_id, scopes)
        VALUES ('Prsn0001', decode(repeat('11', 32), 'hex'), '{ORG}', '{MEMBER}', {SCOPE_SQL}),
               ('Prsn0002', decode(repeat('22', 32), 'hex'), '{ORG}', '{OTHER_MEMBER}', ARRAY['logs:read']);
        INSERT INTO public.project_api_tokens (key_id, key_hash, project_id, scopes)
        VALUES ('Proj0001', decode(repeat('33', 32), 'hex'), 101, {SCOPE_SQL});
    """)
    scoped(db, """
        INSERT INTO public.project_api_tokens (key_id, key_hash, project_id, scopes, expires_at)
        VALUES ('Proj0002', decode(repeat('44', 32), 'hex'), 102, ARRAY['alerts:read'],
                CURRENT_TIMESTAMP + interval '30 days')
    """, 102)
    check("personal identity, prefix, digest, membership, scopes and default expiry",
          scoped(db, f"""
            SELECT key_id, key_prefix, octet_length(key_hash), key_hash = decode(repeat('11', 32), 'hex'),
                   org_id, user_id, scopes = {SCOPE_SQL},
                   expires_at = created_at + interval '90 days',
                   last_used_at IS NULL, revoked_at IS NULL
            FROM public.personal_api_tokens WHERE key_id = 'Prsn0001'
          """), f"Prsn0001|bpat_|32|t|{ORG}|{MEMBER}|t|t|t|t")
    check("project identity, prefix, digest, project, scopes and default no expiry",
          scoped(db, f"""
            SELECT key_id, key_prefix, octet_length(key_hash), key_hash = decode(repeat('33', 32), 'hex'),
                   project_id, scopes = {SCOPE_SQL}, expires_at IS NULL,
                   last_used_at IS NULL, revoked_at IS NULL
            FROM public.project_api_tokens WHERE key_id = 'Proj0001'
          """), "Proj0001|bprj_|32|t|101|t|t|t|t")
    check("explicit project expiry metadata", scoped(db, """
        SELECT project_id, expires_at = created_at + interval '30 days'
        FROM public.project_api_tokens WHERE key_id = 'Proj0002'
    """, 102), "102|t")
    for table in TABLES:
        scoped(db, f"""
            UPDATE public.{table} SET last_used_at = created_at + interval '1 minute',
                                     revoked_at = created_at + interval '2 minutes'
            WHERE key_id IN ('Prsn0001', 'Proj0001')
        """)
        check(f"{table} last use and revocation timestamp persistence",
              scoped(db, f"""
            SELECT last_used_at = created_at + interval '1 minute',
                   revoked_at = created_at + interval '2 minutes'
            FROM public.{table} WHERE key_id IN ('Prsn0001', 'Proj0001')
        """), "t|t")


def verify_lifecycle(db):
    original = rows(db)
    scoped(db, f"UPDATE public.memberships SET role = 'viewer' WHERE user_id = '{MEMBER}'")
    check("membership role is canonical", scoped(db, f"""
        SELECT role FROM public.memberships WHERE user_id = '{MEMBER}'
    """), "viewer")
    check("role change does not rewrite metadata", rows(db), original)

    scoped(db, f"DELETE FROM public.memberships WHERE user_id = '{MEMBER}'")
    check("departed membership removes its personal metadata; other member remains",
          scoped(db, "SELECT key_id FROM public.personal_api_tokens ORDER BY key_id"), "Prsn0002")
    check("project metadata independent of member departure",
          (project_rows(db, 101), project_rows(db, 102)), original[1:])
    scoped(db, f"""
        INSERT INTO public.memberships (org_id, user_id, role) VALUES ('{ORG}', '{MEMBER}', 'member')
    """)
    check("rejoining does not resurrect removed metadata",
          scoped(db, "SELECT key_id FROM public.personal_api_tokens ORDER BY key_id"), "Prsn0002")

    retained = personal_rows(db), project_rows(db, 102)
    scoped(db, "DELETE FROM public.projects WHERE id = 101")
    check("project deletion removes its metadata", project_rows(db, 101), "")
    check("project deletion preserves membership and second project metadata",
          (personal_rows(db), project_rows(db, 102)), retained)
    check("organization memberships remain", scoped(db, "SELECT count(*) FROM public.memberships"), "2")


def verify_catalog(db):
    table_sql = ", ".join(f"'{table}'" for table in TABLES)
    expected_columns = (
        "key_id|text|t", "key_prefix|text|t", "key_hash|bytea|t",
    )
    suffix = (
        "scopes|text[]|t", "created_at|timestamp with time zone|t",
    )
    timestamp_meta = ("last_used_at|timestamp with time zone|f", "revoked_at|timestamp with time zone|f")
    for table, binding, expiry, fk, scope_source in (
        (TABLES[0], ("org_id|uuid|t", "user_id|uuid|t"), "t",
         "FOREIGN KEY (org_id, user_id) REFERENCES memberships(org_id, user_id) ON DELETE CASCADE",
         "memberships"),
        (TABLES[1], ("project_id|bigint|t",), "f",
         "FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE",
         "environments"),
    ):
        check(f"{table} exact metadata-only columns", db.query(f"""
            SELECT a.attname, format_type(a.atttypid, a.atttypmod), a.attnotnull
            FROM pg_attribute a
            WHERE a.attrelid = 'public.{table}'::regclass AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY a.attnum
        """), "\n".join(expected_columns + binding + suffix
                         + (f"expires_at|timestamp with time zone|{expiry}",) + timestamp_meta))
        definitions = db.query(f"""
            SELECT contype, pg_get_constraintdef(oid)
            FROM pg_constraint WHERE conrelid = 'public.{table}'::regclass ORDER BY 1, 2
        """).splitlines()
        print(f"{table} catalog constraints: {definitions}", flush=True)
        assert f"f|{fk}" in definitions
        assert "p|PRIMARY KEY (key_id)" in definitions and "u|UNIQUE (key_hash)" in definitions
        assert any("octet_length(key_hash) = 32" in definition for definition in definitions)
        assert any("^[0-9A-Za-z]{8}$" in definition for definition in definitions)
        scope_checks = [definition for definition in definitions if "scopes <@" in definition]
        assert len(scope_checks) == 1
        check(f"{table} exact scope vocabulary in catalog",
              tuple(re.findall(r"'([^']+)'::text", scope_checks[0])), SCOPES)
        check(f"{table} forced RLS, canonical scope, owner-only ACL", db.query(f"""
            SELECT c.relowner = '{OWNER}'::regrole, c.relrowsecurity, c.relforcerowsecurity,
                   p.polcmd = '*' AND p.polpermissive AND p.polroles = ARRAY[0::oid]
                       AND p.polwithcheck IS NULL
                       AND pg_get_expr(p.polqual, p.polrelid) =
                           (SELECT pg_get_expr(polqual, polrelid) FROM pg_policy
                            WHERE polrelid = 'public.{scope_source}'::regclass
                              AND polname = '{scope_source}_scope'),
                   NOT EXISTS (SELECT FROM aclexplode(coalesce(c.relacl, acldefault('r', c.relowner)))
                               WHERE grantee <> c.relowner)
            FROM pg_class c JOIN pg_policy p ON p.polrelid = c.oid
            WHERE c.oid = 'public.{table}'::regclass
        """), "t|t|t|t|t")
    check("canonical runtime role catalog unchanged; owner-only new table ACL inventory", db.query(f"""
        SELECT count(*), bool_and(NOT r.rolsuper AND NOT r.rolbypassrls
            AND NOT has_table_privilege(r.oid, c.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
            AND NOT has_any_column_privilege(r.oid, c.oid, 'SELECT,INSERT,UPDATE,REFERENCES'))
        FROM pg_class c CROSS JOIN pg_roles r
        WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ({table_sql})
          AND r.rolname IN ('bind_api', 'bind_gateway', 'bind_loader', 'bind_load_dispatcher',
                            'bind_worker', 'bind_worker_sandbox', 'ops_agent')
    """), "14|t")


def history(db):
    return db.query("SELECT * FROM public.bind_schema_migrations ORDER BY filename", OWNER)


def reverse(db, pairs, last_sql):
    command = db.psql(OWNER, "bind_test") + ["-1"]
    for _, down in reversed(pairs):
        command += ["-f", ROOT / "db/migrations/postgres" / down.filename]
    result = subprocess.run([*command, "-c", last_sql], timeout=30)
    print(f"canonical down ({len(pairs)} pairs) exit={result.returncode}", flush=True)
    result.check_returncode()


def check_scratch(db):
    size_kib = int(subprocess.check_output(["du", "-sk", db.work], text=True).split()[0])
    free = shutil.disk_usage(db.work).free
    print(f"owned cluster KiB={size_kib}; free bytes={free}", flush=True)
    assert size_kib <= 1024 * 1024 and free >= 12 * 1024**3


def verify(db):
    print(db.query("SELECT version()", database="postgres"), flush=True)
    check("exact PostgreSQL version", db.query("SHOW server_version_num", database="postgres"), "170011")
    check("private socket and C locale", db.query("""
        SELECT current_setting('listen_addresses') = '', inet_server_addr() IS NULL,
               datcollate, datctype FROM pg_database WHERE datname = current_database()
    """, database="postgres"), "t|t|C|C")
    template = ROOT / "infra/config/roles/postgres/templates/init-roles.sql.j2"
    result = subprocess.run(db.psql("bind_test_admin", "postgres"),
                            input=template.read_text().replace("{{ postgres_database_name }}", "bind_test"),
                            text=True, timeout=20)
    print(f"canonical role bootstrap exit={result.returncode}", flush=True)
    result.check_returncode()
    check("fixture database C locale", db.query("""
        SELECT datcollate, datctype FROM pg_database WHERE datname = current_database()
    """), "C|C")
    os.environ["PATH"] = f"{db.bin}{os.pathsep}{os.environ['PATH']}"
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = runner["postgres_pairs"]()
    up, down = pairs[-1]
    check("canonical prefix contains 15 prior pairs and exactly one new pair",
          (len(pairs), up.filename, down.filename),
          (16, f"{MIGRATION}.up.sql", f"{MIGRATION}.down.sql"))
    url = db.url(OWNER, "bind_test")
    empty = stored_schema(db)
    runner["migrate_postgres"](url, pairs[:-1])
    seed(db)
    prior_rows, prior_schema, prior_history = base_rows(db), stored_schema(db), history(db)

    runner["migrate_postgres"](url, pairs)
    upgraded, upgraded_history = stored_schema(db), history(db)
    check("upgrade preserves prior migration records", upgraded_history.rsplit("\n", 1)[0], prior_history)
    assert upgraded_history.splitlines()[-1].startswith(f"{up.filename}|{up.sha256}|{down.sha256}|")
    check("upgrade preserves prior rows", base_rows(db), prior_rows)
    verify_catalog(db)
    populate(db)
    saved = rows(db)
    runner["migrate_postgres"](url, pairs)
    check("upgrade replay preserves ordinary metadata", rows(db), saved)
    check("upgrade replay preserves schema and history", (stored_schema(db), history(db)),
          (upgraded, upgraded_history))
    check_scratch(db)

    reverse(db, [pairs[-1]], f"DELETE FROM public.bind_schema_migrations WHERE filename = '{up.filename}'")
    check("candidate down restores exact prior schema, history and rows",
          (stored_schema(db), history(db), base_rows(db)), (prior_schema, prior_history, prior_rows))
    runner["migrate_postgres"](url, pairs)
    check("candidate reapply restores empty metadata and prior rows",
          (stored_schema(db), rows(db), base_rows(db)), (upgraded, ("", "", ""), prior_rows))

    reverse(db, pairs, "DROP TABLE public.bind_schema_migrations")
    check("full canonical reversal restores empty schema", stored_schema(db), empty)
    runner["migrate_postgres"](url, pairs)
    clean_history = history(db)
    check("clean canonical apply matches upgraded schema", stored_schema(db), upgraded)
    check("clean canonical apply matches upgrade migration checksums",
          [line.split("|")[:3] for line in clean_history.splitlines()],
          [line.split("|")[:3] for line in upgraded_history.splitlines()])
    seed(db)
    verify_catalog(db)
    populate(db)
    verify_lifecycle(db)
    saved = rows(db)
    runner["migrate_postgres"](url, pairs)
    check("clean replay after lifecycle preserves metadata, schema and history",
          (rows(db), stored_schema(db), history(db)), (saved, upgraded, clean_history))
    check_scratch(db)
    print("PASS metadata storage only", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--diagnostics-dir", type=Path, required=True)
    args = parser.parse_args()
    assert __debug__, "fixture assertions must be enabled"
    args.diagnostics_dir.mkdir(parents=True, exist_ok=True)
    os.environ["LC_ALL"] = "C"
    for key in tuple(os.environ):
        if key.startswith("PG") and key != "PG_BINDIR":
            del os.environ[key]
    with TemporaryDirectory(prefix="bt105-") as work:
        empty_config = Path(work) / "empty-config"
        empty_config.touch(mode=0o600)
        os.environ["PGPASSFILE"] = str(empty_config)
        os.environ["PGSERVICEFILE"] = str(empty_config)
        assert shutil.disk_usage(work).free >= 12 * 1024**3
        try:
            with Postgres(work) as db:
                verify(db)
        finally:
            log = Path(work) / "postgres.log"
            if log.exists():
                shutil.copyfile(log, args.diagnostics_dir / "postgres.log")
    assert not Path(work).exists()
    print("PASS disposable cluster shut down and removed", flush=True)


if __name__ == "__main__":
    main()
