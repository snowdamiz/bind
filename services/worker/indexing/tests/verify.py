#!/usr/bin/env python3
"""Exercise the pinned Jobs runner, parser process, and call-site migration on disposable PostgreSQL."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import shlex
import subprocess
import tempfile
import time

HERE = Path(__file__).resolve().parent
PACKAGE = HERE.parent
ROOT = HERE.parents[3]
OUT = ROOT / ".build/indexing"
POSTGRES = runpy.run_path(str(ROOT / "db/tests/migrations/loader_metadata/verify.py"))["Postgres"]
CRASH = "1" * 40
PROBE = "2" * 40
SECOND_CRASH = "3" * 40
TIMEOUT = "4" * 40
INCREMENTAL = "5" * 40
STAGED = "6" * 40
ROLLBACK = "7" * 40


def wait_until(probe, expected, runner, timeout=12):
    deadline = time.monotonic() + timeout
    actual = None
    while time.monotonic() < deadline:
        assert runner.poll() is None, "the Jobs runner exited"
        actual = probe()
        if actual == expected:
            return
        time.sleep(0.025)
    raise AssertionError(f"expected {expected!r}, got {actual!r}")


def git_blob(data):
    return hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest()


def checkout(root, commit, sources, reused=(), inventory="inventory"):
    tree = root / "101" / commit
    tree.mkdir(parents=True, exist_ok=True)
    files = []
    for relative_path, data in sources:
        path = tree / relative_path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        files.append({"path": relative_path, "blob_sha": git_blob(data), "size": len(data)})
    (tree / f"{inventory}.json").write_text(json.dumps({"files": files, "reused": list(reused)}))


def install_schema(db):
    db.query("CREATE ROLE bind_migrator LOGIN NOBYPASSRLS; CREATE ROLE bind_worker LOGIN NOBYPASSRLS",
             database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    migrations = ROOT / "db/migrations/postgres"
    files = (
        migrations / "20261126193942_accounts.up.sql",
        migrations / "20261126193943_projects_and_ingest.up.sql",
        migrations / "20261126234527_callsite_index.up.sql",
        PACKAGE / "schema.sql",
    )
    command = [*db.psql("bind_migrator", "bind_test"), "-1"]
    for file in files:
        command.extend(("-f", str(file)))
    subprocess.run(command, check=True, timeout=30)
    db.query("""
        INSERT INTO organizations (slug, name) VALUES ('fixture', 'Fixture');
        INSERT INTO projects (org_id, slug, name) SELECT id, slug, name FROM organizations;
        INSERT INTO project_repositories (project_id, repo_id) VALUES (1, 101);
    """)


def verify(db, work):
    install_schema(db)
    repo = work / "checkouts"
    ready = work / "parser-ready"
    release = work / "parser-release"
    hung_pid = work / "hung-parser-pid"
    parser = work / "fixture-parser"
    # The fixture interposes a native signal and a hung process on two language
    # tags. Every healthy file runs the built Mesh/tree-sitter executable.
    parser.write_text(f"""#!/bin/sh
case "$1" in
    swift)
        ulimit -c 0
        printf '%s\n' "$$" > {shlex.quote(str(ready))}
        while [ ! -f {shlex.quote(str(release))} ]; do /bin/sleep 0.01; done
        kill -SEGV "$$"
        ;;
    jsx)
        printf '%s\n' "$$" > {shlex.quote(str(hung_pid))}
        exec /bin/sleep 30
        ;;
    *) exec {shlex.quote(str(OUT / 'parser'))} "$@" ;;
esac
""")
    parser.chmod(0o700)
    good = b'console.info("paid")\n'
    following = b'\nconsole.info("paid")\n'
    bad = b'let broken = "parser crash"\n'
    overlong = b"//" + b"x" * 1999 + b"\n"
    checkout(repo, CRASH, [("first.ts", good), ("bad.swift", bad), ("last.js", following),
                           ("long.ts", overlong), ("oversize.ts", b"x" * 524289),
                           ("vendor/skipped.swift", bad)])
    checkout(repo, PROBE, [("probe.ts", good)])
    checkout(repo, SECOND_CRASH, [("broken.swift", bad), ("second.ts", good)])
    checkout(repo, TIMEOUT, [("hang.jsx", good), ("after.ts", good)])

    running = work / "runner-ready"
    env = {**os.environ, "APP_DATABASE_URL": db.url("bind_worker", "bind_test"),
           "QUEUE_DATABASE_URL": db.url("bind_migrator", "bind_test"),
           "CHECKOUT_ROOT": str(repo), "PARSER_EXE": str(parser), "RUNNER_READY": str(running)}
    driver = OUT / "driver"

    def command(*args):
        return json.loads(subprocess.check_output([driver, *args], env=env, text=True, timeout=8))

    def control(action, **fields):
        return command("control", json.dumps({"action": action, **fields}))

    def enqueue(sha, phase="publish", chunk=""):
        return command("enqueue", sha, f"fixture-{sha}-{phase}-{chunk}", phase, chunk)["id"]

    def job(sha, worker="index.resolve", mode="publish"):
        return db.query(f"""SELECT state || '|' || attempt FROM mesh_jobs.jobs
            WHERE namespace = 'indexing_fixture' AND args->>'commit_sha' = '{sha}'
                AND worker = '{worker}' AND args->>'mode' = '{mode}'""")

    def manifest(sha):
        return db.query(f"""SELECT f.path || '|' || c.line || '|' || c.site_id FROM repo_snapshots s
            CROSS JOIN LATERAL unnest(s.file_index_ids) m(id)
            JOIN repo_file_indexes f ON (s.project_id, s.repo_id, m.id) = (f.project_id, f.repo_id, f.id)
            JOIN callsites c ON (f.project_id, f.repo_id, f.id) = (c.project_id, c.repo_id, c.file_index_id)
            WHERE s.commit_sha = '{sha}' ORDER BY f.path""")

    def snapshot_count():
        return db.query("SELECT count(*) FROM repo_snapshots")

    command("migrate")
    log = work / "worker.log"
    with log.open("w+") as output:
        runner = subprocess.Popen([driver, "serve"], env=env, stdout=output, stderr=output)
        wait = lambda probe, expected: wait_until(probe, expected, runner)
        try:
            wait(running.exists, True)
            first_id = enqueue(CRASH)
            wait(ready.exists, True)
            assert job(CRASH) == "executing|1"
            assert snapshot_count() == "0"
            assert db.query("SELECT count(*) FROM repo_file_indexes") == "0"
            assert db.query("SELECT count(*) FROM index_blob_facts WHERE status = 'facts'") == "1"
            assert db.query("SELECT count(*) FROM index_blob_parse_events WHERE language = 'swift'") == "1"
            control("pause", queue="indexing")
            release.touch()
            wait(lambda: job(CRASH), "retryable|1")
            assert db.query("""SELECT errors->0->>'reason' FROM mesh_jobs.jobs
                WHERE args->>'commit_sha' = '""" + CRASH + "'") == "PARSER_CRASH"
            assert snapshot_count() == "0"
            assert db.query("SELECT count(*) FROM callsites") == "0"
            print("PASS parser received SIGSEGV, attempt 1 became retryable, and no manifest or call sites were visible",
                  flush=True)

            enqueue(PROBE)
            control("resume", queue="indexing")
            wait(lambda: job(PROBE), "completed|1")
            control("run_now", id=first_id)
            wait(lambda: job(CRASH), "completed|2")
            assert manifest(CRASH).splitlines() == [
                "first.ts|1|18446744073709551615", "last.js|2|18446744073709551615",
            ]
            assert db.query("SELECT count(*) FROM index_blob_parse_events WHERE language = 'swift'") == "1"
            assert db.query("SELECT count(*) FROM index_blob_facts WHERE status = 'excluded'") == "1"
            assert enqueue(CRASH) == first_id
            assert snapshot_count() == "2"
            print(f"PASS worker PID {runner.pid} completed a separate job and retried the crash; "
                  "one manifest contains both eligible files and the crash marker prevented a repeat parse",
                  flush=True)

            second_id = enqueue(SECOND_CRASH)
            wait(lambda: job(SECOND_CRASH), "retryable|1")
            control("run_now", id=second_id)
            wait(lambda: job(SECOND_CRASH), "completed|2")
            assert db.query("SELECT count(*) FROM index_blob_parse_events WHERE language = 'swift'") == "2"
            assert db.query("SELECT count(*) FROM index_blob_facts WHERE status = 'poison'") == "1"
            assert manifest(SECOND_CRASH) == "second.ts|1|18446744073709551615"
            print("PASS a second independent crash poisoned the blob and preserved the other file", flush=True)

            timeout_id = enqueue(TIMEOUT)
            wait(hung_pid.exists, True)
            wait_until(lambda: job(TIMEOUT), "retryable|1", runner, timeout=4)
            assert db.query(f"""SELECT errors->0->>'reason' FROM mesh_jobs.jobs
                WHERE args->>'commit_sha' = '{TIMEOUT}'""") == "PARSER_TIMEOUT"
            try:
                os.kill(int(hung_pid.read_text()), 0)
            except ProcessLookupError:
                pass
            else:
                raise AssertionError("hung parser was not reaped")
            assert snapshot_count() == "3"
            control("run_now", id=timeout_id)
            wait(lambda: job(TIMEOUT), "completed|2")
            assert manifest(TIMEOUT) == "after.ts|1|18446744073709551615"
            print("PASS the two-second parser deadline killed and reaped a hung executable", flush=True)

            first_file = int(db.query("SELECT id FROM repo_file_indexes WHERE path = 'first.ts'"))
            checkout(repo, INCREMENTAL, [("new.ts", following)], reused=[first_file])
            enqueue(INCREMENTAL)
            wait(lambda: job(INCREMENTAL), "completed|1")
            assert manifest(INCREMENTAL).splitlines() == [
                "first.ts|1|18446744073709551615", "new.ts|2|18446744073709551615",
            ]
            assert db.query("""SELECT count(*) FROM repo_snapshots s, repo_file_indexes f
                WHERE f.path = 'first.ts' AND f.id = ANY(s.file_index_ids)""") == "2"
            print("PASS an incremental manifest shared an unchanged file index", flush=True)

            staged = b'\n\nconsole.info("paid")\n'
            checkout(repo, STAGED, [("staged.ts", staged)], inventory="inventory-part-one")
            enqueue(STAGED, "extract", "part-one")
            wait(lambda: job(STAGED, "index.extract", "chunk"), "completed|1")
            assert db.query("SELECT count(*) FROM repo_file_indexes WHERE path = 'staged.ts'") == "0"
            assert db.query(f"""SELECT count(*) FROM index_blob_parse_events
                WHERE blob_sha = '{git_blob(staged)}'""") == "1"
            enqueue(STAGED, "resolve", "part-one")
            wait(lambda: job(STAGED, "index.resolve", "chunk"), "completed|1")
            assert db.query(f"""SELECT count(*) FROM index_blob_parse_events
                WHERE blob_sha = '{git_blob(staged)}'""") == "1"
            assert snapshot_count() == "5"
            file_id = int(db.query("SELECT id FROM repo_file_indexes WHERE path = 'staged.ts'"))
            checkout(repo, STAGED, [("final.ts", good)], reused=[file_id])
            enqueue(STAGED)
            wait(lambda: job(STAGED), "completed|1")
            assert manifest(STAGED).splitlines() == [
                "final.ts|1|18446744073709551615", "staged.ts|3|18446744073709551615",
            ]
            print("PASS chunk extraction was reused by resolution and publication waited for the final manifest",
                  flush=True)

            checkout(repo, ROLLBACK, [("rollback.ts", good)], reused=[999999999])
            enqueue(ROLLBACK)
            wait(lambda: job(ROLLBACK), "retryable|1")
            assert snapshot_count() == "6"
            assert db.query("SELECT count(*) FROM repo_file_indexes WHERE path = 'rollback.ts'") == "0"
            print("PASS a rejected manifest rolled back the file index and its call sites", flush=True)
        except BaseException:
            print(db.query("SELECT worker, args, state, attempt, errors FROM mesh_jobs.jobs"), flush=True)
            output.seek(0)
            print(output.read(), flush=True)
            raise
        finally:
            if runner.poll() is None:
                runner.terminate()
                try:
                    runner.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    runner.kill()
                    runner.wait(timeout=5)


def verify_versions(db, work, legacy):
    install_schema(db)
    repo = work / "checkouts"
    mixed = "8" * 40
    replay = "9" * 40
    bad_cache = "a" * 40
    unknown = "b" * 40
    ts = b'console.info(`order ${order.id} paid`)\n'
    swift = b'logger.info("order \\(order.id, privacy: .public) paid")\n'
    sources = [("mixed.ts", ts), ("mixed.swift", swift)]
    checkout(repo, mixed, sources)
    checkout(repo, replay, sources)

    running = work / "runner-ready"
    env = {**os.environ, "APP_DATABASE_URL": db.url("bind_worker", "bind_test"),
           "QUEUE_DATABASE_URL": db.url("bind_migrator", "bind_test"),
           "CHECKOUT_ROOT": str(repo), "PARSER_EXE": str(legacy),
           "PARSER_EXE_V2": str(OUT / "parser"), "RUNNER_READY": str(running)}
    driver = OUT / "driver"

    def enqueue_args(sha, version):
        return [driver, "enqueue", sha, f"versions-{version}-{sha}", "publish", "", str(version)]

    def publish(sha, version, runner, state="completed|1"):
        subprocess.check_output(enqueue_args(sha, version), env=env, timeout=8)
        wait_until(lambda: db.query(f"""SELECT state || '|' || attempt FROM mesh_jobs.jobs
            WHERE args->>'commit_sha' = '{sha}' AND (args->>'extractor_version')::int = {version}"""),
                   state, runner)

    def manifest(sha, version):
        return json.loads(db.query(f"""SELECT to_json(file_index_ids) FROM repo_snapshots
            WHERE commit_sha = '{sha}' AND extractor_version = {version}"""))

    def legacy_cache():
        return db.query("""SELECT jsonb_agg(to_jsonb(f) ORDER BY language)
            FROM index_blob_facts f WHERE extractor_version = 1""")

    subprocess.check_output([driver, "migrate"], env=env, timeout=8)
    with (work / "worker.log").open("w+") as output:
        runner = subprocess.Popen([driver, "serve-v1"], env=env, stdout=output, stderr=output)
        try:
            wait_until(running.exists, True, runner)
            subprocess.check_output(enqueue_args(mixed, 2), env=env, timeout=8)
            publish(mixed, 1, runner)
            old_manifest = manifest(mixed, 1)
            old_facts = legacy_cache()
            assert len(old_manifest) == 2
            assert db.query("""SELECT language, facts->>'extractor_version',
                facts->'calls'->0->'arguments'->0->'value' ? 'swift'
                FROM index_blob_facts ORDER BY language""") == "swift|1|f\nts|1|f"
            assert db.query("""SELECT c.completeness, c.skeleton FROM repo_file_indexes f
                JOIN callsites c ON (f.project_id, f.repo_id, f.id) = (c.project_id, c.repo_id, c.file_index_id)
                WHERE f.path = 'mixed.swift' AND f.extractor_version = 1""") == 'opaque|[{"hole": 0}]'
            assert db.query("""SELECT version, state, attempt FROM mesh_jobs.jobs
                ORDER BY version""") == "1|completed|1\n2|available|0"
            runner.terminate()
            assert runner.wait(timeout=5) == 0
            running.unlink()
            runner = subprocess.Popen([driver, "serve"], env=env, stdout=output, stderr=output)
            wait_until(running.exists, True, runner)
            print("PASS a v1-only runner completed v1 and left v2 unclaimed", flush=True)

            publish(mixed, 2, runner)
            new_manifest = manifest(mixed, 2)
            assert len(new_manifest) == 2 and set(old_manifest).isdisjoint(new_manifest)
            assert manifest(mixed, 1) == old_manifest and legacy_cache() == old_facts
            assert db.query("""SELECT language, facts->>'extractor_version',
                facts->'calls'->0->'arguments'->0->'value' ? 'swift'
                FROM index_blob_facts WHERE extractor_version = 2 ORDER BY language""") == "swift|2|t\nts|1|f"
            rows = db.query(f"""SELECT jsonb_agg(jsonb_build_object(
                    'path', f.path, 'version', f.extractor_version, 'skeleton', c.skeleton,
                    'expr', c.holes->0->>'expr', 'privacy', c.holes->0->>'privacy',
                    'completeness', c.completeness) ORDER BY f.path)
                FROM repo_snapshots s CROSS JOIN LATERAL unnest(s.file_index_ids) m(id)
                JOIN repo_file_indexes f ON (s.project_id, s.repo_id, m.id) = (f.project_id, f.repo_id, f.id)
                JOIN callsites c ON (f.project_id, f.repo_id, f.id) = (c.project_id, c.repo_id, c.file_index_id)
                WHERE s.commit_sha = '{mixed}' AND s.extractor_version = 2""")
            common = {"version": 2, "skeleton": [{"lit": "order "}, {"hole": 0}, {"lit": " paid"}],
                      "expr": "order.id", "completeness": "full"}
            assert json.loads(rows) == [common | {"path": "mixed.swift", "privacy": ".public"},
                                        common | {"path": "mixed.ts", "privacy": None}], rows
            print("PASS one v2 durable job published real TypeScript v1 and Swift v2 skeletons", flush=True)

            publish(replay, 1, runner)
            publish(replay, 2, runner)
            assert manifest(replay, 1) == old_manifest and manifest(replay, 2) == new_manifest
            assert legacy_cache() == old_facts
            assert db.query("""SELECT extractor_version, count(*) FROM index_blob_parse_events
                GROUP BY extractor_version ORDER BY extractor_version""") == "1|2\n2|2"
            print("PASS v1 facts and manifest stayed intact and both versions reused their own caches", flush=True)

            stale_source = b"\n" + swift
            stale_facts = subprocess.check_output([legacy, "swift"], input=stale_source, timeout=4).decode()
            stale_blob = git_blob(stale_source)
            checkout(repo, bad_cache, [("mixed.swift", stale_source)])
            db.query(f"""INSERT INTO index_blob_facts
                VALUES (1, 101, '{stale_blob}', 2, 'swift', 'facts', $fixture${stale_facts}$fixture$::jsonb)""")
            publish(bad_cache, 2, runner, "retryable|1")
            assert db.query(f"""SELECT errors->0->>'reason' FROM mesh_jobs.jobs
                WHERE args->>'commit_sha' = '{bad_cache}'""") == "FILE_FACTS_SCHEMA_MISMATCH"
            assert db.query(f"SELECT count(*) FROM repo_snapshots WHERE commit_sha = '{bad_cache}'") == "0"
            assert db.query(f"SELECT count(*) FROM index_blob_parse_events WHERE blob_sha = '{stale_blob}'") == "0"
            result = subprocess.run(enqueue_args(unknown, 3), env=env, capture_output=True, text=True, timeout=8)
            assert result.returncode and "unsupported indexer version" in result.stderr
            assert db.query(f"SELECT count(*) FROM mesh_jobs.jobs WHERE args->>'commit_sha' = '{unknown}'") == "0"
            print("PASS rejected cached Swift v1 under the v2 key and rejected unknown indexer version 3",
                  flush=True)
        except BaseException:
            print(db.query("SELECT worker, args, state, attempt, errors FROM mesh_jobs.jobs"), flush=True)
            output.seek(0)
            print(output.read(), flush=True)
            raise
        finally:
            if runner.poll() is None:
                runner.terminate()
                try:
                    runner.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    runner.kill()
                    runner.wait(timeout=5)


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("--legacy-parser", type=Path, help="v1 parser executable for the mixed-version fixture")
    legacy = args.parse_args().legacy_parser
    compiler = os.environ.get("MESHC", "meshc")
    subprocess.run([PACKAGE / "build.sh"], check=True, timeout=300)
    subprocess.run([compiler, "build", HERE / "driver", "--output", OUT / "driver"],
                   check=True, timeout=120)
    with tempfile.TemporaryDirectory(prefix="bind-indexing-") as directory:
        work = Path(directory)
        with POSTGRES(work) as db:
            verify(db, work)
    if legacy is not None:
        with tempfile.TemporaryDirectory(prefix="bind-indexing-versions-") as directory:
            work = Path(directory)
            with POSTGRES(work) as db:
                verify_versions(db, work, legacy.resolve())


if __name__ == "__main__":
    main()
