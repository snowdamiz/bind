#!/usr/bin/env python3
"""Run the checkpoint against PostgreSQL 17 and the pinned fresh-process Jobs runner."""

from hashlib import sha1, sha256
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory
import time


HERE = Path(__file__).resolve().parent
PRODUCER = runpy.run_path(str(HERE.parents[1] / "producer/tests/verify.py"))
INVENTORY = PRODUCER["INVENTORY"]
RUNS, AUTH, DB, ROOT, Q = (INVENTORY[name] for name in ("RUNS", "AUTH", "DB", "ROOT", "Q"))
OWNER, WORKER, NS = (INVENTORY[name] for name in ("OWNER", "WORKER", "NS"))
MIGRATION = "20261127183600_repo_sync_inventory_checkpoint"
ROOT_SHA, SECOND_TREE = "b" * 40, "c" * 40
SOURCE = b"console.log('checkpoint-source-marker https://provider.invalid/private-location');\n"
SOURCE_SHA = sha1(f"blob {len(SOURCE)}\0".encode() + SOURCE).hexdigest()


class Gate(INVENTORY["Gate"]):
    def __init__(self, db, work):
        super().__init__(db, work / "runs", work / "inventory")
        self.binary_checkpoint = work / "checkpoint"
        self.provider, self.cache = work / "provider", work / "cache"

    def command_env(self):
        return self.env(GATE_PROVIDER=str(self.provider), GATE_CACHE=str(self.cache))

    def checkpoint(self, command, context, error=None, **env):
        proc = subprocess.run([self.binary_checkpoint, command, context],
                              env=self.command_env() | env, text=True, capture_output=True, timeout=20)
        if error is not None:
            assert proc.returncode == 1 and error in proc.stderr, proc
        else:
            assert proc.returncode == 0 and not proc.stderr, proc
        return proc.stdout.strip()

    def fixture(self, target, value):
        path = self.provider / target.lstrip("/")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(value))

    def revision(self, head, *, target=RUNS["MAIN"]):
        context = self.attempt(f"observe-{head}", target)
        run = self.admit(context, self.reserve(context, target=target), head, target=target)
        self.settle(context)
        return run["revision"]

    def enqueue_first(self, revision):
        receipt = self.inventory("enqueue", revision, NS)
        assert receipt["inserted"] and not receipt["conflict"]
        return receipt["id"]

    def settle(self, context):
        job = json.loads(context)["id"]
        assert self.db.query(f"""
            SELECT mesh_jobs.settle(namespace, id, lease_token, '{{"action":"complete"}}', false)
            FROM mesh_jobs.jobs WHERE namespace = '{NS}' AND id = {Q(job)}
        """, OWNER) == "t"

    def cancel(self, context):
        job = json.loads(context)["id"]
        self.db.query(f"SELECT mesh_jobs.job_control('{NS}', {Q(job)}, 'cancel', NULL, NULL)", OWNER)

    def sql_commit(self, context, revision, work, payload, *, error=None, rollback=False):
        sql = (f"SELECT * FROM public.repo_sync_commit_inventory_checkpoint("
               f"{Q(context)}, {revision}, {Q(work)}, {Q(json.dumps(payload))})")
        scoped = AUTH["scoped"](sql)
        if rollback:
            scoped = f"BEGIN; {scoped}; ROLLBACK;"
        return self.db.query(scoped, WORKER, error=error)

    def verify_counts(self, revision, pages, entries, receipts):
        assert self.db.query(f"""
            SELECT (SELECT count(*) FROM public.repo_sync_inventory_slices WHERE revision = {revision}),
                   (SELECT count(*) FROM public.repo_sync_inventory_entries WHERE revision = {revision}),
                   (SELECT count(*) FROM mesh_jobs.receipts
                    WHERE namespace = '{NS}' AND request_key LIKE 'repo.sync.inventory.step.v1/{revision}/%')
        """) == f"{pages}|{entries}|{receipts}"


def tree_node(path, *, size=None, sha=SOURCE_SHA, directory=False):
    return dict(path=path, sha=sha, byte_size=size, directory=directory)


def root_payload(head, entries=(), truncated=False):
    return dict(installation_id=RUNS["INSTALL"], repository_id=RUNS["REPO"], head_sha=head,
                root_sha=ROOT_SHA, directory_count=0, truncated=truncated, entries=list(entries))


def page_payload(head, offset, entries):
    rows = PRODUCER["canonical_rows"](entries)
    return dict(entries=entries, coverage=dict(
        tree_key=f"{RUNS['INSTALL']}/{RUNS['REPO']}/{head}/{ROOT_SHA}", start=offset,
        entry_count=len(entries), total_bytes=sum(row.get("byte_size", 0) for row in entries),
        rows=rows, digest=sha256(rows.encode()).hexdigest(),
    ))


def verify_legacy(gate, head):
    revision = gate.revision(head)
    gate.enqueue_first(revision)
    context = gate.claim()
    assert gate.db.query(f"SELECT revision FROM public.repo_sync_read_inventory_scope({Q(context)})",
                         WORKER) == str(revision)
    entries = [dict(path="legacy.ts", blob_sha=SOURCE_SHA, byte_size=len(SOURCE))]
    assert gate.record(revision, context, entries) == "written"
    assert gate.seal(revision, context, entries)["coverage_digest"] == INVENTORY["digest"](entries)
    gate.settle(context)


def verify_fences(gate):
    db = gate.db
    head = "1" * 40
    revision = gate.revision(head)
    gate.enqueue_first(revision)
    first = gate.claim()
    assert gate.checkpoint("lookup", first) == "root"
    claim = json.loads(first)
    for changed in (dict(tags=["forged"]), dict(max_attempts=100), dict(metadata={"forged": True})):
        gate.checkpoint("lookup", json.dumps(claim | changed), error="live Jobs claim" if "metadata" not in changed
                        else "no longer owns its lease")
    for invalid in (0, -1, "1", 2**31, None):
        gate.checkpoint("lookup", json.dumps(claim | dict(args=claim["args"] | dict(step=invalid))),
                        error="invalid repo.sync inventory args")
    duplicate = '{"id":"forged",' + first[1:]
    gate.checkpoint("lookup", duplicate, error="ambiguous repo.sync inventory claim")
    gate.sql_commit(duplicate, revision, "root", root_payload(head), error="22023")
    db.query(f"SELECT * FROM public.repo_sync_read_inventory_checkpoint({Q(first)})",
             "bind_api", error="42501")
    db.query("SELECT * FROM public.repo_sync_inventory_checkpoints", WORKER, error="42501")
    restored = db.query(AUTH["scoped"](f"SELECT * FROM public.repo_sync_read_inventory_checkpoint({Q(first)}); "
                                      "SELECT current_setting('bind.project_id'), current_setting('bind.org_id')",
                                      2, AUTH["OTHER_ORG"]), WORKER)
    assert restored.splitlines()[-1] == f"2|{AUTH['OTHER_ORG']}"

    # A real job and a receipt under the exact reserved key are insufficient
    # without a step admitted by the predecessor's transaction.
    fake = gate.attempt(f"repo.sync.inventory.step.v1/{revision}/1",
                        dict(phase="inventory", revision=revision, step=1))
    gate.checkpoint("lookup", fake, error="requires the intended Jobs phase")
    gate.sql_commit(first, revision, "root", root_payload(head), error="23514")
    assert db.query(f"SELECT count(*) FROM public.repo_sync_inventory_checkpoints WHERE revision = {revision}") == "0"
    gate.cancel(fake)
    gate.settle(fake)
    gate.cancel(first)
    gate.checkpoint("lookup", first, error="no longer owns its lease")
    gate.sql_commit(first, revision, "root", root_payload(head), error="42501")
    gate.settle(first)

    head = "2" * 40
    revision = gate.revision(head)
    gate.enqueue_first(revision)
    first = gate.claim()
    root = root_payload(head, truncated=True)
    gate.sql_commit(first, revision, "root", root)
    gate.sql_commit(first, revision, "root", root)
    gate.sql_commit(first, revision, "root", root | dict(root_sha=SECOND_TREE), error="23514")
    assert gate.checkpoint("lookup", first) == "committed"
    db.query(f"SELECT * FROM public.repo_sync_read_inventory_scope({Q(first)})", WORKER, error="55000")
    directory = gate.claim()
    assert gate.checkpoint("lookup", directory) == "directory:"
    listing = dict(installation_id=RUNS["INSTALL"], repository_id=RUNS["REPO"], head_sha=head,
                   path="", sha=ROOT_SHA, entries=[])
    gate.sql_commit(directory, revision, "directory", listing | dict(sha=SECOND_TREE), error="23514")
    gate.sql_commit(directory, revision, "directory", listing | dict(head_sha="1" * 40), error="23514")
    gate.sql_commit(directory, revision, "directory", listing | dict(entries=[
        tree_node("moved/a.ts", size=len(SOURCE)),
    ]), error="22023")
    gate.sql_commit(directory, revision, "directory", listing | dict(entries=[
        tree_node("a.ts", size=len(SOURCE)), tree_node("z.ts", size=len(SOURCE)),
    ]))
    gate.settle(first)
    gate.settle(directory)
    coverage = gate.claim()
    assert gate.checkpoint("lookup", coverage) == "coverage:0"
    db.query(AUTH["scoped"](f"SELECT public.repo_sync_record_inventory_page({Q(coverage)}, {revision}, '[]')"),
             WORKER, error="55000")
    db.query(AUTH["scoped"](f"SELECT public.repo_sync_seal_inventory({Q(coverage)}, {revision}, 0, '{'a' * 64}')"),
             WORKER, error="55000")
    gate.sql_commit(coverage, revision, "seal", {}, error="55000")
    a, z = [dict(path=path, blob_sha=SOURCE_SHA, byte_size=len(SOURCE)) for path in ("a.ts", "z.ts")]
    one, two = page_payload(head, 0, [a]), page_payload(head, 1, [z])
    gate.sql_commit(coverage, revision, "coverage", two, error="23514")
    gate.sql_commit(coverage, revision, "coverage", page_payload(head, 0, [z, a]), error="23514")
    gate.sql_commit(coverage, revision, "coverage", one | {"coverage": one["coverage"] | {"rows": "wrong"}},
                    error="23514")
    gate.sql_commit(coverage, revision, "coverage", one, rollback=True)
    gate.verify_counts(revision, 0, 0, 2)
    gate.sql_commit(coverage, revision, "coverage", one)
    gate.sql_commit(coverage, revision, "coverage", one)
    gate.sql_commit(coverage, revision, "coverage", two, error="23514")
    second = gate.claim()
    assert gate.checkpoint("lookup", second) == "coverage:1"
    gate.sql_commit(second, revision, "coverage", one, error="23514")
    gate.cancel(second)
    gate.sql_commit(second, revision, "coverage", two, error="42501")
    gate.verify_counts(revision, 1, 1, 3)
    gate.settle(coverage)
    gate.settle(second)

    # Cancellation and supersession fence both the lookup and the write.
    head = "3" * 40
    revision = gate.revision(head)
    gate.enqueue_first(revision)
    first = gate.claim()
    gate.sql_commit(first, revision, "root", root_payload(head))
    gate.settle(first)
    seal = gate.claim()
    assert gate.checkpoint("lookup", seal) == "seal"
    result = gate.sql_commit(seal, revision, "seal", {})
    assert result == gate.sql_commit(seal, revision, "seal", {})
    assert sha256(b"").hexdigest() in result
    gate.revision("4" * 40)
    gate.checkpoint("lookup", seal, error="no longer current and active")
    gate.sql_commit(seal, revision, "seal", {}, error="55000")
    gate.settle(seal)
    print("PASS exact claims, forged and crossed steps, cancellation, supersession, conflicts, and identical replay",
          flush=True)


def verify_native_chain(gate):
    db = gate.db
    head = "5" * 40
    revision = gate.revision(head)
    commit = gate.cache / str(RUNS["REPO"]) / head
    commit.mkdir(parents=True)
    gate.fixture(f"/git/commits/{head}", dict(sha=head, tree=dict(sha=ROOT_SHA)))
    gate.fixture(f"/git/trees/{ROOT_SHA}?recursive=1", dict(sha=ROOT_SHA, truncated=True, tree=[]))

    # The producer must traverse more than 100 fresh Jobs even at its full
    # 200-entry coverage budget. Distinct path orders cross the two direct listings.
    expected = []
    root_nodes = [dict(path="d", sha=SECOND_TREE, type="tree", mode="040000")]
    directory_nodes = []
    for index in range(50000):
        component = f"{index:05}.ts" if index in (0, 1, 200, 49999) else f"{index:05}.txt"
        nested = index % 2 != 0
        path = f"d/{component}" if nested else component
        if component.endswith(".ts"):
            (commit / Path(path).parent).mkdir(parents=True, exist_ok=True)
            (commit / path).write_bytes(SOURCE)
            expected.append(dict(path=path, blob_sha=SOURCE_SHA, byte_size=len(SOURCE)))
        else:
            expected.append(dict(path=path, reason="unsupported_path"))
        (directory_nodes if nested else root_nodes).append(
            dict(path=component, sha=SOURCE_SHA, mode="100644", type="blob", size=len(SOURCE)))
    gate.fixture(f"/git/trees/{ROOT_SHA}", dict(sha=ROOT_SHA, truncated=False, tree=root_nodes))
    gate.fixture(f"/git/trees/{SECOND_TREE}", dict(sha=SECOND_TREE, truncated=False, tree=directory_nodes))

    # Rollback of an actual producer transaction removes even the newly created
    # Jobs receipt. The same original claim can then progress.
    gate.enqueue_first(revision)
    first = gate.claim()
    gate.checkpoint("apply", first, "fixture requested rollback", GATE_ROLLBACK="1")
    gate.verify_counts(revision, 0, 0, 0)
    assert gate.checkpoint("lookup", first) == "root"
    job_id = json.loads(first)["id"]
    db.query(f"UPDATE mesh_jobs.jobs SET lease_expires_at_ms = mesh_jobs.now_ms() - 1 WHERE id = {Q(job_id)}")
    db.query(f"SELECT mesh_jobs.recover('{NS}', 10, '[\"github\"]')", OWNER)
    db.query(f"""
        SELECT pg_sleep(greatest(scheduled_at_ms - mesh_jobs.now_ms(), 0) / 1000.0)
        FROM mesh_jobs.jobs WHERE namespace = '{NS}' AND id = {Q(job_id)}
    """, OWNER)

    with AUTH["process"]([gate.binary_checkpoint, "serve"], gate.command_env()) as runner:
        deadline = time.monotonic() + 180
        while time.monotonic() < deadline:
            state = db.query(f"""
                SELECT (SELECT count(*) FROM public.repo_sync_inventory_steps WHERE revision = {revision}),
                       (SELECT count(*) FROM public.repo_sync_inventory_steps AS steps
                        JOIN mesh_jobs.jobs AS job ON job.namespace = '{NS}' AND job.id = steps.job_id
                        WHERE steps.revision = {revision} AND job.state = 'completed')
            """)
            if state == "254|254":
                break
            assert runner.poll() is None, runner.communicate()
            assert db.query(f"""
                SELECT coalesce(jsonb_agg(job.errors)::text, '[]') FROM public.repo_sync_inventory_steps AS steps
                JOIN mesh_jobs.jobs AS job ON job.namespace = '{NS}' AND job.id = steps.job_id
                WHERE steps.revision = {revision} AND job.state = 'discarded'
            """) == "[]"
            time.sleep(0.3)
        else:
            raise AssertionError((state, db.query(f"""
                SELECT steps.step, job.state, job.attempt, job.errors FROM public.repo_sync_inventory_steps AS steps
                JOIN mesh_jobs.jobs AS job ON job.namespace = '{NS}' AND job.id = steps.job_id
                WHERE steps.revision = {revision} AND job.state <> 'completed' ORDER BY steps.step
            """)))
        runner.terminate()
        report = json.loads(AUTH["finish"](runner))
    assert report["wakeups"]["notification_scans"] > 100, report

    gate.verify_counts(revision, 250, 50000, 253)
    assert db.query(f"""
        SELECT string_agg(steps.step::text, ',' ORDER BY steps.step)
        FROM public.repo_sync_inventory_steps AS steps
        JOIN mesh_jobs.jobs AS job ON job.namespace = '{NS}' AND job.id = steps.job_id
        WHERE steps.revision = {revision} AND job.attempt > 1
    """) == "0,4,5"
    assert db.query(f"""
        SELECT bool_and(job.run = 1 AND job.attempt <= 2 AND job.max_attempts = 20
            AND job.args = CASE WHEN steps.step = 0 THEN jsonb_build_object('phase', 'inventory', 'revision', {revision})
                ELSE jsonb_build_object('phase', 'inventory', 'revision', {revision}, 'step', steps.step) END
            AND receipt.receipt->>'id' = job.id::text AND receipt.receipt->>'effect_key' = job.id::text || '/1')
        FROM public.repo_sync_inventory_steps AS steps
        JOIN mesh_jobs.jobs AS job ON job.namespace = '{NS}' AND job.id = steps.job_id
        JOIN mesh_jobs.receipts AS receipt ON receipt.namespace = job.namespace
            AND receipt.request_key = CASE WHEN steps.step = 0 THEN 'repo.sync.inventory.v1/{revision}'
                ELSE 'repo.sync.inventory.step.v1/{revision}/' || steps.step END
        WHERE steps.revision = {revision}
    """) == "t"
    coverage = INVENTORY["digest"](expected)
    assert db.query(f"""
        SELECT coverage_digest, entry_count, total_bytes, chunk_count
        FROM public.repo_sync_inventory_seals WHERE revision = {revision}
    """) == f"{coverage}|50000|{4 * len(SOURCE)}|1"

    for table in ("checkpoints", "steps", "tree_nodes", "slices", "entries", "seals"):
        assert db.query(f"""
            SELECT count(*) > 0 AND bool_and(to_jsonb(saved)::text !~ 'checkpoint-source-marker|provider[.]invalid|https://')
            FROM public.repo_sync_inventory_{table} AS saved WHERE revision = {revision}
        """) == "t", table
    assert db.query(f"""
        SELECT count(*) = 254
           AND bool_and(to_jsonb(job)::text !~ 'checkpoint-source-marker|provider[.]invalid|https://'
                    AND to_jsonb(receipt)::text !~ 'checkpoint-source-marker|provider[.]invalid|https://')
        FROM public.repo_sync_inventory_steps AS steps
        JOIN mesh_jobs.jobs AS job ON job.namespace = '{NS}' AND job.id = steps.job_id
        JOIN mesh_jobs.receipts AS receipt ON receipt.namespace = job.namespace
            AND receipt.request_key = CASE WHEN steps.step = 0 THEN 'repo.sync.inventory.v1/{revision}'
                ELSE 'repo.sync.inventory.step.v1/{revision}/' || steps.step END
        WHERE steps.revision = {revision}
    """) == "t"
    print("PASS native Jobs wake and retry, page/slice/receipt rollback, 50,000 paths, and metadata-only persistence",
          flush=True)


def main():
    with TemporaryDirectory(prefix="bind-repo-sync-checkpoint-") as temp:
        work = Path(temp)
        ignore = shutil.ignore_patterns(".mesh", ".build", "build", "mesh.lock", "__pycache__")
        for package in ("services/worker/repo_sync", "lib/github_app/incremental", "lib/record"):
            shutil.copytree(ROOT / package, work / package, ignore=ignore)
        subprocess.run([work / "lib/github_app/incremental/blob/build-native.sh"], check=True, timeout=90)
        staged = work / "services/worker/repo_sync"
        compiler = os.environ.get("MESHC", "meshc")
        for project, name in (("tests/run", "runs"), ("inventory/tests/driver", "inventory"),
                              ("inventory/checkpoint/tests/driver", "checkpoint")):
            subprocess.run([compiler, "build", staged / project, "--output", work / name], check=True, timeout=120)
        with DB["POSTGRES"](work) as db:
            version = db.query("SHOW server_version", database="postgres")
            assert version.startswith("17."), version
            INVENTORY["migrate"](db)
            runner = runpy.run_path(str(ROOT / "scripts/migrate"))
            pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= MIGRATION + ".up.sql"]
            assert pairs[-1][0].filename == MIGRATION + ".up.sql"
            for _ in range(2):
                runner["migrate_postgres"](db.url(OWNER, "bind_test"), pairs)
            gate = Gate(db, work)
            assert gate.call("migrate") == "migrated"
            db.query(f"INSERT INTO mesh_jobs.queues (namespace, name, concurrency) VALUES ('{NS}', 'github', 40)", OWNER)
            mesh = Path(os.environ.get("BIND_MESH_SOURCE", ROOT / "vendor/mesh"))
            subprocess.run([*db.psql(OWNER, "bind_test"), "-v", "producer=bind_worker", "-v", "worker=bind_worker",
                            "-v", f"operator={OWNER}", "-v", f"inspector={OWNER}",
                            "-f", mesh / "scripts/fixtures/jobs-role-grants.sql"], check=True, timeout=15)
            verify_legacy(gate, "6" * 40)
            verify_fences(gate)
            verify_native_chain(gate)
            migration = ROOT / "db/migrations/postgres" / f"{MIGRATION}.down.sql"
            db.query("BEGIN; " + migration.read_text() + " COMMIT;", OWNER)
            assert db.query("SELECT to_regclass('public.repo_sync_inventory_checkpoints') IS NULL") == "t"
            assert db.query("SELECT count(*) = 3 FROM public.repo_sync_inventory_seals") == "t"
            verify_legacy(gate, "7" * 40)
            print(f"PASS checkout checkpoint migration and down migration on PostgreSQL {version}")


if __name__ == "__main__":
    main()
