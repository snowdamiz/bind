#!/usr/bin/env python3
"""Verify sealed repo.sync extraction with the pinned Mesh runtime and PostgreSQL 17."""

from hashlib import sha1, sha256
import json
import os
from pathlib import Path
import runpy
import select
import shlex
import subprocess
from tempfile import TemporaryDirectory
import time

HERE = Path(__file__).resolve().parent
PACKAGE = HERE.parent
INVENTORY = runpy.run_path(str(PACKAGE.parent / "repo_sync/inventory/tests/verify.py"))
DB, ROOT, AUTH, Q = (INVENTORY[name] for name in ("DB", "ROOT", "AUTH", "Q"))
OWNER, WORKER, NS = (INVENTORY[name] for name in ("OWNER", "WORKER", "NS"))
MIGRATION = "20261127183817_repo_sync_extract_chunk"
REPO = AUTH["REPO"]


def oid(source):
    return sha1(f"blob {len(source)}\0".encode() + source).hexdigest()


class Gate(INVENTORY["Gate"]):
    def __init__(self, db, work):
        super().__init__(db, work / "runs", work / "inventory")
        self.work = work
        self.extractor = work / "extractor"
        self.parser = ROOT / ".build/indexing/parser"

    def args(self, command, *args):
        return [self.extractor, command, *map(str, args)]

    def extract_env(self, **overrides):
        settings = dict(GATE_ORG=AUTH["ORG"], GATE_HEAD=self.head, GATE_CHECKOUT=str(self.work),
                        GATE_PARSER=str(self.parser))
        return self.env(**(settings | overrides))

    def begin(self, label, sources, *, extra=(), sealed=True):
        self.head = sha1(label.encode()).hexdigest()
        run = self.next(label, self.head, version=2)
        self.revision = run["revision"]
        self.files = {path: dict(path=path, blob_sha=oid(source), byte_size=len(source))
                      for path, source in sources.items()}
        checkout = self.work / self.head
        checkout.mkdir()
        written = {}
        for path, source in sources.items():
            dest = checkout / path
            blob = self.files[path]["blob_sha"]
            if blob in written:
                dest.hardlink_to(written[blob])
            else:
                dest.write_bytes(source)
                written[blob] = dest
        entries = list(self.files.values()) + list(extra)
        ctx = self.phase(self.revision)
        for offset in range(0, len(entries), 200):
            self.record(self.revision, ctx, entries[offset:offset + 200])
        if not sealed:
            self.digest = "0" * 64
            return ctx
        seal = self.seal(self.revision, ctx, entries)
        self.digest = seal["inventory_digest"]
        return seal

    def enqueue_chunk(self, number, *, namespace=NS, claim=True, digest=None):
        spec = subprocess.check_output(self.args("spec", self.revision, digest or self.digest, number),
                                       text=True, timeout=5)
        body = json.loads(spec)
        assert body["request_key"] == f"repo.sync.extract.v1/{self.revision}/{number}"
        # Fast ordinary retry for the gate. Production uses the Jobs default.
        body.update(backoff_base_ms=0, backoff_max_ms=0)
        job = json.loads(self.call("enqueue", namespace, json.dumps(body)))
        if not claim:
            return job["id"]
        context = self.claim(namespace)
        assert json.loads(context)["id"] == job["id"]
        return context

    def extract(self, context, *, error=None, **env):
        proc = subprocess.run(self.args("extract", context), env=self.extract_env(**env),
                              text=True, capture_output=True, timeout=22)
        lines = proc.stdout.splitlines()
        if error:
            assert proc.returncode == 1 and error in proc.stderr, proc
            return lines
        assert proc.returncode == 0 and not proc.stderr, proc
        return json.loads(lines[-1]), lines[:-1]

    def receipt(self, number, *, project="1", digest=None):
        wire = subprocess.check_output(self.args("receipt", self.revision, digest or self.digest, number),
                                       env=self.extract_env(GATE_PROJECT=project), text=True, timeout=5)
        return json.loads(wire)

    def owner(self, sql):
        return self.db.query(sql, OWNER)

    def expire(self, context):
        job = Q(json.loads(context)["id"])
        self.owner(f"UPDATE mesh_jobs.jobs SET lease_expires_at_ms = mesh_jobs.now_ms() - 1 WHERE id = {job}")

    def recover(self, context):
        self.expire(context)
        self.owner(f"SELECT mesh_jobs.recover('{NS}', 10, '[\"github\"]')")
        retry = self.claim()
        before, after = json.loads(context), json.loads(retry)
        assert after["id"] == before["id"] and after["effect_key"] == before["effect_key"]
        assert after["attempt"] == before["attempt"] + 1
        return retry

    def census(self, path):
        blob = Q(self.files[path]["blob_sha"])
        return self.db.query(f"""
          SELECT (SELECT count(*) FROM public.index_blob_parse_events WHERE blob_sha = {blob}),
                 (SELECT count(*) FROM public.index_blob_facts WHERE blob_sha = {blob})
        """)


def verify_chunks(gate):
    large = (b" " * 511 + b"\n") * 1024
    small = b'console.info("chunk facts")\n'
    deep = b"const value = " + b"(" * 256 + b"1" + b")" * 256 + b";\n"
    sources = {f"a{i:03}.ts": large for i in range(40)}
    sources.update({f"b{i:03}.mts": small for i in range(200)})
    sources["z-deep.ts"] = deep
    seal = gate.begin("chunk-limits", sources, extra=[
        INVENTORY["blob"]("tsconfig.json", 2), dict(path="ignored.txt", reason="unsupported_path")
    ])
    assert seal["chunk_count"] == 3

    first = gate.enqueue_chunk(1)
    exact, reads = gate.extract(first)
    assert reads == ["checkout a000.ts"]
    assert (exact["facts_count"], exact["byte_size"]) == (40, 20 * 1024 * 1024)
    assert exact["outcome_digest"] == sha256("".join(f"{i}:facts\n" for i in range(1, 41)).encode()).hexdigest()
    assert gate.receipt(1) == exact and gate.census("a000.ts") == "1|1"
    assert gate.receipt(1, project="2") is None and gate.receipt(1, digest="f" * 64) is None
    retry = gate.recover(first)
    assert gate.extract(first, error="requires the original live Jobs claim") == []
    assert gate.extract(retry, GATE_CHECKOUT="/missing") == (exact, [])

    job = gate.enqueue_chunk(2, claim=False)
    with AUTH["process"](gate.args("serve"), gate.extract_env()) as runner:
        gate.watch(f"SELECT state = 'completed' FROM mesh_jobs.jobs WHERE id = {Q(job)}", runner)
        runner.terminate()
        out, err = runner.communicate(timeout=8)
        assert runner.returncode == 0 and json.loads(out)["outcomes"]["completed"] == 1, (out, err)
        assert err.splitlines() == ["checkout b000.mts"], err
    second = gate.receipt(2)
    assert (second["facts_count"], second["byte_size"], second["job_id"]) == (200, 200 * len(small), job)
    assert gate.census("b000.mts") == "1|1"
    assert gate.db.query(f"""
        SELECT facts->>'language', jsonb_array_length(facts->'calls') FROM public.index_blob_facts
        WHERE blob_sha = {Q(oid(small))}
    """) == "ts|1"

    last = gate.enqueue_chunk(3)
    result, reads = gate.extract(last)
    assert reads == ["checkout z-deep.ts"] and result["excluded_count"] == 1 and result["facts_count"] == 0
    assert gate.extract(last) == (result, [])
    assert gate.db.query("SELECT count(*) FROM public.repo_sync_extract_receipts") == "3"
    print("PASS sealed 20 MiB and 200-file chunks, fresh-process Jobs, native facts, parser exclusion, recovery and replay",
          flush=True)


def verify_denials(gate):
    source = b'console.info("deny")\n'
    unsealed = gate.begin("unsealed", {"deny.js": source}, sealed=False)
    assert gate.extract(unsealed, error="invalid repo.sync extract args") == []
    unsealed_job = gate.enqueue_chunk(1)
    assert gate.extract(unsealed_job, error="requires an exact sealed chunk") == []

    gate.begin("denials", {"deny.js": source})
    wrong_namespace = gate.enqueue_chunk(1, namespace="foreign")
    assert gate.extract(wrong_namespace, error="requires the committed enqueue receipt") == []
    out_of_plan = gate.enqueue_chunk(2)
    assert gate.extract(out_of_plan, error="requires an exact sealed chunk") == []
    bad_digest = gate.enqueue_chunk(3, digest="f" * 64)
    assert gate.extract(bad_digest, error="requires an exact sealed chunk") == []
    original = gate.enqueue_chunk(1)
    claim = json.loads(original)
    impostor = gate.attempt("unbound", claim["args"])
    assert gate.extract(impostor, error="requires the committed enqueue receipt") == []
    for fields in (dict(tags=["forged"]), dict(max_attempts=999), dict(namespace=NS), dict(attempt=999)):
        forged = json.dumps(dict(claim, **fields))
        assert gate.extract(forged, error="requires the original live Jobs claim") == []
    fields = dict(claim["args"], files=["deny.js"])
    assert gate.extract(json.dumps(dict(claim, args=fields)), error="invalid repo.sync extract args") == []
    scope = f"SELECT * FROM public.repo_sync_lock_extract_chunk({Q(original)})"
    gate.db.query(f"SELECT pg_current_xact_id(); {scope}", WORKER, error="25001")
    gate.db.query(scope, AUTH["API"], error="42501")
    gate.db.query("SELECT * FROM public.repo_sync_extract_receipts", WORKER, error="42501")
    finish = f"SELECT * FROM public.repo_sync_finish_extract_chunk({Q(original)})"
    gate.db.query(finish, WORKER, error="23514")

    dest = gate.work / gate.head / "deny.js"
    for forged_bytes in (b"x" * len(source), source + b"x", b""):
        dest.write_bytes(forged_bytes)
        assert gate.extract(original, error="do not match the sealed Git blob and size") == ["checkout deny.js"]
    dest.write_bytes(source)
    assert gate.census("deny.js") == "0|0" and gate.receipt(1) is None

    with AUTH["process"](gate.args("extract", original), gate.extract_env(GATE_PAUSE_READ="1")) as proc:
        assert select.select([proc.stdout], [], [], 5)[0] and proc.stdout.readline().strip() == "checkout deny.js"
        lock_key = Q(f"1/{REPO}/{oid(source)}/2/js")
        assert gate.owner(f"SELECT pg_try_advisory_lock(hashtextextended({lock_key}, 958432))") == "t"
        job = Q(claim["id"])
        assert gate.owner(f"""
            SELECT mesh_jobs.try_renew('{NS}', id, lease_token, 60000) FROM mesh_jobs.jobs WHERE id = {job}
        """) == "active"
        assert gate.status("cancel", gate.revision)
        out, err = proc.communicate("continue\n", timeout=8)
        assert proc.returncode == 1 and "no longer current and active" in err and not out, (out, err)
    assert gate.census("deny.js") == "0|0"
    assert gate.extract(original, error="no longer current and active") == []
    print("PASS missing or forged authority, claim and seal denial, byte verification, and unlocked I/O with fenced writes",
          flush=True)


def verify_retry_and_commit(gate):
    source = b'let broken = "grammar crash"\n'
    gate.begin("poison", {"bad.swift": source})
    context = gate.enqueue_chunk(1)
    crashing = gate.work / "crashing-parser"
    crashing.write_text("#!/bin/sh\nulimit -c 0\nkill -SEGV \"$$\"\n")
    crashing.chmod(0o700)
    assert gate.extract(context, error="PARSER_CRASH", GATE_PARSER=str(crashing)) == ["checkout bad.swift"]
    assert gate.receipt(1) is None and gate.census("bad.swift") == "1|0"
    assert gate.extract(context, error="has an unfinished parse marker") == []
    gate.db.query(f"SELECT * FROM public.repo_sync_finish_extract_chunk({Q(context)})", WORKER, error="23514")
    retry = gate.recover(context)
    assert gate.extract(retry, error="PARSER_CRASH", GATE_PARSER=str(crashing)) == ["checkout bad.swift"]
    assert gate.receipt(1) is None and gate.census("bad.swift") == "2|0"
    final = gate.recover(retry)

    gate.owner("""
      CREATE FUNCTION public.reject_extract_receipt() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN RAISE EXCEPTION 'fixture rejected receipt commit'; END; $$;
      CREATE CONSTRAINT TRIGGER reject_receipt AFTER INSERT ON public.repo_sync_extract_receipts
      DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.reject_extract_receipt();
    """)
    assert gate.extract(final, error="fixture rejected receipt commit", GATE_CHECKOUT="/missing") == []
    assert gate.receipt(1) is None and gate.census("bad.swift") == "2|1"
    gate.owner("DROP TRIGGER reject_receipt ON public.repo_sync_extract_receipts")
    receipt, reads = gate.extract(final, GATE_CHECKOUT="/missing")
    assert reads == [] and receipt["poison_count"] == 1 and gate.receipt(1) == receipt
    assert gate.extract(final) == (receipt, [])
    print("PASS markers cannot complete a chunk, two native crashes poison the blob, and receipt commit failure rolls back",
          flush=True)


def verify_write_during_parser(gate):
    source = b'console.info("lease during parse")\n'
    gate.begin("lease-during-parser", {"slow.js": source})
    context = gate.enqueue_chunk(1)
    ready, release = gate.work / "parser-started", gate.work / "parser-release"
    parser = gate.work / "delayed-parser"
    parser.write_text(f"""#!/bin/sh
touch {shlex.quote(str(ready))}
while [ ! -f {shlex.quote(str(release))} ]; do /bin/sleep 0.01; done
exec {shlex.quote(str(gate.parser))} "$@"
""")
    parser.chmod(0o700)
    with AUTH["process"](gate.args("extract", context), gate.extract_env(GATE_PARSER=str(parser))) as proc:
        deadline = time.monotonic() + 5
        while not ready.exists() and time.monotonic() < deadline:
            assert proc.poll() is None, proc.communicate()
            time.sleep(0.01)
        assert ready.exists() and gate.census("slow.js") == "1|0"
        gate.expire(context)
        release.touch()
        _, err = proc.communicate(timeout=8)
        assert proc.returncode == 1 and "requires the original live Jobs claim" in err, err
    assert gate.receipt(1) is None and gate.census("slow.js") == "1|0"
    assert gate.extract(context, error="requires the original live Jobs claim") == []
    print("PASS expiry during native parsing fences fact and receipt writes after the marker", flush=True)


def verify_replaced_authority(gate):
    source = b'console.info("replaced authority")\n'
    gate.begin("superseded", {"replaced.ts": source})
    old = gate.enqueue_chunk(1)
    gate.begin("relinked", {"replaced.ts": source})
    current = gate.enqueue_chunk(1)
    assert gate.extract(old, error="no longer current and active") == []
    assert gate.db.query(AUTH["scoped"](f"SELECT {AUTH['unlink']()}; SELECT {AUTH['link']()}"), AUTH["API"]) == "t\nt"
    assert gate.db.query(f"SELECT count(*) FROM public.repo_sync_runs WHERE revision = {gate.revision}") == "0"
    assert gate.extract(current, error="requires the committed enqueue receipt") == []
    assert gate.census("replaced.ts") == "0|0"
    print("PASS newer revisions and unlink/relink invalidate claims before checkout", flush=True)


def main():
    compiler = os.environ.get("MESHC", "meshc")
    subprocess.run([PACKAGE / "build.sh"], check=True, timeout=300)
    with TemporaryDirectory(prefix="bind-extract-chunk-") as temp:
        work = Path(temp)
        sync = PACKAGE.parent / "repo_sync"
        for project, name in ((sync / "tests/run", "runs"), (sync / "inventory/tests/driver", "inventory"),
                              (HERE / "extract", "extractor")):
            subprocess.run([compiler, "build", project, "--output", work / name], check=True, timeout=120)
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
            gate.owner(f"INSERT INTO mesh_jobs.queues (namespace, name, concurrency) VALUES ('{NS}', 'github', 32)")
            verify_chunks(gate)
            verify_denials(gate)
            verify_retry_and_commit(gate)
            verify_write_during_parser(gate)
            facts = db.query("SELECT count(*) FROM public.index_blob_facts")
            verify_replaced_authority(gate)
            down = ROOT / "db/migrations/postgres" / f"{MIGRATION}.down.sql"
            gate.owner("BEGIN; " + down.read_text() + " COMMIT;")
            assert db.query("SELECT to_regclass('public.repo_sync_extract_receipts') IS NULL") == "t"
            assert facts != "0" and db.query("SELECT count(*) FROM public.index_blob_facts") == facts
            print(f"PASS extraction migration rollback on PostgreSQL {version}", flush=True)


if __name__ == "__main__":
    main()
