#!/usr/bin/env python3
"""Exercise the repo.sync driver with the pinned Mesh runner and PostgreSQL 17."""

import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory
import time


HERE = Path(__file__).resolve().parent
RUNS = runpy.run_path(str(HERE / "verify_runs.py"))
AUTH, DB, Q = (RUNS[key] for key in ("AUTH", "DB", "Q"))
OWNER, WORKER, NS = (RUNS[key] for key in ("OWNER", "WORKER", "NS"))
MAIN, RELEASE, INSTALL = (RUNS[key] for key in ("MAIN", "RELEASE", "INSTALL"))
PUSH, STABLE, PROJECT = (AUTH[key] for key in ("PUSH", "STABLE", "PROJECT"))
PROCESS, FINISH, WRITE = (AUTH[key] for key in ("process", "finish", "write"))
SHA = RUNS["sha"]
MIGRATION = "20261127180000_repo_sync_push_cursor"


class Gate(RUNS["Gate"]):
    def drive(self, context, head=SHA("a"), error=None, **env):
        result = json.loads(self.call("drive", context, GATE_HEAD=head, **env))
        if error:
            assert result["action"] == "fail" and error in result["reason"], result
        else:
            assert result == {"action": "complete"}, result

    def reads(self, label):
        return self.db.query(f"SELECT project_id, git_ref FROM public.gate_head_reads WHERE label = {Q(label)} ORDER BY id")

    def release(self, label, head):
        self.db.query(f"INSERT INTO public.gate_head_replies VALUES ({Q(label)}, {Q(head)})")

    def current(self, target=MAIN):
        return self.db.query(f"""
            SELECT r.state, r.head_sha FROM public.repo_sync_refs f JOIN public.repo_sync_runs r
                ON r.revision = f.current_revision
            WHERE f.project_id = {target['project_id']} AND f.git_ref = {Q(target['ref'])}
        """)

    def cursor(self, job):
        return self.db.query(f"""
            SELECT project_id, git_ref FROM public.repo_sync_push_cursors WHERE effect_key = {Q(job + '/1')}
        """)

    def hold_provider(self, context, label, ref=MAIN["ref"]):
        return PROCESS(self.command("drive", context), self.env(GATE_LABEL=label, GATE_HOLD_REF=ref, GATE_HEAD=SHA("8")))

    def enqueued_attempt(self, label, args):
        spec = dict(worker="repo.sync", queue="github", args=args, request_key=label,
                    timeout_ms=30_000, backoff_base_ms=4_000, backoff_max_ms=4_000)
        return json.loads(self.call("enqueue", NS, json.dumps(spec)))["id"]


def migrate(db):
    RUNS["migrate"](db)
    runner = runpy.run_path(str(RUNS["ROOT"] / "scripts/migrate"))
    pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= MIGRATION + ".up.sql"]
    assert pairs[-1][0].filename == MIGRATION + ".up.sql"
    for _ in range(2):
        runner["migrate_postgres"](db.url(OWNER, "bind_test"), pairs)
    db.query("""
        CREATE TABLE public.gate_head_reads (
            id bigint GENERATED ALWAYS AS IDENTITY, label text, project_id bigint, git_ref text, budget_ms bigint
        );
        CREATE TABLE public.gate_head_replies (label text PRIMARY KEY, head text);
        CREATE TABLE public.gate_inventory_intents (
            request_key text PRIMARY KEY, revision bigint UNIQUE
                REFERENCES public.repo_sync_runs (revision) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED,
            project_id bigint, git_ref text, head text, generation text
        );
        GRANT INSERT, SELECT ON public.gate_head_reads TO bind_worker;
        GRANT SELECT ON public.gate_head_replies TO bind_worker;
        GRANT INSERT, SELECT ON public.gate_inventory_intents TO bind_worker;
    """)
    db.query("SELECT * FROM public.repo_sync_push_cursors", WORKER, error="42501")
    db.query("SELECT * FROM public.repo_sync_read_push_cursor('{}')", "bind_api", error="42501")


def native_connect_and_push(gate):
    db = gate.db
    connect = gate.enqueued_attempt("native-connect", MAIN)
    push = gate.enqueued_attempt("native-push", PUSH)
    with PROCESS(gate.command("serve"), gate.env(GATE_HEAD=SHA("a"), GATE_DEFER_JOB=push,
                                                 GATE_DEFER_REF=MAIN["ref"])) as proc:
        gate.watch(f"SELECT state = 'retryable' FROM mesh_jobs.jobs WHERE id = {Q(push)}", proc)
        assert gate.reads(connect) == f"1|{MAIN['ref']}"
        assert gate.cursor(connect) == ""
        assert gate.cursor(push) == f"1|{RELEASE['ref']}"
        assert gate.current() == f"active|{SHA('a')}"
        assert db.query(f"SELECT scheduled_at_ms > mesh_jobs.now_ms() FROM mesh_jobs.jobs WHERE id = {Q(push)}") == "t"
        proc.terminate()
        FINISH(proc)

    with PROCESS(gate.command("serve"), gate.env(GATE_HEAD=SHA("b"))) as proc:
        gate.watch(f"SELECT state = 'completed' AND attempt = 2 FROM mesh_jobs.jobs WHERE id = {Q(push)}", proc)
        proc.terminate()
        FINISH(proc)
    assert gate.reads(push).splitlines() == [f"1|{RELEASE['ref']}", f"1|{MAIN['ref']}", f"1|{MAIN['ref']}", f"{PROJECT}|{STABLE}"]
    assert gate.cursor(push) == f"{PROJECT}|{STABLE}"
    assert db.query("SELECT project_id, git_ref, head FROM public.gate_inventory_intents ORDER BY revision").splitlines() == [
        f"1|{MAIN['ref']}|{SHA('a')}", f"1|{RELEASE['ref']}|{SHA('a')}",
        f"1|{MAIN['ref']}|{SHA('b')}", f"{PROJECT}|{STABLE}|{SHA('b')}",
    ]
    print("PASS fresh-process Jobs connect, scoped multi-page push and durable governor deferral across runner restart", flush=True)


def replay_and_supersession(gate):
    db = gate.db
    for first_head, newer_head in [("c", "c"), ("d", "e")]:
        slow = gate.attempt(f"slow-{first_head}")
        fast = gate.attempt(f"fast-{first_head}")
        label = f"stalled-{first_head}"
        with gate.hold_provider(slow, label) as proc:
            gate.watch(f"SELECT EXISTS (SELECT FROM public.gate_head_reads WHERE label = {Q(label)})", proc)
            ticket = db.query("SELECT max(ticket) FROM public.repo_sync_observations")
            assert db.query(f"SELECT observed_head IS NULL FROM public.repo_sync_observations WHERE ticket = {ticket}") == "t"
            gate.drive(fast, SHA(newer_head))
            gate.release(label, SHA(first_head))
            assert json.loads(FINISH(proc)) == {"action": "complete"}
        assert gate.current() == f"active|{SHA(newer_head)}"
        assert db.query(f"SELECT count(*) FROM public.gate_inventory_intents WHERE head = {Q(SHA(first_head))}") == (
            "1" if first_head == newer_head else "0"
        )
    assert db.query("""
        SELECT bool_and(i.request_key = 'repo.sync.inventory:v1:' || i.revision::text
            AND (i.project_id, i.git_ref, i.head, i.generation) = (r.project_id, r.git_ref, r.head_sha, r.generation))
        FROM public.gate_inventory_intents i JOIN public.repo_sync_runs r USING (revision)
    """) == "t"
    print("PASS reservation committed before read, concurrent same-head replay and superseded observations", flush=True)


def replay_push_context(gate):
    context = gate.attempt("same-push-context", PUSH)
    job = json.loads(context)["id"]
    with gate.hold_provider(context, "stalled-push", RELEASE["ref"]) as proc:
        gate.watch("SELECT EXISTS (SELECT FROM public.gate_head_reads WHERE label = 'stalled-push')", proc)
        gate.drive(context, SHA("8"))
        assert gate.cursor(job) == f"{PROJECT}|{STABLE}"
        gate.release("stalled-push", SHA("7"))
        assert json.loads(FINISH(proc)) == {"action": "complete"}
    assert gate.db.query(f"SELECT count(*) FROM public.repo_sync_runs WHERE head_sha = {Q(SHA('7'))}") == "0"
    assert gate.db.query(f"SELECT count(*) FROM public.gate_inventory_intents WHERE head = {Q(SHA('8'))}") == "3"
    gate.drive(context, SHA("7"), GATE_LABEL="resumed-push")
    assert gate.reads("resumed-push") == ""
    print("PASS same push context replay respects the committed cursor", flush=True)


def authority_and_deadlines(gate):
    db = gate.db
    label = "revoked-before-dispatch"
    context = gate.attempt(label)
    with PROCESS(db.psql(WORKER, "bind_test")) as revoke:
        WRITE(revoke, f"BEGIN;\nDO $$ BEGIN PERFORM {AUTH['observe']('suspended')}; END $$;\n\\echo locked\n")
        AUTH["expect_lock_marker"](revoke)
        with PROCESS(gate.command("drive", context), gate.env(GATE_LABEL=label, GATE_HEAD=SHA("f"))) as proc:
            gate.watch("""
                SELECT EXISTS (SELECT FROM pg_stat_activity WHERE usename = 'bind_worker'
                    AND query LIKE '%repo_sync_reserve_observation(%' AND cardinality(pg_blocking_pids(pid)) > 0)
            """, proc)
            FINISH(revoke, "COMMIT;\n\\q\n")
            assert "no longer authoritative" in json.loads(FINISH(proc))["reason"]
    assert gate.reads(label) == ""
    assert db.query(f"SELECT {AUTH['observe']('active')}", WORKER) == "t"

    context = gate.attempt("revoked-before-admission")
    with gate.hold_provider(context, "revoked") as proc:
        gate.watch("SELECT EXISTS (SELECT FROM public.gate_head_reads WHERE label = 'revoked')", proc)
        assert db.query(f"SELECT {AUTH['observe']('suspended')}", WORKER) == "t"
        gate.release("revoked", SHA("f"))
        assert "no longer authoritative" in json.loads(FINISH(proc))["reason"]
    assert db.query(f"SELECT {AUTH['observe']('active')}", WORKER) == "t"
    assert db.query(f"SELECT count(*) FROM public.repo_sync_runs WHERE head_sha = {Q(SHA('f'))}") == "0"

    context = gate.attempt("foreign", namespace="other")
    gate.drive(context, error="owns its lease", GATE_LABEL="foreign")
    assert gate.reads("foreign") == ""
    context = gate.attempt("wrong-provider-scope")
    gate.drive(context, error="provider head does not match", GATE_REPLY_REF=RELEASE["ref"])
    context = gate.attempt("late-provider")
    gate.drive(context, error="provider read deadline elapsed", GATE_LABEL="late", GATE_LATE_REF=MAIN["ref"],
               GATE_PROVIDER_MS="100")
    assert 0 < int(db.query("SELECT budget_ms FROM public.gate_head_reads WHERE label = 'late'")) <= 100

    # The provider can use a budget longer than the 5s database transaction limit.
    context = gate.attempt("separate-deadlines")
    with gate.hold_provider(context, "separate-deadlines") as proc:
        gate.watch("SELECT EXISTS (SELECT FROM public.gate_head_reads WHERE label = 'separate-deadlines')", proc)
        assert db.query("""
            SELECT count(*) FROM pg_stat_activity WHERE usename = 'bind_worker' AND xact_start IS NOT NULL
        """) == "0"
        time.sleep(5.1)
        gate.release("separate-deadlines", SHA("f"))
        assert json.loads(FINISH(proc)) == {"action": "complete"}
    assert gate.current() == f"active|{SHA('f')}"
    print("PASS pre-dispatch and admission revocation, namespace and head scope, separate provider and SQL deadlines", flush=True)


def rollback_and_retry(gate):
    db = gate.db
    db.query(f"""
        CREATE FUNCTION public.gate_reject_inventory() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN RAISE EXCEPTION 'fixture rejected inventory commit'; END; $$;
        CREATE CONSTRAINT TRIGGER gate_reject_inventory AFTER INSERT ON public.gate_inventory_intents
            DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
            WHEN (NEW.head = '{SHA('9')}' AND NEW.git_ref = '{MAIN['ref']}')
            EXECUTE FUNCTION public.gate_reject_inventory();
    """)
    job = gate.enqueued_attempt("aborted-handoff", PUSH)
    with PROCESS(gate.command("serve"), gate.env(GATE_HEAD=SHA("9"), GATE_PAGE_SIZE="2")) as proc:
        gate.watch(f"SELECT state = 'retryable' FROM mesh_jobs.jobs WHERE id = {Q(job)}", proc)
        proc.terminate()
        FINISH(proc)
    assert "fixture rejected inventory commit" in db.query(f"SELECT errors FROM mesh_jobs.jobs WHERE id = {Q(job)}")
    assert gate.cursor(job) == f"1|{RELEASE['ref']}"
    assert gate.current() == f"active|{SHA('b')}"
    assert db.query(f"SELECT count(*) FROM public.repo_sync_runs WHERE head_sha = {Q(SHA('9'))}") == "1"
    assert db.query(f"SELECT count(*) FROM public.gate_inventory_intents WHERE head = {Q(SHA('9'))}") == "1"
    assert db.query(f"""
        SELECT observed_head IS NULL FROM public.repo_sync_observations
        WHERE git_ref = {Q(MAIN['ref'])} ORDER BY ticket DESC LIMIT 1
    """) == "t"

    db.query("DROP TRIGGER gate_reject_inventory ON public.gate_inventory_intents")
    with PROCESS(gate.command("serve"), gate.env(GATE_HEAD=SHA("9"), GATE_UNAVAILABLE_REF=STABLE)) as proc:
        gate.watch(f"SELECT state = 'completed' AND attempt = 2 FROM mesh_jobs.jobs WHERE id = {Q(job)}", proc)
        proc.terminate()
        FINISH(proc)
    assert gate.reads(job).splitlines() == [f"1|{RELEASE['ref']}", f"1|{MAIN['ref']}", f"1|{MAIN['ref']}", f"{PROJECT}|{STABLE}"]
    assert gate.cursor(job) == f"{PROJECT}|{STABLE}"
    assert gate.current() == f"active|{SHA('9')}"
    assert db.query(f"SELECT count(*) FROM public.gate_inventory_intents WHERE head = {Q(SHA('9'))}") == "2"
    print("PASS deferred handoff failure rolls back admission and cursor, real retry resumes and skips unavailable ref", flush=True)


def verify_cursor_cleanup(db):
    assert db.query("SELECT count(*) FROM public.repo_sync_push_cursors") == "3"
    assert db.query(f"SELECT {AUTH['presence'](False)}", WORKER) == "t"
    assert db.query("SELECT count(*) FROM public.repo_sync_push_cursors") == "0"
    migrations = RUNS["ROOT"] / "db/migrations/postgres"
    db.query((migrations / f"{MIGRATION}.down.sql").read_text(), OWNER)
    assert db.query("SELECT to_regclass('public.repo_sync_push_cursors') IS NULL") == "t"
    assert db.query("SELECT to_regclass('public.repo_sync_runs') IS NOT NULL") == "t"
    print("PASS repository unlink removes push cursors and down migration preserves run schema", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-repo-sync-driver-") as directory:
        work = Path(directory)
        staged = work / "package"
        shutil.copytree(HERE.parent, staged, ignore=shutil.ignore_patterns(".mesh", "mesh.lock", "__pycache__"))
        binary = work / "repo-sync-driver"
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", staged / "tests/observation", "--output", binary],
                       check=True, timeout=120)
        with DB["POSTGRES"](work) as db:
            version = db.query("SHOW server_version", database="postgres")
            assert version.startswith("17."), version
            migrate(db)
            gate = Gate(db, binary)
            assert gate.call("migrate") == "migrated"
            native_connect_and_push(gate)
            rollback_and_retry(gate)
            assert db.query("SELECT mesh_jobs.queue_control('bind-github', 'github', 'scale', 40)", OWNER)
            replay_and_supersession(gate)
            authority_and_deadlines(gate)
            replay_push_context(gate)
            verify_cursor_cleanup(db)
            print(f"PASS repo.sync observation driver on PostgreSQL {version}")


if __name__ == "__main__":
    main()
