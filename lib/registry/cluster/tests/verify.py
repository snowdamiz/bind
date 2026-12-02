#!/usr/bin/env python3
"""Run the registry cluster package and pinned Mesh Jobs on disposable PostgreSQL."""

from concurrent.futures import ThreadPoolExecutor
import argparse
import json
import os
from pathlib import Path
import re
import runpy
import socket
import subprocess
import tempfile
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
MIGRATIONS = ROOT / "db/migrations/postgres"
MIGRATION = "20261126223552_shape_cluster_jobs"
ROUTES_MIGRATION = "20261126230100_shape_cluster_routes"
REGISTRY = ROOT / "db/tests/migrations/registry/verify.py"
RegistryPostgres = runpy.run_path(str(REGISTRY))["Postgres"]
JOBS_SOURCE = Path(os.environ.get("BIND_MESH_SOURCE", ROOT / "vendor/mesh"))
SCRUB_FIXTURE = "alice@example.com"
REQUIRED = (
    "20261126193942_accounts",
    "20261126193943_projects_and_ingest",
    "20261126193944_audit_log",
    "20261126204539_registry",
    MIGRATION,
    "20261126223857_registry_snapshot_read",
    ROUTES_MIGRATION,
)
HISTORICAL_DIGESTS = {
    MIGRATION: (
        "7df2bc4260d0a847e1b8ce5da741a5647b0f1964035c249b81f1b56ae425dcd6",
        "cb907d47b08f5f0fc887ccfcf85cfe4fffdeccd58a3f3884f81e8d0fa0d236f0",
    ),
    ROUTES_MIGRATION: (
        "607bceefcaeac75278d7034a3e77efae385862c1dac7e1d76c76c200106b5cd8",
        "289b2804fc8c5d06dfc990647ccd10a1e3400421f60cd5a90aa4b484713b2920",
    ),
}


class Postgres(RegistryPostgres):
    """Use the recovered registry helper; Mesh connects over private loopback."""

    def __enter__(self):
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            self.port = sock.getsockname()[1]
        self.run("initdb", "-D", self.data, "-U", "bind_test_admin", "-A", "trust",
                 "--no-locale", "--encoding=UTF8")
        log = self.work / "postgres.log"
        try:
            self.run("pg_ctl", "-D", self.data, "-l", log, "-w", "-t", "15", "-o",
                     f"-p {self.port} -h 127.0.0.1 -k '' -c statement_timeout=15000", "start")
        except subprocess.CalledProcessError:
            if log.exists():
                print(log.read_text(), flush=True)
            if (self.data / "postmaster.pid").exists():
                self.run("pg_ctl", "-D", self.data, "-w", "-m", "immediate", "stop")
            raise
        return self

    def url(self, role, database="postgres"):
        return f"postgresql://{role}@127.0.0.1:{self.port}/{database}?sslmode=disable"

    def query(self, sql, role="bind_test_admin", database="bind_test", error=None):
        if error is None:
            return super().query(sql, role, database)
        proc = subprocess.run([*self.psql(role, database), "-c", sql],
                              capture_output=True, text=True, timeout=30)
        assert proc.returncode and f"ERROR:  {error}:" in proc.stderr, proc
        return proc.stdout.strip()


def scope(project, sql):
    return f"SET LOCAL bind.project_id = '{project}'; {sql}"


class Gate:
    def __init__(self, db, binary):
        self.db = db
        self.binary = binary

    def env(self, action, *, project=1, seq=1, body="", service="loader-proof",
            role="bind_loader", spec=None, signature=""):
        return {
            **os.environ,
            "BIND_CLUSTER_DATABASE_URL": self.db.url(role, "bind_test"),
            "BIND_CLUSTER_ACTION": action,
            "BIND_CLUSTER_PROJECT": str(project),
            "BIND_CLUSTER_REC_SEQ": str(seq),
            "BIND_CLUSTER_BODY": body,
            "BIND_CLUSTER_SERVICE": service,
            "BIND_CLUSTER_SPEC": json.dumps(spec),
            "BIND_CLUSTER_SIGNATURE": signature,
        }

    def mesh(self, action, *, fails=None, **kwargs):
        env = self.env(action, **kwargs)
        proc = subprocess.run([self.binary], env=env, capture_output=True, text=True, timeout=20)
        if fails:
            assert proc.returncode and fails in proc.stderr, proc
        else:
            assert proc.returncode == 0, proc.stderr
        return proc.stdout.strip()

    def initialize_schema(self):
        for role in ("bind_migrator", "bind_api", "bind_gateway", "bind_loader",
                     "bind_load_dispatcher", "bind_worker", "bind_worker_sandbox"):
            self.db.query(f"CREATE ROLE {role} LOGIN NOBYPASSRLS", database="postgres")
        self.db.query("CREATE DATABASE bind_test OWNER bind_migrator", database="postgres")
        os.environ["PATH"] = os.pathsep.join((str(self.db.bin), os.environ["PATH"]))
        migrate = runpy.run_path(str(ROOT / "scripts/migrate"))
        apply = migrate["migrate_postgres"]
        pairs = [pair for pair in migrate["postgres_pairs"]()
                 if pair[0].filename.removesuffix(".up.sql") in REQUIRED]
        assert tuple(up.filename.removesuffix(".up.sql") for up, _ in pairs) == REQUIRED
        for up, down in pairs:
            stem = up.filename.removesuffix(".up.sql")
            if stem in HISTORICAL_DIGESTS:
                assert (up.sha256, down.sha256) == HISTORICAL_DIGESTS[stem]
        url = self.db.url("bind_migrator", "bind_test")
        apply(url, [pair for pair in pairs if pair[0].filename < f"{ROUTES_MIGRATION}.up.sql"])
        self.db.query("""
            INSERT INTO organizations (slug, name) VALUES ('one', 'One');
            INSERT INTO projects (org_id, slug, name)
                SELECT id, 'gate-' || i, 'Gate ' || i
                FROM organizations CROSS JOIN generate_series(1, 8) AS i;
        """)
        self.seed_legacy_patterns()
        apply(url, pairs)
        history_sql = "SELECT * FROM public.bind_schema_migrations ORDER BY filename"
        history = self.db.query(history_sql)
        apply(url, pairs)
        assert self.db.query(history_sql) == history
        for stem, (up, down) in HISTORICAL_DIGESTS.items():
            assert f"{stem}.up.sql|{up}|{down}|" in history
        print("PASS original cluster migration checksums and unchanged migration replay", flush=True)

    def initialize_jobs(self):
        assert self.mesh("migrate-jobs", role="bind_migrator") == "migrated"
        assert self.mesh("migrate-jobs", role="bind_migrator") == "migrated"
        for producer in ("bind_loader", "bind_worker"):
            subprocess.run([
                *self.db.psql("bind_migrator", "bind_test"),
                "-v", f"producer={producer}", "-v", "worker=bind_worker",
                "-v", "operator=bind_migrator", "-v", "inspector=bind_migrator",
                "-f", JOBS_SOURCE / "scripts/fixtures/jobs-role-grants.sql",
            ], check=True, timeout=30)

    def verify_schema(self):
        assert self.db.query("""
            SELECT signature,
                   drain_head_key = md5(public.registry_drain_head(pattern->'tokens'->0)),
                   drain_tail_key = md5(public.registry_drain_tail(pattern->'tokens')),
                   drain_head_key = md5('identifier:req_')
            FROM registry_shape_clusters WHERE project_id = 6 ORDER BY signature
        """) == "drain-v1:101|t|t|f\ndrain-v1:103|t|t|t\ndrain-v1:120|t|t|t"
        assert self.db.query("""
            SELECT count(*) FROM pg_indexes WHERE schemaname = 'public'
                AND indexname IN ('registry_shape_clusters_drain_head_idx',
                                  'registry_shape_clusters_drain_tail_idx')
        """) == "2"
        assert self.db.query(scope(6, "SELECT count(*) FROM registry_shape_observations"),
                             "bind_loader") == "3"
        assert self.db.query(scope(7, "SELECT count(*) FROM registry_shape_observations"),
                             "bind_loader") == "0"
        self.db.query(scope(7, """
            INSERT INTO registry_shape_observations VALUES (6, 999, 'compat', 'drain-v1:101')
        """), "bind_loader", error="42501")
        print("PASS upgraded legacy route keys, both route indexes and scoped observation receipts", flush=True)

    def seed_legacy_patterns(self):
        # The original codec stores both identifier values and delimiters as literals.
        for seq, service, branch, words in (
            (101, "compat", "literal:worker",
             ["worker", " stopped", " reason", "=", "lost", " lease", " host", "=", "edge"]),
            (103, "compat", "*", ["req_18452", " worker", " node", " ready"]),
            (120, "compat-short", "*", ["req_18452", " worker", " ready"]),
        ):
            template = "".join(words)
            pattern = json.dumps({
                "kind": "text",
                "template": template,
                "tokens": [
                    {"kind": "literal", "text": word.lstrip(), "space_before": word.startswith(" ")}
                    for word in words
                ],
            })
            self.db.query(scope(6, f"""
                INSERT INTO registry_shape_clusters (
                    project_id, service, signature, pattern, samples, drain_branch, drain_token_count
                ) VALUES (6, '{service}', 'drain-v1:{seq}', '{pattern}', jsonb_build_array('{template}'),
                          '{branch}', {len(words)});
                INSERT INTO registry_shape_observations (project_id, rec_seq, service, signature)
                VALUES (6, {seq}, '{service}', 'drain-v1:{seq}');
            """), "bind_loader")

    def spans_across_upgrade_and_restart(self):
        project, service = 6, "compat"

        def record(seq, body):
            return self.mesh("record", project=project, service=service, seq=seq, body=body)

        signature = "drain-v1:101"
        assert record(101, "original receipt after migration") == signature
        assert record(102, "worker stopped reason=upstream host= delayed host=edge") == signature
        self.db.run("pg_ctl", "-D", self.db.data, "-l", self.db.work / "postgres.log",
                    "-w", "-t", "15", "-m", "fast", "restart")
        assert record(102, "receipt after restarting PostgreSQL") == signature
        for seq, value in ((104, "timeout"), (105, "another queue failure"), (106, "lost lease")):
            assert record(seq, f"worker stopped reason={value} host=edge") == signature
        assert record(107, "worker stopped cause=timeout host=edge") == "drain-v1:107"
        assert self.db.query("""
            SELECT record_count, drain_token_count, pattern->>'template', pattern->'tokens'->3->>'kind',
                   pattern->'tokens'->4->>'kind'
            FROM registry_shape_clusters WHERE project_id = 6 AND signature = 'drain-v1:101'
        """) == "5|8|worker stopped reason=<*> host=edge|literal|span"
        assert self.db.query("""
            SELECT count(*) FROM registry_shape_observations
            WHERE project_id = 6 AND service = 'compat' AND signature = 'drain-v1:101'
        """) == "5"
        assert self.job_count(6) == "1"
        assert self.db.query("""
            SELECT args->>'signature' FROM mesh_jobs.jobs WHERE namespace = 'bind-project-6'
        """) == signature

        # The migrated catch-all branch is discoverable by its identifier
        # head alone. Two independent literal anchors permit fixed-slot
        # refinement under the current Drain terminal-evidence contract.
        assert self.db.query("""
            SELECT drain_branch, drain_head_key = md5('identifier:req_'),
                   drain_tail_key = md5(' node ready'),
                   drain_tail_key <> md5(' node sustained')
            FROM registry_shape_clusters WHERE project_id = 6 AND service = 'compat'
                AND signature = 'drain-v1:103'
        """) == "*|t|t|t"
        expected = "drain-v1:103"
        assert record(103, "legacy identifier receipt after restart") == expected
        actual = record(108, "req_92abc worker node sustained")
        assert actual == expected, (actual, expected)
        actual = record(109, "req_87192 worker node delayed")
        assert actual == expected, (actual, expected)
        assert record(108, "receipt replay with unrelated text") == expected
        assert self.db.query("""
            SELECT record_count, drain_token_count, pattern->>'template',
                   pattern->'tokens'->0->>'kind', pattern->'tokens'->0->>'text',
                   pattern->'tokens'->3->>'kind', drain_tail_key IS NULL
            FROM registry_shape_clusters WHERE project_id = 6 AND service = 'compat'
                AND signature = 'drain-v1:103'
        """) == "3|4|<*> worker node <*>|identifier|req_|wildcard|t"
        assert self.db.query("""
            SELECT rec_seq, signature FROM registry_shape_observations
            WHERE project_id = 6 AND service = 'compat' AND rec_seq IN (103, 108, 109)
            ORDER BY rec_seq
        """) == "103|drain-v1:103\n108|drain-v1:103\n109|drain-v1:103"

        # Keep the original three-token witness as a negative in its own
        # service: a common identifier head and one literal are not enough
        # to turn distinct terminal statuses into a wildcard.
        def short(seq, body):
            return self.mesh("record", project=project, service="compat-short", seq=seq, body=body)

        assert short(120, "legacy short receipt after restart") == "drain-v1:120"
        actual = short(121, "req_92abc worker sustained")
        assert actual == "drain-v1:121", actual
        assert short(122, "req_87192 worker sustained") == "drain-v1:121"
        assert short(123, "req_87192 worker ready") == "drain-v1:120"
        assert short(121, "req_87192 worker ready") == "drain-v1:121"
        assert self.db.query("""
            SELECT signature, record_count, pattern->>'template', pattern->'tokens'->2->>'kind'
            FROM registry_shape_clusters WHERE project_id = 6 AND service = 'compat-short'
            ORDER BY signature
        """) == ("drain-v1:120|2|<*> worker ready|literal\n"
                 "drain-v1:121|2|<*> worker sustained|literal")
        assert self.db.query("""
            SELECT rec_seq, signature FROM registry_shape_observations
            WHERE project_id = 6 AND service = 'compat-short' ORDER BY rec_seq
        """) == ("120|drain-v1:120\n121|drain-v1:121\n"
                 "122|drain-v1:121\n123|drain-v1:120")

        # The first observation uses both routes. Subsequent leading values
        # use the tail route, including after the stored head becomes a span.
        for seq, head in ((110, "red"), (111, "blue"), (112, "green")):
            assert record(seq, f"{head} worker queue saturated") == "drain-v1:110"
        assert record(113, "green queue saturated") == "drain-v1:113"
        assert self.mesh("record", project=6, service="other", seq=115,
                         body="worker stopped reason=timeout host=edge") == "drain-v1:115"
        assert self.mesh("record", project=7, service=service, seq=116,
                         body="worker stopped reason=timeout host=edge") == "drain-v1:116"
        for seq, identifier, value in ((117, "req_18452", "closed connection"),
                                       (118, "req_92abc", "upstream connection closed"),
                                       (119, "req_87192", "retry")):
            assert record(seq, f"task flush failed for {identifier}: {value}") == "drain-v1:117"
        assert self.db.query("""
            SELECT pattern->'tokens'->4->>'kind', pattern->'tokens'->6->>'kind'
            FROM registry_shape_clusters WHERE project_id = 6 AND signature = 'drain-v1:117'
        """) == "identifier|span"
        print("PASS old patterns and receipts survive upgrade, indexed span matching and PostgreSQL restart", flush=True)

    def race(self, project, actions):
        # Hold the project fence until every Mesh process is waiting on it.
        psql = self.db.psql("bind_test_admin", "bind_test")
        with subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as lock:
            lock.stdin.write(
                f"BEGIN; SELECT pg_advisory_xact_lock(hashtextextended('bind.registry.shape:{project}', 0));\n"
                "\\echo LOCKED\n"
            )
            lock.stdin.flush()
            for line in lock.stdout:
                if line.strip() == "LOCKED":
                    break
            else:
                raise AssertionError("fixture could not hold the project lock")
            try:
                with ThreadPoolExecutor(max_workers=len(actions)) as executor:
                    futures = [executor.submit(self.mesh, action, project=project, **kwargs)
                               for action, kwargs in actions]
                    try:
                        stop = time.monotonic() + 8
                        while time.monotonic() < stop:
                            count = self.db.query("""
                                SELECT count(*) FROM pg_stat_activity
                                WHERE wait_event = 'advisory' AND query LIKE 'SELECT pg_advisory_xact_lock%'
                            """)
                            if int(count) == len(actions):
                                break
                            if any(future.done() for future in futures):
                                raise AssertionError("a concurrent Mesh call bypassed the project fence")
                            time.sleep(0.01)
                        else:
                            raise AssertionError("concurrent Mesh calls did not reach PostgreSQL")
                    finally:
                        lock.stdin.write("COMMIT;\n\\q\n")
                        lock.stdin.flush()
                    assert lock.wait(timeout=5) == 0
                    return [future.result() for future in futures]
            finally:
                if lock.poll() is None:
                    lock.kill()

    def job_count(self, project):
        return self.db.query(
            f"SELECT count(*) FROM mesh_jobs.jobs WHERE namespace = 'bind-project-{project}'")

    def job(self, project):
        rows = json.loads(self.db.query(f"""
            SELECT coalesce(jsonb_agg(mesh_jobs.job_json(j)), '[]')
            FROM mesh_jobs.jobs j WHERE namespace = 'bind-project-{project}'
        """))
        assert len(rows) == 1, rows
        return rows[0]

    def record_threshold_and_replay(self):
        def body(n, status="failed"):
            return f"dispatch task {n} {status} contact={SCRUB_FIXTURE}"

        first = self.mesh("record", seq=1, body=body(42))
        assert first == "drain-v1:1"
        initial_time = json.loads(self.db.query(
            "SELECT to_json(first_seen_at) FROM registry_shape_clusters WHERE project_id = 1"))
        for seq in range(2, 5):
            assert self.mesh("record", seq=seq, body=body(seq, "queued")) == first
        assert self.job_count(1) == "0"
        actions = [("record", {"seq": seq, "body": body(seq)}) for seq in (5, 5, 6, 7)]
        assert self.race(1, actions) == [first] * len(actions)
        for seq in range(8, 27):
            assert self.mesh("record", seq=seq, body=body(seq)) == first

        row = self.db.query("""
            SELECT row_to_json(c) FROM registry_shape_clusters c WHERE project_id = 1
        """)
        cluster = json.loads(row)
        assert cluster["record_count"] == 26 and len(cluster["samples"]) == 20, cluster
        assert SCRUB_FIXTURE not in row and "email" in cluster["samples"][0], row
        assert cluster["first_seen_at"] == initial_time
        assert cluster["last_seen_at"] > cluster["first_seen_at"]
        assert cluster["pattern"]["template"] == "dispatch task <*> <*> contact=<email>", cluster
        assert self.db.query("SELECT count(*) FROM registry_shape_observations WHERE project_id = 1") == "26"
        assert self.job_count(1) == "1"
        assert self.db.query("""
            SELECT worker, queue, version, timeout_ms, max_attempts, args->>'service_name',
                args->>'signature' FROM mesh_jobs.jobs WHERE namespace = 'bind-project-1'
        """) == f"structure.new-shape|structure|1|150000|4|loader-proof|{first}"
        assert self.db.query("""
            SELECT count(*) FROM mesh_jobs.receipts WHERE namespace = 'bind-project-1'
        """) == "1"
        assert self.mesh("record", seq=3, body="record replay from a restarted process") == first
        self.mesh("record", seq=3, body=body(3), service="other", fails="replay changed service")
        assert self.mesh("due") == "0"
        cold = self.race(1, [
            ("record", {"seq": 28, "service": "cold", "body": body(1)}),
            ("record", {"seq": 29, "service": "cold", "body": body(1, "queued")}),
        ])
        assert cold[0] == cold[1] and cold[0] != first, cold
        assert self.db.query("""
            SELECT record_count FROM registry_shape_clusters WHERE project_id = 1 AND service = 'cold'
        """) == "2"
        print("PASS same Drain cluster across fresh workers, threshold race, replay and 20 scrubbed samples", flush=True)

    def timed_threshold_and_isolation(self):
        one = self.mesh("record", project=2, seq=1, body="dispatch task 42 failed")
        assert one == "drain-v1:1"
        assert self.mesh("record", project=2, seq=18446744073709551615, body="dispatch task 7 queued") == one
        assert self.mesh("record", project=2, seq=27, body="received signal") == "drain-v1:27"
        assert self.mesh("due", project=2) == "0"
        self.db.query("""
            UPDATE registry_shape_clusters SET first_seen_at = statement_timestamp() - interval '30 seconds'
            WHERE project_id = 2 AND signature = 'drain-v1:1';
            UPDATE registry_shape_clusters SET first_seen_at = statement_timestamp() - interval '1 day'
            WHERE project_id = 2 AND signature = 'drain-v1:27';
        """)
        assert self.mesh("due", project=2) == "0"
        self.db.query("""
            UPDATE registry_shape_clusters SET first_seen_at = statement_timestamp() - interval '61 seconds'
            WHERE project_id = 2 AND signature = 'drain-v1:1'
        """)
        assert sorted(self.race(2, [("due", {}), ("due", {"role": "bind_worker"})])) == ["0", "1"]
        assert self.job_count(2) == "1"
        assert self.db.query("SELECT args->>'project_id', args->>'signature' FROM mesh_jobs.jobs "
                             "WHERE namespace = 'bind-project-2'") == "2|drain-v1:1"
        replay = "SELECT count(*) FROM registry_shape_observations"
        rows = "SELECT count(*) FROM registry_shape_clusters"
        assert self.db.query(scope(2, replay), "bind_loader") == "3"
        assert self.db.query(scope(2, rows), "bind_worker") == "2"
        assert self.db.query(replay, "bind_loader") == "0"
        assert self.db.query(rows, "bind_worker") == "0"
        self.db.query(scope(2, """
            INSERT INTO registry_shape_observations VALUES (1, 90, 'loader-proof', 'drain-v1:1')
        """), "bind_loader", error="42501")
        assert self.db.query(scope(2, """
            UPDATE registry_shape_clusters SET enqueued_at = NULL WHERE project_id = 1 RETURNING signature
        """), "bind_loader") == ""
        assert self.job_count(1) == "1"
        print("PASS two persisted records age into eligibility, one-off stays unqueued, service RLS isolates tenants",
              flush=True)

    def input_and_sample_boundaries(self):
        project = 8
        for seq, body in enumerate(("", " \t\n", " 　", "  　\t"), 1):
            assert self.mesh("record", project=project, seq=seq, body=body) == "none"
        for seq in ("0", "01", "-1", "+1", "1.0", "1e0", " 1", "1\n",
                    "１", "18446744073709551616", "99999999999999999999", "100000000000000000000"):
            self.mesh("record", project=project, seq=seq, body="worker ready",
                      fails="expected an unsigned loader rec_seq")
        assert self.db.query("SELECT count(*) FROM registry_shape_observations WHERE project_id = 8") == "0"
        assert self.db.query("SELECT count(*) FROM registry_shape_clusters WHERE project_id = 8") == "0"

        prefix = "unicode preview " + "é" * 247
        assert len(prefix.encode("utf-8")) == 510
        body = prefix + "🔔suffix"
        for seq in (18446744073709551614, 18446744073709551615):
            assert self.mesh("record", project=project, seq=seq, body=body) == "drain-v1:18446744073709551614"
        row = json.loads(self.db.query("""
            SELECT row_to_json(c) FROM registry_shape_clusters c WHERE project_id = 8
        """))
        assert row["record_count"] == 2 and row["samples"] == [prefix, prefix], row
        assert self.db.query("""
            SELECT string_agg(rec_seq::text, ',' ORDER BY rec_seq)
            FROM registry_shape_observations WHERE project_id = 8
        """) == "18446744073709551614,18446744073709551615"
        assert self.job_count(project) == "0"
        print("PASS whitespace misses, decimal UInt64 bounds and UTF-8 byte-safe persisted samples", flush=True)

    def retry_real_job(self, project, signature):
        # Ask the compiled producer for the exact spec it used. Independent
        # processes must produce the same request and unique cluster identity.
        spec_args = dict(project=project, signature=signature)
        spec = json.loads(self.mesh("job-spec", **spec_args))
        assert spec == json.loads(self.mesh("job-spec", **spec_args))
        assert re.fullmatch(r"shape:[0-9a-f]{64}", spec["request_key"]), spec
        assert spec["unique"] == {
            "fields": ["worker", "args"], "keys": ["project_id", "service_name", "signature"],
            "states": "incomplete", "period_ms": "infinity",
        }
        for other in (dict(spec_args, project=4), dict(spec_args, service="other"),
                      dict(spec_args, signature="other")):
            assert json.loads(self.mesh("job-spec", **other))["request_key"] != spec["request_key"]
        assert self.db.query(f"""
            SELECT request_key FROM mesh_jobs.receipts WHERE namespace = 'bind-project-{project}'
        """) == spec["request_key"]
        original = json.loads(self.db.query(f"""
            SELECT receipt FROM mesh_jobs.receipts WHERE namespace = 'bind-project-{project}'
        """))
        assert original["inserted"] and not original["conflict"], original
        assert json.loads(self.mesh("enqueue-spec", project=project, spec=spec)) == original
        # Use a distinct request key and a non-key argument. Only the actual
        # worker+selected args uniqueness can recognize this as the same job.
        duplicate = dict(spec, request_key="cluster-uniqueness-probe",
                         args=dict(spec["args"], ignored_probe=True))
        conflict = json.loads(self.mesh("enqueue-spec", project=project, spec=duplicate))
        assert conflict == dict(original, inserted=False, conflict=True), conflict
        queued = self.job(project)
        assert queued["args"] == spec["args"], queued
        assert (queued["id"], queued["effect_key"]) == (original["id"], original["effect_key"])

        config = dict(namespace=f"bind-project-{project}", workers=[dict(worker="structure.new-shape", version=1)],
                      execution="trusted_shared_process", queues={"structure": 1},
                      lease_ms=30000, poll_ms=25, recovery_interval_ms=250, cron_interval_ms=0)
        with subprocess.Popen([self.binary], env=self.env("serve", project=project, role="bind_worker", spec=config),
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as runner:
            def wait_state(state):
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline:
                    assert runner.poll() is None, "cluster runner exited early"
                    row = self.job(project)
                    assert row["state"] not in ("discarded", "cancelled"), row
                    if row["state"] == state:
                        return row
                    time.sleep(0.05)
                raise AssertionError(f"cluster job never reached {state}")

            try:
                retryable = wait_state("retryable")
                assert retryable["attempt"] == 1, retryable
                assert (retryable["id"], retryable["effect_key"]) == (original["id"], original["effect_key"])
                assert retryable["lease_expires_at_ms"] is None, retryable
                assert retryable["errors"] == [{
                    "attempt": 1, "reason": "cluster gate retry",
                    "at_ms": retryable["scheduled_at_ms"] - 4000,
                }], retryable
                # A loader retry/replay and a genuinely new observation during
                # the retry window must not manufacture a second job.
                assert self.mesh("record", project=project, seq=5, body="receive delivery message 42") == signature
                assert self.mesh("record", project=project, seq=6, body="receive delivery message 42") == signature
                assert self.mesh("due", project=project) == "0"
                completed = wait_state("completed")
                assert completed["attempt"] == 2, completed
                assert (completed["id"], completed["effect_key"]) == (original["id"], original["effect_key"])
                assert completed["attempted_at_ms"] >= retryable["scheduled_at_ms"], completed
                assert completed["errors"] == retryable["errors"], completed
                assert completed["lease_expires_at_ms"] is None, completed
            finally:
                if runner.poll() is None:
                    runner.terminate()
                try:
                    stdout, stderr = runner.communicate(timeout=10)
                except subprocess.TimeoutExpired:
                    runner.kill()
                    stdout, stderr = runner.communicate(timeout=5)
            assert runner.returncode == 0, (stdout, stderr)
        attempts = [json.loads(line.removeprefix("cluster attempt ")) for line in stdout.splitlines()
                    if line.startswith("cluster attempt ")]
        assert [a["attempt"] for a in attempts] == [1, 2], attempts
        assert attempts[1]["scheduled_at_ms"] == retryable["scheduled_at_ms"], attempts
        for attempt in attempts:
            assert (attempt["id"], attempt["effect_key"], attempt["args"]) == (
                original["id"], original["effect_key"], spec["args"])
        assert self.job_count(project) == "1"
        assert self.mesh("record", project=project, seq=7, body="receive delivery message 42") == signature
        assert self.job_count(project) == "1"
        print("PASS explicit Jobs unique conflict and stable request receipt; actual worker retries same job/effect", flush=True)

    def failure_and_pruning(self):
        args = {"project": 3, "body": "receive delivery message 42"}
        for seq in range(1, 5):
            assert self.mesh("record", seq=seq, **args) == "drain-v1:1"
        self.db.query("""
            CREATE FUNCTION fail_shape_job_commit() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                RAISE EXCEPTION 'injected cluster job commit failure';
            END;
            $$;
            CREATE CONSTRAINT TRIGGER fail_shape_job_commit AFTER INSERT ON mesh_jobs.jobs
                DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.namespace = 'bind-project-3')
                EXECUTE FUNCTION fail_shape_job_commit();
        """)
        self.mesh("record", seq=5, **args, fails="injected cluster job commit failure")
        assert self.db.query("""
            SELECT record_count, jsonb_array_length(samples), enqueued_at IS NULL
            FROM registry_shape_clusters WHERE project_id = 3
        """) == "4|4|t"
        assert self.db.query("SELECT count(*) FROM registry_shape_observations WHERE project_id = 3") == "4"
        assert self.job_count(3) == "0"
        assert self.db.query("SELECT count(*) FROM mesh_jobs.receipts "
                             "WHERE namespace = 'bind-project-3'") == "0"
        self.db.query("DROP TRIGGER fail_shape_job_commit ON mesh_jobs.jobs; DROP FUNCTION fail_shape_job_commit()")
        assert self.mesh("record", seq=5, **args) == "drain-v1:1"
        assert self.job_count(3) == "1"
        self.retry_real_job(3, "drain-v1:1")
        assert self.db.query("""
            SELECT record_count, jsonb_array_length(samples), enqueued_at IS NOT NULL
            FROM registry_shape_clusters WHERE project_id = 3
        """) == "7|7|t"
        self.db.query("DELETE FROM mesh_jobs.jobs WHERE namespace = 'bind-project-3'; "
                      "DELETE FROM mesh_jobs.receipts WHERE namespace = 'bind-project-3'")
        assert self.mesh("record", seq=5, **args) == "drain-v1:1"
        assert self.mesh("record", seq=8, **args) == "drain-v1:1"
        assert self.mesh("due", project=3) == "0" and self.job_count(3) == "0"
        assert self.db.query("SELECT count(*) FROM mesh_jobs.receipts "
                             "WHERE namespace = 'bind-project-3'") == "0"
        print("PASS commit failure rolls back observation, admission and Jobs receipt; retry and prune remain idempotent",
              flush=True)

    def caps(self):
        self.db.query("""
            INSERT INTO registry_shape_clusters (project_id, service, signature, pattern, record_count, enqueued_at)
            SELECT 4, 'quota-history', i::text, '{}'::jsonb, 5, statement_timestamp()
            FROM generate_series(1, 59) AS i
            UNION ALL
            SELECT 5, 'quota-history', i::text, '{}'::jsonb, 5, statement_timestamp() - interval '2 hours'
            FROM generate_series(1, 499) AS i;
        """)
        body = "receive delivery message 42"
        for project in (4, 5):
            for seq in range(1, 9):
                service = "one" if seq <= 4 else "two"
                self.mesh("record", project=project, seq=seq, body=body, service=service)
            self.race(project, [
                ("record", {"seq": 9, "body": body, "service": "one"}),
                ("record", {"seq": 10, "body": body, "service": "two"}),
            ])
            assert self.job_count(project) == "1"
            assert self.mesh("due", project=project) == "0"
            assert self.db.query(f"""
                SELECT count(*) FROM registry_shape_clusters
                WHERE project_id = {project} AND enqueued_at IS NOT NULL
            """) == ("60" if project == 4 else "500")
            age = "2 hours" if project == 4 else "25 hours"
            self.db.query(f"""
                UPDATE registry_shape_clusters SET enqueued_at = statement_timestamp() - interval '{age}'
                WHERE project_id = {project} AND service = 'quota-history'
            """)
            assert self.mesh("due", project=project) == "1"
            assert self.job_count(project) == "2"
        print("PASS concurrent services share hourly and daily caps and can admit after the windows roll", flush=True)

    def rollback_migration(self):
        owner = self.db.psql("bind_migrator", "bind_test")
        cluster_count = self.db.query("SELECT count(*) FROM registry_shape_clusters")
        receipt_count = self.db.query("SELECT count(*) FROM registry_shape_observations")
        for direction in ("down", "up"):
            subprocess.run([*owner, "-1", "-f", MIGRATIONS / f"{ROUTES_MIGRATION}.{direction}.sql"],
                           check=True, timeout=30)
        assert self.db.query("SELECT count(*) FROM registry_shape_observations") == receipt_count
        subprocess.run([*owner, "-1", "-f", MIGRATIONS / f"{ROUTES_MIGRATION}.down.sql"],
                       check=True, timeout=30)
        for direction in ("down", "up"):
            subprocess.run([*owner, "-1", "-f", MIGRATIONS / f"{MIGRATION}.{direction}.sql"],
                           check=True, timeout=30)
        subprocess.run([*owner, "-1", "-f", MIGRATIONS / f"{ROUTES_MIGRATION}.up.sql"],
                       check=True, timeout=30)
        assert self.db.query("SELECT to_regclass('public.registry_shape_observations') IS NOT NULL") == "t"
        assert self.db.query("SELECT count(*) FROM registry_shape_clusters") == cluster_count
        print("PASS paired cluster migration rolls back and reapplies", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sql-only", action="store_true",
                        help="check restored migration and registry fixtures without claiming Jobs or Mesh coverage")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="bind-shape-clusters-") as tmp:
        binary = Path(tmp) / "cluster-gate"
        postgres = Postgres(tmp)
        version = postgres.run("postgres", "--version").strip()
        print(version, flush=True)
        if not args.sql_only:
            if not re.fullmatch(r"postgres \(PostgreSQL\) 18\.7(?:\s.*)?", version):
                raise SystemExit("Full cluster qualification requires PostgreSQL 18.7")
            subprocess.run([os.environ.get("MESHC_BIN", "meshc"), "test", HERE.parent],
                           check=True, timeout=120)
            subprocess.run([os.environ.get("MESHC_BIN", "meshc"), "build", HERE / "driver", "--output", binary],
                           check=True, timeout=120)
        with postgres:
            gate = Gate(postgres, binary)
            gate.initialize_schema()
            gate.verify_schema()
            if not args.sql_only:
                gate.initialize_jobs()
                gate.spans_across_upgrade_and_restart()
                gate.record_threshold_and_replay()
                gate.timed_threshold_and_isolation()
                gate.input_and_sample_boundaries()
                gate.failure_and_pruning()
                gate.caps()
            gate.rollback_migration()
            print("PASS SQL-only cluster schema (Mesh and Jobs NOT RUN)" if args.sql_only
                  else "PASS compiled cluster tests and PostgreSQL/Jobs integration", flush=True)
