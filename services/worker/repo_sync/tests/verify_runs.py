#!/usr/bin/env python3
"""Verify durable repo.sync authority against native Mesh Jobs and local PostgreSQL 17."""

import json
import os
from pathlib import Path
import runpy
import select
import shutil
import subprocess
from tempfile import TemporaryDirectory
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
AUTH = runpy.run_path(str(HERE / "verify.py"))
DB = AUTH["DATABASE"]
Q = DB["sql_text"]
MIGRATION = "20261127173900_repo_sync_runs"
OWNER, WORKER = "bind_migrator", "bind_worker"
INSTALL, REPO = AUTH["INSTALL"], AUTH["REPO"]
MAIN = dict(installation_id=INSTALL, repository_id=REPO, project_id=1, ref=AUTH["MAIN"])
RELEASE = dict(MAIN, ref=AUTH["RELEASE"])
NEIGHBOR = dict(MAIN, installation_id=INSTALL - 1, project_id=2)
NS = "bind-github"


def sha(char):
    return char * 40


class Gate:
    def __init__(self, db, binary):
        self.db, self.binary = db, binary

    def env(self, target=MAIN, **overrides):
        return {**os.environ, "GATE_APP_DB": self.db.url(WORKER, "bind_test"),
                "GATE_QUEUE_DB": self.db.url(OWNER, "bind_test"), "GATE_TARGET": json.dumps(target), **overrides}

    def command(self, *args):
        return [self.binary, *map(str, args)]

    def call(self, *args, error=None, **env):
        result = subprocess.run(self.command(*args), env=self.env(**env), text=True, capture_output=True, timeout=10)
        if error:
            assert result.returncode == 1 and error in result.stderr, result
        else:
            assert result.returncode == 0 and not result.stderr, result
        return result.stdout.strip()

    def enqueue(self, label, args=MAIN, namespace=NS):
        spec = dict(worker="repo.sync", queue="github", args=args, request_key=label,
                    timeout_ms=60000, backoff_base_ms=0, backoff_max_ms=0)
        return json.loads(self.call("enqueue", namespace, json.dumps(spec)))["id"]

    def attempt(self, label, args=MAIN, namespace=NS):
        job_id = self.enqueue(label, args, namespace)
        ctx = self.db.query(f"""
            SELECT context FROM mesh_jobs.claim({Q(namespace)}, 'github',
                '[{{"worker":"repo.sync","version":1}}]', 60000)
        """, OWNER)
        assert json.loads(ctx)["id"] == job_id, ctx
        return ctx

    def reserve(self, ctx, **env):
        return int(self.call("reserve", ctx, **env))

    def admit(self, ctx, ticket, head, version=1, **env):
        result = self.call("admit", ctx, ticket, head, version, **env)
        return json.loads(result) if result else None

    def next(self, label, head, version=1, target=MAIN):
        ctx = self.attempt(label, target)
        return self.admit(ctx, self.reserve(ctx, target=target), head, version, target=target)

    def snapshot_count(self, head, version=1):
        return self.db.query(f"SELECT count(*) FROM public.repo_snapshots WHERE (commit_sha, extractor_version)"
                             f" = ({Q(head)}, {version})")

    def status(self, command, revision, **env):
        return json.loads(self.call(command, revision, **env))

    def watch(self, predicate, proc):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if self.db.query(predicate) == "t":
                return
            assert proc.poll() is None, proc.communicate()
            time.sleep(0.015)
        raise AssertionError(predicate)


def migrate(db):
    AUTH["bootstrap"](db)
    db.query(AUTH["scoped"](f"INSERT INTO public.repo_snapshots VALUES (1, {REPO}, '{sha('c')}', 1, '{{}}')"),
             WORKER)
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= MIGRATION + ".up.sql"]
    assert pairs[-1][0].filename == MIGRATION + ".up.sql"
    for _ in range(2):
        runner["migrate_postgres"](db.url(OWNER, "bind_test"), pairs)


def verify_origin(gate):
    db = gate.db
    for table in ("repo_sync_refs", "repo_sync_observations", "repo_sync_runs", "repo_sync_run_result"):
        assert db.query(f"SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'public.{table}'::regclass") == OWNER
        assert db.query(f"SELECT has_table_privilege('bind_worker', 'public.{table}', 'SELECT,INSERT,UPDATE,DELETE')") == "f"
    db.query("SELECT public.repo_sync_lock_run(1)", role="bind_api", error="42501")
    db.query("SELECT public.repo_sync_lock_revision(1, true)", role=WORKER, error="42501")
    nonexistent = dict(id="00000000-0000-0000-0000-000000000123", args=MAIN, worker="repo.sync", queue="github", version=1)
    gate.call("reserve", json.dumps(nonexistent), error="mesh_jobs.jobs")
    assert gate.call("migrate") == "migrated"
    assert db.query("SELECT has_table_privilege('bind_worker', 'mesh_jobs.jobs', 'SELECT,INSERT,UPDATE,DELETE')") == "f"

    # A fresh-process Jobs runner uses the original envelope and a separate connection as bind_worker.
    head = sha("f")
    job = gate.enqueue("native-process", AUTH["PUSH"])
    with AUTH["process"](gate.command("serve"), gate.env(GATE_HEAD=head)) as runner:
        gate.watch(f"SELECT state = 'completed' FROM mesh_jobs.jobs WHERE id = {Q(job)}", runner)
        runner.terminate()
        AUTH["finish"](runner)
    assert db.query(f"SELECT head_sha FROM public.repo_sync_runs WHERE head_sha = {Q(head)}") == head
    db.query(f"SELECT mesh_jobs.queue_control('{NS}', 'github', 'scale', 40)", OWNER)

    ctx = gate.attempt("exact")
    gate.call("reserve", ctx, GATE_APP_DB=db.url(OWNER, "bind_test"), error="require bind_worker")
    gate.call("reserve", ctx, GATE_APP_DB=db.url(WORKER, "postgres"), error="does not exist")
    gate.call("reserve", ctx, target=RELEASE, error="does not select")
    gate.call("reserve", ctx, target=NEIGHBOR, error="does not select")
    gate.call("reserve", ctx, GATE_GENERATION="obsolete", error="no longer authoritative")
    gate.call("reserve-in-one-transaction", ctx, sha("1"), error="committed observation ticket")
    wrong_namespace = gate.attempt("wrong-namespace", namespace="other")
    gate.call("reserve", wrong_namespace, error="owns its lease")

    ticket = gate.reserve(ctx)
    other = gate.attempt("other")
    gate.admit(other, ticket, sha("1"), error="committed observation ticket")
    tampered = dict(json.loads(ctx), metadata={"foreign": True})
    gate.admit(json.dumps(tampered), ticket, sha("1"), error="owns its lease")
    db.query(f"SELECT mesh_jobs.job_control('{NS}', '{json.loads(ctx)['id']}', 'cancel', NULL, NULL)", OWNER)
    gate.admit(ctx, ticket, sha("1"), error="owns its lease")
    assert db.query(f"SELECT revision IS NULL FROM public.repo_sync_observations WHERE ticket = {ticket}") == "t"
    gate.call("reserve", ctx, error="owns its lease")

    expiring = gate.attempt("expiring")
    expired_ticket = gate.reserve(expiring)
    job = json.loads(expiring)["id"]
    db.query(f"UPDATE mesh_jobs.jobs SET lease_expires_at_ms = mesh_jobs.now_ms() - 100 WHERE id = {Q(job)}")
    gate.admit(expiring, expired_ticket, sha("1"), error="owns its lease")
    db.query(f"SELECT mesh_jobs.recover('{NS}', 10, '[\"github\"]')", OWNER)
    retry = db.query(f"""
        SELECT context FROM mesh_jobs.claim('{NS}', 'github', '[{{"worker":"repo.sync","version":1}}]', 60000)
    """, OWNER)
    assert json.loads(retry)["id"] == job and json.loads(retry)["attempt"] > json.loads(expiring)["attempt"]
    gate.admit(retry, expired_ticket, sha("1"), error="committed observation ticket")
    print("PASS native original Jobs scopes, committed reservation, cancellation and lease recovery", flush=True)


def verify_order(gate):
    slow = gate.attempt("slow")
    with AUTH["process"](gate.command("observe", slow), gate.env()) as paused:
        assert select.select([paused.stdout], [], [], 5)[0], "original observation did not reserve"
        old_ticket = int(paused.stdout.readline())
        fast = gate.attempt("fast")
        new_ticket = gate.reserve(fast)
        assert old_ticket < new_ticket
        current = gate.admit(fast, new_ticket, sha("a"))
        assert current["revision"] == new_ticket and current["base_revision"] == 0
        assert AUTH["finish"](paused, sha("b") + "\n") == "null"
    assert gate.admit(fast, new_ticket, sha("a")) == current
    gate.admit(fast, new_ticket, sha("b"), error="already has a different result")

    pending = gate.reserve(slow)
    same = gate.reserve(fast)
    assert gate.admit(fast, same, sha("a")) == current
    assert gate.admit(slow, pending, sha("b")) is None
    assert gate.admit(slow, pending, sha("b")) is None
    gate.admit(slow, pending, sha("a"), error="already has a different result")
    assert gate.admit(fast, new_ticket, sha("a")) == current

    same_but_late = gate.reserve(slow)
    newer_same = gate.reserve(fast)
    assert gate.admit(fast, newer_same, sha("a")) == current
    assert gate.admit(slow, same_but_late, sha("a")) == current
    still_waiting = gate.reserve(slow)
    later_pending = gate.reserve(fast)
    assert still_waiting < later_pending
    assert gate.admit(slow, still_waiting, sha("a")) == current
    assert gate.admit(fast, later_pending, sha("a")) == current

    branch_context = gate.attempt("coalesced", AUTH["PUSH"])
    branch_ticket = gate.reserve(branch_context, target=RELEASE)
    gate.admit(branch_context, branch_ticket, sha("a"), error="committed observation ticket")
    branch = gate.admit(branch_context, branch_ticket, sha("a"), target=RELEASE)
    assert branch["git_ref"] == RELEASE["ref"] and branch["revision"] != current["revision"]
    assert gate.status("lock", current["revision"]) == current
    assert gate.call("phase", current["revision"]) == "written"
    assert gate.status("cancel", current["revision"]) is True
    assert gate.status("cancel", current["revision"]) is True
    assert gate.call("phase", current["revision"], error="no longer active") == ""
    gate.call("publish", current["revision"], "commit", error="revision or provider head changed")
    replay = gate.next("cancelled-replay", sha("a"))
    assert replay == dict(current, state="cancelled")
    replacement = gate.next("changed-after-cancel", sha("b"))
    assert replacement["revision"] > replay["revision"] and replacement["state"] == "active"
    gate.call("phase", replay["revision"], error="no longer current")
    assert gate.snapshot_count(sha("a")) == "0"
    print("PASS reordered observations, same-head watermark, exact ref, cancellation and supersession", flush=True)


def verify_publication(gate):
    db = gate.db
    legacy = gate.next("legacy-same-head", sha("c"))
    assert legacy["base_revision"] == 0 and legacy["state"] == "active"
    assert gate.status("receipt", legacy["revision"]) is None
    gate.call("publish", legacy["revision"], "commit", error="manifest does not match verified coverage")
    assert gate.snapshot_count(sha("c")) == "1"
    assert gate.status("receipt", legacy["revision"]) is None

    head = sha("d")
    run = gate.next("publish", head)
    rev = run["revision"]
    assert run["base_revision"] == 0
    assert db.query(f"SELECT state FROM public.repo_sync_runs WHERE revision = {legacy['revision']}") == "superseded"
    gate.call("phase", legacy["revision"], error="no longer current")
    gate.call("publish", legacy["revision"], "commit", error="no longer current")
    gate.call("publish", rev, "missing", error="manifest does not match verified coverage")
    gate.call("publish", rev, "commit", GATE_HEAD=sha("e"), error="provider head changed")
    gate.call("publish", rev, "commit", GATE_INVENTORY="wrong", error="requires inventory")
    gate.call("publish", rev, "rollback", error="rolled back after receiving receipt")
    db.query(f"""
        CREATE FUNCTION public.gate_reject_manifest() RETURNS trigger LANGUAGE plpgsql AS
        $$ BEGIN RAISE EXCEPTION 'deferred fixture rejects manifest'; END; $$;
        CREATE CONSTRAINT TRIGGER gate_reject_manifest AFTER INSERT ON public.repo_snapshots
            DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
            WHEN (NEW.commit_sha = '{head}') EXECUTE FUNCTION public.gate_reject_manifest();
    """)
    gate.call("publish", rev, "commit", error="deferred fixture rejects manifest")
    db.query("DROP TRIGGER gate_reject_manifest ON public.repo_snapshots; DROP FUNCTION public.gate_reject_manifest()")
    assert gate.snapshot_count(head) == "0"
    assert db.query(f"SELECT count(*) FROM public.repo_file_indexes WHERE path = 'publish-{rev}.ts'") == "0"
    assert gate.status("receipt", rev) is None
    assert gate.status("lock", rev) == run

    with AUTH["process"](gate.command("publish", rev, "hold"), gate.env()) as publisher:
        AUTH["expect_lock_marker"](publisher)
        with AUTH["process"](gate.command("cancel", rev), gate.env()) as cancellation:
            gate.watch("""SELECT EXISTS (SELECT FROM pg_stat_activity WHERE usename = 'bind_worker'
                AND query LIKE '%repo_sync_cancel_run(%' AND cardinality(pg_blocking_pids(pid)) > 0)""", cancellation)
            receipt = json.loads(AUTH["finish"](publisher, "continue\n"))
            assert AUTH["finish"](cancellation) == "false"
    assert receipt == dict(run, state="accepted", inventory="ab" * 32, resolution="cd" * 32)
    assert gate.snapshot_count(head) == "1"
    assert gate.status("receipt", rev) == receipt
    assert json.loads(gate.call("publish", rev, "commit")) == receipt
    gate.call("publish", rev, "commit", GATE_INVENTORY="e" * 64, error="already has different digests")
    assert gate.next("same-accepted-head", head) == receipt
    gate.call("phase", rev, error="no longer active")

    following = gate.next("incremental", sha("e"))
    assert (following["base_revision"], following["base_head"]) == (rev, head)
    assert gate.status("lock", rev) is None
    assert gate.status("receipt", rev) == receipt
    newer_extractor = gate.next("version-change", sha("e"), version=2)
    assert newer_extractor["base_revision"] == 0 and newer_extractor["revision"] > following["revision"]
    assert gate.next("version-replay", sha("e"), version=2) == newer_extractor
    assert gate.status("lock", following["revision"]) is None
    assert gate.status("receipt", rev, GATE_ORG=AUTH["OTHER_ORG"], GATE_PROJECT="2") is None
    print("PASS sealed manifest matching, atomic abort and commit failure, lost acknowledgement and incremental base", flush=True)
    return receipt


def verify_lifecycle(gate, receipt):
    db = gate.db
    neighbor = gate.next("same-repo-neighbor", receipt["head"], target=NEIGHBOR)
    assert neighbor["org_id"] == AUTH["OTHER_ORG"] and neighbor["repository_id"] == REPO
    assert neighbor["base_revision"] == 0
    assert gate.status("lock", neighbor["revision"]) is None
    assert gate.status("lock", neighbor["revision"], GATE_ORG=AUTH["OTHER_ORG"], GATE_PROJECT="2") == neighbor

    project = AUTH["PROJECT"]
    target = AUTH["LINK"]
    deleting = gate.next("deleting", sha("7"), target=target)
    deletion = (f"SELECT public.deletion_append_request({project}, "
                """'10000000-0000-0000-0000-000000000001', '{"kind":"project"}')""")
    db.query(AUTH["scoped"](deletion, project), WORKER)
    assert gate.status("lock", deleting["revision"], GATE_PROJECT=str(project)) is None
    gate.call("phase", deleting["revision"], GATE_PROJECT=str(project), error="no longer current")

    pending = gate.attempt("basis-change")
    ticket = gate.reserve(pending)
    assert db.query(AUTH["scoped"](f"SELECT {AUTH['proof'](name='team/renamed')}"), AUTH["API"]) == "t"
    gate.admit(pending, ticket, receipt["head"], GATE_GENERATION=receipt["generation"], error="no longer authoritative")
    gate.admit(pending, ticket, receipt["head"], error="committed observation ticket")
    assert gate.status("receipt", receipt["revision"]) is None
    assert db.query(f"SELECT state FROM public.repo_sync_runs WHERE revision = {receipt['revision']}") == "accepted"

    relinked = gate.next("new-basis", receipt["head"])
    assert relinked["base_revision"] == 0 and relinked["generation"] != receipt["generation"]
    assert gate.snapshot_count(receipt["head"]) == "1"
    assert db.query(AUTH["scoped"](f"SELECT {AUTH['unlink']()}"), AUTH["API"]) == "t"
    assert db.query("SELECT count(*) FROM public.repo_sync_runs WHERE project_id = 1") == "0"
    assert db.query("SELECT count(*) FROM public.repo_sync_observations WHERE project_id = 1") == "0"
    assert db.query(AUTH["scoped"](f"SELECT {AUTH['link']()}"), AUTH["API"]) == "t"

    current = gate.next("relinked", sha("9"))
    assert current["revision"] > relinked["revision"] and current["base_revision"] == 0
    assert json.loads(gate.call("publish", current["revision"], "commit"))["state"] == "accepted"
    assert db.query(f"SELECT public.github_record_verified_uninstall({INSTALL})", WORKER) == "recorded"
    assert db.query("SELECT count(*) FROM public.repo_sync_refs WHERE project_id = 1") == "0"
    assert gate.snapshot_count(current["head"]) == "0"
    assert gate.status("receipt", current["revision"]) is None
    assert gate.status("lock", neighbor["revision"], GATE_ORG=AUTH["OTHER_ORG"], GATE_PROJECT="2") == neighbor

    db.query(AUTH["scoped"](f"INSERT INTO public.repo_snapshots VALUES (2, {REPO}, '{sha('8')}', 1, '{{}}')",
                            2, AUTH["OTHER_ORG"]), WORKER)
    migration_dir = ROOT / "db/migrations/postgres"
    db.query((migration_dir / f"{MIGRATION}.down.sql").read_text(), OWNER)
    assert db.query("SELECT to_regclass('public.repo_sync_runs') IS NULL") == "t"
    assert gate.snapshot_count(sha("8")) == "1"
    print("PASS cross-tenant isolation, deletion, basis change, unlink, uninstall and down migration retention", flush=True)


def main():
    compiler = os.environ.get("MESHC", "meshc")
    with TemporaryDirectory(prefix="bind-repo-sync-run-") as directory:
        work = Path(directory)
        staged = work / "package"
        shutil.copytree(HERE.parent, staged, ignore=shutil.ignore_patterns(".mesh", "mesh.lock", "__pycache__"))
        binary = work / "repo-sync-run"
        subprocess.run([compiler, "build", staged / "tests/run", "--output", binary], check=True, timeout=120)
        with DB["POSTGRES"](work) as db:
            version = db.query("SHOW server_version", database="postgres")
            assert version.startswith("17."), version
            migrate(db)
            gate = Gate(db, binary)
            verify_origin(gate)
            verify_order(gate)
            receipt = verify_publication(gate)
            verify_lifecycle(gate, receipt)
            print(f"PASS durable repo.sync authority on PostgreSQL {version}")


if __name__ == "__main__":
    main()
