#!/usr/bin/env python3
"""Run the compiled janitor against fresh local PostgreSQL and MinIO."""
import argparse
from contextlib import contextmanager
from hashlib import sha256
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
from threading import Event, Thread
from time import sleep

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
FINISH = runpy.run_path(str(ROOT / "db/tests/migrations/load_finish/verify.py"))
PLAN = FINISH["PLAN"]
PG = FINISH["PG_FIXTURE"]
MIGRATIONS = PLAN["MIGRATIONS"]
sql_text = PLAN["sql_text"]
sql_json = PLAN["sql_json"]
MIGRATION = "20261126202203_load_retirement"
BUCKET = "bind-stream-fence"
TARGET = "953a51c4-3a0c-4d2c-9c2c-592464df77bf"
CH_IMAGE = "clickhouse/clickhouse-server@sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7"
sys.path.insert(0, str(ROOT / "evals/gates/stream-fence"))
from run import drop_put, minio, slot  # noqa: E402


def zstd(body):
    return subprocess.check_output(["zstd", "--quiet", "--stdout"], input=body, timeout=10)


def segment(flush, batch, size=0, bad=None):
    rows = [json.dumps(dict(project_id=1, ts=flush, body=f"row-{i}", env="prod", service="test",
                            release="r1", observed_ts=1, severity=3, attrs={})).encode()
            for i in range(size)]
    if bad is not None:
        rows[bad] = b"{bad-row"
    trailer = dict(version=1, flush_time_ns=flush, closed=False, rows=size, billable_bytes=200 * size,
                   batches=[dict(project_id=1, batch_id=batch, rows=size, billable_bytes=200 * size)] if size else [],
                   counts=[FINISH["counters"](1, 1)] if size else [])
    return zstd(b"\n".join([*rows, json.dumps({"_segment": trailer}).encode(), b""]))


@contextmanager
def intercept(target, method, *, lose_reply=False):
    ready, release = Event(), Event()
    requests = []
    statuses = []
    failures = []

    class Proxy(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def forward(self):
            req = (self.command, self.path, dict(self.headers),
                   self.rfile.read(int(self.headers.get("Content-Length", "0"))))
            requests.append(req)
            if self.command == method:
                ready.set()
                if lose_reply:
                    self.close_connection = True
                    return
                if not release.wait(15):
                    failures.append("proxy release timed out")
                    self.send_error(500)
                    return
            code, headers, body = send(req)
            self.send_response(code)
            for name, value in headers:
                if name.lower() not in {"server", "date", "connection", "transfer-encoding"}:
                    self.send_header(name, value)
            self.end_headers()
            self.wfile.write(body)

        do_GET = do_PUT = do_HEAD = forward

    def send(request):
        verb, path, headers, body = request
        conn = HTTPConnection(target, timeout=10)
        try:
            conn.request(verb, path, body if verb == "PUT" else None, headers)
            response = conn.getresponse()
            payload = response.read()
            if verb == method:
                statuses.append(response.status)
            return response.status, response.getheaders(), payload
        finally:
            conn.close()

    with ThreadingHTTPServer(("127.0.0.1", 0), Proxy) as server:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"127.0.0.1:{server.server_port}", ready, release, requests, statuses, send
        finally:
            release.set()
            server.shutdown()
            thread.join(timeout=5)
            assert not failures, failures


class Gate:
    def __init__(self, db, binary, work, host, access, secret, aws):
        self.db, self.binary, self.work, self.host, self.aws = db, binary, work, host, aws
        self.env = {
            **os.environ,
            "BIND_JANITOR_DB": db.url("bind_loader", "bind_test"),
            "BIND_JANITOR_HOST": host,
            "BIND_JANITOR_KEY": access,
            "BIND_JANITOR_SECRET": secret,
            "BIND_JANITOR_TARGET": TARGET,
        }
        self.ordinals = {}
        self.wires = {}

    def loader(self, sql, error=None):
        return self.db.query(sql, "bind_loader", error=error)

    def args(self, op, shard, *args, segment_no=1):
        return [self.binary, op, str(shard), str(self.ordinals[shard]), "source", str(segment_no), *map(str, args)]

    def run(self, op, shard, *args, endpoint=None, holder="owner", epoch="1", expect=None, segment_no=1):
        result = subprocess.run(self.args(op, shard, *args, segment_no=segment_no),
                                text=True, capture_output=True, timeout=40,
                                env={**self.env, "BIND_JANITOR_HOST": endpoint or self.host,
                                     "BIND_JANITOR_HOLDER": holder, "BIND_JANITOR_EPOCH": epoch})
        if expect is not None:
            assert (result.returncode, result.stdout.strip()) == (int(expect.startswith("ERROR")), expect), (
                op, shard, result.returncode, result.stdout, result.stderr,
            )
        else:
            assert result.returncode == 0, result
        return result.stdout.strip()

    @contextmanager
    def retiring(self, shard, endpoint):
        with subprocess.Popen(self.args("retire", shard), text=True, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env={**self.env, "BIND_JANITOR_HOST": endpoint}) as proc:
            try:
                yield proc
            finally:
                if proc.poll() is None:
                    proc.kill()

    @staticmethod
    def key(shard):
        return slot(f"segments/{shard}/source/boot/", 1)

    def put_wire(self, shard, wire, endpoint=None, expect="APPENDED", segment_no=1):
        path = self.work / f"{shard}.wire"
        path.write_bytes(wire)
        self.run("append", shard, path, len(wire), endpoint=endpoint, expect=expect, segment_no=segment_no)

    def source(self, shard, size=0, bad=None, wire=None, held_creation=False):
        flush = int(FINISH["register"](self.db, shard, "source"))
        assert self.loader(f"SELECT loader_acquire_lease({shard}, 'owner', 300000)") == "1"
        self.ordinals[shard] = int(self.loader(f"SELECT loader_claim_segment({shard}, 1, 'source', 'boot', 1)"))
        body = segment(flush, f"batch-{shard}", size, bad) if wire is None else wire
        self.wires[shard] = body
        if not held_creation:
            self.put_wire(shard, body)
        return body

    def finish_empty(self, shard):
        self.run("prepare", shard, expect="PREPARED 0 0")
        self.run("finish", shard, expect="FINISHED 0 0")

    def age(self, *shards, hours=169):
        self.db.query(f"""
            UPDATE loader_units SET first_finished_at = clock_timestamp() - interval '{hours} hours'
            WHERE shard_id IN ({','.join(map(str, shards))})
        """)

    def qualify(self, endpoint=None, recovery=True):
        store = f"http://{endpoint or self.host}/{BUCKET} us-east-1"
        evidence = "'local separate restore fixture'" if recovery else "NULL"
        self.db.query(f"""UPDATE loader_retirement_control SET
            store_id = {sql_text(store)}, store_qualification = 'disposable CAS proof',
            recovery_qualification = {evidence}""", "bind_migrator")

    def pause(self, identity, cut, expect):
        assert self.db.query(f"SELECT loader_pause_retirement('{identity}', {cut})", "bind_migrator") == expect

    def resume(self, identity, error=None):
        self.db.query(f"SELECT loader_resume_retirement('{identity}')", "bind_migrator", error=error)

    def resolve(self, shard, identity, retired):
        ordinal = self.ordinals[shard]
        attempt = self.db.query(f"SELECT attempt FROM loader_slot_retirements WHERE ordinal = {ordinal}")
        self.db.query(f"SELECT loader_resolve_retirement('{identity}', {ordinal}, '{attempt}', "
                      f"{retired}, 'checked terminal MinIO status and request drain')", "bind_migrator")

    def read(self, key):
        out = self.work / "download"
        self.aws("get-object", "--key", key, str(out))
        return out.read_bytes()

    def body(self, shard):
        return self.read(self.key(shard))

    def assert_marker(self, shard):
        assert self.body(shard) == b""
        # Confirm the same slot remains occupied even if the same sender retries.
        self.put_wire(shard, self.wires[shard], expect="OCCUPIED")


def finish_large_batch(gate):
    shard, bad = 2, 543
    wire = gate.source(shard, size=1001, bad=bad)
    ordinal = gate.ordinals[shard]
    for _ in range(2):
        gate.run("inspect", shard, expect="READABLE 1001 1")
    key = f"quarantine/{gate.key(shard)}/{sha256(wire).hexdigest()}/row-{bad}.bin"
    assert gate.read(key) == b"{bad-row"
    assert gate.db.query(f"""
        SELECT record_index, kind, object_key, body_sha256
        FROM loader_quarantine_receipts WHERE ordinal = {ordinal}
    """) == f"{bad}|decode|{key}|{sha256(b'{bad-row').hexdigest()}"
    gate.run("prepare", shard, expect="PREPARED 1000 1")
    inventory = gate.db.query(f"""
        SELECT partition_day, chunk, rec_seqs::text, payloads::text
        FROM loader_unit_parts WHERE shard_id = {shard} AND table_name = 'logs'
    """)
    partition, chunk, seqs_json, payloads_json = inventory.split("|")
    projected = list(zip(json.loads(seqs_json), json.loads(payloads_json), strict=True))
    values = ",".join(f"({seq},{sql_text(payload[2])})" for seq, payload in projected)
    # Insert the manifest's projected rows in a real disposable ClickHouse table.
    # Mark and finish only with membership actually read back from that table.
    sql = ("CREATE TABLE logs (rec_seq UInt64, body String) ENGINE = MergeTree ORDER BY rec_seq;\n"
           f"INSERT INTO logs VALUES {values};\n"
           "SELECT rec_seq, body FROM logs ORDER BY rec_seq;\n")
    output = subprocess.check_output([
        "docker", "run", "--rm", "--network=none", "-i", "--entrypoint", "/usr/bin/clickhouse",
        CH_IMAGE, "local", "--max_threads", "2", "--query", sql,
    ], text=True, timeout=90).splitlines()
    assert output == [f"{ordinal * 16777216 + n}\trow-{n}" for n in range(1001) if n != bad]
    observed = [row.split("\t")[0] for row in output]
    gate.db.query(f"INSERT INTO loader_write_shards VALUES ({shard}, '{TARGET}')")
    assert gate.loader(f"SELECT loader_request_write({shard}, 1, 'owner')") == "f"
    gate.db.query(f"SELECT loader_write_mark('{TARGET}', 1, {shard}, 1, 'owner', {ordinal}, {chunk}, "
                  f"'logs', {sql_json({partition: observed})})", "bind_load_dispatcher")
    gate.run("finish", shard, expect="FINISHED 1000 1000")
    assert gate.db.query(f"SELECT record_count, billable_bytes FROM usage_ledger WHERE segment_id = {ordinal}") == "1000|200000"
    gate.age(shard)
    gate.run("retire", shard, expect="RETAINED")
    assert gate.body(shard) == wire
    print("PASS 1,001-record batch: exact raw quarantine copy and receipt, 1,000 ClickHouse identities, one ledger charge, original retained", flush=True)


def quarantine_controls(gate):
    unloaded = gate.source(3)
    unreadable = gate.source(4, wire=b"not a compressed segment")
    ambiguous = gate.source(5, wire=zstd(b"readable frame with no trailer\n"))
    insert = gate.source(6, size=2)
    gate.run("inspect", 4, expect="WHOLE")
    gate.run("inspect", 4, expect="WHOLE")
    assert gate.db.query(f"""
        SELECT record_index, kind, object_key FROM loader_quarantine_receipts WHERE ordinal = {gate.ordinals[4]}
    """) == f"-1|compression|{gate.key(4)}"
    gate.run("inspect", 5, expect="ERROR ambiguous segment framing: expected JSON value")
    gate.run("prepare", 6, expect="PREPARED 2 0")
    manifest = gate.db.query("SELECT manifest_hash FROM loader_units WHERE shard_id = 6")
    gate.run("insert-rejection", 6, 1, "fixture terminal deterministic rejection", expect="RECEIPT")
    gate.run("insert-rejection", 6, 1, "fixture terminal deterministic rejection", expect="RECEIPT")
    assert gate.db.query("SELECT manifest_hash FROM loader_units WHERE shard_id = 6") == manifest
    assert gate.db.query(f"""
        SELECT record_index, kind FROM loader_quarantine_receipts
        WHERE ordinal IN ({gate.ordinals[3]}, {gate.ordinals[5]}, {gate.ordinals[6]})
    """) == "1|insert"
    for shard, expected in [(3, unloaded), (4, unreadable), (5, ambiguous), (6, insert)]:
        gate.run("retire", shard, expect="RETAINED")
        assert gate.body(shard) == expected
    print("PASS unloaded, ambiguous and quarantined payloads retained; insert receipt preserves the prepared manifest", flush=True)


def policy_and_restore_first(gate):
    wire = gate.source(1)
    gate.finish_empty(1)
    gate.age(1)
    gate.run("retire", 1, expect="RETAINED")
    gate.qualify(recovery=False)
    gate.run("retire", 1, expect="RETAINED")
    gate.qualify()
    gate.db.query("UPDATE loader_retirement_control SET store_qualification = NULL", "bind_migrator")
    gate.run("retire", 1, expect="RETAINED")
    gate.qualify()
    gate.age(1, hours=167)
    gate.run("retire", 1, expect="RETAINED")
    gate.age(1)
    gate.run("retire", 1, holder="impostor", expect="RETAINED")
    gate.run("retire", 1, epoch="2", expect="RETAINED")
    gate.run("eligible", 1, expect=str(gate.ordinals[1]))
    gate.loader("SELECT loader_pause_retirement('unauthorized', 1)", error="42501")
    with intercept(gate.host, "GET") as (endpoint, held, release, reqs, _, _):
        gate.qualify(endpoint)
        with gate.retiring(1, endpoint) as process:
            assert held.wait(10)
            gate.pause("restore-first", gate.ordinals[1], "ready")
            release.set()
            output, stderr = process.communicate(timeout=30)
            assert (process.returncode, output.strip()) == (0, "RETAINED"), (output, stderr)
        assert [req[0] for req in reqs] == ["GET"]
    assert gate.body(1) == wire
    gate.resume("restore-first")
    with intercept(gate.host, "GET") as (endpoint, held, release, reqs, _, _):
        gate.qualify(endpoint)
        with gate.retiring(1, endpoint) as process:
            assert held.wait(10)
            gate.db.query("UPDATE loader_shards SET lease_until = clock_timestamp() WHERE shard_id = 1")
            assert gate.loader("SELECT loader_acquire_lease(1, 'successor', 300000)") == "2"
            release.set()
            output, stderr = process.communicate(timeout=30)
            assert (process.returncode, output.strip()) == (0, "RETAINED"), (output, stderr)
        assert [req[0] for req in reqs] == ["GET"]
    assert gate.body(1) == wire
    gate.qualify()
    print("PASS separate qualification and seven-day gate; pause and lease takeover each fence a discovered candidate", flush=True)


def changed_version(gate):
    original = gate.source(7)
    gate.finish_empty(7)
    gate.age(7)
    with intercept(gate.host, "PUT") as (endpoint, held, release, reqs, statuses, _):
        gate.qualify(endpoint)
        with gate.retiring(7, endpoint) as process:
            assert held.wait(10)
            new = gate.work / "changed"
            replacement = zstd(b"another version")
            assert replacement != original
            new.write_bytes(replacement)
            gate.aws("put-object", "--key", gate.key(7), "--body", str(new),
                     "--metadata", f"bind-slot=data,write-id=replacement,bind-sha256={sha256(replacement).hexdigest()}")
            release.set()
            output, stderr = process.communicate(timeout=35)
            assert (process.returncode, output.strip()) == (1, "ERROR settled slot changed during retirement"), (output, stderr)
        assert statuses == [412] and [req[0] for req in reqs] == ["GET", "PUT"]
        assert gate.body(7) == replacement
    gate.pause("changed", gate.ordinals[7], "pending")
    gate.resume("changed", error="55000")
    gate.resolve(7, "changed", False)
    gate.pause("changed", gate.ordinals[7], "ready")
    gate.resume("changed")
    print("PASS changed version survives a single stale-ETag CAS, with no refresh or retry", flush=True)


def janitor_first(gate):
    shard = 8
    wire = gate.source(shard, held_creation=True)
    with drop_put(gate.host, gate.key(shard)) as (late_endpoint, deliver_late, _):
        gate.put_wire(shard, wire, endpoint=late_endpoint,
                      expect="ERROR conditional PUT: outcome unknown (HTTP transport failed)")
        gate.put_wire(shard, wire)
        gate.finish_empty(shard)
        gate.age(shard)
        with intercept(gate.host, "PUT") as (endpoint, held, release, reqs, statuses, _):
            gate.qualify(endpoint)
            with gate.retiring(shard, endpoint) as process:
                assert held.wait(10)
                gate.pause("janitor-first", gate.ordinals[shard], "pending")
                gate.run("retire", shard, endpoint=endpoint, expect="RETAINED")
                assert gate.body(shard) == wire
                release.set()
                output, stderr = process.communicate(timeout=35)
                assert (process.returncode, output.strip()) == (0, "RETIRED"), (output, stderr)
            assert statuses == [200] and [req[0] for req in reqs] == ["GET", "PUT"]
            headers = {name.lower(): value for name, value in reqs[1][2].items()}
            assert "if-match" in headers and headers["if-match"].startswith('"')
            assert headers["x-amz-meta-bind-slot"] == "retired" and reqs[1][3] == b""
            fingerprint = gate.db.query(f"""
                SELECT etag, write_id FROM loader_slot_retirements WHERE ordinal = {gate.ordinals[shard]}
            """)
            assert fingerprint == f'{headers["if-match"]}|{headers["x-amz-meta-write-id"]}'
        gate.pause("janitor-first", gate.ordinals[shard], "replay_payload_retired")
        gate.assert_marker(shard)
        assert deliver_late() == 412
        gate.assert_marker(shard)
        gate.resume("janitor-first")
        gate.pause("later-cut", gate.ordinals[shard] + 1, "ready")
        gate.resume("later-cut")
    print("PASS durable admission drains under pause; same-slot marker fences the delayed signed create-only PUT", flush=True)


def lost_outcome(gate):
    shard = 9
    wire = gate.source(shard)
    gate.finish_empty(shard)
    gate.age(shard)
    with intercept(gate.host, "PUT", lose_reply=True) as (endpoint, held, _, reqs, _, deliver):
        gate.qualify(endpoint)
        gate.run("retire", shard, endpoint=endpoint, expect="ERROR conditional PUT: outcome unknown (HTTP transport failed)")
        assert held.is_set()
        gate.pause("lost", 1, "pending")
        gate.run("retire", shard, endpoint=endpoint, expect="RETAINED")
        assert gate.body(shard) == wire
        assert deliver(reqs[1])[0] == 200
        gate.assert_marker(shard)
        gate.pause("lost", 1, "pending")
        gate.resolve(shard, "lost", True)
        gate.pause("lost", 1, "replay_payload_retired")
        gate.resume("lost")
    print("PASS late retirement commits after caller exit; pause remains blocked through explicit drain resolution", flush=True)


def service_sweep(gate, loader):
    service = runpy.run_path(str(ROOT / "services/loader/tests/verify.py"))
    launch, wait_for = service["loader_server"], service["wait_for"]
    shard = 10
    quarantined, young, unloaded = 21, 22, 23
    ordinals, wires = {}, {}
    flush = FINISH["register"](gate.db, shard, "source")
    assert gate.loader(f"SELECT loader_acquire_lease({shard}, 'owner', 300000)") == "1"
    for index in range(1, unloaded + 1):
        ordinal = int(gate.loader(f"SELECT loader_claim_segment({shard}, 1, 'source', 'boot', {index})"))
        gate.ordinals[shard] = ordinals[index] = ordinal
        bad_rows = int(index == quarantined)
        wires[index] = segment(flush + index, f"service-{index}", size=bad_rows, bad=0 if bad_rows else None)
        gate.put_wire(shard, wires[index], segment_no=index)
        if index == unloaded:
            break
        if index == quarantined:
            gate.run("inspect", shard, segment_no=index, expect="READABLE 1 1")
        gate.run("prepare", shard, segment_no=index, expect=f"PREPARED 0 {bad_rows}")
        gate.run("finish", shard, segment_no=index, expect="FINISHED 0 0")
    gate.db.query(f"""
        UPDATE loader_units SET first_finished_at = clock_timestamp() - interval '169 hours'
        WHERE shard_id = {shard} AND first_ordinal < {ordinals[young]};
    """)
    # Leave an eligible ordinal with a mismatched object so it cannot block the scan.
    def key(index):
        return slot(f"segments/{shard}/source/boot/", index)

    changed = gate.work / "changed-service"
    changed.write_bytes(wires[2])
    gate.aws("put-object", "--key", key(1), "--body", str(changed), "--metadata",
             f"bind-slot=data,write-id=changed,bind-sha256={sha256(wires[2]).hexdigest()}")

    def expire():
        gate.db.query(f"UPDATE loader_shards SET lease_until = clock_timestamp() WHERE shard_id = {shard}")

    def receipts():
        return gate.db.query(f"""
            SELECT r.ordinal, r.retired FROM loader_slot_retirements AS r
            JOIN loader_segments USING (ordinal) WHERE shard_id = {shard} ORDER BY r.ordinal
        """).splitlines()

    def scans(requests):
        pages = []
        for method, path, *_ in requests:
            if method == "GET" and "list-type=2" in path:
                pages.append([])
            elif method == "GET" and path.endswith(".slot"):
                pages[-1].append(path)
        return pages

    with intercept(gate.host, "PUT") as (endpoint, held, release, requests, _, _):
        env = {
            "PATH": os.environ["PATH"],
            "BIND_SHARD_ID": str(shard),
            "BIND_LOADER_DATABASE_URL": gate.env["BIND_JANITOR_DB"],
            "BIND_OBJECT_STORE_HOST": endpoint,
            "BIND_OBJECT_STORE_BUCKET": BUCKET,
            "BIND_OBJECT_STORE_REGION": "us-east-1",
            "BIND_OBJECT_STORE_ACCESS_KEY": gate.env["BIND_JANITOR_KEY"],
            "BIND_OBJECT_STORE_SECRET_KEY": gate.env["BIND_JANITOR_SECRET"],
            "BIND_OBJECT_STORE_TLS": "false",
        }
        gate.qualify(endpoint)
        expire()
        with launch(loader, gate.work, env):
            wait_for(lambda: len(scans(requests)) >= 2)
            assert not any(scans(requests)) and receipts() == []
            assert gate.read(key(2)) == wires[2]
        print("PASS compiled loader leaves qualified, aged payloads alone by default", flush=True)

        gate.qualify(endpoint, recovery=False)
        expire()
        requests.clear()
        with launch(loader, gate.work, {**env, "BIND_LOADER_RETIRE_PAYLOADS": "true"}):
            wait_for(lambda: len(scans(requests)) >= 2)
            assert not any(scans(requests)) and receipts() == []
            gate.pause("service", ordinals[2], "ready")
            gate.qualify(endpoint)
            seen = len(scans(requests))
            wait_for(lambda: len(scans(requests)) >= seen + 2)
            assert not any(scans(requests)) and receipts() == []
            gate.resume("service")

            assert held.wait(15)
            assert receipts() == [f"{ordinals[2]}|"]
            gate.pause("service", ordinals[2], "pending")
            gate.resume("service", error="55000")
            assert gate.read(key(2)) == wires[2]
            # The completed attempt may overrun the sweep budget. The next scan
            # must return to stream discovery before examining any other object.
            sleep(2.1)
            seen = len(scans(requests))
            release.set()
            wait_for(lambda: receipts() == [f"{ordinals[2]}|t"] and len(scans(requests)) > seen)
            assert scans(requests)[seen - 1] == [f"/{BUCKET}/{key(i)}" for i in (1, 2)]
            gate.pause("service", ordinals[2], "replay_payload_retired")
            assert gate.read(key(2)) == b""
            assert gate.read(key(3)) == wires[3]
            gate.resume("service")

            expected = [f"{ordinals[i]}|t" for i in range(2, quarantined)]
            wait_for(lambda: receipts() == expected)
            later = [page for page in scans(requests)[seen:] if page]
            assert len(later) >= 2 and all(len(page) <= 16 for page in later), later
            assert gate.read(key(1)) == wires[2]
            for i in (quarantined, young, unloaded):
                assert gate.read(key(i)) == wires[i]
    print("PASS compiled loader needs both qualifications, drains under restore pause, and retires a bounded page "
          "while preserving changed, quarantined, recent and unloaded payloads", flush=True)


def setup(db):
    db.query("CREATE ROLE bind_migrator LOGIN; CREATE ROLE bind_gateway LOGIN; "
             "CREATE ROLE bind_loader LOGIN; CREATE ROLE bind_load_dispatcher LOGIN",
             database="postgres")
    db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
    migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
    os.environ["PATH"] = os.pathsep.join([str(db.bin), os.environ.get("PATH", "")])
    pairs = [pair for pair in migrate["postgres_pairs"]() if pair[0].filename <= f"{MIGRATION}.up.sql"]
    migrate["migrate_postgres"](db.url("bind_migrator", "bind_test"), pairs)
    for direction in ("down", "up"):
        subprocess.run([*db.psql("bind_migrator", "bind_test"), "-1", "-f",
                        MIGRATIONS / f"{MIGRATION}.{direction}.sql"], check=True, timeout=15)
    db.query(f"""
        INSERT INTO organizations (slug, name) VALUES ('janitor', 'Janitor');
        INSERT INTO projects (org_id, slug, name) SELECT id, 'fixture', 'Fixture' FROM organizations;
        INSERT INTO loader_write_targets (incarnation, endpoint, server_uuid, database_name,
            replica_name, logs_path, events_path, reader_user, writer_user, qualification, frozen)
        VALUES ('{TARGET}', 'http://127.0.0.1:1', gen_random_uuid(), 'default', 'fixture',
            '/fixture/logs', '/fixture/events', 'fixture_reader', 'fixture_writer', 'test mark authority', false);
    """)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--meshc", default="meshc")
    parser.add_argument("--minio", type=Path, help="local MinIO executable instead of the pinned container")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="bind-load-janitor-") as scratch:
        work = Path(scratch)
        binary = work / "janitor"
        loader = work / "loader"
        subprocess.run([args.meshc, "build", HERE / "driver", "-o", binary], check=True, timeout=120)
        subprocess.run([args.meshc, "build", ROOT / "services/loader", "-o", loader], check=True, timeout=120)
        with PG(work) as db, minio(work, args.minio) as (host, access, secret, aws):
            print(db.run("postgres", "--version").strip(), flush=True)
            setup(db)
            gate = Gate(db, binary, work, host, access, secret, aws)
            policy_and_restore_first(gate)
            finish_large_batch(gate)
            quarantine_controls(gate)
            changed_version(gate)
            janitor_first(gate)
            lost_outcome(gate)
            service_sweep(gate, loader)
            db.query((MIGRATIONS / f"{MIGRATION}.down.sql").read_text(), "bind_migrator", error="55000")
    print("PASS T1.4.3 disposable PostgreSQL, MinIO, and ClickHouse gate", flush=True)


if __name__ == "__main__":
    main()
