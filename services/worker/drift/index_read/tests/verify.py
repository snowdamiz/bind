#!/usr/bin/env python3
"""Exercise the pinned Mesh drift index reader with real published manifests."""

import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
Postgres = runpy.run_path(str(ROOT / "db/tests/migrations/loader_metadata/verify.py"))["Postgres"]
MIGRATE = runpy.run_path(str(ROOT / "scripts/migrate"))

ORG = "d820d721-10b5-48b7-a2ec-6999edb77c51"
FOREIGN_ORG = "d820d721-10b5-48b7-a2ec-6999edb77c52"
COMMIT = "a" * 40
OLDER = "b" * 40
BLOB = "c" * 40
PATH = "src/commande 'é'.ts"
OLD_PATH = "legacy/orders.ts"
MAX_ID = "18446744073709551615"


def literal(value):
    return "'" + value.replace("'", "''") + "'"


def scoped(db, body, project=71):
    org = ORG if project == 71 else FOREIGN_ORG
    return db.query(f"""
        BEGIN;
        SET LOCAL bind.org_id = '{org}';
        SET LOCAL bind.project_id = '{project}';
        {body}
        COMMIT;
    """, role="bind_worker")


def index_file(db, path, sites, *, project=71, version=2):
    return int(scoped(db, f"""
        SELECT public.record_repo_file_index({project}, 901, {literal(path)}, '{BLOB}',
            decode('01', 'hex'), {version}, 'ts', {sites});
    """, project))


def publish(db, commit, files, *, project=71, version=2):
    scoped(db, f"""
        INSERT INTO public.repo_snapshots (project_id, repo_id, commit_sha, extractor_version, file_index_ids)
        VALUES ({project}, 901, '{commit}', {version}, ARRAY{files}::bigint[]);
    """, project)


def site(number, message):
    return json.dumps(dict(site_id=number, line=3, end_line=3, column=2, symbol="completeOrder",
                           logger="logger.info", sink_chain=[], recognized_by="bound", level=9,
                           kind="text", skeleton=[{"lit": message}], holes=[], payload_keys=[],
                           skeleton_hash=MAX_ID, completeness="full", flags=[]))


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
        INSERT INTO public.organizations (id, slug, name) VALUES
            ('{ORG}', 'visible', 'Visible'), ('{FOREIGN_ORG}', 'foreign', 'Foreign');
        INSERT INTO public.projects (id, org_id, slug, name) OVERRIDING SYSTEM VALUE VALUES
            (71, '{ORG}', 'drift', 'Drift'), (72, '{FOREIGN_ORG}', 'drift', 'Foreign Drift');
        INSERT INTO public.project_repositories (project_id, repo_id) VALUES (71, 901), (72, 901), (72, 902);
    """)


def verify(db, executable):
    provision(db)
    one = site(MAX_ID, "order complete")
    two = site("2", "payment settled")
    file_index = index_file(db, PATH, literal(f"[{one},{two}]") + "::jsonb")
    zero_calls = index_file(db, "src/silent.ts", "'[]'::jsonb")
    foreign = index_file(db, PATH, literal(f"[{site(MAX_ID, 'foreign order')}]") + "::jsonb", project=72)
    oversized = index_file(db, "src/dense.ts", f"""(
        SELECT jsonb_agg({literal(two)}::jsonb || jsonb_build_object('site_id', id::text))
        FROM generate_series(1, 1025) AS id
    )""")
    large_body = index_file(db, "src/large.ts", f"""jsonb_build_array({literal(two)}::jsonb ||
        jsonb_build_object('skeleton', jsonb_build_array(jsonb_build_object('lit', repeat('x', 790000)))))""")
    prior_site = json.loads(site(MAX_ID, "order complete "))
    prior_site.update(skeleton=[{"lit": "order complete "}, {"hole": 0}],
                      holes=[{"n": 0, "expr": "order.amount", "type_hint": "float"}], skeleton_hash="20")
    prior_index = index_file(db, OLD_PATH, literal(json.dumps([prior_site])) + "::jsonb")
    publish(db, COMMIT, [file_index, zero_calls, oversized, large_body])
    publish(db, OLDER, [zero_calls, prior_index])
    publish(db, COMMIT, [foreign], project=72)

    def settings(**overrides):
        return os.environ | dict(DATABASE=db.url("bind_worker", "bind_test"), ORG=ORG, PROJECT="71", REPO="901",
                                 COMMIT=COMMIT, VERSION="2", EPOCH="0", PATHS=json.dumps([PATH])) | overrides

    def read(**overrides):
        return json.loads(subprocess.check_output([executable], env=settings(**overrides), timeout=10))

    result = read(PATHS=json.dumps(["src/silent.ts", "src/new.ts", PATH]))
    assert result["status"] == "read", result
    empty, missing, indexed = result["files"]
    assert empty == dict(path="src/silent.ts", blob_sha=BLOB, language="ts", callsites=[]), empty
    assert missing == dict(path="src/new.ts"), missing
    assert indexed["path"] == PATH and indexed["blob_sha"] == BLOB and indexed["language"] == "ts", indexed
    assert [row["site_id"] for row in indexed["callsites"]] == ["2", MAX_ID], indexed
    assert all(row["skeleton_hash"] == MAX_ID and row["variant_of"] is None for row in indexed["callsites"])
    assert indexed["callsites"][1]["skeleton"] == [{"lit": "order complete"}], indexed
    assert read(COMMIT=OLDER)["files"] == [dict(path=PATH)]
    assert read(VERSION="1") == {"status": "missing"}
    assert read(COMMIT="d" * 40) == {"status": "missing"}
    assert read(PROJECT="72", ORG=FOREIGN_ORG)["files"][0]["callsites"][0]["skeleton"] == [{"lit": "foreign order"}]
    assert read(PROJECT="72") == read(ORG=FOREIGN_ORG) == read(REPO="902") == {"status": "unverified"}
    assert read(DATABASE=db.url("bind_test_admin", "bind_test")) == {"status": "unverified"}
    findings = read(OLD_PATH=OLD_PATH, OLD_COMMIT=OLDER)["findings"]
    assert ["field_removed", "warning"] in findings and ["callsite_added", "info"] in findings, findings
    assert all(kind != "callsite_removed" for kind, _ in findings), findings
    print("PASS real indexed base and head decode and classify a renamed file", flush=True)
    for paths in ([PATH, PATH], [], [f"src/{i}.ts" for i in range(65)], ["../src/x.ts"], ["a" * 4097]):
        assert read(PATHS=json.dumps(paths))["status"] == "error", paths
    for path in ("src/dense.ts", "src/large.ts"):
        assert read(PATHS=json.dumps([PATH, path])) == {"status": "too_large"}
    print("PASS exact manifest, path order, zero-call versus unindexed files, tenant scope and output bounds", flush=True)

    with subprocess.Popen(db.psql("bind_test_admin", "bind_test"), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as locker:
        locker.stdin.write("BEGIN; LOCK public.callsites IN ACCESS EXCLUSIVE MODE;\n\\echo locked\n")
        locker.stdin.flush()
        assert locker.stdout.readline().strip() == "locked"
        try:
            with subprocess.Popen([executable], env=settings(), stdout=subprocess.PIPE) as reading:
                deadline = time.monotonic() + 3
                waiting = "0"
                while time.monotonic() < deadline and waiting == "0":
                    waiting = db.query("""SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock'
                        AND usename = 'bind_worker' AND query LIKE '%WITH manifest AS MATERIALIZED%'""")
                    if waiting == "0":
                        time.sleep(0.01)
                assert waiting == "1", "reader never reached the index query"
                scoped(db, """SELECT public.deletion_append_request(71, gen_random_uuid(),
                    '{"kind":"record_ids"}', ARRAY[123]::public.event_rec_seq[]);""")
                locker.stdin.write("COMMIT;\n")
                locker.stdin.flush()
                stdout, _ = reading.communicate(timeout=5)
                assert reading.returncode == 0 and json.loads(stdout) == {"status": "unverified"}, stdout
        finally:
            locker.stdin.write("\\q\n")
            locker.stdin.flush()
    assert read() == {"status": "unverified"}
    assert read(EPOCH="1")["status"] == "read"
    scoped(db, """SELECT public.deletion_append_request(71, gen_random_uuid(),
        '{"kind":"project"}', ARRAY[]::public.event_rec_seq[]);""")
    assert read(EPOCH="2") == {"status": "unverified"}
    print("PASS in-flight deletion epoch invalidation, replay with current epoch and deleted-project denial", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-drift-index-read-") as scratch:
        work = Path(scratch)
        fixture = work / "fixture"
        fixture.mkdir()
        shutil.copy(HERE / "main.mpl.in", fixture / "main.mpl")
        (fixture / "mesh.toml").write_text(f"""[package]
name = "drift-index-read-gate"
version = "0.1.0"

[dependencies]
bind-drift-index-read = {{ path = {json.dumps(str(HERE.parent))} }}
bind-drift-analysis = {{ path = {json.dumps(str(HERE.parent.parent / "analysis"))} }}
""")
        executable = work / "gate"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", fixture, "-o", executable],
                       cwd=work, check=True, timeout=120)
        with Postgres(work) as db:
            verify(db, executable)


if __name__ == "__main__":
    main()
