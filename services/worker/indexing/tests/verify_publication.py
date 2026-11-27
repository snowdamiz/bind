#!/usr/bin/env python3
"""Exercise repo.sync index publication with the pinned Mesh runtime and PostgreSQL 17."""

import hashlib
import json
import os
from pathlib import Path
import runpy
import select
import subprocess
import tempfile
import time


HERE = Path(__file__).resolve().parent
PACKAGE = HERE.parent
ROOT = HERE.parents[3]
AUTHORITY = runpy.run_path(str(PACKAGE.parent / "repo_sync/tests/verify.py"))
MIGRATION = "20261127170601_repo_sync_index_attempt"
WORKER = "bind_worker"
OWNER = "bind_migrator"
NS = "bind-github"
MAIN = dict(project_id=1, installation_id=AUTHORITY["INSTALL"], repository_id=AUTHORITY["REPO"],
            ref=AUTHORITY["MAIN"])
PUSH = AUTHORITY["PUSH"]
Q = AUTHORITY["DATABASE"]["sql_text"]
PROCESS = AUTHORITY["process"]


class Gate:
    def __init__(self, db, binary, parser):
        self.db = db
        self.binary = binary
        self.env = {**os.environ, "GATE_QUEUE_DB": db.url(OWNER, "bind_test"),
                    "GATE_TARGET_DB": db.url(WORKER, "bind_test"), "GATE_PARSER": str(parser)}

    def environment(self, label, target=MAIN, **overrides):
        sha = hashlib.sha1(label.encode()).hexdigest()
        source = f'console.info("{label}")\n'
        blob = hashlib.sha1(f"blob {len(source)}\0{source}".encode()).hexdigest()
        return {**self.env, "GATE_APP_DB": self.db.url(WORKER, "bind_test"),
                "GATE_TARGET_ARGS": json.dumps(target), "GATE_REF": target["ref"],
                "GATE_PATH": f"{label}.ts", "GATE_SOURCE": source,
                "GATE_BLOB": blob, "GATE_SHA": sha, "GATE_HEAD": sha, **overrides}

    def call(self, command, *args, env=None, error=None):
        proc = subprocess.run([self.binary, command, *args], env=env or self.env,
                              text=True, capture_output=True, timeout=10)
        if error:
            assert proc.returncode == 1 and error in proc.stderr, proc
        else:
            assert proc.returncode == 0 and not proc.stderr, proc
        return proc.stdout.strip()

    def enqueue(self, label, args=PUSH, namespace=NS):
        spec = dict(worker="repo.sync", queue="github", args=args, request_key=label,
                    timeout_ms=60000, backoff_base_ms=0, backoff_max_ms=0)
        return json.loads(self.call("enqueue", namespace, json.dumps(spec)))["id"]

    def claim(self, namespace=NS):
        result = self.db.query(f"""
            SELECT token, context FROM mesh_jobs.claim({Q(namespace)}, 'github',
                '[{{"worker":"repo.sync","version":1}}]', 60000)
        """, OWNER)
        token, wire = result.split("|", 1)
        return json.loads(wire), token

    def attempt(self, label, args=PUSH, namespace=NS):
        job_id = self.enqueue(label, args, namespace)
        context, token = self.claim(namespace)
        assert context["id"] == job_id
        return context, token

    def index(self, context, env, error=None):
        return self.call("index", json.dumps(context), env=env, error=error)

    def race(self, context, env, point, mutate, error, *, command="index"):
        with PROCESS([self.binary, command, json.dumps(context)], {**env, "GATE_BARRIER": point}) as proc:
            assert select.select([proc.stdout], [], [], 5)[0], f"fixture did not reach {point}"
            assert proc.stdout.readline().strip() == point, proc.communicate(timeout=1)
            mutate()
            output, stderr = proc.communicate("continue\n", timeout=8)
            assert proc.returncode == 1 and error in stderr and "fetch authorized" not in output, (output, stderr)

    def census(self, env):
        path, sha = Q(env["GATE_PATH"]), Q(env["GATE_SHA"])
        return self.db.query(f"""
            SELECT (SELECT count(*) FROM public.repo_file_indexes WHERE path = {path}),
                   (SELECT count(*) FROM public.callsites AS call JOIN public.repo_file_indexes AS file
                    ON file.id = call.file_index_id WHERE file.path = {path}),
                   (SELECT count(*) FROM public.repo_snapshots WHERE commit_sha = {sha})
        """)

    def cache(self, env):
        sha = Q(env["GATE_BLOB"])
        return self.db.query(f"""
            SELECT (SELECT count(*) FROM public.index_blob_facts WHERE blob_sha = {sha}),
                   (SELECT count(*) FROM public.index_blob_parse_events WHERE blob_sha = {sha})
        """)

    def wait_for(self, predicate, proc):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            row = self.db.query(f"SELECT EXISTS (SELECT FROM pg_stat_activity WHERE {predicate})")
            if row == "t":
                return
            assert proc.poll() is None, proc.communicate(timeout=1)
            time.sleep(0.015)
        raise AssertionError(f"session did not reach {predicate}")


def install(db):
    AUTHORITY["bootstrap"](db)
    subprocess.run([*db.psql(OWNER, "bind_test"), "-1", "-f", PACKAGE / "schema.sql"],
                   check=True, timeout=10)
    db.query(f"""
        INSERT INTO public.index_blob_facts
            (project_id, repo_id, blob_sha, extractor_version, language, status)
        VALUES (1, {AUTHORITY['LEGACY']}, repeat('9', 40), 1, 'ts', 'excluded')
    """)
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= MIGRATION + ".up.sql"]
    assert pairs[-1][0].filename == MIGRATION + ".up.sql"
    for _ in range(2):
        runner["migrate_postgres"](db.url(OWNER, "bind_test"), pairs)
    assert db.query("SELECT status FROM public.index_blob_facts WHERE blob_sha = repeat('9', 40)") == "excluded"
    print("PASS migration adopts an existing cache without losing its rows")


def verify_scope(gate):
    db = gate.db
    env = gate.environment("scope")
    unavailable = dict(id="00000000-0000-0000-0000-000000000001",
                       effect_key="00000000-0000-0000-0000-000000000001/1",
                       worker="repo.sync", queue="github", version=1, args=PUSH, attempt=1)
    gate.index(unavailable, env, "mesh_jobs.jobs")
    assert gate.census(env) == "0|0|0"
    assert gate.cache(env) == "0|0"
    assert gate.call("migrate") == "migrated"
    for privilege in ("SELECT", "UPDATE", "INSERT", "DELETE"):
        assert db.query(f"SELECT has_table_privilege('bind_worker', 'mesh_jobs.jobs', '{privilege}')") == "f"
    db.query("SELECT public.lock_repo_sync_index_attempt('{}')", role="bind_api", error="42501")
    db.query("SELECT * FROM mesh_jobs.jobs", role=WORKER, error="42501")
    context, _ = gate.attempt("scope", MAIN)
    assert gate.call("authorize-fetch", json.dumps(context), env=env) == "fetch authorized"
    gate.index(context, {**env, "GATE_APP_DB": db.url(OWNER, "bind_test")}, "require bind_worker")
    gate.index(context, {**env, "GATE_APP_DB": db.url(WORKER, "postgres")}, "does not exist")
    gate.index(dict(context, args=dict(MAIN, ref="refs/heads/Release/v2")), env,
               "does not select this project and ref")
    gate.call("authorize-fetch", json.dumps(dict(context, args=dict(MAIN, ref="refs/heads/Release/v2"))),
              env=env, error="does not select this project and ref")
    gate.index(dict(context, version=2), env, "does not match the index target")
    gate.index(dict(context, effect_key=context["effect_key"].replace("/1", "/2")), env, "owns its lease")
    wrong_context, _ = gate.attempt("wrong-namespace", namespace="other")
    gate.index(wrong_context, env, "owns its lease")
    assert gate.census(env) == "0|0|0"
    assert gate.cache(env) == "0|0"
    db.query(f"SELECT mesh_jobs.job_control('{NS}', '{context['id']}', 'cancel', NULL, NULL)", OWNER)
    assert not gate.call("authorize-fetch", json.dumps(context), env=env, error="owns its lease")
    db.query(f"UPDATE mesh_jobs.jobs SET lease_expires_at_ms = mesh_jobs.now_ms() - 1 WHERE id = '{context['id']}'")
    db.query(f"SELECT mesh_jobs.recover('{NS}', 10, '[\"github\"]')", OWNER)
    print("PASS missing Jobs, wrong database and role, unauthorized args/ref/version/run/namespace, and restricted grants")


def verify_success(gate):
    db = gate.db
    env = gate.environment("exact")
    job_id = gate.enqueue("exact", dict(PUSH, head_sha="a" * 40))
    with PROCESS([gate.binary, "serve"], env) as runner:
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            state = db.query(f"SELECT state FROM mesh_jobs.jobs WHERE id = '{job_id}'")
            if state == "completed":
                break
            assert runner.poll() is None, runner.communicate(timeout=1)
            time.sleep(0.03)
        else:
            raise AssertionError(db.query(f"SELECT state, errors FROM mesh_jobs.jobs WHERE id = '{job_id}'"))
        runner.terminate()
        AUTHORITY["finish"](runner)
    assert gate.census(env) == "1|1|1"
    assert db.query(f"""
        SELECT snapshot.project_id, snapshot.repo_id, snapshot.extractor_version, file.path, call.site_id
        FROM public.repo_snapshots AS snapshot
        JOIN public.repo_file_indexes AS file ON file.id = ANY(snapshot.file_index_ids)
        JOIN public.callsites AS call ON call.file_index_id = file.id
        WHERE snapshot.commit_sha = {Q(env["GATE_SHA"])}
    """) == f"1|{MAIN['repository_id']}|2|exact.ts|177"
    db.query(f"SELECT mesh_jobs.queue_control('{NS}', 'github', 'scale', 40)", OWNER)
    context, _ = gate.attempt("staged")
    staged = gate.environment("staged")
    assert gate.index(context, {**staged, "GATE_WORK": "resolve"}) == "indexed"
    assert gate.census(staged) == "1|1|0"
    assert gate.index(context, staged) == "indexed"
    assert gate.index(context, staged) == "indexed"
    assert gate.census(staged) == "1|1|1"
    print("PASS ordinary Jobs.start, exact current SHA despite old delivery hint, staging, and publication replay")


def verify_denials(gate):
    db = gate.db
    context, _ = gate.attempt("head-moved")
    stale = gate.environment("head-moved", GATE_HEAD="f" * 40)
    gate.index(context, stale, "branch head does not match")
    assert gate.census(stale) == "0|0|0"

    def cancel():
        db.query(f"SELECT mesh_jobs.job_control('{NS}', '{context['id']}', 'cancel', NULL, NULL)", OWNER)

    context, _ = gate.attempt("cancelled")
    env = gate.environment("cancelled", GATE_WORK="resolve")
    gate.race(context, env, "head", cancel, "owns its lease")
    assert gate.census(env) == "0|0|0"

    context, _ = gate.attempt("expired")
    env = gate.environment("expired")
    job_id = context["id"]
    gate.race(context, env, "head", lambda: db.query(f"""
        UPDATE mesh_jobs.jobs SET lease_expires_at_ms = mesh_jobs.now_ms() - 1 WHERE id = '{job_id}'
    """), "owns its lease")
    assert gate.census(env) == "0|0|0"
    assert db.query(f"SELECT mesh_jobs.recover('{NS}', 10, '[\"github\"]')", OWNER) == "1"
    replacement, _ = gate.claim()
    assert replacement["id"] == job_id and replacement["attempt"] == context["attempt"] + 1
    gate.index(context, env, "owns its lease")
    assert gate.census(env) == "0|0|0"
    assert gate.index(replacement, env) == "indexed" and gate.census(env) == "1|1|1"

    context, _ = gate.attempt("wrong-args")
    env = gate.environment("wrong-args")
    gate.index(dict(context, args=dict(PUSH, head_sha="f" * 40)), env, "owns its lease")
    db.query(f"""
        UPDATE mesh_jobs.jobs SET attempted_at_ms = mesh_jobs.now_ms() - timeout_ms - 1
        WHERE id = '{context["id"]}'
    """)
    gate.index(context, env, "owns its lease")
    assert gate.census(env) == "0|0|0"
    assert gate.cache(env) == "0|0"

    context, token = gate.attempt("snoozed")
    env = gate.environment("snoozed")
    assert db.query(f"""
        SELECT mesh_jobs.settle_state('{NS}', '{context["id"]}', '{token}',
            '{{"action":"snooze","delay_ms":0}}', false)
    """, OWNER) == "scheduled"
    snoozed, _ = gate.claim()
    assert snoozed["effect_key"] == context["effect_key"] and snoozed["attempt"] == context["attempt"]
    assert snoozed["metadata"]["snoozed"] == 1
    gate.index(context, env, "owns its lease")
    gate.index(snoozed, env, "owns its lease")
    assert gate.census(env) == "0|0|0" and gate.cache(env) == "0|0"
    print("PASS head mismatch, cancellation, expiry, superseded and snoozed attempts, tampered args, and timeout")


def verify_atomicity(gate):
    db = gate.db
    db.query("""
        CREATE FUNCTION public.fixture_reject_snapshot() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            IF EXISTS (SELECT FROM public.repo_file_indexes WHERE path = 'rollback.ts') THEN
                RAISE EXCEPTION 'fixture rejects snapshot after file write';
            END IF;
            RETURN NULL;
        END;
        $$;
        CREATE CONSTRAINT TRIGGER fixture_reject_snapshot AFTER INSERT ON public.repo_snapshots
            DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.fixture_reject_snapshot();

        CREATE FUNCTION public.fixture_delay_file() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            IF NEW.path = 'during-write.ts' THEN PERFORM pg_sleep(0.8);
            ELSIF NEW.path = 'ordered.ts' THEN PERFORM pg_sleep(1.6);
            END IF;
            RETURN NEW;
        END;
        $$;
        CREATE TRIGGER fixture_delay_file BEFORE INSERT ON public.repo_file_indexes
            FOR EACH ROW EXECUTE FUNCTION public.fixture_delay_file();
    """)
    context, _ = gate.attempt("rollback")
    env = gate.environment("rollback")
    gate.index(context, env, "fixture rejects snapshot after file write")
    assert gate.census(env) == "0|0|0"

    context, _ = gate.attempt("during-write")
    env = gate.environment("during-write")
    gate.race(context, env, "head", lambda: db.query(f"""
        UPDATE mesh_jobs.jobs SET lease_expires_at_ms = mesh_jobs.now_ms() + 500 WHERE id = '{context["id"]}'
    """), "owns its lease")
    assert gate.census(env) == "0|0|0"

    context, token = gate.attempt("ordered")
    env = gate.environment("ordered")
    job_id = context["id"]
    with PROCESS([gate.binary, "index", json.dumps(context)], env) as writer:
        gate.wait_for("usename = 'bind_worker' AND wait_event = 'PgSleep' "
                      "AND query LIKE '%record_repo_file_index%'", writer)
        assert gate.census(env) == "0|0|0"
        db.query(f"SELECT mesh_jobs.try_renew('{NS}', '{job_id}', '{token}', 60000)", OWNER, error="55P03")
        with PROCESS([*db.psql(OWNER, "bind_test"), "-c",
                      f"SELECT mesh_jobs.job_control('{NS}', '{job_id}', 'cancel', NULL, NULL)"]) as cancel:
            gate.wait_for("query LIKE '%job_control%' AND cardinality(pg_blocking_pids(pid)) > 0", cancel)
            assert AUTHORITY["finish"](writer) == "indexed"
            assert json.loads(AUTHORITY["finish"](cancel))["cancel_requested_at_ms"] > 0
    assert gate.census(env) == "1|1|1"
    print("PASS SQL rollback, expiry during the write, and publication ordering against heartbeat and cancellation")


def verify_target_changes(gate):
    db = gate.db
    scoped = AUTHORITY["scoped"]

    def relink():
        sql = f"SELECT {AUTHORITY['unlink']()}; SELECT {AUTHORITY['link']()}"
        assert db.query(scoped(sql), "bind_api") == "t\nt"

    for point in ("fetch", "source", "head"):
        context, _ = gate.attempt(f"relink-{point}")
        env = gate.environment(f"relink-{point}")
        gate.race(context, env, point, relink, "target is no longer authoritative",
                  command="authorize-fetch" if point == "fetch" else "index")
        assert gate.census(env) == "0|0|0"
        # The head barrier follows already authorized cache writes. The GitHub
        # unlink primitive removes the GitHub link and preserves the index anchor.
        assert gate.cache(env) == ("1|1" if point == "head" else "0|0")

    project = AUTHORITY["PROJECT"]
    target = AUTHORITY["LINK"]
    context, _ = gate.attempt("deleted", target)
    env = gate.environment("deleted", target)
    deletion = (f"SELECT public.deletion_append_request({project}, "
                """'10000000-0000-0000-0000-000000000001', '{"kind":"project"}')""")
    gate.race(context, env, "head", lambda: db.query(scoped(deletion, project), WORKER),
              "target is no longer authoritative")
    assert gate.census(env) == "0|0|0"
    print("PASS unlink/relink denies fetch and stale writes; deletion prevents index and snapshot writes")


def main():
    compiler = os.environ.get("MESHC", "meshc")
    output = ROOT / ".build/indexing"
    subprocess.run([PACKAGE / "build.sh"], check=True, timeout=300)
    with tempfile.TemporaryDirectory(prefix="bind-index-publication-") as directory:
        work = Path(directory)
        binary = work / "index-publication"
        subprocess.run([compiler, "build", HERE / "publication", "--output", binary], check=True, timeout=120)
        with AUTHORITY["DATABASE"]["POSTGRES"](work) as db:
            assert db.query("SHOW server_version_num", database="postgres").startswith("17")
            install(db)
            gate = Gate(db, binary, output / "parser")
            verify_scope(gate)
            verify_success(gate)
            verify_denials(gate)
            verify_atomicity(gate)
            verify_target_changes(gate)


if __name__ == "__main__":
    main()
