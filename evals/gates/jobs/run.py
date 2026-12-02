#!/usr/bin/env python3
import argparse
import json
import os
import platform
from pathlib import Path
import secrets
import signal
import socket
import subprocess
import tempfile
import time

from features import FeatureGate
from gate_support import require_equal, run


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
HISTORICAL_MESH_REVISION = "61f423a8a32eff8ab929df84c10411b17e5ff088"
MESH_REVISION = "f8050490b4c5729505fa6028deaa2dd2607fb789"
SOAK_JOBS = 100_000
FAULT_QUEUES = {1: "owner_a", 2: "owner_b", 3: "child"}


def interrupt(_signum, _frame):
    raise KeyboardInterrupt


class Soak:
    def __init__(self, args, directory):
        self.args = args
        self.directory = directory
        self.binary = directory / "jobs"
        self.feature_binary = directory / "jobs-features"
        self.data = directory / "postgres"
        self.rdbms = args.pg_bin.resolve()
        self.started = time.monotonic()
        self.deadline = self.started + args.timeout
        self.workers = []
        self.postgres = False
        self.schema_ready = False
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "MESH_"))}
        self.env.update(MESH_SCHEDULER_MIN_WORKERS="1", MESH_SCHEDULER_MAX_WORKERS="2")
        self.proof = dict(mesh_revision=args.mesh_revision, mesh_profile=args.profile, lane=args.lane,
                          platform=platform.platform(), machine=platform.machine(),
                          requested_jobs=args.jobs, concurrency=args.concurrency,
                          timeout_s=args.timeout, signals=[])

    def remaining(self):
        remaining = self.deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError(f"run exceeded {self.args.timeout}s")
        return remaining

    def pg(self, *args, timeout=20):
        return run([self.rdbms / args[0], *args[1:]], env=self.env, timeout=timeout)

    def sql(self, *args, timeout=20):
        return self.pg("psql", "-XAt", "-v", "ON_ERROR_STOP=1", *args, timeout=timeout)

    def build(self):
        source = self.args.mesh_source.resolve()
        require_equal("Mesh revision", run(["git", "-C", source, "rev-parse", "HEAD"]), self.args.mesh_revision)
        require_equal("Mesh tracked source edits", run([
            "git", "--no-optional-locks", "-C", source, "status", "--porcelain", "--untracked-files=no"
        ]), "")
        build = source / "target" / self.args.profile
        compiler, runtime = build / "meshc", build / "libmesh_rt.a"
        self.proof["meshc"] = run([compiler, "--version"], env=self.env)
        if self.args.mesh_revision != HISTORICAL_MESH_REVISION:
            require_equal("compiler built from requested Mesh revision",
                          self.args.mesh_revision in self.proof["meshc"], True)
        env = dict(self.env, MESH_RT_LIB_PATH=str(runtime))
        if not runtime.is_file():
            raise FileNotFoundError(runtime)
        programs = []
        if self.args.lane != "features":
            programs.append((HERE / "mesh", self.binary))
        if self.args.lane != "soak":
            programs.append((HERE / "feature_mesh", self.feature_binary))
        for project, binary in programs:
            print(run([compiler, "build", project, "--output", binary],
                      env=env, timeout=min(120, self.remaining())), flush=True)

    def start_postgres(self):
        self.proof["postgres"] = self.pg("postgres", "--version")
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            port = listener.getsockname()[1]
        password = secrets.token_hex(24)
        self.env.update(PGHOST="127.0.0.1", PGPORT=str(port), PGUSER="bind_soak",
                        PGDATABASE="postgres", PGPASSWORD=password, PGSSLMODE="disable",
                        PGCONNECT_TIMEOUT="5",
                        BIND_JOBS_DATABASE_URL=(
                            f"postgres://bind_soak:{password}@127.0.0.1:{port}/postgres?sslmode=disable"
                        ))
        password_file = self.directory / "pg-password"
        try:
            password_file.write_text(password + "\n")
            self.pg("initdb", "-D", self.data, "--username=bind_soak", "--pwfile", password_file,
                    "--auth=scram-sha-256", "--no-locale", "--encoding=UTF8", timeout=60)
        finally:
            password_file.unlink(missing_ok=True)
        options = (f"-h 127.0.0.1 -p {port} -k '' -c max_connections=48 "
                   "-c shared_buffers=64MB -c fsync=on -c synchronous_commit=on")
        self.postgres = True
        self.pg("pg_ctl", "-D", self.data, "-l", self.directory / "postgres.log",
                "-o", options, "-w", "-t", "30", "start", timeout=45)
        settings = dict(zip(("fsync", "synchronous_commit"),
                            self.sql("-c", "SHOW fsync; SHOW synchronous_commit").splitlines()))
        require_equal("Postgres durable commits", settings, {"fsync": "on", "synchronous_commit": "on"})
        self.proof["postgres_settings"] = settings

    def mesh_env(self, command, **extra):
        return dict(self.env, BIND_JOBS_COMMAND=command, **extra)

    def seed(self):
        print(run([self.binary], env=self.mesh_env("migrate")), flush=True)
        self.sql("-v", f"jobs={self.args.jobs}", "-f", HERE / "schema.sql")
        self.schema_ready = True
        batches = self.directory / "batches.jsonl"
        batches.write_text(self.sql("-f", HERE / "batches.sql"))
        queue = dict(action="configure", queue="default", concurrency=self.args.concurrency)
        env = self.mesh_env("seed", BIND_JOBS_BATCHES=str(batches),
                            BIND_JOBS_QUEUE_CONFIG=json.dumps(queue))
        print(run([self.binary], env=env, timeout=self.remaining()), flush=True)
        self.proof["seed"] = json.loads(self.sql("-c", """
            SELECT jsonb_build_object('jobs', count(*), 'available', count(*) FILTER (WHERE state = 'available'),
                'distinct_counter_ids', count(DISTINCT args->>'counter_id'),
                'receipts', (SELECT count(*) FROM mesh_jobs.receipts))
            FROM mesh_jobs.jobs
        """))
        require_equal("enqueued jobs", self.proof["seed"], dict.fromkeys(
            ("jobs", "available", "distinct_counter_ids", "receipts"), self.args.jobs))
        print(f"seed {json.dumps(self.proof['seed'], sort_keys=True)}", flush=True)

    def worker(self, name, queues):
        config = dict(namespace="bind_soak", workers=[dict(worker="increment", version=1)],
                      execution="fresh_process", queues=queues, lease_ms=30_000,
                      poll_ms=25, recovery_interval_ms=250)
        log = self.directory / f"{name}.log"
        with log.open("w") as output:
            worker = subprocess.Popen([self.binary], stdout=output, stderr=subprocess.STDOUT,
                                      env=self.mesh_env("serve", BIND_JOBS_CONFIG=json.dumps(config)),
                                      start_new_session=True)
        self.workers.append(worker)
        return worker

    def hold(self, counter_id, worker):
        deadline = time.monotonic() + min(45, self.remaining())
        query = f"""
            SELECT jsonb_build_object('counter_id', c.id, 'counter', c.value, 'job_id', j.id,
                'effect_key', a.effect_key,
                'attempt', a.attempt, 'state', j.state, 'lease_remaining_ms',
                j.lease_expires_at_ms - mesh_jobs.now_ms())
            FROM bind_soak.counters c JOIN bind_soak.attempts a ON a.counter_id = c.id
            JOIN mesh_jobs.jobs j ON j.namespace = 'bind_soak' AND j.id = a.job_id
            WHERE c.id = {counter_id} AND c.value = 1 AND a.attempt = 1 AND a.applied
              AND j.attempt = 1 AND j.state = 'executing' AND j.lease_token IS NOT NULL
              AND j.lease_expires_at_ms > mesh_jobs.now_ms()
        """
        while time.monotonic() < deadline:
            require_equal(f"victim runner {worker.pid} exit code", worker.poll(), None)
            row = self.sql("-c", query)
            if row:
                return json.loads(row)
            time.sleep(0.1)
        raise TimeoutError(f"counter {counter_id} never committed during attempt 1")

    def inject_kills(self):
        victims = {key: self.worker(queue, {queue: 1}) for key, queue in FAULT_QUEUES.items()}
        for key, worker in victims.items():
            observation = self.hold(key, worker)
            children = []
            for row in run(["ps", "-axww", "-o", "pid=,ppid=,command="]).splitlines():
                pid, ppid, command = row.split(maxsplit=2)
                if int(ppid) == worker.pid and "--mesh-internal-job-attempt-v1" in command:
                    children.append(int(pid))
            require_equal(f"runner {worker.pid} attempt process count", len(children), 1)
            child = children[0]
            require_equal("attempt process group", os.getpgid(child), child)
            target = child if key == 3 else worker.pid
            receipt = dict(observation, target="attempt" if key == 3 else "runner",
                           signal="SIGKILL", pid=target, runner_pid=worker.pid, attempt_pid=child)
            os.kill(target, signal.SIGKILL)
            self.proof["signals"].append(receipt)
            if key != 3:
                receipt["runner_exit"] = worker.wait(timeout=10)
                require_equal("killed runner exit code", receipt["runner_exit"], -signal.SIGKILL)
            print(f"signal {json.dumps(receipt, sort_keys=True)}", flush=True)
        return victims[3]

    def drain(self, child_runner):
        recovery = self.worker("recovery", dict(owner_a=1, owner_b=1, default=self.args.concurrency))
        while True:
            self.remaining()
            for worker in (recovery, child_runner):
                require_equal(f"live runner {worker.pid} exit code", worker.poll(), None)
            states = json.loads(self.sql("-c", """
                SELECT coalesce(jsonb_object_agg(state, n), '{}'::jsonb)
                FROM (SELECT state, count(*) n FROM mesh_jobs.jobs GROUP BY state) totals
            """))
            self.proof["last_states"] = states
            print(f"{time.monotonic() - self.started:.1f}s {json.dumps(states, sort_keys=True)}", flush=True)
            if states == {"completed": self.args.jobs}:
                break
            if states.get("cancelled", 0) or states.get("discarded", 0):
                raise RuntimeError("a job reached a terminal failure state")
            time.sleep(min(15 if self.args.jobs >= 1000 else 1, self.remaining()))
        for worker in (recovery, child_runner):
            worker.terminate()
        for worker in (recovery, child_runner):
            require_equal(f"runner {worker.pid} graceful shutdown", worker.wait(timeout=15), 0)

    def verify(self):
        result = json.loads(self.sql("-f", HERE / "verify.sql"))
        self.proof["verify"] = result
        count = self.args.jobs
        failures = 1 + count // 100
        expected = dict.fromkeys(("jobs", "receipts", "counters", "effects", "increments"), count)
        expected.update(dict.fromkeys(("counter_violations", "incomplete", "leases", "job_violations",
                                      "effect_violations", "attempt_violations"), 0))
        expected.update(attempts=count + failures + 3, handler_failures=failures,
                        owner_recoveries=2, attempt_kills=1, states={"completed": count})
        require_equal("final database proof", result, expected)
        require_equal("SIGKILL count", len(self.proof["signals"]), 3)

    def cleanup(self):
        try:
            live = [worker for worker in self.workers if worker.poll() is None]
            for worker in live:
                worker.terminate()
            for worker in live:
                try:
                    worker.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    os.killpg(worker.pid, signal.SIGKILL)
                    worker.wait(timeout=10)
        finally:
            if self.postgres and (self.data / "postmaster.pid").is_file():
                self.pg("pg_ctl", "-D", self.data, "-w", "-t", "20", "-m", "fast", "stop", timeout=25)

    def execute(self):
        try:
            self.build()
            self.start_postgres()
            if self.args.lane != "features":
                self.seed()
                child_runner = self.inject_kills()
                self.drain(child_runner)
                self.verify()
            if self.args.lane != "soak":
                FeatureGate(self).execute()
            self.remaining()
            if self.args.lane == "features":
                self.proof["result"] = "PASS (features only)"
            elif self.args.lane == "soak":
                self.proof["result"] = "PASS (soak only)" if self.args.jobs == SOAK_JOBS else "PASS (soak only, partial workload)"
            else:
                self.proof["result"] = "PASS" if self.args.jobs == SOAK_JOBS else "PASS (partial workload)"
        except (KeyboardInterrupt, OSError, RuntimeError, ValueError, KeyError, TypeError, IndexError,
                subprocess.SubprocessError) as error:
            self.proof.update(result="FAIL", error=str(error) or type(error).__name__)
            if self.schema_ready and "verify" not in self.proof:
                try:
                    self.proof["verify"] = json.loads(self.sql("-f", HERE / "verify.sql"))
                except (OSError, ValueError, subprocess.SubprocessError) as audit_error:
                    self.proof["audit_error"] = str(audit_error)
        finally:
            try:
                self.cleanup()
            except (OSError, subprocess.SubprocessError) as error:
                self.proof.update(result="FAIL", cleanup_error=str(error))
            self.proof["elapsed_s"] = round(time.monotonic() - self.started, 2)
            receipt = json.dumps(self.proof, indent=2, sort_keys=True)
            (self.directory / "result.json").write_text(receipt + "\n")
            print(receipt, flush=True)
        return 1 if self.proof["result"] == "FAIL" else 0


def main():
    parser = argparse.ArgumentParser(description="Run the Bind durable Jobs soak and D22 feature gate in a new local cluster.")
    parser.add_argument("--mesh-source", required=True, type=Path)
    parser.add_argument("--mesh-revision", default=MESH_REVISION,
                        help="exact clean Mesh source SHA (default: reviewed upstream main)")
    parser.add_argument("--lane", choices=("all", "soak", "features"), default="all",
                        help="all is required for a full gate PASS; soak replays historical evidence")
    parser.add_argument("--profile", choices=("debug", "release"), default="release")
    parser.add_argument("--pg-bin", required=True, type=Path)
    parser.add_argument("--jobs", type=int, default=SOAK_JOBS)
    parser.add_argument("--concurrency", type=int, default=8)
    parser.add_argument("--timeout", type=int, default=1800, help="run budget in seconds")
    args = parser.parse_args()
    if not 4 <= args.jobs <= SOAK_JOBS:
        parser.error(f"--jobs must be between 4 and {SOAK_JOBS}")
    if not 1 <= args.concurrency <= 16 or args.timeout <= 0:
        parser.error("--concurrency must be between 1 and 16 and --timeout must be positive")
    if args.mesh_revision == HISTORICAL_MESH_REVISION and args.lane != "soak":
        parser.error("the historical revision is supported only for --lane soak")
    base = ROOT / ".build" / "jobs"
    base.mkdir(parents=True, exist_ok=True)
    directory = Path(tempfile.mkdtemp(prefix="soak-", dir=base))
    print(f"artifacts {directory}", flush=True)
    signal.signal(signal.SIGTERM, interrupt)
    raise SystemExit(Soak(args, directory).execute())


if __name__ == "__main__":
    main()
