#!/usr/bin/env python3
"""Exercise GitHub installation authority with real PostgreSQL logins."""

import json
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
POSTGRES = runpy.run_path(str(HERE.parent / "loader_metadata/verify.py"))["Postgres"]
MIGRATION = "20261127161500_github_installation_authority"
ORG_A = "00000000-0000-0000-0000-000000000001"
ORG_B = "00000000-0000-0000-0000-000000000002"
OWNER = "00000000-0000-0000-0001-000000000001"
ADMIN = "00000000-0000-0000-0001-000000000002"
VIEWER = "00000000-0000-0000-0001-000000000003"
OTHER = "00000000-0000-0000-0001-000000000004"
MEMBER = "00000000-0000-0000-0001-000000000005"
INSTALL_A = 9223372036854775807
INSTALL_B = 9223372036854775806
OVERLAP = 9007199254740993
ADJACENT = 9007199254740992
LEGACY = 9223372036854775807


def scope(sql, project=1, org=ORG_A, actor=OWNER):
    return (f"SET LOCAL bind.org_id = '{org}'; SET LOCAL bind.project_id = '{project}'; "
            f"SET LOCAL bind.user_id = '{actor}'; {sql}")


def record(project, installation, *repositories):
    payload = [{"repo_id": str(repo), "default_ref": ref} for repo, ref in repositories]
    return f"SELECT public.github_record_verified_installation({project}, {installation}, '{json.dumps(payload)}')"


def link(project, installation, repo, refs="'{}'"):
    return f"SELECT public.github_link_repository({project}, {installation}, {repo}, {refs})"


def exercise(db):
    def api(sql, **controls):
        error = controls.pop("error", None)
        return db.query(scope(sql, **controls), "bind_api", error=error)

    def webhook(installation=INSTALL_A, repo=OVERLAP, ref="'refs/heads/main'", role="bind_api", error=None):
        return db.query(f"SELECT public.github_webhook_tracks_branch({installation}, {repo}, {ref})", role, error=error)

    def worker(project=1, installation=INSTALL_A, repo=OVERLAP, ref="refs/heads/main", bind_project=1, **controls):
        sql = f"SELECT public.github_worker_tracks_branch({project}, {installation}, {repo}, '{ref}')"
        return db.query(scope(sql, project=bind_project, **controls), "bind_worker")

    def lifecycle(call):
        return db.query(f"SELECT public.github_observe_{call}", "bind_worker")

    def picker(requested_project, installation, **controls):
        return api(f"SELECT * FROM public.github_verified_repositories({requested_project}, {installation})", **controls)

    initial = record(1, INSTALL_A, (OVERLAP, "refs/heads/main"), (ADJACENT, "refs/heads/second"))
    assert webhook() == "f"
    assert lifecycle(f"installation({INSTALL_A}, 'unclaimed')") == "t"
    assert webhook() == "f"
    assert db.query(initial, "bind_api") == "f"
    for actor in ("", VIEWER, OTHER, MEMBER):
        assert api(initial, actor=actor) == "f"
    assert api(initial, project=2, org=ORG_B, actor=OTHER) == "f"
    assert api(initial, project=1, org=ORG_B, actor=OTHER) == "f"
    foreign_claim = scope(record(2, INSTALL_A, (OVERLAP, "refs/heads/private")), project=2, org=ORG_B, actor=OTHER)
    accepted, rejected = db.race(scope(initial), foreign_claim, "bind_api", "bind_api")
    assert accepted == ["t"] and rejected == "f"
    assert api(initial) == "t"
    assert api(record(1, 101)) == "f"
    api(f"SELECT public.github_record_verified_installation(1, {INSTALL_A}, '{{}}')", error="22023")
    api(record(1, INSTALL_A, (INSTALL_A + 1, "refs/heads/main")), error="22003")
    assert picker(1, INSTALL_A) == f"{ADJACENT}|refs/heads/second\n{OVERLAP}|refs/heads/main"
    assert picker(1, INSTALL_A, actor=ADMIN) == ""
    assert picker(3, INSTALL_A, project=3) == ""
    assert picker(2, INSTALL_A, project=2, org=ORG_B, actor=OTHER) == ""
    assert api(link(1, INSTALL_A, OVERLAP), actor=ADMIN) == "f"
    assert api(link(1, INSTALL_A, LEGACY)) == "f"
    assert api(link(3, INSTALL_A, OVERLAP), project=3) == "f"
    assert api(link(1, INSTALL_A, OVERLAP, "ARRAY['refs/tags/main']"), error="23514") == ""
    assert api(link(1, INSTALL_A, OVERLAP, "ARRAY[NULL]::text[]"), error="23514") == ""
    assert api(link(1, INSTALL_A, OVERLAP, "ARRAY['refs/heads/release/v1', 'refs/heads/Release/v2']")) == "t"
    assert webhook() == "t"
    assert webhook(ref="'refs/heads/release/v1'") == "t"
    assert webhook(ref="'refs/heads/Release/v2'") == "t"
    for ref in ("main", "refs/tags/main", "refs/heads/Main", "refs/heads/main ", "refs/heads/release/v10"):
        assert webhook(ref=f"'{ref}'") == "f"
    assert webhook(repo=LEGACY) == "f"
    assert webhook(repo=ADJACENT) == "f"
    assert webhook(installation=INSTALL_B) == "f"
    assert webhook(installation="NULL") == webhook(repo="NULL") == webhook(ref="NULL") == "f"
    assert worker() == "t"
    assert worker(project=2) == worker(org=ORG_B) == worker(bind_project=3) == "f"
    print("PASS verified subset, authenticated actor/project, legacy links, exact refs and bigint IDs", flush=True)

    assert api(record(2, INSTALL_B, (OVERLAP, "refs/heads/beta")), project=2, org=ORG_B, actor=OTHER) == "t"
    assert api(link(2, INSTALL_B, OVERLAP), project=2, org=ORG_B, actor=OTHER) == "t"
    assert webhook(INSTALL_B, ref="'refs/heads/beta'") == "t"
    assert webhook(INSTALL_B) == "f"
    assert worker(2, INSTALL_B, ref="refs/heads/beta", bind_project=2, org=ORG_B) == "t"
    assert worker(2, INSTALL_A, bind_project=2, org=ORG_B) == "f"

    for role in ("bind_api", "bind_worker", "bind_gateway", "bind_worker_sandbox"):
        for table in ("github_installations", "github_installation_repositories", "github_project_repositories",
                      "github_removed_repositories", "github_organization_tombstones"):
            db.query(f"SELECT * FROM public.{table}", role, error="42501")
            db.query(f"DELETE FROM public.{table}", role, error="42501")
        db.query(f"SELECT * FROM public.github_tracked_projects({INSTALL_A}, {OVERLAP}, 'refs/heads/main')",
                 role, error="42501")
    db.query("INSERT INTO public.project_repositories VALUES (1, 123)", "bind_api", error="42501")
    db.query(initial, "bind_worker", error="42501")
    db.query(f"SELECT public.github_observe_installation({INSTALL_A}, 'revoked')", "bind_api", error="42501")
    db.query(f"SELECT public.github_worker_tracks_branch(1, {INSTALL_A}, {OVERLAP}, 'refs/heads/main')",
             "bind_api", error="42501")
    for role in ("bind_worker", "bind_gateway", "bind_worker_sandbox"):
        webhook(role=role, error="42501")
    assert webhook() == "t"
    print("PASS overlapping tenants under real roles with function-only grants", flush=True)

    assert api(record(1, INSTALL_A, (ADJACENT, "refs/heads/other")), actor=ADMIN) == "t"
    assert picker(1, INSTALL_A, actor=ADMIN) == f"{ADJACENT}|refs/heads/other"
    assert picker(1, INSTALL_A) == f"{ADJACENT}|refs/heads/second\n{OVERLAP}|refs/heads/main"
    assert api(link(1, INSTALL_A, ADJACENT), actor=ADMIN) == "t"
    duplicate = record(1, INSTALL_A, (OVERLAP, "refs/heads/new"), (OVERLAP, "refs/heads/main"))
    api(duplicate, error="21000")
    assert webhook() == "t"
    assert api(record(1, INSTALL_A, (OVERLAP, "refs/heads/new"))) == "t"
    assert webhook() == "f" and webhook(ref="'refs/heads/new'") == "t"
    assert webhook(repo=ADJACENT, ref="'refs/heads/other'") == "t"
    assert api(record(1, INSTALL_A)) == "t"
    assert picker(1, INSTALL_A) == "" and webhook(ref="'refs/heads/new'") == "f"
    assert webhook(repo=ADJACENT, ref="'refs/heads/other'") == "t"
    assert api(initial) == "t" and webhook() == "f"
    assert api(link(1, INSTALL_A, OVERLAP)) == "t"
    assert api(f"SELECT public.github_unlink_repository(1, {OVERLAP})", actor=VIEWER) == "f"
    assert api(f"SELECT public.github_unlink_repository(1, {OVERLAP})", actor=ADMIN) == "t"
    assert webhook() == "f" and webhook(INSTALL_B, ref="'refs/heads/beta'") == "t"
    assert api(link(1, INSTALL_A, OVERLAP)) == "t"
    assert lifecycle(f"installation({INSTALL_A}, 'suspended')") == "t"
    assert webhook() == "f" and worker() == "f" and picker(1, INSTALL_A) == ""
    assert api(initial) == "f"
    assert lifecycle(f"installation({INSTALL_A}, 'active')") == "t" and webhook() == "t"
    _, blocked = db.race(f"SELECT public.github_observe_repository({INSTALL_A}, {OVERLAP}, false)",
                         scope(initial), "bind_worker", "bind_api")
    assert blocked == "f" and webhook() == "f"
    assert webhook(INSTALL_B, ref="'refs/heads/beta'") == "t"
    assert picker(1, INSTALL_A) == f"{ADJACENT}|refs/heads/second"
    assert lifecycle(f"repository({INSTALL_A}, {OVERLAP}, true)") == "t"
    assert api(link(1, INSTALL_A, OVERLAP)) == "f"
    assert api(initial) == "t" and webhook() == "f"
    assert api(link(1, INSTALL_A, OVERLAP)) == "t" and webhook() == "t"

    db.query(scope(f"DELETE FROM public.project_repositories WHERE (project_id, repo_id) = (1, {OVERLAP}); "
                   f"INSERT INTO public.project_repositories VALUES (1, {OVERLAP})"), "bind_migrator")
    assert webhook() == "f"
    assert api(link(1, INSTALL_A, OVERLAP)) == "t" and webhook() == "t"
    _, blocked = db.race(f"SELECT public.github_observe_installation({INSTALL_A}, 'revoked')",
                         scope(link(1, INSTALL_A, OVERLAP)), "bind_worker", "bind_api")
    assert blocked == "f" and webhook() == "f"
    assert lifecycle(f"installation({INSTALL_A}, 'active')") == "f"
    assert api(initial) == "f"
    assert api(record(2, INSTALL_A, (OVERLAP, "refs/heads/beta")), project=2, org=ORG_B, actor=OTHER) == "f"
    assert api(record(1, 101, (OVERLAP, "refs/heads/main"))) == "t"
    assert api(link(1, 101, OVERLAP)) == "t" and webhook(101) == "t"
    print("PASS snapshot replacement, unlink, suspension, removal, revocation and concurrent writes", flush=True)

    assert api(record(3, 101, (LEGACY, "refs/heads/gamma")), project=3) == "t"
    assert api(link(3, 101, LEGACY), project=3) == "t"
    assert webhook(101, LEGACY, "'refs/heads/gamma'") == "t"
    assert api(f"SELECT outcome FROM public.deletion_submit_project(1, '{OWNER}', "
               "extract(epoch FROM statement_timestamp())::bigint - 1, "
               "'{\"request_id\":\"00000000-0000-0000-0002-000000000001\"}', NULL, NULL)") == "accepted"
    assert webhook(101) == "f" and worker(1, 101) == "f"
    db.query("DELETE FROM public.loader_raw_project_states WHERE project_id = 1")
    assert webhook(101) == "f" and worker(1, 101) == "f"
    assert api(record(1, 101)) == "f" and api(link(1, 101, OVERLAP)) == "f"
    assert webhook(101, LEGACY, "'refs/heads/gamma'") == "t"
    db.query("INSERT INTO public.loader_raw_project_states (project_id, deleted) VALUES (3, true)")
    assert webhook(101, LEGACY, "'refs/heads/gamma'") == "f"

    db.query(f"DELETE FROM public.organizations WHERE id = '{ORG_B}'")
    assert webhook(INSTALL_B, ref="'refs/heads/beta'") == "f"
    assert db.query(f"SELECT org_id FROM public.github_installations WHERE installation_id = {INSTALL_B}") == ORG_B
    db.query(f"""
        INSERT INTO public.organizations (id, slug, name) VALUES ('{ORG_B}', 'restored', 'Restored');
        INSERT INTO public.memberships (org_id, user_id, role) VALUES ('{ORG_B}', '{OTHER}', 'owner');
        INSERT INTO public.projects (id, org_id, slug, name) OVERRIDING SYSTEM VALUE VALUES
            (2, '{ORG_B}', 'beta', 'Beta');
        INSERT INTO public.project_repositories VALUES (2, {OVERLAP});
        INSERT INTO public.github_installation_repositories VALUES
            ({INSTALL_B}, 2, '{ORG_B}', '{OTHER}', {OVERLAP}, 'refs/heads/beta');
        INSERT INTO public.github_project_repositories VALUES (2, {OVERLAP}, {INSTALL_B}, '{OTHER}', '{{}}');
    """)
    assert webhook(INSTALL_B, ref="'refs/heads/beta'") == "f"
    assert worker(2, INSTALL_B, ref="refs/heads/beta", bind_project=2, org=ORG_B) == "f"
    assert api(record(2, INSTALL_B, (OVERLAP, "refs/heads/beta")), project=2, org=ORG_B, actor=OTHER) == "f"
    print("PASS project and organization tombstones, raw deletion state and tenant isolation", flush=True)


def schema(db):
    dump = db.run("pg_dump", "--schema-only", db.url("bind_migrator", "bind_test"))
    return [line for line in dump.splitlines() if not line.startswith(("\\restrict ", "\\unrestrict "))]


def bootstrap(db):
    for role in ("bind_migrator", "bind_api", "bind_gateway", "bind_loader", "bind_load_dispatcher",
                 "bind_worker", "bind_worker_sandbox", "ops_agent"):
        db.query(f"CREATE ROLE {role} LOGIN NOBYPASSRLS", database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    os.environ["PATH"] = os.pathsep.join((str(db.bin), os.environ["PATH"]))
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    prior = [pair for pair in runner["postgres_pairs"]() if pair[0].filename < f"{MIGRATION}.up.sql"]
    current = [pair for pair in runner["postgres_pairs"]() if pair[0].filename == f"{MIGRATION}.up.sql"]
    assert len(current) == 1
    url = db.url("bind_migrator", "bind_test")
    runner["migrate_postgres"](url, prior)
    db.query((HERE / "seed.sql").read_text())
    return runner, prior + current


def verify(db):
    runner, migrations = bootstrap(db)
    url = db.url("bind_migrator", "bind_test")
    baseline = schema(db)
    runner["migrate_postgres"](url, migrations)
    before = db.query(f"SELECT applied_at FROM bind_schema_migrations WHERE filename = '{MIGRATION}.up.sql'")
    runner["migrate_postgres"](url, migrations)
    assert db.query(f"SELECT applied_at FROM bind_schema_migrations WHERE filename = '{MIGRATION}.up.sql'") == before
    exercise(db)

    down = ROOT / "db/migrations/postgres" / f"{MIGRATION}.down.sql"
    subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f", down, "-c",
                    f"DELETE FROM bind_schema_migrations WHERE filename = '{MIGRATION}.up.sql'"],
                   check=True, timeout=20)
    assert schema(db) == baseline
    assert db.query(f"SELECT count(*) FROM project_repositories WHERE (project_id, repo_id) = (1, {LEGACY})") == "1"
    runner["migrate_postgres"](url, migrations)
    assert db.query(f"SELECT public.github_webhook_tracks_branch({INSTALL_A}, {OVERLAP}, 'refs/heads/main')", "bind_api") == "f"
    print("PASS checksum replay, down schema equivalence, legacy anchor preservation and reapply", flush=True)


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-github-installation-") as work, POSTGRES(work) as postgres:
        print(postgres.run("postgres", "--version").strip(), flush=True)
        verify(postgres)
