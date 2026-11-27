#!/usr/bin/env python3
"""Run the native T9.1 service mapper against disposable PostgreSQL."""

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
POSTGRES = runpy.run_path(str(ROOT / "db/tests/migrations/loader_metadata/verify.py"))["Postgres"]
MIGRATE = runpy.run_path(str(ROOT / "scripts/migrate"))
ORG = "d820d721-10b5-48b7-a2ec-6999edb77c51"
OTHER_ORG = "d820d721-10b5-48b7-a2ec-6999edb77c52"
HEAD, BASE, MERGE_BASE = (digit * 40 for digit in "abc")
UNVERIFIED = {"status": "unverified"}


def provision(db):
    roles = ("bind_migrator", "bind_api", "bind_worker", "bind_gateway", "bind_loader",
             "bind_worker_sandbox", "ops_agent")
    db.query(";".join(f"CREATE ROLE {role} LOGIN NOBYPASSRLS" for role in roles), database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    MIGRATE["migrate_postgres"](db.url("bind_migrator", "bind_test"), MIGRATE["postgres_pairs"]())
    db.query(f"""
        INSERT INTO public.organizations (id, slug, name) VALUES
            ('{ORG}', 'one', 'First'), ('{OTHER_ORG}', 'two', 'Second');
        INSERT INTO public.projects (id, org_id, slug, name) OVERRIDING SYSTEM VALUE VALUES
            (71, '{ORG}', 'east', 'East'), (72, '{OTHER_ORG}', 'other', 'Other'), (73, '{ORG}', 'west', 'West');
        INSERT INTO public.project_repositories (project_id, repo_id)
            VALUES (71, 901), (71, 903), (71, 904), (71, 905), (72, 901), (72, 902), (73, 901);
        INSERT INTO public.services (project_id, repo_id, service_id, include_globs, exclude_globs) VALUES
            (71, 901, 'mobile', ARRAY['apps/mobile/**', 'packages/logger/**'], ARRAY['**/__generated__/**']),
            (71, 901, 'checkout', ARRAY['apps/checkout/**', 'packages/logger/**'],
                ARRAY['**/__generated__/**', '**/*.test.ts']),
            (71, 901, 'observer', ARRAY['apps/checkout/café?.ts'], '{{}}'),
            (71, 901, 'quiet', ARRAY['tools/**'], '{{}}'),
            (71, 904, 'other-repo', ARRAY['**'], '{{}}'),
            (71, NULL, 'unapplied', ARRAY['**'], '{{}}'),
            (72, 901, 'checkout', ARRAY['secret/**'], '{{}}'),
            (72, 902, 'unlinked', ARRAY['**'], '{{}}'),
            (73, 901, 'same-org', ARRAY['**'], '{{}}');
    """)


def change(filename, status="modified", previous=""):
    return dict(filename=filename, status=status, previous_filename=previous)


def mapped(kind, *, base=None, head=None):
    return dict(kind=kind, base=base, head=head)


def verify(db, executable, work):
    provision(db)
    path = work / "changes.json"

    def settings(files, **overrides):
        path.write_text(json.dumps(files), encoding="utf-8")
        return os.environ | dict(DATABASE=db.url("bind_worker", "bind_test"), ORG=ORG,
                                 HEAD=HEAD, BASE=BASE, MERGE_BASE=MERGE_BASE, HEAD_REPO="990",
                                 FILES=str(path)) | overrides

    def read(files, **overrides):
        return json.loads(subprocess.check_output([executable], env=settings(files, **overrides), timeout=20))

    checkout = "apps/checkout/"
    mobile = "apps/mobile/"
    shared = "packages/logger/"
    unicode_path = checkout + "café界.ts"
    unicode_old = checkout + "ancienne 'é'.ts"
    changes = [
        change(shared + "sink.mjs"),
        change(unicode_path, "renamed", unicode_old),
        change(mobile + "moved.swift", "renamed", checkout + "moved.ts"),
        change(checkout + "into.ts", "renamed", checkout + "into.test.ts"),
        change(checkout + "out.test.ts", "renamed", checkout + "out.ts"),
        change(checkout + "__generated__/artifact.ts"),
        change(checkout + "README.md"),
        change(checkout + "manifest.ts", "renamed", checkout + "manifest.json"),
        change(checkout + "switched.md", "renamed", checkout + "switched.ts"),
        change(checkout + "Vendor/bundle.js"),
        change(checkout + "copy.ts", "copied", shared + "sink.mjs"),
        change(checkout + "bare-copy.cts", "copied"),
        change(checkout + "added.tsx", "added"),
        change(checkout + "removed.jsx", "removed"),
        change("secret/tenant.ts"),
        change("outside/mapped.ts", "changed"),
    ]

    result = read(changes)
    assert result == read(list(reversed(changes))), result
    assert {key: value for key, value in result.items() if key != "services"} == dict(
        status="scoped", deletion_epoch=0, origin=901, installation=701, pull=42, project=71,
        base_repo=901, head_repo=990, base=BASE, merge_base=MERGE_BASE, head=HEAD, expected_head=HEAD), result
    assert result["services"] == [
        dict(service_id="checkout", files=[
            mapped("added", head=checkout + "added.tsx"),
            mapped("added", head=checkout + "bare-copy.cts"),
            mapped("renamed", base=unicode_old, head=unicode_path),
            mapped("added", head=checkout + "copy.ts"),
            mapped("added", head=checkout + "into.ts"),
            mapped("added", head=checkout + "manifest.ts"),
            mapped("removed", base=checkout + "out.ts"),
            mapped("removed", base=checkout + "removed.jsx"),
            mapped("removed", base=checkout + "switched.ts"),
            mapped("removed", base=checkout + "moved.ts"),
            mapped("modified", base=shared + "sink.mjs", head=shared + "sink.mjs"),
        ]),
        dict(service_id="mobile", files=[
            mapped("added", head=mobile + "moved.swift"),
            mapped("modified", base=shared + "sink.mjs", head=shared + "sink.mjs"),
        ]),
        dict(service_id="observer", files=[mapped("added", head=unicode_path)]),
    ], result
    print("PASS pinned fork, Unicode path order, each rename side, ignores, copies and overlapping shared dependencies",
          flush=True)

    assert read(changes, ORG=OTHER_ORG, PROJECT="72")["services"] == [
        dict(service_id="checkout", files=[mapped("modified", base="secret/tenant.ts", head="secret/tenant.ts")])]
    assert [entry["service_id"] for entry in read(changes[:-1], PROJECT="73")["services"]] == ["same-org"]
    assert read(changes, PROJECT="72") == read(changes, ORG=OTHER_ORG) == read(changes, REPO="902") == UNVERIFIED
    assert read(changes, DATABASE=db.url("bind_test_admin", "bind_test")) == UNVERIFIED
    assert read(changes, REPO="903")["services"] == []
    assert read([change(checkout + "new.ts")], REPO="904")["services"] == [
        dict(service_id="other-repo", files=[mapped("modified", base=checkout + "new.ts", head=checkout + "new.ts")])]
    assert read([change(checkout + "README.md")])["services"] == []
    assert read([], HEAD_REPO="", MERGE_BASE="")["head_repo"] is None
    assert read([], HEAD_REPO="", MERGE_BASE="")["merge_base"] is None
    for override in (dict(PULL_REPO="904"), dict(PULL_INSTALLATION="702"), dict(BASE_REPO="904"),
                     dict(EXPECTED_HEAD=BASE), dict(EXPECTED_HEAD=""), dict(HEAD_REPO="0"),
                     dict(MERGE_BASE="invalid")):
        assert "scope identity" in read(changes, **override)["reason"], override
    print("PASS exact org, project, linked repository and grant, RLS role, empty mapping, and pinned revisions", flush=True)

    for status in ("changed", "unchanged"):
        assert "unsupported GitHub status" in read([change(checkout + "ambiguous.ts", status)])["reason"]
    assert "changed-file history" in read([change(checkout + "missing.ts", "renamed")])["reason"]
    assert "duplicate drift base" in read([change(checkout + "new.ts", "renamed", unicode_path),
                                          change(unicode_path)])["reason"]
    assert "file count" in read([], FILE_COUNT="1")["reason"]
    long_source = checkout + ("x" * 250 + "/") * 5 + "tail.ts"
    assert "glob path limit" in read([change(long_source)])["reason"]
    db.query("""
        INSERT INTO public.services (project_id, repo_id, service_id, include_globs) VALUES
            (71, 905, 'invalid-glob', ARRAY['src/[ab].ts']);
    """)
    assert "Invalid repository glob" in read([], REPO="905")["reason"]
    db.query("UPDATE public.services SET include_globs = array_fill('**'::public.repo_relative_path, ARRAY[513]) "
             "WHERE project_id = 71 AND repo_id = 905")
    assert "mappings exceed" in read([], REPO="905")["reason"]
    db.query("DELETE FROM public.services WHERE project_id = 71 AND repo_id = 905")
    db.query("""
        INSERT INTO public.services (project_id, repo_id, service_id, include_globs)
        SELECT 71, 905, 'scope-' || n::text, ARRAY['**']::public.repo_relative_path[]
        FROM generate_series(1, 513) n;
    """)
    assert "mappings exceed" in read([], REPO="905")["reason"]
    db.query("DELETE FROM public.services WHERE project_id = 71 AND repo_id = 905 AND service_id NOT IN "
             "('scope-1', 'scope-2', 'scope-3', 'scope-4', 'scope-5')")
    cap = [change(f"src/{n:04}.mts") for n in range(3000)]
    assert "assignment limit" in read(cap, REPO="905")["reason"]
    db.query("DELETE FROM public.services WHERE project_id = 71 AND repo_id = 905 AND service_id = 'scope-5'")
    assert all(len(entry["files"]) == 3000 for entry in read(cap, REPO="905")["services"])
    assert "file count" in read(cap + [change("src/overflow.ts")], REPO="905")["reason"]
    db.query("UPDATE public.services SET include_globs = array_fill('**'::public.repo_relative_path, ARRAY[512]) "
             "WHERE project_id = 71 AND repo_id = 905")
    assert "work limit" in read(cap, REPO="905")["reason"]
    db.query("UPDATE public.services SET include_globs = "
             "array_fill(repeat('x', 1024)::public.repo_relative_path, ARRAY[512]) "
             "WHERE project_id = 71 AND repo_id = 905")
    assert "mappings exceed" in read([], REPO="905")["reason"]
    print("PASS explicit failure for unrepresentable changes, invalid mappings and breached input or output bounds", flush=True)

    def append_deletion(kind, ids=""):
        db.query(f"""
            BEGIN;
            SET LOCAL bind.org_id = '{ORG}';
            SET LOCAL bind.project_id = '71';
            SELECT public.deletion_append_request(71, gen_random_uuid(), '{{"kind":"{kind}"}}',
                ARRAY[{ids}]::public.event_rec_seq[]);
            COMMIT;
        """, role="bind_worker")

    with subprocess.Popen(db.psql("bind_test_admin", "bind_test"), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as locker:
        locker.stdin.write("BEGIN; LOCK public.services IN ACCESS EXCLUSIVE MODE;\n\\echo locked\n")
        locker.stdin.flush()
        assert locker.stdout.readline().strip() == "locked"
        try:
            with subprocess.Popen([executable], env=settings(changes), stdout=subprocess.PIPE) as reading:
                deadline = time.monotonic() + 1.5
                while time.monotonic() < deadline:
                    if db.query("""
                        SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock'
                        AND usename = 'bind_worker' AND query LIKE '%WITH authorized AS MATERIALIZED%'
                    """) == "1":
                        break
                    time.sleep(0.01)
                else:
                    raise AssertionError("mapping reader never reached the blocked mapping query")
                append_deletion("record_ids", "123")
                locker.stdin.write("COMMIT;\n")
                locker.stdin.flush()
                stdout, _ = reading.communicate(timeout=5)
                assert reading.returncode == 0 and json.loads(stdout) == UNVERIFIED, stdout
        finally:
            locker.stdin.write("\\q\n")
            locker.stdin.flush()
    assert read(changes) == (result | {"deletion_epoch": 1})
    assert read([], REPO="903")["deletion_epoch"] == 1
    db.query("DELETE FROM public.project_repositories WHERE project_id = 71 AND repo_id = 903")
    assert read([], REPO="903") == UNVERIFIED
    append_deletion("project")
    assert read(changes) == UNVERIFIED
    assert read([], ORG=OTHER_ORG, PROJECT="72")["deletion_epoch"] == 0
    print("PASS live deletion epoch invalidation, current-epoch retry and deleted-project denial", flush=True)


def build(work):
    packages = (
        "lib/record", "lib/redact", "lib/miner", "lib/github_app/incremental", "lib/indexing/service_paths",
        "services/worker/repo_maintenance", "services/worker/drift/github", "services/worker/drift/analysis",
        "services/worker/drift/service_scope",
    )
    for directory in packages:
        shutil.copytree(ROOT / directory, work / directory,
                        ignore=shutil.ignore_patterns(".build", "__pycache__", "mesh.lock"))
    subprocess.run([work / "services/worker/repo_maintenance/build-native.sh"], check=True, timeout=30)
    subprocess.run([work / "lib/github_app/incremental/blob/build-native.sh"], check=True, timeout=90)
    fixture = work / "driver"
    fixture.mkdir()
    shutil.copy(HERE / "main.mpl.in", fixture / "main.mpl")
    (fixture / "mesh.toml").write_text("""[package]
name = "drift-service-scope-gate"
version = "0.1.0"

[dependencies]
bind-drift-service-scope = { path = "../services/worker/drift/service_scope" }
""")
    executable = work / "gate"
    subprocess.run([os.environ.get("MESHC", "meshc"), "build", fixture, "-o", executable],
                   cwd=work, check=True, timeout=120)
    return executable


def main():
    with TemporaryDirectory(prefix="bind-drift-service-scope-") as scratch:
        work = Path(scratch).resolve()
        executable = build(work)
        with POSTGRES(work) as db:
            verify(db, executable, work)


if __name__ == "__main__":
    main()
