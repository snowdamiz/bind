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
        self.change_ns = db.query("""
            SELECT (extract(epoch FROM clock_timestamp() - interval '35 minutes') * 1000000000)::bigint
        """)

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
        return self.jobs_for_run(run_id(number))

    def jobs_for_run(self, run):
        return self.db.query(f"""
            SELECT args->>'target', id, state, attempt
            FROM mesh_jobs.jobs
            WHERE {NAMESPACE} AND args->>'run_id' = '{run}'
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


@contextmanager
def hold_admission(db, project):
    with subprocess.Popen(db.psql("bind_test_admin", "bind_test"), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as session:
        try:
            session.stdin.write(f"BEGIN;\nSELECT dashboard_run_serialize({project});\n\\echo LOCKED\n")
            session.stdin.flush()
            assert any(line == "LOCKED\n" for line in session.stdout)
            yield
        finally:
            session.stdin.close()
            assert session.wait(timeout=5) == 0


def verify_automatic_wake(gate, work, running_worker, wait_for):
    db = gate.db
    first = COORDINATOR["FIRST"]["Gate"](db, gate.producer)
    fast, timer, off, raw, failing = 6, 7, 8, 9, 10
    target = COORDINATOR["FIRST"]["LIVE_TARGET"]
    # Project 1 has the wrong organization in the operator file. Project 5 is absent.
    db.query(f"""
        WITH org AS (
            INSERT INTO organizations (slug, name) VALUES ('wake-failure', 'Wake failure') RETURNING id
        )
        INSERT INTO projects (org_id, slug, name) SELECT id, 'wake-failure', 'Wake failure' FROM org;
        INSERT INTO loader_raw_project_states (project_id, deleted)
        SELECT id, false FROM projects WHERE id IN (1, 5, 6, 7, 8, 9, 10);
        UPDATE loader_raw_snapshots SET projects = projects || (
            SELECT jsonb_object_agg(id, jsonb_build_object('registry_empty', id = {raw}, 'logs_retention_days', 30))
            FROM public.projects WHERE id IN (1, 5, 6, 7, 8, 9, 10)
        ) WHERE version = 1;
        INSERT INTO loader_hosted_project_policy (project_id, default_field_policy, no_repo)
        SELECT id, true, true FROM projects WHERE id IN (1, 5, 6, 7, 8, 9, 10);
        INSERT INTO loader_shards (shard_id) SELECT generate_series(60, 68);
        INSERT INTO loader_write_shards
        SELECT shard_id, '{target}'::uuid
        FROM loader_shards WHERE shard_id BETWEEN 60 AND 68;
        CREATE SEQUENCE fixture_failed_wakes;
        GRANT USAGE ON SEQUENCE fixture_failed_wakes TO bind_worker;
        CREATE FUNCTION fixture_fail_automatic_enqueue() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            IF NEW.namespace = 'bind-dashboard-runs' AND NEW.args->>'project_id' = '{failing}' THEN
                PERFORM nextval('public.fixture_failed_wakes');
                RAISE EXCEPTION 'fixture automatic enqueue failure';
            END IF;
            RETURN NEW;
        END $$;
        CREATE CONSTRAINT TRIGGER fixture_fail_automatic_enqueue AFTER INSERT ON mesh_jobs.jobs
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION fixture_fail_automatic_enqueue();
    """)
    orgs = dict(row.split("|") for row in db.query("SELECT id, org_id FROM projects").splitlines())
    placements = work / "automatic-placements.json"
    placements.write_text(json.dumps([dict(project_id=project, org_id=orgs[str(2 if project == 1 else project)])
                                      for project in (1, fast, timer, off, raw, failing)]))
    env = gate.env | {"BIND_DASHBOARD_RUNS_PROJECTS_FILE": str(placements)}

    for project in (fast, timer, off, 5, failing):
        first.publish(project, "Sample")
    for stem in ("Second", "Third"):
        first.publish(fast, stem)
    first.publish(1, "A")
    gate.publication.policy(off, "off")
    for project, shard in ((1, 60), (5, 61), (off, 62), (failing, 68)):
        # The timer project shares an already mature unit whose only event belongs to another project.
        batches = [(project, 1, 1), (timer, 1, 0)] if project == failing else [(project, 1, 1)]
        unit = first.prepare(shard, batches)
        first.finish(unit)
        first.first_ns(unit, minutes=11)
    first.finish(first.prepare(63, [(raw, 205, 0)], raw=True))
    fast_first_ns = first.finish(first.prepare(64, [(fast, 199, 199), (raw, 1, 0)]))
    prepared = first.prepare(65, [(fast, 1, 1)])
    timer_unit = first.prepare(66, [(timer, 1, 1)])
    first.finish(timer_unit)
    for project in (fast, timer, failing):
        observed_ns = int(db.query("""
            SELECT (extract(epoch FROM clock_timestamp() - interval '2 minutes') * 1000000000)::bigint
        """))
        gate.gate.event(project, 800 + project, observed_ns)

    def receipt(project):
        value = db.query(f"""
            SELECT jsonb_build_object('id', id, 'signal', signal, 'status', status,
                'admitted_ns', (extract(epoch FROM admitted_at) * 1000000000)::bigint)
            FROM dashboard_runs WHERE project_id = {project} AND trigger = 'first_structured_events'
        """)
        return json.loads(value) if value else None

    def timer_watermark():
        return db.query(f"""
            SELECT xmin, first_finished_at, settled_at FROM loader_units WHERE first_ordinal = {timer_unit[1]}
        """)

    def settle_run(project, first_ns, published, rows):
        result = wait_for(lambda: receipt(project), lambda row: row and row["status"] == "finished", seconds=25)
        assert result["signal"] == dict(first_event_ns=first_ns, published_event_types=published, total_events=rows)
        jobs = wait_for(lambda: gate.jobs_for_run(result["id"]),
                        lambda jobs: len(jobs) == 3 and all("|completed|" in job for job in jobs))
        assert [job.split("|")[0] for job in jobs] == ["arrange", "fill", "publication"], jobs
        assert gate.publication.counts(project) == (1, 0, 1)
        assert sum(run == result["id"] for run, _ in gate.gate.model.calls) == 1
        return result, jobs

    db.query("SELECT dashboard_first_events_wake(6)", role="bind_api", error="42501")
    assert db.query("SELECT state FROM dashboard_first_events_wake(6)", role="bind_worker") == "idle"
    with (running_worker(gate.configured, env | {"BIND_WORKER_ROLE": "sandbox"}),
          running_worker(gate.configured, env | {"BIND_DASHBOARD_RUNS_PROJECTS_FILE": ""})):
        assert all(receipt(project) is None for project in (fast, timer, failing))

    # Advance only the fixture's existing finish timestamp. The timer must pass with no new load write.
    timer_first_ns = first.first_ns(timer_unit, minutes=9.72)
    watermark = timer_watermark()
    with running_worker(gate.configured, env), running_worker(gate.configured, env):
        wait_for(lambda: db.query("SELECT is_called FROM fixture_failed_wakes"), lambda found: found == "t")
        assert all(receipt(project) is None for project in (fast, timer, failing))
        with hold_admission(db, fast):
            first.finish(prepared)
            wait_for(lambda: db.query("""
                SELECT count(*) FROM pg_stat_activity WHERE usename = 'bind_worker' AND wait_event = 'advisory'
                   AND query LIKE 'SELECT status FROM public.dashboard_admit_first_events%'
            """), lambda blocked: blocked == "2", seconds=10)
        fast_run, fast_jobs = settle_run(fast, fast_first_ns, 3, 200)
        timer_run, timer_jobs = settle_run(timer, timer_first_ns, 1, 1)
        assert fast_run["admitted_ns"] - fast_first_ns < 600_000_000_000
        assert 600_000_000_000 <= timer_run["admitted_ns"] - timer_first_ns < 620_000_000_000
        assert timer_watermark() == watermark
        assert all(receipt(project) is None for project in (1, 5, off, raw, failing))
        assert db.query(f"SELECT count(*) FROM mesh_jobs.jobs WHERE {NAMESPACE} "
                        "AND args->>'project_id' IN ('1','8','9','10')") == "0"
    print("PASS automatic volume and write-free timer paths, concurrent producers, placement and policy fences, "
          "raw-only inputs, and isolation from a failed enqueue transaction", flush=True)

    first.finish(first.prepare(67, [(fast, 1, 1)]))
    db.query("DROP TRIGGER fixture_fail_automatic_enqueue ON mesh_jobs.jobs")
    failing_first_ns = int(db.query("""
        SELECT (extract(epoch FROM first_finished_at) * 1000000000)::bigint FROM loader_units WHERE shard_id = 68
    """))
    with running_worker(gate.configured, env):
        settle_run(failing, failing_first_ns, 1, 1)
        assert receipt(fast) == fast_run and gate.jobs_for_run(fast_run["id"]) == fast_jobs
        assert receipt(timer) == timer_run and gate.jobs_for_run(timer_run["id"]) == timer_jobs
    print("PASS producer restart recovers failed admission and preserves terminal run and Jobs IDs", flush=True)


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
            verify_automatic_wake(gate, work, native["running_worker"], native["wait_for"])


if __name__ == "__main__":
    main()
