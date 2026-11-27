#!/usr/bin/env python3
"""Run the checked search_code tool on a disposable PostgreSQL index."""

import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[5]
PACKAGE = HERE.parent
Postgres = runpy.run_path(str(ROOT / "db/tests/migrations/loader_metadata/verify.py"))["Postgres"]
MIGRATE = runpy.run_path(str(ROOT / "scripts/migrate"))

ORG = "90000000-0000-4000-8000-000000000010"
FOREIGN_ORG = "90000000-0000-4000-8000-000000000011"
USER = "90000000-0000-4000-8000-000000000012"
FOREIGN_USER = "90000000-0000-4000-8000-000000000013"
THREAD = "90000000-0000-4000-8000-000000000014"
OTHER_THREAD = "90000000-0000-4000-8000-000000000015"
PROJECT = 101
FOREIGN = 102
EMPTY = 103
REPO = 701
OLD = "a" * 40
SHA = "b" * 40
FOREIGN_SHA = "c" * 40
EXACT_PATH = "src/Order #?é%25.ts"
NO_SCOPE = {"code": "chat_scope_denied"}


def sql_text(value):
    return "'" + value.replace("'", "''") + "'"


def provision(db):
    db.query("""
        CREATE ROLE bind_migrator LOGIN NOBYPASSRLS;
        CREATE ROLE bind_api LOGIN NOBYPASSRLS;
        CREATE ROLE bind_worker LOGIN NOBYPASSRLS;
        CREATE ROLE bind_gateway LOGIN NOBYPASSRLS;
        CREATE ROLE bind_loader LOGIN NOBYPASSRLS;
        CREATE ROLE bind_worker_sandbox LOGIN NOBYPASSRLS;
        CREATE ROLE ops_agent LOGIN NOBYPASSRLS;
    """, database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    MIGRATE["migrate_postgres"](db.url("bind_migrator", "bind_test"), MIGRATE["postgres_pairs"]())
    db.query(f"""
        GRANT SELECT ON public.projects, public.memberships TO bind_api;
        INSERT INTO public.organizations (id, slug, name) VALUES
            ('{ORG}', 'visible', 'Visible'), ('{FOREIGN_ORG}', 'foreign', 'Foreign');
        INSERT INTO public.users (id) VALUES ('{USER}'), ('{FOREIGN_USER}');
        INSERT INTO public.memberships (org_id, user_id, role) VALUES
            ('{ORG}', '{USER}', 'member'), ('{FOREIGN_ORG}', '{FOREIGN_USER}', 'owner');
        INSERT INTO public.projects (id, org_id, slug, name) OVERRIDING SYSTEM VALUE VALUES
            ({PROJECT}, '{ORG}', 'code', 'Code'),
            ({FOREIGN}, '{FOREIGN_ORG}', 'code', 'Foreign Code'),
            ({EMPTY}, '{ORG}', 'empty', 'Empty');
        INSERT INTO public.chat_threads (project_id, user_id, id, first_request_id) VALUES
            ({PROJECT}, '{USER}', '{THREAD}', gen_random_uuid()),
            ({EMPTY}, '{USER}', '{THREAD}', gen_random_uuid()),
            ({FOREIGN}, '{FOREIGN_USER}', '{OTHER_THREAD}', gen_random_uuid());
        INSERT INTO public.project_repositories (project_id, repo_id) VALUES
            ({PROJECT}, {REPO}), ({FOREIGN}, {REPO});
        INSERT INTO public.registry_event_types (project_id, id, name) VALUES
            ({PROJECT}, 'evt_Order', 'order.completed'), ({FOREIGN}, 'evt_Order', 'order.completed');
        INSERT INTO public.registry_templates (project_id, id, event_type_id, status, source, match_pattern) VALUES
            ({PROJECT}, 'tpl_Order', 'evt_Order', 'active', '{{"kind":"callsite"}}', '{{"kind":"text"}}'),
            ({FOREIGN}, 'tpl_Order', 'evt_Order', 'active', '{{"kind":"callsite"}}', '{{"kind":"text"}}');
    """)


def worker(db, statement, *, project=PROJECT):
    org = FOREIGN_ORG if project == FOREIGN else ORG
    return db.query(f"""
        BEGIN;
        SET LOCAL bind.project_id = '{project}';
        SET LOCAL bind.org_id = '{org}';
        {statement}
        COMMIT;
    """, role="bind_worker")


def site(line, text, *, symbol="enclosingOrder", expr=None):
    return dict(site_id=str(line), line=line, end_line=line, column=2, symbol=symbol, logger="logger.info",
                sink_chain=[], recognized_by="bound", kind="text", skeleton=[{"lit": text}],
                holes=[] if expr is None else [{"expr": expr, "origin": "argument"}],
                payload_keys=[{"key": "hiddenPayloadKey"}], skeleton_hash="18446744073709551615",
                completeness="full", flags=[])


def file_index(db, path, sites, *, project=PROJECT):
    sha = hashlib.sha1(path.encode()).hexdigest()
    return int(worker(db, f"""
        SELECT public.record_repo_file_index({project}, {REPO}, {sql_text(path)},
            '{sha}', decode('01', 'hex'), 1, 'ts', {sql_text(json.dumps(sites))}::jsonb);
    """, project=project))


def publish(db, sha, ids, owner, name, *, project=PROJECT):
    worker(db, f"""
        INSERT INTO public.repo_snapshots (project_id, repo_id, commit_sha, extractor_version, file_index_ids)
            VALUES ({project}, {REPO}, '{sha}', 1, ARRAY{ids}::bigint[]);
        INSERT INTO public.chat_code_repo_heads (project_id, repo_id, commit_sha, extractor_version, owner_name, repo_name)
            VALUES ({project}, {REPO}, '{sha}', 1, {sql_text(owner)}, {sql_text(name)});
    """, project=project)


def now(db):
    return int(db.query("SELECT (extract(epoch FROM clock_timestamp()) * 1000000000)::bigint"))


def seed(db):
    old = file_index(db, "src/stale.ts", [site(1, "stale only")])
    publish(db, OLD, [old], "acme", "old-name")
    old_cutoff = now(db)

    main = file_index(db, EXACT_PATH, [
        site(9, "Payment [literal].\nnext", expr="order.total()"), site(10, "second site"),
    ])
    bulk = file_index(db, "bulk/many.ts", [site(line, "cap marker " + "a" * 300) for line in range(1, 26)])
    nested = file_index(db, "src/nested/x%_1.ts", [site(6, "cap marker", symbol="anotherSymbol")])
    file_index(db, "src/unpublished.ts", [site(5, "unpublished only")])
    worker(db, f"""
        INSERT INTO public.chat_code_names (project_id, repo_id, file_index_id, kind, name, line, "column") VALUES
            ({PROJECT}, {REPO}, {main}, 'import', 'ImportOnly', 1, 1),
            ({PROJECT}, {REPO}, {main}, 'callee', 'runOrder', 17, 3),
            ({PROJECT}, {REPO}, {nested}, 'callee', 'runOrderExtra', 19, 3);
        INSERT INTO public.chat_code_template_sites (project_id, template_id, repo_id, file_index_id, site_id)
            VALUES ({PROJECT}, 'tpl_Order', {REPO}, {main}, 9);
    """)
    publish(db, SHA, [main, bulk, nested], "acme", "order-code")
    unpublished_event_cutoff = now(db)

    foreign = file_index(db, "src/foreign-only.ts", [site(5, "Payment [literal]. foreign canary")], project=FOREIGN)
    worker(db, f"""
        INSERT INTO public.chat_code_template_sites (project_id, template_id, repo_id, file_index_id, site_id)
            VALUES ({FOREIGN}, 'tpl_Order', {REPO}, {foreign}, 5);
        INSERT INTO public.chat_code_names (project_id, repo_id, file_index_id, kind, name, line, "column") VALUES
            ({FOREIGN}, {REPO}, {foreign}, 'import', 'ImportOnly', 1, 1),
            ({FOREIGN}, {REPO}, {foreign}, 'callee', 'runOrder', 5, 3);
    """, project=FOREIGN)
    publish(db, FOREIGN_SHA, [foreign], "different", "foreign", project=FOREIGN)
    db.query(f"""
        INSERT INTO public.registry_parser_specs (project_id, template_id, event_type_id, version, spec, published_at)
        SELECT project, 'tpl_Order', 'evt_Order', 1,
            '{{"template":"tpl_Order","version":1,"origin":"user","status":"active","match":{{}},"fields":[],"tests":[]}}',
            clock_timestamp()
        FROM (VALUES ({PROJECT}), ({FOREIGN})) projects(project);
    """)
    return old_cutoff, unpublished_event_cutoff


def verify(db, executable):
    provision(db)
    old_cutoff, unpublished_event_cutoff = seed(db)
    env = dict(FIXTURE_DATABASE_URL=db.url("bind_api", "bind_test"), FIXTURE_PROJECT=str(PROJECT),
               FIXTURE_ORG=ORG, FIXTURE_USER=USER, FIXTURE_THREAD=THREAD, FIXTURE_CUTOFF_NS=str(now(db)))

    def search(kind, query, *, scope=None, **args):
        arguments = json.dumps(dict(kind=kind, query=query, **args))
        return json.loads(subprocess.check_output([executable], cwd=executable.parent, text=True, timeout=8,
                          env=os.environ | env | (scope or {}) | {"FIXTURE_ARGUMENTS": arguments}))

    initial = search("text", "[LITERAL].", include_snippet=True)
    link = f"https://github.com/acme/order-code/blob/{SHA}/src/Order%20%23%3F%C3%A9%2525.ts#L9"
    exact = {"path": EXACT_PATH, "line": 9, "preview": "Payment [literal]. next", "commit_sha": SHA, "permalink": link}
    assert initial == {"hits": [exact], "snippet_status": "unavailable", "snippet_candidate_count": 1}, initial
    assert search("text", "order.total()")["hits"] == [exact]
    assert search("text", ".*")["hits"] == []
    assert search("text", "hiddenPayloadKey")["hits"] == []
    assert search("text", "logger.info")["hits"] == []
    assert search("text", "stale only")["hits"] == []
    assert search("text", "unpublished only")["hits"] == []
    old = search("text", "stale only", scope={"FIXTURE_CUTOFF_NS": str(old_cutoff)})["hits"]
    assert len(old) == 1 and old[0]["commit_sha"] == OLD and "/old-name/blob/" in old[0]["permalink"], old

    assert [hit["line"] for hit in search("symbol", "enclosingOrder", path_glob="src/**")["hits"]] == [9, 10]
    assert [(hit["path"], hit["line"]) for hit in search("symbol", "ImportOnly")["hits"]] == [(EXACT_PATH, 1)]
    assert [(hit["path"], hit["line"]) for hit in search("callers", "runOrder")["hits"]] == [(EXACT_PATH, 17)]
    assert search("callers", "run")["hits"] == []
    for key in ("evt_Order", "tpl_Order", "order.completed"):
        assert search("event", key)["hits"] == [exact]
    assert search("event", "evt_Order", scope={"FIXTURE_CUTOFF_NS": str(unpublished_event_cutoff)})["hits"] == []
    assert search("event", "tpl_Order", scope={"FIXTURE_CUTOFF_NS": str(unpublished_event_cutoff)})["hits"] == [exact]
    print("PASS literal text and holes, exact symbols/imports/callees, event/template joins and turn cutoff")

    capped = search("text", "cap marker", include_snippet=True)
    assert [hit["line"] for hit in capped["hits"]] == list(range(1, 21)), capped
    assert all(len(hit["preview"]) == 240 for hit in capped["hits"])
    assert capped["snippet_status"] == "unavailable" and capped["snippet_candidate_count"] == 3
    assert all("snippet" not in hit for hit in capped["hits"])
    assert search("text", "missing", include_snippet=True) == {
        "hits": [], "snippet_status": "no_hits", "snippet_candidate_count": 0,
    }
    assert search("text", "cap marker")["snippet_status"] == "not_requested"
    assert search("text", "payment", path_glob="src/**/Order*.ts")["hits"] == [exact]
    assert search("text", "payment", path_glob="src/*/*.ts")["hits"] == []
    nested = search("text", "cap marker", path_glob="src/**/x%_?.ts")["hits"]
    assert [hit["path"] for hit in nested] == ["src/nested/x%_1.ts"], nested
    for invalid in ("../*.ts", "/src/**", "src/***/x.ts", "src//*.ts", "src/[ab].ts",
                    "src/(a|b).ts", "src/{a,b}.ts", "src\\*.ts", "https://other.example/x"):
        assert search("text", "payment", path_glob=invalid) == {"code": "invalid_code_path_glob"}, invalid
    assert search("regex", ".*") == {"code": "invalid_argument"}
    assert search("text", "q" * 513) == {"code": "invalid_argument"}
    assert search("text", "payment", path_glob="a" * 513) == {"code": "invalid_argument"}
    assert search("text", "payment", url="https://other.example/") == {"code": "unknown_argument"}
    print("PASS deterministic 20-hit limit, 3 snippet candidates, exact URL encoding and strict path globbing")

    assert search("text", "payment", scope={"FIXTURE_PROJECT": str(EMPTY)}) == {
        "code": "no_code_repository", "message": "This project has no connected repository.",
    }
    assert search("text", "payment", scope={"FIXTURE_THREAD": OTHER_THREAD}) == NO_SCOPE
    assert search("text", "payment", scope={"FIXTURE_PROJECT": str(FOREIGN), "FIXTURE_ORG": FOREIGN_ORG}) == NO_SCOPE
    assert search("text", "payment", scope={"FIXTURE_ORG": FOREIGN_ORG}) == NO_SCOPE
    foreign_scope = dict(FIXTURE_PROJECT=str(FOREIGN), FIXTURE_ORG=FOREIGN_ORG,
                         FIXTURE_USER=FOREIGN_USER, FIXTURE_THREAD=OTHER_THREAD)
    for kind, query in (("text", "payment"), ("symbol", "ImportOnly"), ("callers", "runOrder"), ("event", "evt_Order")):
        hits = search(kind, query, scope=foreign_scope)["hits"]
        assert [hit["path"] for hit in hits] == ["src/foreign-only.ts"], hits
    assert db.query("SELECT count(*) FROM public.chat_search_code(101, 9223372036854775807, 'text', 'payment', '')",
                    role="bind_api") == "0"
    db.query("SELECT * FROM public.callsites", role="bind_api", error="42501")
    db.query("SELECT * FROM public.chat_code_names", role="bind_api", error="42501")
    db.query("DELETE FROM public.chat_code_repo_heads", role="bind_worker", error="42501")
    db.query("REVOKE EXECUTE ON FUNCTION public.chat_search_code(bigint, bigint, text, text, text) FROM bind_api")
    assert search("text", "payment") == {"code": "code_search_unavailable"}
    db.query("GRANT EXECUTE ON FUNCTION public.chat_search_code(bigint, bigint, text, text, text) TO bind_api")
    worker(db, f"""
        SELECT public.deletion_append_request({PROJECT}, gen_random_uuid(), '{{"kind":"record_ids"}}',
            ARRAY[124]::public.event_rec_seq[]);
    """)
    assert search("text", "payment")["hits"] == [exact]
    worker(db, f"""
        SELECT public.deletion_append_request({PROJECT}, gen_random_uuid(), '{{"kind":"project"}}',
            ARRAY[]::public.event_rec_seq[]);
    """)
    assert search("text", "payment") == NO_SCOPE
    db.query(f"DELETE FROM public.memberships WHERE org_id = '{FOREIGN_ORG}' AND user_id = '{FOREIGN_USER}'")
    assert search("event", "evt_Order", scope=foreign_scope) == NO_SCOPE
    print("PASS missing repository, tenant/thread fences, fixed database failure and deletion authority on "
          + db.query("SHOW server_version"))

    migrations = ROOT / "db/migrations/postgres"
    down, = migrations.glob("*_chat_code_search.down.sql")
    before = db.query("SELECT count(*) FROM public.callsites")
    subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f", down, "-c",
                    f"DELETE FROM bind_schema_migrations WHERE filename = '{down.name.replace('.down.', '.up.')}'"],
                   check=True, timeout=20)
    assert db.query("SELECT to_regclass('public.chat_code_repo_heads') IS NULL") == "t"
    assert db.query("SELECT count(*) FROM public.callsites") == before
    MIGRATE["migrate_postgres"](db.url("bind_migrator", "bind_test"), MIGRATE["postgres_pairs"]())
    assert db.query("SELECT count(*) FROM public.chat_code_repo_heads") == "0"
    assert db.query("SELECT count(*) FROM public.callsites") == before
    print("PASS search migration rollback and reapply preserve the call-site index")


def main():
    with TemporaryDirectory(prefix="bind-chat-search-code-") as tmp:
        work = Path(tmp)
        fixture = work / "fixture"
        shutil.copytree(HERE / "fixture", fixture)
        # The pinned test runner copies nested .mpl files into its parent package.
        (fixture / "main.mpl.in").rename(fixture / "main.mpl")
        manifest = fixture / "mesh.toml"
        manifest.write_text(manifest.read_text().replace('"../.."', json.dumps(str(PACKAGE)))
                            .replace('"../../.."', json.dumps(str(PACKAGE.parent))))
        executable = work / "gate"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", fixture, "-o", executable],
                       cwd=work, check=True, timeout=120)
        with Postgres(work) as db:
            verify(db, executable)


if __name__ == "__main__":
    main()
