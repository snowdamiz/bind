#!/usr/bin/env python3
"""Exercise publish scope, provider observation, and durable repo.sync handoff."""

import json
import os
from pathlib import Path
import runpy
import select
import subprocess
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
MANIFEST = runpy.run_path(str(HERE / "verify_manifest.py"))
DB, ROOT, OWNER, WORKER, Q = (MANIFEST[key] for key in ("DB", "ROOT", "OWNER", "WORKER", "Q"))
AUTH = MANIFEST["INVENTORY"]["AUTH"]
RUNS = MANIFEST["INVENTORY"]["RUNS"]
MIGRATION = "20261127183300_repo_sync_publish_scope"
sha = MANIFEST["sha"]


def setup(gate):
    db = gate.db
    mesh = Path(os.environ.get("BIND_MESH_SOURCE", ROOT / "vendor/mesh"))
    subprocess.run([*db.psql(OWNER, "bind_test"), "-v", "producer=bind_worker", "-v", "worker=bind_worker",
                    "-v", f"operator={OWNER}", "-v", f"inspector={OWNER}",
                    "-f", mesh / "scripts/fixtures/jobs-role-grants.sql"], check=True, timeout=15)
    MANIFEST["seed_dispositions"](db)
    db.query("""
        CREATE TABLE public.gate_publish_resolution (
            revision bigint PRIMARY KEY, project_id bigint, inventory text, resolution text, files text
        );
        CREATE TABLE public.gate_publish_reads (
            project_id bigint, installation_id bigint, repository_id bigint, git_ref text, budget bigint
        );
        GRANT SELECT ON public.gate_publish_resolution TO bind_worker;
        GRANT INSERT ON public.gate_publish_reads TO bind_worker;
    """)


def stage(gate, name, head, *, claim=True):
    rev, _, seal, job_id = MANIFEST["enqueue_publication"](gate, name, head)
    gate.db.query(f"""
        INSERT INTO public.gate_publish_resolution
        VALUES ({rev}, 1, {Q(seal)}, {Q(MANIFEST["RESOLUTION"])}, {Q(json.dumps(MANIFEST["PROOF"]))})
    """)
    if not claim:
        return rev, job_id
    context = gate.claim()
    assert json.loads(context)["id"] == job_id
    return rev, context


def drive(gate, context, head, **env):
    return gate.call("drive-publish", context, GATE_HEAD=head, **env)


def verify_fresh_process(gate):
    rev, job = stage(gate, "fresh-publish", sha("a"), claim=False)
    with AUTH["process"](gate.command("serve"), gate.env(GATE_HEAD=sha("a"))) as runner:
        gate.watch(f"SELECT state = 'completed' FROM mesh_jobs.jobs WHERE id = {Q(job)}", runner)
        runner.terminate()
        AUTH["finish"](runner)
    assert gate.status("receipt", rev)["state"] == "accepted"
    assert gate.snapshot_count(sha("a")) == "1"
    assert gate.db.query(f"""
        SELECT count(*) = 1 AND bool_and(
            (project_id, installation_id, repository_id, git_ref) =
            (1, {RUNS["INSTALL"]}, {RUNS["REPO"]}, {Q(AUTH["MAIN"])}) AND budget BETWEEN 1 AND 5000)
        FROM public.gate_publish_reads
    """) == "t"
    print("PASS fresh-process publish uses the exact authorized ref and commits one manifest", flush=True)


def verify_preflight_and_replay(gate):
    db = gate.db
    head = sha("b")
    rev, context = stage(gate, "publish-replay", head)
    original = json.loads(context)
    drive(gate, json.dumps(dict(original, max_attempts=original["max_attempts"] + 1)), head,
          error="requires the original live Jobs claim")
    impostor = gate.attempt("unadmitted-publish", args=original["args"])
    drive(gate, impostor, head, error="requires the admitted Jobs phase")
    assert db.query("SELECT count(*) FROM public.gate_publish_reads") == "1"
    assert drive(gate, context, head, GATE_PUBLISH_MODE="defer").startswith("retry ")
    assert drive(gate, context, head, GATE_PUBLISH_MODE="unavailable") == "unavailable"
    drive(gate, context, head, GATE_REPLY_REF=AUTH["RELEASE"], error="provider head does not match")
    drive(gate, context, head, GATE_PUBLISH_MODE="slow", GATE_PROVIDER_MS="100", error="deadline elapsed")
    assert gate.snapshot_count(head) == "0"
    accepted = json.loads(drive(gate, context, head))
    assert accepted["revision"] == rev and accepted["state"] == "accepted"
    reads = db.query("SELECT count(*) FROM public.gate_publish_reads")
    db.query(f"DELETE FROM public.gate_publish_resolution WHERE revision = {rev}")
    gate.next("newer-after-acceptance", sha("d"))
    assert json.loads(drive(gate, context, sha("d"))) == accepted
    assert db.query("SELECT count(*) FROM public.gate_publish_reads") == reads
    print("PASS denied claims keep the provider untouched and historical replay returns the original receipt", flush=True)


def verify_moved_head(gate):
    db = gate.db
    rev, context = stage(gate, "publish-moved-head", sha("d"))
    assert drive(gate, context, sha("e")) == "reobservation"
    assert drive(gate, context, sha("e")) == "reobservation"
    assert gate.snapshot_count(sha("d")) == "0"
    key = Q(f"repo.sync.reobserve.v1/{rev}")
    job = db.query(f"SELECT receipt->>'id' FROM mesh_jobs.receipts WHERE request_key = {key}", OWNER)
    next_context = json.loads(gate.claim())
    assert next_context["id"] == job and next_context["args"] == RUNS["MAIN"]
    raw = json.dumps(next_context)
    run = gate.admit(raw, gate.reserve(raw), sha("e"))
    assert run["head"] == sha("e") and run["revision"] != rev
    assert drive(gate, context, sha("d")) == "obsolete"
    print("PASS moved ref enqueues one exact observation across replay and the new revision fences the old job", flush=True)


def verify_revocation(gate):
    db = gate.db
    rev, context = stage(gate, "publish-revoked", sha("f"))
    with AUTH["process"](gate.command("drive-publish", context),
                         gate.env(GATE_PUBLISH_MODE="hold")) as paused:
        assert select.select([paused.stdout], [], [], 5)[0], "provider request did not start"
        assert paused.stdout.readline().strip() == "provider"
        # Completing this update before releasing the reader proves the provider holds no scope locks.
        db.query(f"SELECT {AUTH['observe']('suspended')}")
        assert AUTH["finish"](paused, sha("d") + "\n") == "obsolete"
    assert gate.snapshot_count(sha("f")) == "0"
    assert db.query(f"SELECT count(*) FROM mesh_jobs.receipts WHERE request_key = 'repo.sync.reobserve.v1/{rev}'",
                    OWNER) == "0"
    print("PASS revocation during the provider read prevents a stale reobservation handoff", flush=True)


def verify_supersession(gate):
    head = sha("7")
    rev, context = stage(gate, "publish-superseded", head)
    with AUTH["process"](gate.command("drive-publish", context),
                         gate.env(GATE_PUBLISH_MODE="hold")) as paused:
        assert select.select([paused.stdout], [], [], 5)[0], "provider request did not start"
        assert paused.stdout.readline().strip() == "provider"
        gate.next("publish-superseding-observation", sha("8"))
        out, err = paused.communicate(head + "\n", timeout=8)
        assert paused.returncode == 1 and not out and "publish revision is no longer current" in err, (out, err)
    assert gate.snapshot_count(head) == "0" and gate.status("receipt", rev) is None
    print("PASS supersession during a matching head read prevents manifest publication", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-repo-sync-publish-driver-") as temp:
        work = Path(temp)
        MANIFEST["build_fixture"](work)
        with DB["POSTGRES"](work) as db:
            version = db.query("SHOW server_version", database="postgres")
            assert version.startswith("17."), version
            gate = MANIFEST["migrated_gate"](db, work, MIGRATION)
            setup(gate)
            verify_fresh_process(gate)
            verify_preflight_and_replay(gate)
            verify_moved_head(gate)
            verify_supersession(gate)
            verify_revocation(gate)
            down = ROOT / "db/migrations/postgres" / f"{MIGRATION}.down.sql"
            db.query("BEGIN; " + down.read_text() + " COMMIT;", OWNER)
            assert gate.snapshot_count(sha("a")) == "1" and gate.snapshot_count(sha("b")) == "1"
            print(f"PASS publish scope rollback preserves manifests on PostgreSQL {version}")


if __name__ == "__main__":
    main()
