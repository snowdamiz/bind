#!/usr/bin/env python3
"""Compile and run the release mapper against an owned Git/PostgreSQL fixture."""
import argparse
import hashlib
import os
from pathlib import Path
import runpy
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
MIGRATION = "20261126234527_callsite_index.up.sql"


def git_commits(work):
    repo = work / "repo"
    repo.mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)

    def git(*args):
        return subprocess.check_output(
            ["git", "-C", repo, *args], env=env, text=True, timeout=10
        ).strip()

    git("init", "--object-format=sha1", "-b", "main")
    git("config", "user.name", "Release fixture")
    git("config", "user.email", "fixture@example.invalid")
    commits = []
    for kind in ("indexed", "push", "deployment", "confirmed"):
        # An empty tree has a complete empty index manifest.
        git("commit", "--allow-empty", "-m", kind)
        sha = git("rev-parse", "HEAD")
        assert git("cat-file", "-t", sha) == "commit"
        commits.append(sha)
        print(f"Git {kind}: {sha}", flush=True)
    assert set(git("rev-list", "HEAD").splitlines()) == set(commits)
    return commits


def setup(db, indexed):
    for role in ("bind_migrator", "bind_api", "bind_gateway", "bind_loader",
                 "bind_load_dispatcher", "bind_worker", "bind_worker_sandbox", "ops_agent"):
        db.query(f"CREATE ROLE {role} LOGIN NOBYPASSRLS", database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    os.environ["PATH"] = os.pathsep.join((str(db.bin), os.environ["PATH"]))
    assert db.query("SHOW listen_addresses") == "127.0.0.1"
    assert db.query("SELECT host(inet_server_addr())") == "127.0.0.1"
    print(f"PostgreSQL observed 127.0.0.1:{db.port}; {db.run('postgres', '--version').strip()}", flush=True)

    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= MIGRATION]
    up, down = pairs[-1]
    assert up.filename == MIGRATION
    assert up.sha256 == "b70b1705ef0bc6f18c9e0a3ebb7723171afe4cef8131d7c89de71e3642340d0b"
    assert down.sha256 == "28f458026127072735e5eaaa0d5c75f4ec41884782a62765eb8a6d18654636bc"
    url = db.url("bind_migrator", "bind_test")
    runner["migrate_postgres"](url, pairs)
    history_sql = "SELECT * FROM public.bind_schema_migrations ORDER BY filename"
    history = db.query(history_sql)
    runner["migrate_postgres"](url, pairs)
    assert db.query(history_sql) == history
    print("PASS canonical migration prefix and unchanged migration replay", flush=True)

    db.query("""
        INSERT INTO organizations (slug, name) VALUES ('fixture', 'Fixture');
        INSERT INTO projects (org_id, slug, name)
            SELECT id, slug, name FROM organizations WHERE slug = 'fixture';
    """)
    assert db.query("""
        SELECT p.id FROM projects p JOIN organizations o ON p.org_id = o.id
        WHERE p.slug = 'fixture' AND o.slug = 'fixture'
    """) == "1"
    db.query("SET LOCAL bind.project_id = '1'; INSERT INTO project_repositories VALUES (1, 101)",
             "bind_migrator")
    db.query(f"""
        SET LOCAL bind.project_id = '1';
        INSERT INTO services (project_id, service_id, repo_id, include_globs)
            VALUES (1, 'checkout', 101, ARRAY['**']::public.repo_relative_path[]);
        INSERT INTO repo_snapshots VALUES (1, 101, '{indexed}', 1, '{{}}');
    """, "bind_worker")
    assert db.query("SET LOCAL bind.project_id = '1'; SELECT count(*) FROM releases", "bind_worker") == "0"
    return history


def check_persisted(db, commits, history):
    indexed, pushed, deployed, confirmed = commits
    actual = db.query("""
        SET LOCAL bind.project_id = '1';
        SELECT project_id, service_id, release, repo_id, commit_sha FROM releases ORDER BY release
    """, "bind_worker").splitlines()
    expected = sorted([f"1|checkout|{sha}|101|{sha}" for sha in commits] + ["1|checkout|v1.2.3||"])
    assert actual == expected, (actual, expected)
    print("Persisted exact history:", *actual, sep="\n", flush=True)
    assert db.query("SET LOCAL bind.project_id = '1'; SELECT commit_sha FROM repo_snapshots", "bind_worker") == indexed
    assert db.query("SELECT * FROM public.bind_schema_migrations ORDER BY filename") == history
    print("PASS persisted exact commits, stale tombstone, no fabricated snapshots, unchanged migrations", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--meshc", type=Path, required=True)
    args = parser.parse_args()
    compiler = args.meshc.resolve(strict=True)
    for key in tuple(os.environ):
        if key.startswith("PG") and key != "PG_BINDIR":
            del os.environ[key]
    # Reuse the repository's existing literal-loopback disposable cluster
    # helper; do not execute its unrelated registry checks.
    postgres = runpy.run_path(str(ROOT / "lib/registry/snapshot/tests/verify.py"))["Postgres"]
    with TemporaryDirectory(prefix="bind-release-mapping-") as tmp:
        work = Path(tmp)
        empty = work / "empty-config"
        empty.touch(mode=0o600)
        os.environ["PGPASSFILE"] = str(empty)
        os.environ["PGSERVICEFILE"] = str(empty)
        commits = git_commits(work)
        binary = work / "release-fixture"
        subprocess.run([compiler, "build", HERE, "--output", binary], check=True, timeout=120)
        print(f"Compiled fixture SHA-256: {hashlib.file_digest(binary.open('rb'), 'sha256').hexdigest()}", flush=True)
        with postgres(work) as db:
            try:
                history = setup(db, commits[0])
                env = os.environ | dict(zip(
                    ("BIND_TEST_INDEXED_SHA", "BIND_TEST_PUSH_SHA", "BIND_TEST_DEPLOY_SHA", "BIND_TEST_CONFIRMED_SHA"),
                    commits
                ))
                env["BIND_RELEASE_TEST_PORT"] = str(db.port)
                subprocess.run([binary], env=env, check=True, timeout=60)
                check_persisted(db, commits, history)
            finally:
                print("PostgreSQL startup/runtime diagnostics:", (work / "postgres.log").read_text(), sep="\n", flush=True)


if __name__ == "__main__":
    main()
