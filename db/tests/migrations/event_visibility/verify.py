#!/usr/bin/env python3
"""Exercise event visibility and refresh fencing on the pinned PostgreSQL image."""
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
MIGRATION = "20261126233727_event_visibility"
ROLLUP_WORKER_MIGRATION = "20261127000438_event_rollup_worker"
MIGRATIONS = ROOT / "db/migrations/postgres"
POSTGRES = runpy.run_path(str(HERE.parent / "loader_metadata/verify.py"))["Postgres"]
IMAGE = "postgres@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328"
WORKER = "bind_worker"
API = "bind_api"

MAX_SEQ = 2**64 - 1
SEQ = 2**63 + 15
MINUTE = "2026-11-01 01:00:00+00"
NEXT = "2026-11-01 01:01:00+00"
LATER = "2026-11-01 01:02:00+00"


class PinnedPostgres(POSTGRES):
    def __init__(self):
        self.bin = Path(shutil.which("psql")).parent
        self.container = subprocess.check_output([
            "docker", "run", "--rm", "--detach", "--pull=never", "--publish", "127.0.0.1::5432",
            "--env", "POSTGRES_USER=bind_test_admin", "--env", "POSTGRES_HOST_AUTH_METHOD=trust",
            IMAGE, "-c", "statement_timeout=15000",
        ], text=True, timeout=30).strip()

    def __enter__(self):
        try:
            endpoint = subprocess.check_output(
                ["docker", "port", self.container, "5432/tcp"], text=True, timeout=10).strip()
            self.port = int(endpoint.rsplit(":", 1)[1])
            for _ in range(100):
                ready = subprocess.run([*self.psql("bind_test_admin", "postgres"), "-c", "SELECT 1"],
                                       capture_output=True, timeout=5)
                if ready.returncode == 0:
                    return self
                time.sleep(0.1)
            raise RuntimeError(ready.stderr.decode())
        except BaseException:
            self.__exit__()
            raise

    def __exit__(self, *_):
        subprocess.run(["docker", "rm", "-f", "-v", self.container],
                       check=True, stdout=subprocess.DEVNULL, timeout=20)


def sql_text(value):
    return "'" + value.replace("'", "''") + "'"


def payload(values):
    return sql_text(json.dumps(values)) + "::jsonb"


def scoped(sql, project=1, org=None):
    org = project if org is None else org
    return (
        f"SET LOCAL bind.org_id = '00000000-0000-0000-0000-{org:012d}'; "
        f"SET LOCAL bind.project_id = '{project}'; {sql}"
    )


def member(seq, env="new", minute=NEXT, old=None):
    row = dict(rec_seq=str(seq), new_env=env, new_minute=minute)
    if old is not None:
        row.update(zip(("old_generation", "old_parser_version", "old_env", "old_minute"), old))
    return row


def evidence(generation, members, version=3, project=1, template=1):
    return [
        dict(project_id=project, event_id=project, template_id=template, parser_version=version,
             gen=generation, edge=0, rec_seq=row["rec_seq"], env=row["new_env"], minute=row["new_minute"])
        for row in members
    ]


def open_sql(request, members, version=3, template="tpl_A", project=1, snapshot=None):
    snapshot = project + 1 if snapshot is None else snapshot
    request = f"10000000-0000-0000-0000-{request:012d}"
    return f"""SELECT public.event_open_generation(
        {project}, {sql_text(template)}, {version}, {snapshot}, '{request}', {payload(members)})"""


def publish_sql(generation, observed, project=1):
    return f"SELECT public.event_publish_generation({project}, {generation}, {payload(observed)})"


def cas_sql(revision, event_id, env="new", minute=NEXT, project=1):
    return f"""SELECT public.event_claim_rollup_refresh(
        {project}, {event_id}, {sql_text(env)}, {sql_text(minute)}, {revision})"""


def bootstrap(db, through=None):
    for role in ("bind_migrator", "bind_api", "bind_gateway", "bind_loader",
                 "bind_load_dispatcher", "bind_worker", "bind_worker_sandbox"):
        db.query(f"CREATE ROLE {role} LOGIN NOBYPASSRLS", database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    os.environ["PATH"] = os.pathsep.join((str(db.bin), os.environ["PATH"]))
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = runner["postgres_pairs"]()
    if through is not None:
        pairs = [pair for pair in pairs if pair[0].filename <= f"{through}.up.sql"]
    for _ in range(2):
        runner["migrate_postgres"](db.url("bind_migrator", "bind_test"), pairs)

    db.query("""
        INSERT INTO organizations (id, slug, name)
        VALUES ('00000000-0000-0000-0000-000000000001', 'one', 'One'),
               ('00000000-0000-0000-0000-000000000002', 'two', 'Two');
        INSERT INTO projects (org_id, slug, name)
            SELECT id, slug, name FROM organizations ORDER BY id;
        INSERT INTO registry_event_types (project_id, id, name)
            SELECT project.id, 'evt_Paid', 'Paid' FROM projects AS project ORDER BY project.id;
        INSERT INTO registry_templates (project_id, id, event_type_id, status, source, match_pattern)
            SELECT project.id, template.id, 'evt_Paid', 'active', '{"kind":"mined"}', '{"kind":"text"}'
            FROM projects AS project CROSS JOIN (VALUES ('tpl_A'), ('tpl_B')) AS template(id)
            ORDER BY project.id, template.id;
        INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
            SELECT project_id, id, event_type_id, version,
                jsonb_build_object('template', id, 'version', version, 'origin', 'user',
                    'status', 'active', 'match', '{"kind":"text"}'::jsonb, 'fields', '[]'::jsonb,
                    'tests', '[]'::jsonb, 'source', jsonb_build_object('valid_from_commit', release))
            FROM registry_templates CROSS JOIN (VALUES
                (1, NULL), (2, 'release'), (3, NULL), (4, NULL), (5, NULL)
            ) AS versions(version, release);
        INSERT INTO registry_project_snapshots (project_id, bundle)
            SELECT id, '{}' FROM projects ORDER BY id;
        INSERT INTO registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
            SELECT project_id, template_id, spec.version, snapshot.snapshot_version
            FROM registry_parser_specs AS spec JOIN registry_project_snapshots AS snapshot USING (project_id);
    """)
    return runner, pairs


def visible(db, first, second=4294967295):
    # Exercise the consumer predicate against alternative physical event tuples.
    return db.query(scoped(f"""
        WITH physical(label, project_id, template_id, version, gen, rec_seq, edge) AS (VALUES
            ('replaced',  1, 1, 1, 0, {SEQ}, false),
            ('gap',       1, 1, 1, 0, {SEQ + 1}, false),
            ('live',      1, 1, 2, 0, {SEQ}, false),
            ('other',     1, 2, 1, 0, {SEQ}, false),
            ('edge',      1, 1, 1, 0, {SEQ}, true),
            ('g1',        1, 1, 3, {first}, {SEQ}, false),
            ('max',       1, 1, 3, {first}, {MAX_SEQ}, false),
            ('unexpected',1, 1, 3, {first}, {SEQ + 1}, false),
            ('g2',        1, 1, 4, {second}, {SEQ}, false),
            ('tenant',    2, 3, 1, 0, {SEQ}, false)
        )
        SELECT string_agg(label, ',' ORDER BY label)
        FROM physical AS row
        WHERE row.project_id = 1
          AND (row.gen = 0 OR (NOT row.edge AND EXISTS (
              SELECT FROM event_published_members AS published
              WHERE (published.project_id, published.template_id, published.parser_version,
                     published.generation, published.rec_seq)
                  = (row.project_id, row.template_id, row.version, row.gen, row.rec_seq)
          )))
          AND (row.edge OR NOT EXISTS (
              SELECT FROM event_published_members AS published
              WHERE (published.project_id, published.template_id, published.old_parser_version,
                     published.old_generation, published.rec_seq)
                  = (row.project_id, row.template_id, row.version, row.gen, row.rec_seq)
          ))
    """), API)


def dirty(db, project=1):
    rows = db.query(scoped("""
        SELECT env, minute::text, revision FROM rollup_dirty ORDER BY env, minute
    """, project=project), API)
    return {(env, minute): int(revision)
            for env, minute, revision in (row.split("|") for row in rows.splitlines())}


def verify(db):
    first_members = [member(SEQ, old=(0, 1, "old", MINUTE)), member(MAX_SEQ)]
    opening = scoped(open_sql(1, first_members))
    reordered = scoped(open_sql(1, list(reversed(first_members))))
    first_attempt, replay = db.race(opening, reordered, WORKER, WORKER)
    assert first_attempt == [replay]
    first = int(replay)
    observed = evidence(first, first_members)
    db.query(scoped(open_sql(1, first_members[:1])), WORKER, error="22023")
    db.query(scoped(open_sql(2, [member(4)])), WORKER, error="23505")
    db.query(scoped(open_sql(2, [member(SEQ)], template="tpl_B")), WORKER, error="22023")
    db.query(scoped(open_sql(2, [], version=2, template="tpl_B")), WORKER, error="22023")
    db.query(scoped(open_sql(2, [], template="tpl_B", snapshot=3)), WORKER, error="22023")
    db.query("BEGIN ISOLATION LEVEL REPEATABLE READ; " + opening, WORKER, error="25000")
    assert db.query(scoped("SELECT generation FROM event_pending_generations"), API) == replay
    assert visible(db, first) == "edge,gap,live,other,replaced"
    assert dirty(db) == {}
    print("PASS concurrent open retry, exclusive pending correction, hidden generation", flush=True)

    tenant_open = open_sql(1, [member(SEQ)], project=2)
    db.query(scoped(tenant_open), WORKER, error="42501")
    db.query(scoped(tenant_open, project=2, org=1), WORKER, error="42501")
    db.query(open_sql(3, []), WORKER, error="42501")
    db.query(scoped(open_sql(3, [], project=42), project=42, org=1), WORKER, error="42501")
    for role in (API, "bind_gateway", "bind_loader", "bind_load_dispatcher", "bind_worker_sandbox"):
        db.query(opening, role, error="42501")
        db.query(scoped(publish_sql(first, observed)), role, error="42501")
        db.query(scoped(cas_sql(1, 1)), role, error="42501")
    second_tenant = int(db.query(scoped(tenant_open, project=2), WORKER))
    assert second_tenant != first
    assert db.query(scoped("SELECT generation FROM event_pending_generations", project=2), API) == str(second_tenant)
    assert db.query(scoped("SELECT count(*) FROM event_pending_generations", project=2, org=1), API) == "0"
    assert db.query("SELECT count(*) FROM event_pending_generations", API) == "0"
    db.query(scoped(publish_sql(first, [], project=2), project=2), WORKER, error="P0002")
    db.query(scoped("SELECT * FROM event_generation_members"), API, error="42501")
    db.query(scoped("SELECT * FROM event_published_members"), "bind_loader", error="42501")
    db.query(scoped("UPDATE event_generation_members SET new_env = 'changed'"), WORKER, error="42501")
    db.query(scoped("UPDATE event_generations SET published = true"), WORKER, error="42501")
    db.query(scoped("DELETE FROM rollup_dirty"), WORKER, error="42501")
    db.query(scoped("SELECT event_check_correction_sources(1, 1)"), WORKER, error="42501")
    tenant_observed = evidence(second_tenant, [member(SEQ)], project=2, template=3)
    assert db.query(scoped(publish_sql(second_tenant, tenant_observed, project=2), project=2), WORKER) == "t"
    assert db.query(scoped("SELECT count(*) FROM event_published_members"), API) == "0"
    assert dirty(db) == {} and len(dirty(db, 2)) == 1
    print("PASS tenant identity, cross-tenant and role isolation, manifest mutation denied", flush=True)

    for bad in (observed[:1], [observed[0], observed[0]], [*observed, observed[0]]):
        db.query(scoped(publish_sql(first, bad)), WORKER, error="22023")
    for field, wrong in (("rec_seq", str(SEQ + 1)), ("minute", LATER), ("project_id", 2), ("event_id", 2),
                         ("template_id", 2), ("parser_version", 2), ("gen", second_tenant), ("edge", 1)):
        bad = [observed[0], {**observed[1], field: wrong}]
        db.query(scoped(publish_sql(first, bad)), WORKER, error="22023")
    cutover = scoped(publish_sql(first, observed))
    assert db.query(f"BEGIN; {cutover}; ROLLBACK", WORKER) == "t"
    assert visible(db, first) == "edge,gap,live,other,replaced" and dirty(db) == {}
    first_attempt, replay = db.race(cutover, cutover, WORKER, WORKER)
    assert first_attempt == ["t"] and replay == "f"
    assert visible(db, first) == "edge,g1,gap,live,max,other"
    revision_1 = dirty(db)
    assert revision_1.keys() == {("old", MINUTE), ("new", NEXT)}
    assert db.query(cutover, WORKER) == "f" and dirty(db) == revision_1
    db.query(scoped(publish_sql(first, [observed[0], observed[0]])), WORKER, error="22023")
    print("PASS exact coverage, publish rollback and retry, two templates, two live versions and edge visibility",
          flush=True)

    for wrong in ((first, 1, "new", NEXT), (first, 3, "wrong", NEXT), (0, 1, "old", MINUTE), None):
        db.query(scoped(open_sql(3, [member(SEQ, old=wrong)], version=4)), WORKER, error="22023")
    db.query(scoped(open_sql(3, [member(SEQ + 1, old=(first, 3, "new", NEXT))], version=4)),
             WORKER, error="22023")
    db.query(scoped(open_sql(3, [member(SEQ, old=(first, 3, "new", NEXT))], version=4, template="tpl_B")),
             WORKER, error="22023")
    for invalid in (-1, MAX_SEQ + 1, "1.5"):
        db.query(scoped(open_sql(3, [member(invalid)], version=4)), WORKER, error="23514")
    db.query(scoped(open_sql(3, [member(0), member(0)], version=4)), WORKER, error="23505")
    rolled_back = int(db.query("BEGIN; " + scoped(open_sql(3, [member(0)], version=4)) + "; ROLLBACK", WORKER))
    assert db.query(scoped("SELECT count(*) FROM event_pending_generations"), API) == "0"

    next_members = [member(SEQ, "later", LATER, old=(first, 3, "new", NEXT))]
    second = int(db.query(scoped(open_sql(4, next_members, version=4)), WORKER))
    assert second != rolled_back
    assert visible(db, first, second) == "edge,g1,gap,live,max,other"
    cas = scoped(cas_sql(revision_1["new", NEXT], 1))
    refresh, stale = db.race(scoped(publish_sql(second, evidence(second, next_members, version=4))),
                             cas, WORKER, WORKER)
    assert refresh == ["t"] and stale == "f"
    revision_2 = dirty(db)
    assert revision_1["new", NEXT] != revision_2["new", NEXT]
    assert revision_1["old", MINUTE] == revision_2["old", MINUTE]
    assert visible(db, first, second) == "edge,g2,gap,live,max,other"
    assert db.query(cutover, WORKER) == "f" and dirty(db) == revision_2

    third_members = [member(SEQ, "new", NEXT, old=(second, 4, "later", LATER))]
    third = int(db.query(scoped(open_sql(5, third_members, version=5)), WORKER))
    current_cas = scoped(cas_sql(revision_2["new", NEXT], 1))
    assert db.query(f"BEGIN; {current_cas}; ROLLBACK", WORKER) == "t"
    assert dirty(db) == revision_2
    db.query(scoped(cas_sql(revision_2["new", NEXT], 1), org=2), WORKER, error="42501")
    third_publish = scoped(publish_sql(third, evidence(third, third_members, version=5)))
    claimed, published = db.race(current_cas, third_publish, WORKER, WORKER)
    assert claimed == ["t"] and published == "t"
    revision_3 = dirty(db)
    assert revision_3["new", NEXT] not in (revision_1["new", NEXT], revision_2["new", NEXT])
    assert db.query(current_cas, WORKER) == "f" and dirty(db) == revision_3
    fresh = scoped(cas_sql(revision_3["new", NEXT], 1))
    claimed, duplicate_claim = db.race(fresh, fresh, WORKER, WORKER)
    assert claimed == ["t"] and duplicate_claim == "f" and ("new", NEXT) not in dirty(db)

    db.query("DELETE FROM registry_parser_specs WHERE (project_id, template_id, version) = (1, 'tpl_A', 3)",
             error="23503")
    assert db.query("""
        BEGIN;
        DELETE FROM projects WHERE id = 1;
        SET CONSTRAINTS ALL IMMEDIATE;
        SELECT (SELECT count(*) FROM event_generations WHERE project_id = 1)
             + (SELECT count(*) FROM event_generation_members WHERE project_id = 1)
             + (SELECT count(*) FROM rollup_dirty WHERE project_id = 1);
        ROLLBACK;
    """) == "0"
    assert dirty(db, 2)
    print("PASS positive-source validation, full UInt64, stale CAS and refresh rollback, both lock orders",
          flush=True)


def verify_down(db, runner, pairs):
    owner = "bind_migrator"
    commands = ["BEGIN;"]
    for migration in (ROLLUP_WORKER_MIGRATION, MIGRATION):
        commands.append((MIGRATIONS / f"{migration}.down.sql").read_text())
        commands.append(f"DELETE FROM bind_schema_migrations WHERE filename = '{migration}.up.sql';")
    commands.append("COMMIT;")
    db.query("\n".join(commands), owner)
    assert db.query("""
        SELECT count(*) FROM pg_class WHERE relnamespace = 'public'::regnamespace
          AND (relname LIKE 'event_%' OR relname LIKE 'rollup_dirty%')
    """) == "0"
    assert db.query("""
        SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname LIKE 'event_%'
    """) == "0"
    assert db.query("SELECT count(*) FROM registry_parser_specs") == "20"
    runner["migrate_postgres"](db.url(owner, "bind_test"), pairs)
    assert db.query(scoped("SELECT count(*) FROM event_pending_generations"), API) == "0"
    opened = int(db.query(scoped(open_sql(1, [member(0)])), WORKER))
    assert db.query(scoped(publish_sql(opened, evidence(opened, [member(0)]))), WORKER) == "t"
    assert db.query(scoped("SELECT rec_seq::text FROM event_published_members"), API) == "0"
    print("PASS full migration chain, paired down and runner reapply", flush=True)


if __name__ == "__main__":
    with PinnedPostgres() as postgres:
        version = postgres.query("SHOW server_version_num", database="postgres")
        assert version == "180007", version
        print(postgres.query("SELECT version()", database="postgres"), flush=True)
        runner, pairs = bootstrap(postgres, through=MIGRATION)
        verify(postgres)
        verify_down(postgres, runner, pairs)
