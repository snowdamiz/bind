#!/usr/bin/env python3
"""Verify the persisted app profile contract on private disposable PostgreSQL."""

import argparse
import hashlib
import json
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
MIGRATION = "20261205112732_app_profiles"
OWNER = "bind_migrator"
ORG = "10000000-0000-0000-0000-000000000001"
PROJECTS = (101, 102)
CASES = (
    ("saas_web", "subscription", "Team planning and collaboration.", ["team", "task"]),
    ("ecommerce", "transactional", "Checkout and order management for small online shops.", ["user", "order"]),
    ("marketplace", "transactional", "Booking local services.", ["provider", "booking"]),
    ("mobile_app", "ads", "A mobile recipe collection.", ["recipe", "collection"]),
    ("api_service", "subscription", "Hosted invoice generation.", ["invoice"]),
    ("developer_tool", "free", "Tools for checking source formatting.", ["file", "rule"]),
    ("game", "ads", "A puzzle game.", ["player", "puzzle"]),
    ("internal_tool", "free", "An internal equipment inventory.", ["equipment"]),
    ("other", "unknown", "A community project.", []),
)


def check(label, actual, expected):
    print(f"{label}: {actual!r}", flush=True)
    assert actual == expected, (label, actual, expected)


def scoped(db, sql, project=None):
    scope = f"SET LOCAL bind.org_id = '{ORG}'; SET LOCAL TIME ZONE 'UTC'; "
    if project is not None:
        scope += f"SET LOCAL bind.project_id = '{project}'; "
    return db.query(scope + sql, OWNER)


def profile(kind, model, summary, entities):
    return dict(summary=summary, app_kind=kind, business_model=model, primary_entities=entities)


def source_hash(project, repo, revision):
    return hashlib.sha256(f"synthetic source {project}/{repo}/{revision}".encode()).hexdigest()


def seed(db):
    scoped(db, f"""
        INSERT INTO public.organizations (id, slug, name)
        VALUES ('{ORG}', 'fixture-org', 'Fixture Org');
        INSERT INTO public.projects (id, org_id, slug, name) OVERRIDING SYSTEM VALUE
        VALUES (101, '{ORG}', 'product', 'Product'), (102, '{ORG}', 'other', 'Other');
    """)
    for project, repos in ((101, range(201, 210)), (102, (201,))):
        values = ", ".join(f"({project}, {repo})" for repo in repos)
        scoped(db, f"INSERT INTO public.project_repositories VALUES {values}", project)


def base_rows(db):
    return (
        scoped(db, "SELECT id, slug, name FROM public.organizations ORDER BY id"),
        scoped(db, "SELECT id, org_id, slug, name FROM public.projects ORDER BY id"),
        *(scoped(db, "SELECT * FROM public.project_repositories ORDER BY repo_id", p) for p in PROJECTS),
    )


def rows(db, project):
    return json.loads(scoped(db, """
        SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY repo_id), '[]'::jsonb)
        FROM public.app_profiles p
    """, project))


def store(db, project, repo, revision, value):
    digest = source_hash(project, repo, revision)
    scoped(db, f"""
        INSERT INTO public.app_profiles (project_id, repo_id, source_hash, profile)
        VALUES ({project}, {repo}, '{digest}', $profile${json.dumps(value)}$profile$::jsonb)
        ON CONFLICT (project_id, repo_id) DO UPDATE
          SET source_hash = excluded.source_hash, profile = excluded.profile,
              updated_at = excluded.updated_at
    """, project)


def verify_contents(db, project, expected):
    actual = rows(db, project)
    check(f"project {project} exact hashes and closed output",
          [{k: v for k, v in r.items() if k != "updated_at"} for r in actual],
          [dict(project_id=project, repo_id=repo, source_hash=source_hash(project, repo, rev),
                profile=value) for repo, (rev, value) in sorted(expected.items())])
    assert all(r["updated_at"] for r in actual)
    return actual


def populate(db):
    first = {repo: (1, profile(*case)) for repo, case in enumerate(CASES, 201)}
    second = {201: (1, profile("api_service", "free", "A public timetable API.", ["route"]))}
    for project, contents in zip(PROJECTS, (first, second)):
        for repo, (revision, value) in contents.items():
            store(db, project, repo, revision, value)
    before = verify_contents(db, 101, first)
    other = verify_contents(db, 102, second)

    first[201] = (2, profile("saas_web", "subscription", " ".join(["planning"] * 80),
                             ["team", "task", "schedule"]))
    store(db, 101, 201, *first[201])
    after = verify_contents(db, 101, first)
    check("unmodified repositories retain data and timestamps", after[1:], before[1:])
    check("independent project repository remains unchanged", rows(db, 102), other)
    check("same-key replacement advances the timestamp",
          after[0]["updated_at"] > before[0]["updated_at"], True)


def verify_catalog(db):
    check("exact required output columns", db.query("""
        SELECT a.attname, format_type(a.atttypid, a.atttypmod), a.attnotnull,
               coalesce(pg_get_expr(d.adbin, d.adrelid), '')
        FROM pg_attribute a LEFT JOIN pg_attrdef d
          ON (d.adrelid, d.adnum) = (a.attrelid, a.attnum)
        WHERE a.attrelid = 'public.app_profiles'::regclass AND a.attnum > 0 AND NOT a.attisdropped
        ORDER BY a.attnum
    """), "\n".join((
        "project_id|bigint|t|", "repo_id|bigint|t|", "source_hash|text|t|",
        "profile|jsonb|t|", "updated_at|timestamp with time zone|t|clock_timestamp()",
    )))
    constraints = db.query("""
        SELECT contype, pg_get_constraintdef(oid)
        FROM pg_constraint
        WHERE conrelid = 'public.app_profiles'::regclass AND contype IN ('c','f','p','u')
        ORDER BY 1, 2
    """).splitlines()
    print("Stored constraints:", constraints, flush=True)
    check("exact primary and foreign keys", [c for c in constraints if not c.startswith("c|")], [
        "f|FOREIGN KEY (project_id, repo_id) REFERENCES project_repositories(project_id, repo_id) ON DELETE CASCADE",
        "p|PRIMARY KEY (project_id, repo_id)",
    ])
    check("two checks", sum(c.startswith("c|") for c in constraints), 2)
    check("profile validator check", "c|CHECK (valid_app_profile(profile))" in constraints, True)
    check("C-collated SHA-256 hex check",
          any(c.startswith("c|CHECK") and all(part in c for part in
              ('source_hash', 'COLLATE "C"', '~', '^[0-9a-f]{64}$')) for c in constraints), True)
    check("all constraints validated", db.query("""
        SELECT bool_and(convalidated) FROM pg_constraint
        WHERE conrelid = 'public.app_profiles'::regclass
    """), "t")
    check("canonical parent project cascade", db.query("""
        SELECT pg_get_constraintdef(oid) FROM pg_constraint
        WHERE conrelid = 'public.project_repositories'::regclass AND contype = 'f'
    """), "FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE")
    check("owner, forced RLS, canonical policy and owner-only ACL", db.query(f"""
        SELECT c.relowner = '{OWNER}'::regrole, c.relrowsecurity, c.relforcerowsecurity,
               p.polcmd = '*' AND p.polpermissive AND p.polroles = ARRAY[0::oid]
                  AND p.polwithcheck IS NULL AND p.polname = 'project_scope'
                  AND pg_get_expr(p.polqual, p.polrelid) =
                     (SELECT pg_get_expr(polqual, polrelid) FROM pg_policy
                      WHERE polrelid = 'public.project_repositories'::regclass AND polname = 'project_scope'),
               NOT EXISTS (SELECT FROM aclexplode(coalesce(c.relacl, acldefault('r', c.relowner)))
                           WHERE grantee <> c.relowner)
        FROM pg_class c JOIN pg_policy p ON p.polrelid = c.oid
        WHERE c.oid = 'public.app_profiles'::regclass
    """), "t|t|t|t|t")
    check("validator owner, invoker rights, immutable strict SQL, fixed search path and owner-only ACL", db.query(f"""
        SELECT p.proowner = '{OWNER}'::regrole, NOT p.prosecdef, p.provolatile = 'i',
               p.proisstrict, l.lanname = 'sql', p.proconfig = ARRAY['search_path=pg_catalog'],
               p.prorettype = 'boolean'::regtype,
               NOT EXISTS (SELECT FROM aclexplode(coalesce(p.proacl, acldefault('f', p.proowner)))
                           WHERE grantee <> p.proowner)
        FROM pg_proc p JOIN pg_language l ON l.oid = p.prolang
        WHERE p.oid = 'public.valid_app_profile(jsonb)'::regprocedure
    """), "t|t|t|t|t|t|t|t")
    print("Stored validator definition:\n" + db.query(
        "SELECT pg_get_functiondef('public.valid_app_profile(jsonb)'::regprocedure)"), flush=True)
    roles = ("bind_api", "bind_gateway", "bind_loader", "bind_load_dispatcher",
             "bind_worker", "bind_worker_sandbox", "ops_agent")
    check("runtime role inventory (static privilege inspection)", db.query("""
        SELECT rolname, NOT rolsuper AND NOT rolbypassrls,
               NOT has_table_privilege(oid, 'public.app_profiles',
                   'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER'),
               NOT has_any_column_privilege(oid, 'public.app_profiles', 'SELECT,INSERT,UPDATE,REFERENCES'),
               NOT has_function_privilege(oid, 'public.valid_app_profile(jsonb)', 'EXECUTE')
        FROM pg_roles
        WHERE rolname IN ('bind_api','bind_gateway','bind_loader','bind_load_dispatcher',
                          'bind_worker','bind_worker_sandbox','ops_agent')
        ORDER BY rolname
    """), "\n".join(f"{role}|t|t|t|t" for role in sorted(roles)))


def history(db):
    return db.query("SELECT * FROM public.bind_schema_migrations ORDER BY filename", OWNER)


def reverse(db, pairs, last_sql):
    command = db.psql(OWNER, "bind_test") + ["-1"]
    for _, down in reversed(pairs):
        command += ["-f", ROOT / "db/migrations/postgres" / down.filename]
    subprocess.run([*command, "-c", last_sql], check=True, timeout=30)


def check_scratch(db):
    size_kib = int(subprocess.check_output(["du", "-sk", db.work], text=True).split()[0])
    free = shutil.disk_usage(db.work).free
    print(f"Owned cluster storage: {size_kib} KiB; free disk: {free} bytes", flush=True)
    assert size_kib <= 1024 * 1024 and free >= 12 * 1024**3


def verify(db):
    print(db.query("SELECT version()", database="postgres"), flush=True)
    assert db.query("SHOW server_version_num", database="postgres") in ("170011", "180007", "190000")
    check("socket isolation and locale", db.query("""
        SELECT current_setting('listen_addresses') = '', inet_server_addr() IS NULL,
               datcollate, datctype FROM pg_database WHERE datname = current_database()
    """, database="postgres"), "t|t|C|C")
    template = ROOT / "infra/config/roles/postgres/templates/init-roles.sql.j2"
    subprocess.run(db.psql("bind_test_admin", "postgres"),
                   input=template.read_text().replace("{{ postgres_database_name }}", "bind_test"),
                   check=True, text=True, timeout=20)
    os.environ["PATH"] = f"{db.bin}{os.pathsep}{os.environ['PATH']}"
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    current = f"{MIGRATION}.up.sql"
    pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= current]
    assert len(pairs) == 15 and pairs[-1][0].filename == current
    prior = pairs[:-1]
    url = db.url(OWNER, "bind_test")
    migrate = runner["migrate_postgres"]

    empty = stored_schema(db)
    migrate(url, prior)
    seed(db)
    prior_data, prior_schema, prior_history = base_rows(db), stored_schema(db), history(db)
    check("prior history length", len(prior_history.splitlines()), 14)
    migrate(url, pairs)
    upgraded, upgraded_history = stored_schema(db), history(db)
    check("canonical upgraded history length", len(upgraded_history.splitlines()), 15)
    assert upgraded_history.rsplit("\n", 1)[0] == prior_history
    up, down = pairs[-1]
    assert upgraded_history.splitlines()[-1].startswith(f"{current}|{up.sha256}|{down.sha256}|")
    check("upgrade preserves canonical organization, projects and repositories", base_rows(db), prior_data)
    verify_catalog(db)
    populate(db)

    snapshot = tuple(rows(db, p) for p in PROJECTS)
    migrate(url, pairs)
    check("upgrade replay preserves exact profiles", tuple(rows(db, p) for p in PROJECTS), snapshot)
    assert history(db) == upgraded_history and stored_schema(db) == upgraded
    print("PASS no-op replay preserves schema, digests and application times", flush=True)
    check_scratch(db)

    reverse(db, [pairs[-1]], f"DELETE FROM public.bind_schema_migrations WHERE filename = '{current}'")
    assert stored_schema(db) == prior_schema and history(db) == prior_history
    check("candidate reversal preserves base rows", base_rows(db), prior_data)
    migrate(url, pairs)
    assert stored_schema(db) == upgraded
    check("candidate reapply creates empty profile table", tuple(rows(db, p) for p in PROJECTS), ([], []))
    print("PASS candidate reversal and reapply", flush=True)

    reverse(db, pairs, "DROP TABLE public.bind_schema_migrations")
    assert stored_schema(db) == empty
    migrate(url, pairs)
    assert stored_schema(db) == upgraded
    clean_history = history(db)
    assert [line.split("|")[:3] for line in clean_history.splitlines()] == [
        line.split("|")[:3] for line in upgraded_history.splitlines()]
    print("PASS all 15 pairs reversed and clean apply matches upgraded schema and checksums", flush=True)
    seed(db)
    verify_catalog(db)
    populate(db)
    other = rows(db, 102)
    scoped(db, "DELETE FROM public.projects WHERE id = 101", 101)
    check("project deletion cascades through repositories to profiles", rows(db, 101), [])
    check("project repositories removed",
          scoped(db, "SELECT count(*) FROM public.project_repositories", 101), "0")
    check("unrelated project profiles retained", rows(db, 102), other)
    check("organization and remaining project retained", scoped(db, """
        SELECT (SELECT count(*) FROM public.organizations),
               (SELECT count(*) FROM public.projects)
    """), "1|1")
    migrate(url, pairs)
    check("clean replay retains deleted and surviving profile state",
          tuple(rows(db, p) for p in PROJECTS), ([], other))
    assert history(db) == clean_history and stored_schema(db) == upgraded
    check_scratch(db)
    print("PASS app profile storage component only", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--diagnostics-dir", type=Path, required=True)
    args = parser.parse_args()
    args.diagnostics_dir.mkdir(parents=True, exist_ok=True)
    assert __debug__, "fixture assertions must be enabled"
    os.environ["LC_ALL"] = "C"
    for key in tuple(os.environ):
        if key.startswith("PG") and key != "PG_BINDIR":
            del os.environ[key]
    with TemporaryDirectory(prefix="bind-ap-") as work:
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


if __name__ == "__main__":
    main()
