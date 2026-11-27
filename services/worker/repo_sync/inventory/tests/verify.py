#!/usr/bin/env python3
"""Exercise sealed inventory and chunk planning through native Mesh and PostgreSQL 17."""

from functools import cache
from hashlib import sha1, sha256
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from tempfile import TemporaryDirectory


HERE = Path(__file__).resolve().parent
RUNS = runpy.run_path(str(HERE.parents[1] / "tests/verify_runs.py"))
AUTH, DB, ROOT, Q = (RUNS[key] for key in ("AUTH", "DB", "ROOT", "Q"))
OWNER, WORKER, NS = (RUNS[key] for key in ("OWNER", "WORKER", "NS"))
MIGRATION = "20261127175200_repo_sync_inventory"
SCOPE_MIGRATION = "20261127181300_repo_sync_inventory_scope"
MIB = 1024 * 1024


def sha(char):
    return char * 40


@cache
def fixture_blob_sha(size):
    return sha1(f"blob {size}\0".encode("ascii") + b"x" * size).hexdigest()


def blob(path, size=1, oid=None):
    return dict(path=path, blob_sha=fixture_blob_sha(size) if oid is None else oid, byte_size=size)


def digest(entries):
    rows = bytearray()
    for entry in sorted(entries, key=lambda item: item["path"].encode("utf-8")):
        path = sha256(entry["path"].encode("utf-8")).hexdigest()
        value = entry.get("reason") or f"{entry['blob_sha']}:{entry['byte_size']}"
        rows.extend(f"{path}:{value}\n".encode("ascii"))
    return sha256(rows).hexdigest()


def seal_for(run, entries, chunks):
    coverage = digest(entries)
    revision, head, version = (run[key] for key in ("revision", "head", "version"))
    identity = f"bind-repo-sync-inventory-v1:{revision}:{head}:{version}:{coverage}"
    return dict(revision=revision, head_sha=head, extractor_version=version, entry_count=len(entries),
                coverage_digest=coverage, inventory_digest=sha256(identity.encode("ascii")).hexdigest(),
                total_bytes=sum(entry.get("byte_size", 0) for entry in entries), chunk_count=chunks)


class Gate(RUNS["Gate"]):
    def __init__(self, db, run_binary, inventory_binary):
        super().__init__(db, run_binary)
        self.inventory_binary = inventory_binary

    def inventory(self, command, revision, *args, error=None, **env):
        proc = subprocess.run([self.inventory_binary, command, str(revision), *map(str, args)],
                              env=self.env(**env), capture_output=True, text=True, timeout=12)
        if error:
            assert proc.returncode == 1 and error in proc.stderr, (command, revision, proc.returncode, proc.stderr)
            return None
        assert proc.returncode == 0 and not proc.stderr, (command, revision, proc.returncode, proc.stderr)
        return json.loads(proc.stdout) if command != "record" else proc.stdout.strip()

    def claim(self, namespace=NS):
        return self.db.query(f"""
            SELECT context FROM mesh_jobs.claim({Q(namespace)}, 'github',
                '[{{"worker":"repo.sync","version":1}}]', 60000)
        """, OWNER)

    def phase(self, revision, namespace=NS):
        queued = self.inventory("enqueue", revision, namespace)
        context = self.claim(namespace)
        assert queued["id"] == json.loads(context)["id"]
        return context

    def record(self, revision, context, page, **env):
        return self.inventory("record", revision, context, json.dumps(page), **env)

    def scope(self, context, error=None, **env):
        proc = subprocess.run([self.inventory_binary, "scope", context], env=self.env(**env),
                              capture_output=True, text=True, timeout=12)
        if error:
            assert proc.returncode == 1 and error in proc.stderr, proc
        else:
            assert proc.returncode == 0 and proc.stdout.strip() == "authorized" and not proc.stderr, proc

    def seal(self, revision, context, entries, **env):
        return self.inventory("seal", revision, context, len(entries), digest(entries), **env)

    def sql_record(self, revision, context, page, error=None, **scope):
        sql = f"SELECT public.repo_sync_record_inventory_page({Q(context)}, {revision}, {Q(json.dumps(page))})"
        return self.db.query(AUTH["scoped"](sql, **scope), WORKER, error=error)


def migrate(db):
    RUNS["migrate"](db)
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    pairs = [pair for pair in runner["postgres_pairs"]() if pair[0].filename <= SCOPE_MIGRATION + ".up.sql"]
    assert pairs[-1][0].filename == SCOPE_MIGRATION + ".up.sql"
    for _ in range(2):
        runner["migrate_postgres"](db.url(OWNER, "bind_test"), pairs)


def verify_native_scope(gate):
    db = gate.db
    mesh = Path(os.environ.get("BIND_MESH_SOURCE", ROOT / "vendor/mesh"))
    subprocess.run([*db.psql(OWNER, "bind_test"), "-v", "producer=bind_worker", "-v", "worker=bind_worker",
                    "-v", f"operator={OWNER}", "-v", f"inspector={OWNER}",
                    "-f", mesh / "scripts/fixtures/jobs-role-grants.sql"], check=True, timeout=15)
    db.query("""
        CREATE TABLE public.gate_inventory_checkouts (
            revision bigint, project_id bigint, org_id uuid, installation_id bigint,
            repository_id bigint, git_ref text, deletion_epoch bigint, generation text,
            head_sha text, extractor_version integer
        );
        GRANT INSERT ON public.gate_inventory_checkouts TO bind_worker;
    """)
    context = gate.attempt("native-invalid-inventory")
    revision = gate.admit(context, gate.reserve(context), sha("8"))["revision"]
    assert db.query(f"""
        SELECT mesh_jobs.settle(namespace, id, lease_token, '{{"action":"complete"}}', false)
        FROM mesh_jobs.jobs WHERE namespace = '{NS}' AND id = {Q(json.loads(context)["id"])}
    """, OWNER) == "t"
    rejected = {}
    for request, args, reason in (
        (f"repo.sync.inventory.v1/{revision}", dict(phase="inventory", revision=revision, project_id=1),
         "invalid repo.sync inventory args"),
        ("unadmitted-inventory", dict(phase="inventory", revision=revision),
         "requires the admitted Jobs phase"),
    ):
        spec = dict(worker="repo.sync", version=1, queue="github", args=args, request_key=request, max_attempts=1)
        job = json.loads(gate.call("enqueue", NS, json.dumps(spec)))["id"]
        rejected[job] = reason
    origin = gate.enqueue("native-inventory-handoff", RUNS["NEIGHBOR"])
    with AUTH["process"]([gate.inventory_binary, "serve"], gate.env(GATE_HEAD=sha("9"))) as runner:
        gate.watch(f"""
            SELECT (SELECT job.state FROM mesh_jobs.jobs AS job WHERE job.id = {Q(origin)}) = 'completed'
               AND EXISTS (
                 SELECT FROM public.gate_inventory_checkouts AS marker
                 JOIN mesh_jobs.receipts AS receipt ON receipt.namespace = 'bind-github'
                    AND receipt.request_key = 'repo.sync.inventory.v1/' || marker.revision
                 JOIN mesh_jobs.jobs AS phase ON phase.namespace = receipt.namespace
                    AND phase.id = (receipt.receipt->>'id')::uuid
                 WHERE phase.state = 'completed'
                    AND phase.args = jsonb_build_object('phase', 'inventory', 'revision', marker.revision))
        """, runner)
        for job, reason in rejected.items():
            gate.watch(f"""
                SELECT state = 'discarded' AND strpos(errors->0->>'reason', {Q(reason)}) > 0
                FROM mesh_jobs.jobs WHERE id = {Q(job)}
            """, runner)
        runner.terminate()
        AUTH["finish"](runner)
    assert db.query("""
        SELECT count(*) = 1 AND bool_and(
            (marker.project_id, marker.org_id, marker.installation_id, marker.repository_id, marker.git_ref,
             marker.deletion_epoch, marker.generation, marker.head_sha, marker.extractor_version)
          = (run.project_id, run.org_id, run.installation_id, run.repo_id, run.git_ref,
             run.deletion_epoch, run.generation, run.head_sha, run.extractor_version)
            AND marker.project_id = 2 AND marker.extractor_version = 7 AND marker.head_sha = repeat('9', 40))
        FROM public.gate_inventory_checkouts AS marker JOIN public.repo_sync_runs AS run USING (revision)
    """) == "t"
    db.query(f"SELECT mesh_jobs.queue_control('{NS}', 'github', 'scale', 40)", OWNER)
    print("PASS fresh-process handoff, exact scope, released locks, and denial of forged args and receipts", flush=True)


def verify_scope_guards(gate):
    db = gate.db
    rev = gate.next("scope-guards", sha("a"))["revision"]
    args = dict(phase="inventory", revision=rev)
    wrong_receipt = gate.attempt("not-the-phase-request-key", args=args)
    wrong_namespace = gate.phase(rev, namespace="scope-other")
    context = gate.phase(rev)
    claim = json.loads(context)
    call = f"public.repo_sync_read_inventory_scope({Q(context)})"

    for bad_args in (dict(args, revision=str(rev)), dict(args, revision=0), dict(args, revision=1.5),
                     dict(args, revision=2**63), dict(args, project_id=1), dict(args, phase="manifest")):
        gate.scope(json.dumps(dict(claim, args=bad_args)), error="invalid repo.sync inventory args")
    gate.scope(json.dumps(dict(claim, args=dict(args, revision=rev + 1))), error="requires the admitted Jobs phase")
    for invalid in (wrong_receipt, wrong_namespace, json.dumps(dict(claim, effect_key=f"{claim['id']}/2"))):
        gate.scope(invalid, error="requires the admitted Jobs phase")
    gate.scope(json.dumps(dict(claim, metadata={"forged": True})), error="no longer owns its lease")
    for fields in (dict(tags=["forged"]), dict(max_attempts=999), dict(namespace="forged")):
        gate.scope(json.dumps(dict(claim, **fields)), error="requires the original live Jobs claim")

    # The lookup derives scope even on a connection with another tenant's GUCs, and restores them.
    assert db.query(AUTH["scoped"](
        f"SELECT project_id, org_id, revision FROM {call}; "
        "SELECT current_setting('bind.project_id'), current_setting('bind.org_id')", 2, AUTH["OTHER_ORG"]),
        WORKER) == f"1|{AUTH['ORG']}|{rev}\n2|{AUTH['OTHER_ORG']}"
    db.query(f"SELECT pg_current_xact_id(); SELECT * FROM {call}", WORKER, error="25001")
    db.query(f"BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT * FROM {call}", WORKER, error="25001")
    for role in (AUTH["API"], "bind_worker_sandbox", "bind_gateway"):
        db.query(f"SELECT * FROM {call}", role, error="42501")
    db.query("SELECT * FROM public.repo_sync_runs", WORKER, error="42501")
    gate.scope(context, GATE_APP_DB=db.url(OWNER, "bind_test"), error="require bind_worker")

    job = Q(claim["id"])
    request = Q(f"repo.sync.inventory.v1/{rev}")
    receipt_key = f"namespace = '{NS}' AND request_key = {request}"
    receipt = Q(db.query(f"SELECT receipt FROM mesh_jobs.receipts WHERE {receipt_key}"))
    db.query(f"""
        UPDATE mesh_jobs.receipts SET receipt = receipt || '{{"inserted":false,"conflict":true}}'
        WHERE {receipt_key}
    """)
    gate.scope(context, error="requires the admitted Jobs phase")
    db.query(f"UPDATE mesh_jobs.receipts SET receipt = {receipt} WHERE {receipt_key}")
    db.query(f"UPDATE mesh_jobs.jobs SET lease_expires_at_ms = mesh_jobs.now_ms() - 1 WHERE id = {job}")
    gate.scope(context, error="no longer owns its lease")
    db.query(f"SELECT mesh_jobs.recover('{NS}', 10, '[\"github\"]')", OWNER)
    db.query(f"""SELECT pg_sleep(greatest(scheduled_at_ms - mesh_jobs.now_ms(), 0) / 1000.0)
                 FROM mesh_jobs.jobs WHERE namespace = '{NS}' AND id = {job}""")
    retry = gate.claim()
    assert json.loads(retry)["attempt"] == claim["attempt"] + 1
    gate.scope(context, error="no longer owns its lease")
    gate.scope(retry)
    db.query(f"SELECT mesh_jobs.job_control('{NS}', {job}, 'cancel', NULL, NULL)", OWNER)
    gate.scope(retry, error="no longer owns its lease")

    cancelled = gate.next("scope-run-cancel", sha("b"))["revision"]
    context = gate.phase(cancelled)
    assert gate.status("cancel", cancelled)
    gate.scope(context, error="no longer current and active")
    superseded = gate.next("scope-before-replacement", sha("c"))["revision"]
    context = gate.phase(superseded)
    gate.next("scope-replacement", sha("d"))
    gate.scope(context, error="no longer current and active")
    assert db.query("SELECT revision FROM public.gate_inventory_checkouts WHERE project_id = 1") == str(rev)
    print("PASS original claim and receipt, role denial, isolated scope, lease expiry/retry, cancel and supersession",
          flush=True)


def verify_plan(gate):
    run = gate.next("observe-plan", sha("1"))
    rev = run["revision"]
    context = gate.phase(rev)
    long_path = "/".join(["p" * 250] * 15 + ["very-long.ts"])
    first = [blob("A.ts", 0), blob("a.ts", 0, sha("b"))]
    first += [blob(f"b{i:03}.ts", 512 * 1024) for i in range(40)]
    second = [blob("b040.ts")] + [blob(f"c{i:03}.ts") for i in range(199)]
    third = [blob("d.ts"), blob("unicode/é\nquote'file.ts"), blob(long_path)]
    context_file = blob("tsconfig.json", MIB)
    exclusions = [dict(path="Node_Modules/source.ts", reason="ignored_directory"),
                  dict(path="unsupported.txt", reason="unsupported_path"),
                  dict(path="symlink.ts", reason="non_regular"),
                  dict(path="large.ts", reason="file_too_large"),
                  dict(path="long-line.ts", reason="line_too_long")]
    entries = first + second + third + [context_file] + exclusions
    assert gate.record(rev, context, []) == "written"
    assert gate.inventory("read", rev) is None
    gate.seal(rev, context, entries, error="does not match expected coverage")
    assert gate.record(rev, context, list(reversed(entries[100:])) + [third[0]]) == "written"
    gate.seal(rev, context, entries, error="does not match expected coverage")
    assert gate.record(rev, context, entries[:100] + [entries[0]]) == "written"
    assert gate.record(rev, context, [entries[0], third[0], exclusions[0]]) == "written"

    gate.seal(rev, context, first[:-1] + [blob("substitution.ts")] + entries[len(first):],
              error="does not match expected coverage")
    gate.seal(rev, context, first[:-1] + [dict(first[-1], byte_size=2)] + entries[len(first):],
              error="does not match expected coverage")

    expected = seal_for(run, entries, 3)
    assert gate.seal(rev, context, entries, GATE_ROLLBACK="1") == expected
    assert gate.inventory("read", rev) is None
    assert gate.db.query(f"SELECT count(ordinal) FROM public.repo_sync_inventory_entries WHERE revision = {rev}") == "0"
    assert gate.seal(rev, context, entries) == expected
    assert gate.seal(rev, context, list(reversed(entries))) == expected
    gate.seal(rev, context, entries[:-1], error="seal already has different coverage")
    assert gate.record(rev, context, [context_file] + exclusions) == "written"
    gate.record(rev, context, [blob("extra.ts")], error="already sealed")
    gate.record(rev, context, [dict(first[0], byte_size=1)], error="conflicting")
    assert gate.inventory("read", rev) == expected
    identity = expected["inventory_digest"]
    pages = gate.inventory("page", rev, identity, 0) + gate.inventory("page", rev, identity, 200)
    assert [row["ordinal"] for row in pages] == list(range(1, len(entries) + 1))
    assert [row["path"] for row in pages] == sorted(row["path"] for row in entries)
    assert gate.inventory("page", rev, identity, len(entries)) == []
    assert next(row for row in pages if row["path"] == context_file["path"])["kind"] == "context"
    for excluded in exclusions:
        row = next(row for row in pages if row["path"] == excluded["path"])
        assert row["reason"] == excluded["reason"] and row["blob_sha"] is None and row["chunk_no"] is None
    for i, planned in enumerate((first, second, third), 1):
        chunk = gate.inventory("chunk", rev, identity, i)
        assert [(row["path"], row["blob_sha"], row["byte_size"]) for row in chunk] == sorted(
            (row["path"], row["blob_sha"], row["byte_size"]) for row in planned)
        assert all(row["chunk_no"] == i and row["kind"] == "source" for row in chunk)
    assert sum(row["byte_size"] for row in first) == 20 * MIB and len(second) == 200
    gate.inventory("chunk", rev, identity, 4, error="cursor or chunk")
    gate.inventory("page", rev, "0" * 64, 0, error="seal is unavailable or does not match")
    print("PASS unordered pages, exact replay, byte and file thresholds, exclusions and seal rollback", flush=True)
    return rev, context


def verify_write_guards(gate):
    db = gate.db
    origin = gate.attempt("origin")
    run = gate.admit(origin, gate.reserve(origin), sha("2"))
    rev = run["revision"]
    phase_args = dict(phase="inventory", revision=rev)
    other_key = gate.attempt("different-inventory-key", args=phase_args)
    wrong_phase = gate.attempt("manifest-key", args=dict(phase="manifest", revision=rev))
    wrong_namespace = gate.phase(rev, namespace="other")
    context = gate.phase(rev)
    for wrong in (origin, other_key, wrong_phase, wrong_namespace):
        gate.record(rev, wrong, [], error="requires the intended Jobs phase")

    assert gate.inventory("enqueue", rev, NS)["id"] == json.loads(context)["id"]
    wrong_metadata = json.dumps(dict(json.loads(context), metadata={"foreign": True}))
    gate.record(rev, wrong_metadata, [], error="no longer owns its lease")
    gate.record(rev, context, [], GATE_PROJECT="2", GATE_ORG=AUTH["OTHER_ORG"], error="no longer current and active")
    gate.record(rev, context, [], GATE_ORG=AUTH["OTHER_ORG"], error="no longer current and active")

    for page in ({}, [blob(f"p{i}.ts") for i in range(201)], [dict(blob("index.ts"), file_index_id=1)],
                 [dict(blob("source.ts"), body="text")], [dict(path="a.ts", reason="missing")],
                 [dict(path="a.ts", reason="ignored_directory")], [dict(blob("a.ts"), byte_size=-1)],
                 [dict(blob("a.ts"), byte_size=1.5)],
                 [blob("a.ts", 512 * 1024 + 1)], [blob("vendor/file.ts")], [blob("a.txt")],
                 [blob("1:/bad.ts")], [blob("x" * 256 + ".ts")]):
        gate.sql_record(rev, context, page, error="22023")
    for path in ("../escape.ts", "/absolute.ts", "dir//a.ts", "dir\\a.ts"):
        gate.sql_record(rev, context, [blob(path)], error="23514")
    gate.sql_record(rev, context, [blob("not-canonical.ts", oid=sha("A"))], error="23514")
    assert gate.record(rev, context, [blob("rollback.ts")], GATE_ROLLBACK="1") == "written"
    gate.sql_record(rev, context, [blob("duplicate.ts"), blob("duplicate.ts", 2)], error="23514")
    gate.record(rev, context, [blob("first.ts"), blob("second.ts", 2, fixture_blob_sha(1))],
                error="conflicting repo.sync inventory blob size")
    assert db.query(f"SELECT count(*) FROM public.repo_sync_inventory_entries WHERE revision = {rev}") == "0"

    job = json.loads(context)["id"]
    db.query(f"UPDATE mesh_jobs.jobs SET lease_expires_at_ms = mesh_jobs.now_ms() - 1 WHERE id = {Q(job)}")
    gate.record(rev, context, [], error="no longer owns its lease")
    db.query(f"SELECT mesh_jobs.recover('{NS}', 10, '[\"github\"]')", OWNER)
    db.query(f"""SELECT pg_sleep(greatest(scheduled_at_ms - mesh_jobs.now_ms(), 0) / 1000.0)
                 FROM mesh_jobs.jobs WHERE namespace = '{NS}' AND id = {Q(job)}""")
    retry = gate.claim()
    assert json.loads(retry)["id"] == job and json.loads(retry)["attempt"] > json.loads(context)["attempt"]
    gate.record(rev, context, [], error="no longer owns its lease")
    assert gate.record(rev, retry, []) == "written"
    db.query(f"SELECT mesh_jobs.job_control('{NS}', {Q(job)}, 'cancel', NULL, NULL)", OWNER)
    gate.record(rev, retry, [], error="no longer owns its lease")
    assert db.query(f"""
        SELECT mesh_jobs.settle(namespace, id, lease_token, '{{"action":"complete"}}', false)
        FROM mesh_jobs.jobs WHERE namespace = '{NS}' AND id = {Q(job)}
    """, OWNER) == "t"
    db.query(f"SELECT mesh_jobs.job_control('{NS}', {Q(job)}, 'retry', NULL, NULL)", OWNER)
    changed_effect = gate.claim()
    assert json.loads(changed_effect)["id"] == job
    assert json.loads(changed_effect)["effect_key"] != json.loads(retry)["effect_key"]
    gate.record(rev, changed_effect, [], error="requires the intended Jobs phase")

    assert gate.status("cancel", rev)
    gate.seal(rev, retry, [], error="no longer current and active")
    assert gate.inventory("read", rev) is None
    db.query(f"SELECT public.repo_sync_read_inventory({rev})", role=AUTH["API"], error="42501")
    db.query("SELECT * FROM public.repo_sync_inventory_entries", role=WORKER, error="42501")
    db.query("SELECT * FROM public.repo_sync_inventory_seals", role=WORKER, error="42501")
    print("PASS exact Jobs receipt, scope, lease expiration, retry, cancellation and page rollback", flush=True)


def verify_serialization(gate):
    rev = gate.next("serialize-cancellation", sha("6"))["revision"]
    context = gate.phase(rev)
    page = Q(json.dumps([blob("locked.ts")]))
    _, result = gate.db.race(
        AUTH["scoped"](f"SELECT public.repo_sync_record_inventory_page({Q(context)}, {rev}, {page})"),
        AUTH["scoped"](f"SELECT public.repo_sync_cancel_run({rev})"),
        first_role=WORKER, second_role=WORKER,
    )
    assert result == "t"
    assert gate.db.query(f"SELECT path FROM public.repo_sync_inventory_entries WHERE revision = {rev}") == "locked.ts"
    gate.record(rev, context, [blob("late.ts")], error="no longer current and active")
    print("PASS run cancellation waits for inventory writes to commit", flush=True)


def accept_empty(gate, receipt):
    db = gate.db
    rev, head, version, identity = (receipt[key] for key in (
        "revision", "head_sha", "extractor_version", "inventory_digest"))
    sql = f"""
        INSERT INTO public.repo_snapshots (project_id, repo_id, commit_sha, extractor_version, file_index_ids)
        VALUES (1, {RUNS['REPO']}, '{head}', {version}, '{{}}');
        SELECT inventory_digest FROM public.repo_sync_accept_manifest({rev}, '{head}', '{identity}',
            '{'f' * 64}', '{{}}')
    """
    assert db.query(AUTH["scoped"](sql), WORKER) == identity


def verify_receipts(gate, superseded, superseded_context):
    db = gate.db
    rev = superseded
    assert gate.inventory("read", rev) is None
    gate.record(rev, superseded_context, [], error="no longer current and active")
    gate.seal(rev, superseded_context, [], error="no longer current and active")

    old = gate.next("empty", sha("3"))
    rev = old["revision"]
    context = gate.phase(rev)
    receipt = gate.seal(rev, context, [])
    assert receipt == seal_for(old, [], 0)
    assert gate.inventory("page", rev, receipt["inventory_digest"], 0) == []
    accept_empty(gate, receipt)
    gate.record(rev, context, [], error="no longer current and active")
    new = gate.next("different-extractor", old["head"], version=2)
    new_rev = new["revision"]
    assert gate.inventory("read", new_rev) is None and gate.inventory("read", rev) == receipt
    assert gate.status("receipt", rev)["inventory"] == receipt["inventory_digest"]
    assert gate.status("receipt", new_rev) is None
    new_context = gate.phase(new_rev)
    newer = gate.seal(new_rev, new_context, [])
    assert newer == seal_for(new, [], 0) and newer["inventory_digest"] != receipt["inventory_digest"]
    gate.inventory("page", new_rev, receipt["inventory_digest"], 0, error="seal is unavailable or does not match")
    accept_empty(gate, newer)
    assert gate.inventory("read", rev) == receipt and gate.inventory("read", new_rev) == newer
    assert gate.status("receipt", new_rev)["inventory"] == newer["inventory_digest"]

    neighbor = gate.next("neighbor-shares-repo", old["head"], target=RUNS["NEIGHBOR"])
    neighbor_rev = neighbor["revision"]
    neighbor_context = gate.phase(neighbor_rev)
    neighbor_scope = dict(GATE_PROJECT="2", GATE_ORG=AUTH["OTHER_ORG"])
    assert gate.inventory("read", new_rev, **neighbor_scope) is None
    assert gate.inventory("read", neighbor_rev) is None
    gate.seal(neighbor_rev, new_context, [], **neighbor_scope, error="intended Jobs phase")
    assert gate.seal(neighbor_rev, neighbor_context, [], **neighbor_scope) == seal_for(neighbor, [], 0)

    stale = gate.next("before-basis-change", sha("4"))
    stale_context = gate.phase(stale["revision"])
    assert db.query(AUTH["scoped"](f"SELECT {AUTH['proof'](name='team/renamed')}"), AUTH["API"]) == "t"
    assert gate.inventory("read", rev) is None
    assert gate.inventory("read", new_rev) is None
    gate.record(stale["revision"], stale_context, [], error="no longer current and active")
    gate.scope(stale_context, error="no longer current and active")
    deletion = (f"SELECT public.deletion_append_request(2, "
                """'10000000-0000-0000-0000-000000000001', '{"kind":"project"}')""")
    db.query(AUTH["scoped"](deletion, 2, AUTH["OTHER_ORG"]), WORKER)
    gate.seal(neighbor_rev, neighbor_context, [], **neighbor_scope, error="no longer current and active")
    gate.scope(neighbor_context, error="no longer current and active")
    assert gate.inventory("read", neighbor_rev, **neighbor_scope) is None
    print("PASS empty inventory, exact old/new receipts, supersession, tenant, generation and deletion", flush=True)


def verify_archive_bounds(gate):
    db = gate.db
    run = gate.next("bounds", sha("5"))
    rev = run["revision"]
    context = gate.phase(rev)

    def fill(prefix, paths, size):
        db.query(AUTH["scoped"](f"""
            DO $fill$
            DECLARE
                page jsonb;
            BEGIN
                FOR n IN 0..({paths} - 1) / 200 LOOP
                    SELECT jsonb_agg(jsonb_build_object('path', '{prefix}-' || lpad(i::text, 5, '0') || '.ts',
                                                       'blob_sha', '{fixture_blob_sha(size)}', 'byte_size', {size}))
                    INTO page FROM generate_series(n * 200, least(n * 200 + 199, {paths} - 1)) AS i;
                    PERFORM public.repo_sync_record_inventory_page({Q(context)}, {rev}, page);
                END LOOP;
            END
            $fill$;
        """), WORKER)

    fill("full", 4096, 512 * 1024)
    gate.sql_record(rev, context, [blob("one-byte-too-many.ts")], error="23514")
    assert db.query(f"SELECT count(*) FROM public.repo_sync_inventory_entries WHERE revision = {rev}") == "4096"
    assert gate.record(rev, context, [blob("full-00000.ts", 512 * 1024)]) == "written"
    fill("zero", 45904, 0)
    gate.sql_record(rev, context, [dict(path="over-count.txt", reason="unsupported_path")], error="23514")
    assert db.query(f"SELECT count(*) FROM public.repo_sync_inventory_entries WHERE revision = {rev}") == "50000"
    entries = [blob(f"full-{i:05}.ts", 512 * 1024) for i in range(4096)]
    entries.extend(blob(f"zero-{i:05}.ts", 0) for i in range(45904))
    # After 102 byte-limited chunks, the remaining 16 full-size files and
    # the zero-byte files are limited by count.
    count = 102 + (16 + 45904 + 199) // 200
    assert gate.seal(rev, context, entries) == seal_for(run, entries, count)
    print("PASS exact 2 GiB and 50,000-entry inventory, overflow rollback and bounded seal", flush=True)


def main():
    with TemporaryDirectory(prefix="bind-repo-sync-inventory-") as temp:
        work = Path(temp)
        staged = work / "repo_sync"
        shutil.copytree(HERE.parents[1], staged, ignore=shutil.ignore_patterns(".mesh", "mesh.lock", "__pycache__"))
        compiler = os.environ.get("MESHC", "meshc")
        for project, binary in (
            (staged / "tests/run", work / "runs"),
            (staged / "inventory/tests/driver", work / "inventory"),
        ):
            subprocess.run([compiler, "build", project, "--output", binary], check=True, timeout=120)
        with DB["POSTGRES"](work) as db:
            version = db.query("SHOW server_version", database="postgres")
            assert version.startswith("17."), version
            migrate(db)
            gate = Gate(db, work / "runs", work / "inventory")
            assert gate.call("migrate") == "migrated"
            db.query(f"INSERT INTO mesh_jobs.queues (namespace, name, concurrency) VALUES ('{NS}', 'github', 40)", OWNER)
            verify_native_scope(gate)
            verify_scope_guards(gate)
            superseded, context = verify_plan(gate)
            verify_write_guards(gate)
            verify_serialization(gate)
            verify_receipts(gate, superseded, context)
            verify_archive_bounds(gate)
            for name in (SCOPE_MIGRATION, MIGRATION):
                migration = ROOT / "db/migrations/postgres" / f"{name}.down.sql"
                db.query("BEGIN; " + migration.read_text() + " COMMIT;", OWNER)
            assert db.query("SELECT to_regprocedure('public.repo_sync_read_inventory_scope(jsonb)') IS NULL") == "t"
            assert db.query("SELECT to_regclass('public.repo_sync_inventory_entries') IS NULL") == "t"
            assert db.query("SELECT count(*) > 0 FROM public.repo_sync_runs WHERE state = 'accepted'") == "t"
            print(f"PASS down migration preserves run receipts on PostgreSQL {version}")


if __name__ == "__main__":
    main()
