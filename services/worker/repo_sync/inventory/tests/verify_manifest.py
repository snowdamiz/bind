#!/usr/bin/env python3
"""Verify that a live repo.sync publish job can commit only a complete manifest."""

import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
INVENTORY = runpy.run_path(str(HERE / "verify.py"))
ROOT, DB, Q, OWNER, WORKER, NS = (INVENTORY[key] for key in ("ROOT", "DB", "Q", "OWNER", "WORKER", "NS"))
Gate, blob, sha = (INVENTORY[key] for key in ("Gate", "blob", "sha"))
scoped = INVENTORY["AUTH"]["scoped"]
REPO = INVENTORY["RUNS"]["REPO"]
MIGRATION = "20261127182610_repo_sync_manifest_publish"
RESOLUTION = "ed" * 32
A_HASH, B_HASH, WRONG_HASH = "01" * 32, "02" * 32, "03" * 32
ENTRIES = [
    blob("a.mts", 1), blob("b.jsx", 2), blob("clock.swift", 3), blob("empty.ts", 0),
    dict(path="notes.txt", reason="unsupported_path"), blob("tsconfig.json", 5),
]
PROOF = [
    dict(ordinal=4, outcome="excluded"), dict(ordinal=3, outcome="poison"),
    dict(ordinal=2, outcome=B_HASH), dict(ordinal=1, outcome=A_HASH),
]


def record_file(db, entry, resolve_hash, language):
    return int(db.query(scoped(f"""
        SELECT public.record_repo_file_index(1, {REPO}, {Q(entry["path"])}, {Q(entry["blob_sha"])},
            decode({Q(resolve_hash)}, 'hex'), 1, {Q(language)}, '[]')
    """), WORKER))


def enqueue_publication(gate, label, head):
    run = gate.next(label, head)
    revision = run["revision"]
    inventory_context = gate.phase(revision)
    gate.record(revision, inventory_context, list(reversed(ENTRIES)))
    seal = gate.seal(revision, inventory_context, ENTRIES)
    receipt = json.loads(gate.call("enqueue-publish", revision))
    return revision, inventory_context, seal["inventory_digest"], receipt["id"]


def claim_publication(gate, label, head):
    revision, inventory_context, seal, job_id = enqueue_publication(gate, label, head)
    context = gate.claim()
    assert job_id == json.loads(context)["id"]
    return revision, inventory_context, seal, context


def publish(gate, revision, context, head, seal, proof=PROOF, resolution=RESOLUTION, error=None):
    result = gate.call("publish-sealed", revision, context, head, seal, resolution, json.dumps(proof), error=error)
    if error is None:
        return json.loads(result)


def seed_dispositions(db):
    second = record_file(db, ENTRIES[1], B_HASH, "jsx")
    first = record_file(db, ENTRIES[0], A_HASH, "ts")
    record_file(db, dict(ENTRIES[0], blob_sha=sha("e")), WRONG_HASH, "ts")
    for entry, language, status in zip(ENTRIES[2:4], ("swift", "ts"), ("poison", "excluded"), strict=True):
        db.query(scoped(f"""
            INSERT INTO public.index_blob_facts (project_id, repo_id, blob_sha, extractor_version, language, status)
            VALUES (1, {REPO}, {Q(entry["blob_sha"])}, 1, {Q(language)}, {Q(status)})
        """), WORKER)
    return first, second


def verify_publication(gate):
    db = gate.db
    first, second = seed_dispositions(db)

    head = sha("a")
    rev, inventory_context, seal, context = claim_publication(gate, "publish-ready", head)
    publish(gate, rev, inventory_context, head, seal, error="requires the live publish Jobs claim")
    impostor = gate.attempt("publish-noncanonical", args={"phase": "publish", "revision": rev})
    publish(gate, rev, impostor, head, seal, error="requires the live publish Jobs claim")
    publish(gate, rev, context, sha("b"), seal, error="head or revision changed")
    publish(gate, rev, context, head, "ff" * 32, error="requires the sealed inventory")
    publish(gate, rev, context, head, seal, PROOF[:-1], error="coverage has the wrong size")
    for wrong in (PROOF[2], dict(ordinal=5, outcome=A_HASH), dict(ordinal=1, outcome=WRONG_HASH),
                  dict(ordinal=1, outcome="poison")):
        publish(gate, rev, context, head, seal, PROOF[:-1] + [wrong], error="do not prove complete coverage")
    db.query(scoped(f"INSERT INTO public.repo_snapshots VALUES (1, {REPO}, {Q(head)}, 1, '{{}}')"),
             WORKER, error="23514")
    db.query(scoped(f"SELECT public.repo_sync_accept_manifest({rev}, {Q(head)}, {Q(seal)}, {Q(RESOLUTION)}, '{{}}')"),
             WORKER, error="42501")
    assert gate.snapshot_count(head) == "0" and gate.status("receipt", rev) is None

    receipt = publish(gate, rev, context, head, seal)
    assert (receipt["state"], receipt["inventory"], receipt["resolution"]) == ("accepted", seal, RESOLUTION)
    assert db.query(f"SELECT file_index_ids FROM public.repo_snapshots WHERE commit_sha = {Q(head)}") == f"{{{first},{second}}}"
    assert publish(gate, rev, context, head, seal, list(reversed(PROOF))) == receipt
    publish(gate, rev, context, head, seal, resolution="ef" * 32, error="already has different digests")
    print("PASS exact live job, immutable proof, typed terminal exclusions and canonical manifest order", flush=True)
    return receipt


def verify_rollback(gate, receipt):
    db = gate.db
    head = sha("b")
    rev, _, seal, context = claim_publication(gate, "publish-rollback", head)
    assert gate.status("lock", rev)["base_revision"] == receipt["revision"]
    assert gate.status("receipt", receipt["revision"]) == receipt
    db.query(f"""
        CREATE FUNCTION public.gate_reject_publication() RETURNS trigger LANGUAGE plpgsql AS '
        BEGIN RAISE EXCEPTION ''fixture rejected commit''; END';
        CREATE CONSTRAINT TRIGGER gate_reject_publication AFTER INSERT ON public.repo_snapshots
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.commit_sha = {Q(head)})
        EXECUTE FUNCTION public.gate_reject_publication();
    """)
    publish(gate, rev, context, head, seal, error="fixture rejected commit")
    assert gate.snapshot_count(head) == "0" and gate.status("receipt", rev) is None
    db.query("DROP TRIGGER gate_reject_publication ON public.repo_snapshots")
    db.query(f"""
        UPDATE mesh_jobs.jobs SET lease_expires_at_ms = mesh_jobs.now_ms() - 1
        WHERE id = {Q(json.loads(context)["id"])}
    """, OWNER)
    publish(gate, rev, context, head, seal, error="requires the live publish Jobs claim")
    assert gate.snapshot_count(head) == "0" and gate.status("receipt", rev) is None

    head = sha("c")
    rev, _, seal, context = claim_publication(gate, "publish-legacy-conflict", head)
    publish(gate, rev, context, head, seal, error="manifest does not match verified coverage")
    assert db.query(f"SELECT file_index_ids FROM public.repo_snapshots WHERE commit_sha = {Q(head)}") == "{}"
    assert gate.status("receipt", rev) is None
    print("PASS commit failure rolls back both writes, expired lease and incompatible legacy snapshot refuse publication",
          flush=True)


def build_fixture(work):
    staged = work / "repo_sync"
    shutil.copytree(HERE.parents[1], staged, ignore=shutil.ignore_patterns(".mesh", "mesh.lock", "__pycache__"))
    compiler = os.environ.get("MESHC", "meshc")
    for project, binary in (("tests/run", "runs"), ("inventory/tests/driver", "inventory")):
        subprocess.run([compiler, "build", staged / project, "--output", work / binary], check=True, timeout=120)


def migrated_gate(db, work, migration):
    INVENTORY["migrate"](db)
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= migration + ".up.sql"]
    assert pairs[-1][0].filename == migration + ".up.sql"
    for _ in range(2):
        runner["migrate_postgres"](db.url(OWNER, "bind_test"), pairs)
    gate = Gate(db, work / "runs", work / "inventory")
    assert gate.call("migrate") == "migrated"
    db.query(f"INSERT INTO mesh_jobs.queues (namespace, name, concurrency) VALUES ('{NS}', 'github', 40)", OWNER)
    return gate


def main():
    with TemporaryDirectory(prefix="bind-repo-sync-manifest-") as temp:
        work = Path(temp)
        build_fixture(work)
        with DB["POSTGRES"](work) as db:
            version = db.query("SHOW server_version", database="postgres")
            assert version.startswith("17."), version
            gate = migrated_gate(db, work, MIGRATION)
            receipt = verify_publication(gate)
            verify_rollback(gate, receipt)
            down = ROOT / "db/migrations/postgres" / f"{MIGRATION}.down.sql"
            db.query("BEGIN; " + down.read_text() + " COMMIT;", OWNER)
            assert gate.status("receipt", receipt["revision"]) == receipt
            assert db.query("""
                SELECT has_function_privilege('bind_worker',
                  'public.repo_sync_accept_manifest(bigint,public.repo_git_sha,text,text,bigint[])','EXECUTE')
            """) == "t"
            print(f"PASS publication rollback migration preserves accepted receipts on PostgreSQL {version}")


if __name__ == "__main__":
    main()
