#!/usr/bin/env python3
"""Run the dashboard Jobs chain in the native worker against pinned disposable stores."""

from contextlib import contextmanager
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import runpy
import shutil
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

HERE = Path(__file__).resolve().parent
DASHBOARD = HERE.parent.parent
ROOT = HERE.parents[4]
COORDINATOR = runpy.run_path(str(DASHBOARD / "coordinator/tests/verify.py"))
DATABASE = COORDINATOR["DATABASE"]
SAVE = COORDINATOR["SAVE"]
run_id = COORDINATOR["run_id"]
NAMESPACE = "namespace = 'bind-dashboard-runs'"
BLOCKED = "dashboard Jobs activation requires a production cutoff-bound observation reader and per-project planner policy"


def build(work, provider_port):
    for tree in ("lib", "services/worker"):
        shutil.copytree(ROOT / tree, work / tree, ignore=shutil.ignore_patterns(".mesh", "build", "__pycache__"))
    worker = work / "services/worker"
    dashboard = worker / "dashboard"

    def compile_to(package, name):
        binary = work / name
        subprocess.run([os.environ.get("MESHC", "meshc"), "build", package, "-o", binary], check=True, timeout=180)
        return binary

    unconfigured = compile_to(worker, "worker")
    producer = compile_to(dashboard / "jobs/tests/mesh", "producer")
    publication = compile_to(dashboard / "publication/tests/mesh", "publication")
    fixture = dashboard / "jobs/tests/mesh/dashboard_run_authority.mpl.fixture"
    shutil.copyfile(fixture, dashboard / "jobs/dashboard_run_authority.mpl")
    dispatch = work / "lib/llm/client/llm_client.mpl"
    upstream = "https://us.openrouter.ai/api/v1/chat/completions"
    source = dispatch.read_text()
    assert source.count(upstream) == 1
    dispatch.write_text(source.replace(upstream, f"http://127.0.0.1:{provider_port}/api/v1/chat/completions"))
    configured = compile_to(worker, "local-authority-worker")
    return unconfigured, configured, producer, publication


@contextmanager
def native_gate_helpers():
    # Reuse the native worker's health and clean shutdown checks.
    sys.path.insert(0, str(ROOT / "services/worker/notifications/drain/tests"))
    try:
        yield runpy.run_path(str(ROOT / "services/worker/notifications/drain/tests/verify_worker.py"))
    finally:
        sys.path.pop(0)


class Gate:
    def __init__(self, db, work, binaries, endpoint, model):
        self.db = db
        self.native, self.configured, self.producer, publication = binaries
        self.gate = COORDINATOR["Gate"](db, endpoint, work, (self.producer, publication), model)
        self.publication = self.gate.publication
        placements = work / "placements.json"
        placements.write_text(json.dumps([
            dict(project_id=project, org_id=self.publication.orgs[project]) for project in (2, 3, 4)
        ]))
        self.env = {key: value for key, value in os.environ.items() if not key.lower().endswith("_proxy")} | {
            "BIND_WORKER_ROLE": "trusted",
            "BIND_DASHBOARD_RUNS_PROJECTS_FILE": str(placements),
            "BIND_NOTIFY_PROJECTS_FILE": "",
            "BIND_FIELD_STATS_PROJECTS_FILE": "",
            "BIND_APP_PROFILE_DATABASE_URL_FILE": "",
            "CREDENTIALS_DIRECTORY": str(self.gate.credentials),
            "DB": db.url("bind_worker", "bind_test"),
            "CLICKHOUSE": endpoint,
        }
        self.change_ns = str(time.time_ns() - 1_810_000_000_000)

    def command(self, name, project=3, number=33, *, expect_error=False, **override):
        env = self.env | dict(COMMAND=name, PROJECT=str(project), RUN=run_id(number),
                              ORG=self.publication.orgs[project], CHANGE_NS=self.change_ns) | override
        result = subprocess.run([self.producer], env=env, text=True, capture_output=True, timeout=15)
        if expect_error:
            assert result.returncode == 1 and expect_error in result.stderr, result
        else:
            assert result.returncode == 0, result
        return result.stdout.strip()

    def jobs(self, number):
        return self.db.query(f"""
            SELECT args->>'target', id, state, attempt
            FROM mesh_jobs.jobs
            WHERE {NAMESPACE} AND args->>'run_id' = '{run_id(number)}'
              AND args->>'org_id' = (SELECT org_id::text FROM projects WHERE id = (args->>'project_id')::int)
            ORDER BY args->>'target'
        """).splitlines()

    def job_state(self, job):
        return self.db.query(f"SELECT state FROM mesh_jobs.jobs WHERE id = '{job}'")


def verify_admission(gate):
    db = gate.db
    first = COORDINATOR["FIRST"]["Gate"](db, gate.producer)
    assert gate.command("first") == "not_due"
    first.publish(3, "Sample")
    unit = first.prepare(33, [(3, 1, 1)])
    first.finish(unit)
    first.first_ns(unit, minutes=11)
    db.query("""
        CREATE FUNCTION fixture_fail_enqueue() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            RAISE EXCEPTION 'fixture enqueue failure';
        END $$;
        CREATE CONSTRAINT TRIGGER fixture_fail_enqueue AFTER INSERT ON mesh_jobs.jobs
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION fixture_fail_enqueue();
    """)
    gate.command("first", expect_error="fixture enqueue failure")
    assert db.query("SELECT count(*) FROM dashboard_runs") == "0" and gate.jobs(33) == []
    db.query("DROP TRIGGER fixture_fail_enqueue ON mesh_jobs.jobs")
    assert gate.command("first", ORG=gate.publication.orgs[2]) == "scope_denied"
    assert gate.command("first", BIND_WORKER_ROLE="sandbox") == "scope_denied"
    gate.command("first")  # Ignore the committed receipt and retry the same admission.
    jobs = gate.jobs(33)
    assert len(jobs) == 1 and jobs[0].split("|")[::2] == ["arrange", "available"], jobs
    assert gate.command("first") == "replay" and gate.jobs(33) == jobs
    assert gate.command("first", number=34) == "already_triggered" and gate.jobs(34) == []
    print("PASS loader admission and arrange enqueue commit together, replay returns the same job", flush=True)


def verify_native_modes(gate, running_worker):
    before = gate.jobs(33)
    with running_worker(gate.native, gate.env | {"BIND_WORKER_ROLE": "sandbox"}):
        assert gate.jobs(33) == before
    with running_worker(gate.native, gate.env | {"BIND_DASHBOARD_RUNS_PROJECTS_FILE": ""}):
        assert gate.jobs(33) == before
    result = subprocess.run([gate.native], env=gate.env, text=True, capture_output=True, timeout=12)
    assert result.returncode == 1 and result.stderr.strip() == f"worker: {BLOCKED}", result
    assert gate.jobs(33) == before
    print("PASS native worker sandbox and unconfigured trusted health, and configured production fails closed", flush=True)


def sleeping_backend(db):
    return db.query("SELECT pid FROM pg_stat_activity WHERE usename = 'bind_worker' AND wait_event = 'PgSleep'")


def verify_worker_loss(gate, running_worker, wait_for):
    db = gate.db
    cutoff = gate.gate.cutoff(33)
    gate.gate.event(3, 701, cutoff - 120_000_000_000)
    db.query("""
        CREATE FUNCTION fixture_hold_fill() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            IF NEW.namespace = 'bind-dashboard-runs' AND NEW.args->>'target' = 'fill' THEN
                PERFORM pg_sleep(90);
            END IF;
            RETURN NEW;
        END $$;
        CREATE TRIGGER fixture_hold_fill BEFORE INSERT ON mesh_jobs.jobs
        FOR EACH ROW EXECUTE FUNCTION fixture_hold_fill();
        CREATE FUNCTION fixture_hold_fill_settle() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            IF NEW.namespace = 'bind-dashboard-runs' AND NEW.args->>'target' = 'fill'
               AND OLD.state = 'executing' AND NEW.state = 'completed' THEN
                PERFORM pg_sleep(90);
            END IF;
            RETURN NEW;
        END $$;
        CREATE TRIGGER fixture_hold_fill_settle BEFORE UPDATE OF state ON mesh_jobs.jobs
        FOR EACH ROW EXECUTE FUNCTION fixture_hold_fill_settle();
    """)
    with running_worker(gate.configured, gate.env) as worker:
        backend = wait_for(lambda: sleeping_backend(db))
        stages = gate.gate.stages(3, 33)
        assert len(stages) == 6 and stages[5]["model_output"], stages
        assert len(gate.gate.provider_calls(33)) == 1 and gate.publication.counts(3) == (0, 0, 0)
        arrange, = gate.jobs(33)
        target, arrange_id, state, attempt = arrange.split("|")
        assert (target, state, attempt) == ("arrange", "executing", "1")
        child, = subprocess.check_output(["pgrep", "-P", str(worker.pid)], text=True).split()
        os.kill(int(child), signal.SIGKILL)
        assert db.query(f"SELECT pg_terminate_backend({int(backend)}, 3000)") == "t"
        db.query("DROP TRIGGER fixture_hold_fill ON mesh_jobs.jobs")
        backend = wait_for(lambda: sleeping_backend(db))
        arranged, fill, publication = gate.jobs(33)
        assert arranged == f"arrange|{arrange_id}|completed|2"
        target, fill_id, state, attempt = fill.split("|")
        assert (target, state, attempt) == ("fill", "executing", "1")
        assert publication.split("|")[::2] == ["publication", "available"]
        os.killpg(worker.pid, signal.SIGKILL)
        assert worker.wait(timeout=6) == -signal.SIGKILL
        assert db.query(f"SELECT pg_terminate_backend({int(backend)}, 3000)") == "t"
        db.query("DROP TRIGGER fixture_hold_fill_settle ON mesh_jobs.jobs")
        # Keep the production lease protocol and avoid a 30-second wall-clock wait.
        db.query(f"UPDATE mesh_jobs.jobs SET lease_expires_at_ms = mesh_jobs.now_ms() - 1 WHERE id = '{fill_id}'")

    with running_worker(gate.configured, gate.env):
        wait_for(lambda: gate.publication.counts(3), lambda counts: counts == (1, 0, 1))
        rows = wait_for(lambda: gate.jobs(33), lambda jobs: len(jobs) == 3 and all("|completed|" in j for j in jobs))

    publication_id = publication.split("|")[1]
    assert rows == [arranged, f"fill|{fill_id}|completed|2", f"publication|{publication_id}|completed|1"], rows
    assert gate.gate.cutoff(33) == cutoff and gate.gate.stages(3, 33)[:6] == stages
    assert len(gate.gate.provider_calls(33)) == 1
    assert gate.command("first") == "replay" and gate.jobs(33) == rows
    assert db.query(f"SELECT count(*) FROM mesh_jobs.receipts WHERE {NAMESPACE}") == "3"
    assert db.query(f"SELECT count(*) FROM mesh_jobs.jobs WHERE {NAMESPACE} AND lease_token IS NOT NULL") == "0"
    assert db.query(f"SELECT count(*) FROM dashboard_runs WHERE id = '{run_id(33)}' AND lease_token IS NOT NULL") == "0"
    item, = gate.publication.snapshot(3)["items"]
    assert item["query"]["source"] == {"scope": "project"}, item
    print("PASS loss before and after successor enqueue preserves Jobs IDs, cutoff, one model call and one revision", flush=True)


def verify_scope_and_policy(gate, running_worker, wait_for):
    db = gate.db
    gate.command("observed", 5, 55, expect_error="project is outside trusted dashboard Jobs placement")
    assert db.query(f"SELECT count(*) FROM dashboard_runs WHERE id = '{run_id(55)}'") == "0"
    gate.publication.policy(2, "suggest_only")
    assert gate.command("observed", 2, 22) == "queued"
    assert gate.command("observed", 2, 22) == "queued" and len(gate.jobs(22)) == 1
    gate.gate.event(2, 702, gate.gate.cutoff(22) - 120_000_000_000)
    assert gate.command("observed", 4, 44) == "queued"
    cutoff = gate.gate.cutoff(44)
    gate.gate.event(4, 703, cutoff + 10_000_000)
    assert gate.publication.step(4, run_id(44), "claim")["status"] == "claimed"
    assert gate.command("admitted", 4, 45) == "not_found"
    other_org = gate.command("enqueue", 4, 44, ORG=gate.publication.orgs[3], TARGET="arrange")
    outside = gate.command("enqueue", 5, 55, TARGET="arrange")
    before_arrange = gate.command("enqueue", 4, 44, TARGET="publication")
    # Pause the canonical arrange job so the out-of-order check sees the missing receipt.
    arrange_id = gate.jobs(44)[0].split("|")[1]
    db.query(f"UPDATE mesh_jobs.jobs SET scheduled_at_ms = mesh_jobs.now_ms() + 60000 WHERE id = '{arrange_id}'")
    with running_worker(gate.configured, gate.env):
        for job in (other_org, outside, before_arrange):
            wait_for(lambda: gate.job_state(job), lambda state: state == "discarded")
        assert not gate.gate.stages(4, 44) and not gate.gate.provider_calls(44)
        db.query(f"UPDATE mesh_jobs.jobs SET scheduled_at_ms = mesh_jobs.now_ms() WHERE id = '{arrange_id}'")
        wait_for(lambda: gate.job_state(arrange_id), lambda state: state == "retryable")
        assert not gate.gate.stages(4, 44) and not gate.gate.provider_calls(44)
        db.query(f"UPDATE dashboard_runs SET lease_until = clock_timestamp() - interval '1 second' WHERE id = '{run_id(44)}'")
        wait_for(lambda: gate.publication.counts(2), lambda counts: counts == (0, 1, 1))
        wait_for(lambda: gate.publication.counts(4), lambda counts: counts == (0, 0, 1))
    assert gate.gate.cutoff(44) == cutoff and gate.gate.stages(4, 44)[6]["dropped"]
    assert len(gate.gate.provider_calls(22)) == 1 and len(gate.gate.provider_calls(44)) == 1
    offer, = gate.publication.inbox(2)
    assert gate.publication.accept(2, run_id(22), offer) == {"status": "accepted", "revision": "1"}
    assert gate.publication.counts(2) == (1, 1, 1)
    print("PASS placement and stage order, app lease recovery, tenant/cutoff isolation, and suggest-only acceptance",
          flush=True)


def main():
    with TemporaryDirectory(prefix="bind-dashboard-jobs-") as directory, COORDINATOR["provider"]() as model:
        work = Path(directory)
        binaries = build(work, model.server_port)
        with (DATABASE["PinnedPostgres"]() as db, SAVE["clickhouse"](datetime.now(timezone.utc)) as endpoint,
              native_gate_helpers() as native):
            print("PostgreSQL", db.query("SHOW server_version", database="postgres"), flush=True)
            COORDINATOR["seed"](db)
            gate = Gate(db, work, binaries, endpoint, model)
            gate.gate.clickhouse().execute("TRUNCATE TABLE bind.events")
            gate.gate.clickhouse().execute("CREATE USER jobs_stats IDENTIFIED WITH no_password DEFAULT ROLE bind_field_stats_role")
            assert gate.command("migrate", DB=db.url("bind_test_admin", "bind_test")) == "migrated"
            mesh = Path(os.environ.get("BIND_MESH_SOURCE", ROOT / "vendor/mesh"))
            subprocess.run([*db.psql("bind_test_admin", "bind_test"),
                            "-v", "producer=bind_worker", "-v", "worker=bind_worker",
                            "-v", "operator=bind_test_admin", "-v", "inspector=bind_test_admin",
                            "-f", mesh / "scripts/fixtures/jobs-role-grants.sql"], check=True, timeout=15)
            verify_admission(gate)
            verify_native_modes(gate, native["running_worker"])
            verify_worker_loss(gate, native["running_worker"], native["wait_for"])
            verify_scope_and_policy(gate, native["running_worker"], native["wait_for"])


if __name__ == "__main__":
    main()
