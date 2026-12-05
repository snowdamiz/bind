#!/usr/bin/env python3
"""Verify raw organization/team project nominations on disposable PostgreSQL."""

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
MIGRATION = "20261205014424_team_project_nominations"
OWNER = "bind_migrator"
TABLES = ("teams", "team_members", "project_member_nominations", "project_team_nominations")
ROLES = ("bind_api", "bind_gateway", "bind_loader", "bind_load_dispatcher",
         "bind_worker", "bind_worker_sandbox", "ops_agent")
ORG = "10000000-0000-0000-0000-000000000001"
OTHER_ORG = "10000000-0000-0000-0000-000000000002"
MEMBER = "20000000-0000-0000-0000-000000000001"
VIEWER = "20000000-0000-0000-0000-000000000002"
THIRD = "20000000-0000-0000-0000-000000000003"
TEAM_A = "30000000-0000-0000-0000-000000000001"
TEAM_B = "30000000-0000-0000-0000-000000000002"
OTHER_TEAM = "30000000-0000-0000-0000-000000000003"


def check(label, actual, expected):
    print(f"{label}: {actual!r}", flush=True)
    assert actual == expected, (label, actual, expected)


def scoped(db, sql, org=ORG):
    return db.query(f"SET LOCAL bind.org_id = '{org}'; {sql}", OWNER)


def seed(db):
    db.query(f"""
        INSERT INTO public.users (id, display_name) VALUES
            ('{MEMBER}', 'Member'), ('{VIEWER}', 'Viewer'), ('{THIRD}', 'Third');
    """)
    scoped(db, f"""
        INSERT INTO public.organizations (id, slug, name)
        VALUES ('{ORG}', 'fixture-org', 'Fixture Org');
        INSERT INTO public.memberships (org_id, user_id, role) VALUES
            ('{ORG}', '{MEMBER}', 'member'), ('{ORG}', '{VIEWER}', 'viewer'),
            ('{ORG}', '{THIRD}', 'member');
        INSERT INTO public.projects (id, org_id, slug, name, access) OVERRIDING SYSTEM VALUE
        VALUES (101, '{ORG}', 'restricted', 'Restricted', 'restricted'),
               (102, '{ORG}', 'other-project', 'Other project', 'restricted'),
               (103, '{ORG}', 'org-project', 'Org project', 'org');
    """)
    scoped(db, f"""
        INSERT INTO public.organizations (id, slug, name)
        VALUES ('{OTHER_ORG}', 'other-org', 'Other Org');
        INSERT INTO public.memberships (org_id, user_id, role)
        VALUES ('{OTHER_ORG}', '{MEMBER}', 'member');
        INSERT INTO public.projects (id, org_id, slug, name, access) OVERRIDING SYSTEM VALUE
        VALUES (201, '{OTHER_ORG}', 'other-restricted', 'Other restricted', 'restricted');
    """, OTHER_ORG)


def base_rows(db):
    return db.query("""
        SELECT id, org_id, slug, access FROM public.projects ORDER BY id;
        SELECT org_id, user_id, role FROM public.memberships ORDER BY org_id, user_id;
        SELECT id, slug, name FROM public.organizations ORDER BY id;
        SELECT id, display_name FROM public.users ORDER BY id;
    """)


def nominations(db, org=ORG):
    return scoped(db, """
        SELECT project_id, user_id, role FROM public.project_member_nominations
        ORDER BY project_id, user_id;
        SELECT project_id, team_id, role FROM public.project_team_nominations
        ORDER BY project_id, team_id;
    """, org)


def populate(db):
    scoped(db, f"""
        INSERT INTO public.teams (org_id, id, name) VALUES
            ('{ORG}', '{TEAM_A}', 'Engineering'), ('{ORG}', '{TEAM_B}', 'Delivery');
        INSERT INTO public.team_members (org_id, team_id, user_id) VALUES
            ('{ORG}', '{TEAM_A}', '{MEMBER}'), ('{ORG}', '{TEAM_B}', '{MEMBER}'),
            ('{ORG}', '{TEAM_A}', '{VIEWER}'), ('{ORG}', '{TEAM_B}', '{THIRD}');
        INSERT INTO public.project_member_nominations (org_id, project_id, user_id, role) VALUES
            ('{ORG}', 101, '{MEMBER}', 'viewer'), ('{ORG}', 101, '{VIEWER}', 'member'),
            ('{ORG}', 101, '{THIRD}', 'viewer'), ('{ORG}', 102, '{MEMBER}', 'member');
        INSERT INTO public.project_team_nominations (org_id, project_id, team_id, role) VALUES
            ('{ORG}', 101, '{TEAM_A}', 'member'), ('{ORG}', 101, '{TEAM_B}', 'viewer'),
            ('{ORG}', 102, '{TEAM_A}', 'viewer');
    """)
    scoped(db, f"""
        INSERT INTO public.teams (org_id, id, name) VALUES
            ('{OTHER_ORG}', '{OTHER_TEAM}', 'Operations');
        INSERT INTO public.team_members (org_id, team_id, user_id) VALUES
            ('{OTHER_ORG}', '{OTHER_TEAM}', '{MEMBER}');
        INSERT INTO public.project_member_nominations (org_id, project_id, user_id, role)
        VALUES ('{OTHER_ORG}', 201, '{MEMBER}', 'viewer');
        INSERT INTO public.project_team_nominations (org_id, project_id, team_id, role)
        VALUES ('{OTHER_ORG}', 201, '{OTHER_TEAM}', 'member');
    """, OTHER_ORG)
    check("direct and team rows", nominations(db), "\n".join((
        f"101|{MEMBER}|viewer", f"101|{VIEWER}|member", f"101|{THIRD}|viewer",
        f"102|{MEMBER}|member", f"101|{TEAM_A}|member", f"101|{TEAM_B}|viewer",
        f"102|{TEAM_A}|viewer",
    )))
    check("ordinary association (unresolved source rows)", scoped(db, f"""
        SELECT p.access, m.role, direct.role, t.name, team.role
        FROM public.projects p
        JOIN public.memberships m ON m.org_id = p.org_id
        JOIN public.project_member_nominations direct
            ON (direct.org_id, direct.project_id, direct.user_id) = (p.org_id, p.id, m.user_id)
        JOIN public.team_members tm ON (tm.org_id, tm.user_id) = (m.org_id, m.user_id)
        JOIN public.teams t ON (t.org_id, t.id) = (tm.org_id, tm.team_id)
        JOIN public.project_team_nominations team
            ON (team.org_id, team.project_id, team.team_id) = (p.org_id, p.id, t.id)
        WHERE p.id = 101 AND m.user_id IN ('{MEMBER}', '{VIEWER}')
        ORDER BY m.user_id, t.name
    """), "\n".join((
        "restricted|member|viewer|Delivery|viewer",
        "restricted|member|viewer|Engineering|member",
        "restricted|viewer|member|Engineering|member",
    )))


def table_rows(db, org=ORG):
    return scoped(db, """
        SELECT id, name FROM public.teams ORDER BY id;
        SELECT team_id, user_id FROM public.team_members ORDER BY team_id, user_id;
        SELECT project_id, user_id, role FROM public.project_member_nominations
        ORDER BY project_id, user_id;
        SELECT project_id, team_id, role FROM public.project_team_nominations
        ORDER BY project_id, team_id;
    """, org)


def verify_lifecycle(db):
    original = nominations(db)
    scoped(db, f"UPDATE public.memberships SET role = 'viewer' WHERE user_id = '{MEMBER}'")
    check("membership role after ordinary change",
          scoped(db, f"SELECT role FROM public.memberships WHERE user_id = '{MEMBER}'"), "viewer")
    check("raw nominations unchanged after membership role change", nominations(db), original)
    scoped(db, "UPDATE public.projects SET access = 'org' WHERE id = 101")
    check("canonical project access changed", scoped(db, "SELECT access FROM public.projects WHERE id = 101"), "org")
    check("mode change does not rewrite raw nominations", nominations(db), original)
    scoped(db, "UPDATE public.projects SET access = 'restricted' WHERE id = 101")

    scoped(db, f"DELETE FROM public.team_members WHERE team_id = '{TEAM_B}' AND user_id = '{MEMBER}'")
    check("remaining memberships after leaving team",
          scoped(db, f"SELECT team_id FROM public.team_members WHERE user_id = '{MEMBER}'"), TEAM_A)
    check("leaving a team does not remove its nomination", nominations(db), original)

    scoped(db, f"DELETE FROM public.memberships WHERE user_id = '{VIEWER}'")
    check("membership deletion removes direct and team membership",
          scoped(db, f"""
            SELECT (SELECT count(*) FROM public.team_members WHERE user_id = '{VIEWER}'),
                   (SELECT count(*) FROM public.project_member_nominations WHERE user_id = '{VIEWER}')
          """), "0|0")

    db.query(f"DELETE FROM public.users WHERE id = '{THIRD}'")
    check("user deletion cascades via membership",
          scoped(db, f"""
            SELECT (SELECT count(*) FROM public.memberships WHERE user_id = '{THIRD}'),
                   (SELECT count(*) FROM public.team_members WHERE user_id = '{THIRD}'),
                   (SELECT count(*) FROM public.project_member_nominations WHERE user_id = '{THIRD}')
          """), "0|0|0")

    scoped(db, f"DELETE FROM public.teams WHERE id = '{TEAM_A}'")
    check("team deletion with links and multiple project nominations",
          scoped(db, """
            SELECT (SELECT count(*) FROM public.teams),
                   (SELECT count(*) FROM public.team_members),
                   (SELECT count(*) FROM public.project_team_nominations);
          """), "1|0|1")
    check("remaining nominations after team deletion", nominations(db), "\n".join((
        f"101|{MEMBER}|viewer", f"102|{MEMBER}|member", f"101|{TEAM_B}|viewer",
    )))

    scoped(db, "DELETE FROM public.projects WHERE id = 101")
    check("project deletion removes both nomination kinds", nominations(db), f"102|{MEMBER}|member")
    check("project deletion leaves team and membership", scoped(db, """
        SELECT (SELECT count(*) FROM public.teams), (SELECT count(*) FROM public.memberships)
    """), "1|1")

    other = table_rows(db, OTHER_ORG)
    scoped(db, f"DELETE FROM public.organizations WHERE id = '{ORG}'")
    check("organization deletion cascades to all raw relations", db.query(f"""
        SELECT (SELECT count(*) FROM public.teams WHERE org_id = '{ORG}'),
               (SELECT count(*) FROM public.team_members WHERE org_id = '{ORG}'),
               (SELECT count(*) FROM public.project_member_nominations WHERE org_id = '{ORG}'),
               (SELECT count(*) FROM public.project_team_nominations WHERE org_id = '{ORG}'),
               (SELECT count(*) FROM public.projects WHERE org_id = '{ORG}'),
               (SELECT count(*) FROM public.memberships WHERE org_id = '{ORG}')
    """), "0|0|0|0|0|0")
    check("independent ordinary organization association persists", table_rows(db, OTHER_ORG), other)


def verify_catalog(db):
    tables = ", ".join(f"'{t}'" for t in TABLES)
    constraints = db.query(f"""
        SELECT c.relname, k.contype, pg_get_constraintdef(k.oid)
        FROM pg_constraint k JOIN pg_class c ON c.oid = k.conrelid
        WHERE c.relnamespace = 'public'::regnamespace AND k.contype IN ('c', 'f', 'p', 'u')
          AND (c.relname IN ({tables}) OR k.conname = 'projects_org_id_id_key')
        ORDER BY 1, 2, 3
    """)
    expected = (
        "project_member_nominations|c|CHECK ((role = ANY (ARRAY['member'::text, 'viewer'::text])))",
        "project_member_nominations|f|FOREIGN KEY (org_id, project_id) REFERENCES projects(org_id, id) ON DELETE CASCADE",
        "project_member_nominations|f|FOREIGN KEY (org_id, user_id) REFERENCES memberships(org_id, user_id) ON DELETE CASCADE",
        "project_member_nominations|p|PRIMARY KEY (org_id, project_id, user_id)",
        "project_team_nominations|c|CHECK ((role = ANY (ARRAY['member'::text, 'viewer'::text])))",
        "project_team_nominations|f|FOREIGN KEY (org_id, project_id) REFERENCES projects(org_id, id) ON DELETE CASCADE",
        "project_team_nominations|f|FOREIGN KEY (org_id, team_id) REFERENCES teams(org_id, id) ON DELETE CASCADE",
        "project_team_nominations|p|PRIMARY KEY (org_id, project_id, team_id)",
        "projects|u|UNIQUE (org_id, id)",
        "team_members|f|FOREIGN KEY (org_id, team_id) REFERENCES teams(org_id, id) ON DELETE CASCADE",
        "team_members|f|FOREIGN KEY (org_id, user_id) REFERENCES memberships(org_id, user_id) ON DELETE CASCADE",
        "team_members|p|PRIMARY KEY (org_id, team_id, user_id)",
        "teams|c|CHECK ((btrim(name) <> ''::text))",
        "teams|f|FOREIGN KEY (org_id) REFERENCES organizations(id) ON DELETE CASCADE",
        "teams|p|PRIMARY KEY (org_id, id)",
    )
    check("actual constraints", constraints, "\n".join(expected))
    check("all columns are required; canonical identity column types", db.query(f"""
        SELECT c.relname, a.attname, format_type(a.atttypid, a.atttypmod), a.attnotnull
        FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid
        WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ({tables})
            AND a.attnum > 0 AND NOT a.attisdropped
        ORDER BY c.relname, a.attnum
    """), "\n".join((
        "project_member_nominations|org_id|uuid|t",
        "project_member_nominations|project_id|bigint|t",
        "project_member_nominations|user_id|uuid|t",
        "project_member_nominations|role|text|t",
        "project_team_nominations|org_id|uuid|t",
        "project_team_nominations|project_id|bigint|t",
        "project_team_nominations|team_id|uuid|t",
        "project_team_nominations|role|text|t",
        "team_members|org_id|uuid|t", "team_members|team_id|uuid|t", "team_members|user_id|uuid|t",
        "teams|org_id|uuid|t", "teams|id|uuid|t", "teams|name|text|t",
        "teams|created_at|timestamp with time zone|t",
    )))
    check("owner, forced RLS, scope expression, owner-only ACL", db.query(f"""
        SELECT c.relname, c.relowner = '{OWNER}'::regrole,
               c.relrowsecurity, c.relforcerowsecurity,
               p.polcmd = '*' AND p.polpermissive AND p.polroles = ARRAY[0::oid]
                 AND p.polwithcheck IS NULL
                 AND pg_get_expr(p.polqual, p.polrelid) =
                    (SELECT pg_get_expr(polqual, polrelid) FROM pg_policy
                     WHERE polrelid = 'public.memberships'::regclass AND polname = 'memberships_scope'),
               NOT EXISTS (SELECT FROM aclexplode(coalesce(c.relacl, acldefault('r', c.relowner)))
                           WHERE grantee <> c.relowner)
        FROM pg_class c JOIN pg_policy p ON p.polrelid = c.oid
        WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ({tables})
        ORDER BY c.relname
    """), "\n".join(f"{table}|t|t|t|t|t" for table in sorted(TABLES)))
    for role in ROLES:
        check(f"{role} actual new table ACLs and role attributes", db.query(f"""
            SELECT c.relname, NOT r.rolsuper AND NOT r.rolbypassrls,
                   NOT has_table_privilege(r.oid, c.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER'),
                   NOT has_any_column_privilege(r.oid, c.oid, 'SELECT,INSERT,UPDATE,REFERENCES')
            FROM pg_class c CROSS JOIN pg_roles r
            WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ({tables})
              AND r.rolname = '{role}' ORDER BY c.relname
        """), "\n".join(f"{table}|t|t|t" for table in sorted(TABLES)))


def history(db):
    return db.query("SELECT * FROM public.bind_schema_migrations ORDER BY filename", OWNER)


def reverse(db, pairs, last_sql):
    command = db.psql(OWNER, "bind_test") + ["-1"]
    for _, down in reversed(pairs):
        command += ["-f", ROOT / "db/migrations/postgres" / down.filename]
    subprocess.run([*command, "-c", last_sql], check=True, timeout=30)


def check_scratch(db):
    size_kib = int(subprocess.check_output(["du", "-sk", db.work], text=True).split()[0])
    print(f"Owned cluster storage: {size_kib} KiB", flush=True)
    assert size_kib < 1024 * 1024
    assert shutil.disk_usage(db.work).free >= 12 * 1024**3


def verify(db):
    version = db.query("SELECT version()", database="postgres")
    print(version, flush=True)
    assert db.query("SHOW server_version_num", database="postgres") in ("170011", "180007")
    check("socket isolation, locale", db.query("""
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
    up, down = pairs[-1]
    assert up.filename == current
    prior = pairs[:-1]
    url = db.url(OWNER, "bind_test")

    empty = stored_schema(db)
    runner["migrate_postgres"](url, prior)
    seed(db)
    prior_data, prior_schema, prior_history = base_rows(db), stored_schema(db), history(db)
    runner["migrate_postgres"](url, pairs)
    upgraded = stored_schema(db)
    upgraded_history = history(db)
    assert upgraded_history.rsplit("\n", 1)[0] == prior_history
    assert upgraded_history.splitlines()[-1].startswith(f"{current}|{up.sha256}|{down.sha256}|")
    check("canonical history length", len(upgraded_history.splitlines()), len(pairs))
    check("upgrade preserves existing account and project rows", base_rows(db), prior_data)
    verify_catalog(db)
    populate(db)

    rows, other = table_rows(db), table_rows(db, OTHER_ORG)
    runner["migrate_postgres"](url, pairs)
    check("upgrade replay keeps raw rows", table_rows(db), rows)
    check("upgrade replay keeps other ordinary rows", table_rows(db, OTHER_ORG), other)
    assert history(db) == upgraded_history and stored_schema(db) == upgraded
    print("PASS canonical no-op replay preserves migration hashes, applied times and schema", flush=True)
    check_scratch(db)

    reverse(db, [pairs[-1]], f"DELETE FROM public.bind_schema_migrations WHERE filename = '{current}'")
    assert stored_schema(db) == prior_schema and history(db) == prior_history
    check("candidate down preserves prior account and project rows", base_rows(db), prior_data)
    runner["migrate_postgres"](url, pairs)
    assert stored_schema(db) == upgraded
    check("reapplied nomination tables start empty", table_rows(db), "")
    check("reapplied other organization starts empty", table_rows(db, OTHER_ORG), "")
    print("PASS candidate down restores exact prior schema/history and reapply restores schema", flush=True)

    reverse(db, pairs, "DROP TABLE public.bind_schema_migrations")
    assert stored_schema(db) == empty
    runner["migrate_postgres"](url, pairs)
    assert stored_schema(db) == upgraded
    clean_history = history(db)
    assert [line.split("|")[:3] for line in clean_history.splitlines()] == [
        line.split("|")[:3] for line in upgraded_history.splitlines()
    ]
    print(f"PASS complete clean prefix apply ({len(pairs)} pairs) matches upgraded schema and hashes", flush=True)
    seed(db)
    populate(db)
    verify_catalog(db)
    verify_lifecycle(db)
    rows, other = table_rows(db), table_rows(db, OTHER_ORG)
    runner["migrate_postgres"](url, pairs)
    check("clean replay preserves ordinary rows after lifecycle", table_rows(db), rows)
    check("clean replay preserves independent association", table_rows(db, OTHER_ORG), other)
    assert history(db) == clean_history and stored_schema(db) == upgraded
    check_scratch(db)
    print("PASS storage component only; no effective-grant resolution or permission admission tested", flush=True)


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
    with TemporaryDirectory(prefix="bind-tn-") as work:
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
