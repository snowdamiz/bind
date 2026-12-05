"""D22/M16 integration assertions, separate from the historical fault workload."""
import json
from pathlib import Path
import subprocess
import time
from uuid import UUID

from gate_support import require_equal, run


HERE = Path(__file__).resolve().parent
NAMESPACE = "bind_features"
DELAY_MS = 4000
FEATURE_TIMEOUT_MS = 150000
ORIGINAL_CHECKS = {
    "enqueue_in_rollback", "unique_conflict", "request_key_conflict",
    "timeout_ms_150000", "retry_after", "snooze", "cron", "listen_wakeup",
    "fresh_process", "trusted_shared_process", "read_events",
}
CONTROL_CHECKS = {"queue_pause_resume", "queue_stats", "admin_retry", "admin_cancel"}
REQUIRED_CHECKS = ORIGINAL_CHECKS | CONTROL_CHECKS


def spec(label, **options):
    return dict(worker="feature", queue="features", args={"label": label}, **options)


def verify_attempts(job, attempts, numbers):
    """Check every handler invocation (a snooze deliberately repeats a number)."""
    require_equal("handler attempt numbers", [a["context"]["attempt"] for a in attempts], numbers)
    require_equal("idempotent applications", [a["applied"] for a in attempts],
                  [True] + [False] * (len(numbers) - 1))
    for row in attempts:
        context = row["context"]
        require_equal("stable job ID", (row["job_id"], context["id"]), (job["id"], job["id"]))
        require_equal("stable effect key", context["effect_key"], job["effect_key"])
        require_equal("unchanged args", context["args"], job["args"])
        require_equal("handler not run before due time",
                      row["recorded_at_ms"] >= context["scheduled_at_ms"], True)


def verify_events(batches, expected):
    """Correlate public read_events output with durable job IDs and transitions.

    expected maps job UUIDs to ordered (attempt number, settlement) pairs.
    Attempt IDs (not attempt numbers) distinguish snoozed invocations.
    """
    require_equal("event stream present", bool(batches), True)
    require_equal("no dropped events", all(b["dropped"] == 0 for b in batches), True)
    require_equal("event stream closed after join", batches[-1]["closed"], True)
    events = [event for batch in batches for event in batch["events"]]
    require_equal("event records present", bool(events), True)
    require_equal("runner lifecycle", (events[0]["event"], events[-1]["event"]),
                  ("runner_started", "runner_stopped"))
    require_equal("event envelope version", {e["version"] for e in events}, {1})
    require_equal("one runner identity", len({e["runner_id"] for e in events}), 1)
    require_equal("no unexpected failure events",
                  [e for e in events if e["event"] in
                   {"lease_lost", "ack_stale", "ack_uncertain", "storage_failure"}], [])
    per_job = {}
    for event in events:
        if event["event"] in ("attempt_started", "settlement_committed"):
            per_job.setdefault(event["attempt"]["job_id"], []).append(event)
    require_equal("event job IDs", set(per_job), set(expected))
    seen_ids = set()
    for job_id, transitions in expected.items():
        observed = per_job[job_id]
        require_equal("event count per job", len(observed), 2 * len(transitions))
        for index, (number, state) in enumerate(transitions):
            start, finish = observed[2 * index:2 * index + 2]
            require_equal("attempt event order", (start["event"], finish["event"]),
                          ("attempt_started", "settlement_committed"))
            require_equal("matching event identity", finish["attempt"], start["attempt"])
            identity = start["attempt"]
            require_equal("event attempt number", identity["attempt_number"], number)
            require_equal("new attempt ID", bool(identity["attempt_id"]) and
                          identity["attempt_id"] not in seen_ids, True)
            seen_ids.add(identity["attempt_id"])
            require_equal("event settlement", finish["settlement"], state)
            for name, value in (("queue wait", identity["queue_wait_ms"]),
                                ("handler duration", finish["handler_duration_ms"])):
                require_equal(f"nonnegative event {name}", isinstance(value, int) and value >= 0, True)
    return events


class FeatureGate:
    def __init__(self, gate):
        self.gate = gate
        self.binary = gate.feature_binary
        self.directory = gate.directory / "features"
        self.directory.mkdir()
        self.proof = gate.proof["features"] = {}
        self.expected = {}
        self.receipts = {}
        self.runners = []

    def passed(self, name, **evidence):
        self.proof[name] = dict(result="PASS", **evidence)
        print(f"feature {name} PASS", flush=True)

    def env(self, action, payload=None, markers=None):
        env = dict(self.gate.env, BIND_FEATURE_COMMAND=action,
                   BIND_FEATURE_SPEC=json.dumps(payload))
        if markers is not None:
            env["BIND_FEATURE_MARKERS"] = str(markers)
        return env

    def command(self, action, payload=None):
        result = subprocess.run([self.binary], env=self.env(action, payload), capture_output=True,
                                text=True, timeout=min(30, self.gate.remaining()))
        if result.returncode != 0:
            raise RuntimeError(f"feature {action} failed ({result.returncode}): "
                               f"{result.stdout}{result.stderr}")
        return json.loads(result.stdout)

    def sql(self, query):
        return json.loads(self.gate.sql("-c", query, timeout=min(20, self.gate.remaining())))

    def jobs(self, label):
        # All labels are fixture-owned constants; quote them as SQL literals.
        literal = "'" + label.replace("'", "''") + "'"
        return self.sql(f"""
            SELECT coalesce(jsonb_agg(mesh_jobs.job_json(j) ORDER BY scheduled_at_ms, id), '[]')
            FROM mesh_jobs.jobs j WHERE namespace = '{NAMESPACE}' AND args->>'label' = {literal}
        """)

    def job(self, label):
        rows = self.jobs(label)
        if len(rows) > 1:
            raise RuntimeError(f"unexpected duplicate job: {label}: {rows}")
        return rows[0] if rows else None

    def attempts(self, job_id):
        # IDs come from PostgreSQL, not arbitrary job arguments.
        job_id = str(UUID(job_id))
        return self.sql(f"""
            SELECT coalesce(jsonb_agg(to_jsonb(a) ORDER BY seq), '[]')
            FROM bind_features.attempts a WHERE job_id = '{job_id}'::uuid
        """)

    def wait(self, label, predicate, timeout=20, processes=()):
        deadline = time.monotonic() + min(timeout, self.gate.remaining())
        while time.monotonic() < deadline:
            for process in [*self.runners, *processes]:
                require_equal(f"live feature process {process.pid}", process.poll(), None)
            value = predicate()
            if value:
                return value
            time.sleep(0.05)
        raise TimeoutError(f"feature gate timed out waiting for {label}")

    def state(self, label, state, timeout=20):
        def ready():
            row = self.job(label)
            if row and row["state"] in ("discarded", "cancelled") and row["state"] != state:
                raise RuntimeError(f"{label} reached terminal failure: {row}")
            return row if row and row["state"] == state else None
        return self.wait(f"{label} {state}", ready, timeout=timeout)

    def process(self, name, action, payload):
        markers = self.directory / name
        markers.mkdir()
        with (markers / "stdout.log").open("w") as out, (markers / "stderr.log").open("w") as err:
            child = subprocess.Popen([self.binary], env=self.env(action, payload, markers),
                                     stdout=out, stderr=err, start_new_session=True)
        # The existing Soak cleanup terminates every still-live process on failure.
        self.gate.workers.append(child)
        return child, markers

    def runner(self, name, execution, queues, **options):
        config = dict(namespace=NAMESPACE, workers=[dict(worker="feature", version=1)],
                      execution=execution, queues=queues, lease_ms=30000, poll_ms=25,
                      recovery_interval_ms=250, cron_interval_ms=0, event_buffer=128)
        config.update(options)
        child, markers = self.process(name, "serve", config)
        self.runners.append(child)
        self.wait(f"{name} ready", lambda: self.status(markers))
        return child, markers

    @staticmethod
    def status(markers):
        path = markers / "status"
        return json.loads(path.read_text()) if path.exists() else None

    def stop(self, runner):
        process, markers = runner
        require_equal("runner still alive before stop", process.poll(), None)
        process.terminate()
        require_equal("runner graceful shutdown", process.wait(timeout=min(15, self.gate.remaining())), 0)
        self.runners.remove(process)
        joined = json.loads((markers / "stdout.log").read_text().splitlines()[-1])
        require_equal("joined runner stopped", joined["state"], "stopped")
        return [json.loads(line) for line in (markers / "events.jsonl").read_text().splitlines()]

    @staticmethod
    def attempt_children(process):
        children = []
        for row in run(["ps", "-axww", "-o", "pid=,ppid=,command="]).splitlines():
            fields = row.split(maxsplit=2)
            if len(fields) == 3 and int(fields[1]) == process.pid and "--mesh-internal-job-attempt-v1" in fields[2]:
                children.append(int(fields[0]))
        return children

    def expect(self, job, transitions):
        require_equal("job ID is new in expectation ledger", job["id"] in self.expected, False)
        require_equal("job completed", job["state"], "completed")
        self.expected[job["id"]] = transitions
        attempts = self.attempts(job["id"])
        verify_attempts(job, attempts, [n for n, _ in transitions])
        require_equal("final attempt number", job["attempt"], transitions[-1][0])
        return attempts

    def transaction_census(self):
        return self.sql("""
            SELECT jsonb_build_object(
                'jobs', (SELECT count(*) FROM mesh_jobs.jobs WHERE namespace = 'bind_features'),
                'receipts', (SELECT count(*) FROM mesh_jobs.receipts WHERE namespace = 'bind_features'),
                'business', (SELECT count(*) FROM bind_features.business),
                'attempts', (SELECT count(*) FROM bind_features.attempts))
        """)

    def transaction(self, action, label, expected_result):
        payload = spec(label, request_key=label)
        payload["queue"] = "wake"
        process, markers = self.process(label, action, payload)

        def staged():
            try:
                return json.loads((markers / "staged").read_text())
            except (FileNotFoundError, json.JSONDecodeError):
                return None

        receipt = self.wait(f"{label} staged", staged, processes=(process,))
        require_equal("enqueue_in inserted inside transaction", receipt["inserted"], True)
        require_equal("enqueue and app write invisible before commit", self.transaction_census(),
                      dict(jobs=0, receipts=0, business=0, attempts=0))
        (markers / "commit").touch()
        require_equal("producer exit", process.wait(timeout=min(15, self.gate.remaining())), 0)
        response = json.loads((markers / "stdout.log").read_text())
        require_equal("transaction response", response, receipt if expected_result else None)
        return receipt

    def rollback_and_wakeup(self):
        runner = self.runner("listen-trusted", "trusted_shared_process", {"wake": 1},
                             listen=True, poll_ms=60000)
        process, markers = runner

        def subscribed():
            status = self.status(markers)
            wake = status["wakeups"] if status else None
            return wake if wake and wake["subscribed"] and wake["subscription_scans"] > 0 else None

        baseline = self.wait("initial LISTEN subscription scan", subscribed)
        require_equal("no fallback at listener startup", baseline["fallback_scans"], 0)
        rolled_back = self.transaction("stage_rollback", "wake-rolled-back", False)
        # Allow the status observer and listener to process any erroneous hint.
        end = time.monotonic() + 1
        while True:
            self.gate.remaining()
            require_equal("rollback left no job, receipt, business write or attempt",
                          self.transaction_census(), dict(jobs=0, receipts=0, business=0, attempts=0))
            wake = self.status(markers)["wakeups"]
            require_equal("rollback sent no wake", wake["notification_scans"], baseline["notification_scans"])
            require_equal("no fallback poll during rollback", wake["fallback_scans"], 0)
            if time.monotonic() >= end:
                break
            time.sleep(0.05)
        self.passed("enqueue_in_rollback", staged_receipt=rolled_back, census=self.transaction_census(),
                    before=baseline, after=wake)

        commit_started = time.monotonic()
        committed = self.transaction("stage_commit", "wake-committed", True)
        executing = self.state("wake-committed", "executing")
        self.wait("committed handler running", lambda: self.attempts(executing["id"]))
        wake = self.wait("notification-triggered claim", lambda: (
            w if (w := self.status(markers)["wakeups"])["notification_scans"] >
            baseline["notification_scans"] else None))
        require_equal("wake without fallback polling", wake["fallback_scans"], 0)
        require_equal("no listener reconnect", wake["subscriptions"], baseline["subscriptions"])
        elapsed_ms = round((time.monotonic() - commit_started) * 1000)
        require_equal("wake faster than 60s fallback", elapsed_ms < 60000, True)
        require_equal("committed job identity", executing["id"], committed["id"])
        require_equal("commit persisted job, receipt and business write", self.transaction_census(),
                      dict(jobs=1, receipts=1, business=1, attempts=1))

        # The handler is parked after its durable write. In shared-process mode
        # there is no attempt child, and its stdout belongs to the runner.
        children = self.attempt_children(process)
        require_equal("trusted handler has no OS attempt child", children, [])
        (markers / "release").touch()
        job = self.state("wake-committed", "completed")
        require_equal("committed effect key", job["effect_key"], committed["effect_key"])
        self.receipts["wake-committed"] = committed
        attempts = self.expect(job, [(1, "completed")])
        batches = self.stop(runner)
        require_equal("trusted handler output in parent stdout",
                      "bind feature handler:wake-committed" in (markers / "stdout.log").read_text(), True)
        self.passed("listen_wakeup", baseline=baseline, after_commit=wake,
                    elapsed_ms=elapsed_ms, job=job)
        self.passed("trusted_shared_process", runner_pid=process.pid, attempt_children=children,
                    attempts=attempts)
        events = verify_events(batches, {job["id"]: self.expected[job["id"]]})
        self.proof["trusted_events"] = events

    def conflicts(self):
        unique = spec("unique", unique=dict(fields=["worker", "args"], keys=["group"], states="incomplete"))
        unique["args"]["group"] = "same"
        first = self.command("enqueue", unique)
        changed = dict(unique, args={"label": "unique-conflict", "group": "same"})
        conflict = self.command("enqueue", changed)
        require_equal("unique initial insert", (first["inserted"], first["conflict"]), (True, False))
        require_equal("unique conflict receipt", conflict, dict(first, inserted=False, conflict=True))
        require_equal("unique leaves original arguments unchanged", self.job("unique")["args"], unique["args"])
        require_equal("unique does not insert duplicate", self.job("unique-conflict"), None)

        request = spec("request", request_key="request-once")
        original = self.command("enqueue", request)
        require_equal("request initial insert", (original["inserted"], original["conflict"]), (True, False))
        replay = self.command("enqueue", request)
        require_equal("request replay receipt", replay, original)
        changed = dict(request, args={"label": "request-conflict"})
        rejected = subprocess.run([self.binary], env=self.env("enqueue", changed),
                                  capture_output=True, text=True, timeout=min(30, self.gate.remaining()))
        require_equal("changed request rejected by API", rejected.returncode, 1)
        error = rejected.stdout + rejected.stderr
        require_equal("specific request_key conflict",
                      "request_key already bound to a different spec" in error, True)
        require_equal("request leaves original args", self.job("request")["args"], request["args"])
        require_equal("request rejection creates no job", self.job("request-conflict"), None)
        self.receipts["request-once"] = original
        self.passed("unique_conflict", initial=first, duplicate=conflict)
        self.passed("request_key_conflict", initial=original, replay=replay, error=error.strip())
        return {"unique": first, "request": original}

    def delayed_outcome(self, label):
        retry = label == "retry"
        payload = spec(label, max_attempts=2 if retry else 1, backoff_base_ms=100, backoff_max_ms=100)
        if not retry:
            payload["metadata"] = {"snoozed": 0}
        receipt = self.command("enqueue", payload)
        intermediate = self.state(label, "retryable" if retry else "scheduled")
        require_equal("job ID survives requeue", intermediate["id"], receipt["id"])
        first = self.attempts(receipt["id"])
        verify_attempts(intermediate, first, [1])
        require_equal("requeue clears lease", intermediate["lease_expires_at_ms"], None)
        require_equal("delay has not elapsed at first invocation",
                      intermediate["scheduled_at_ms"] >= first[0]["recorded_at_ms"] + DELAY_MS, True)
        if retry:
            require_equal("retry consumes attempt", intermediate["attempt"], 1)
            require_equal("retry error history", intermediate["errors"], [
                dict(attempt=1, reason="bind explicit retry",
                     at_ms=intermediate["scheduled_at_ms"] - DELAY_MS)])
        else:
            require_equal("snooze refunds attempt", intermediate["attempt"], 0)
            require_equal("snooze increments metadata", intermediate["metadata"]["snoozed"], 1)
            require_equal("snooze no error history", intermediate["errors"], [])
        completed = self.state(label, "completed")
        require_equal("completed requeue ID and effect key",
                      (completed["id"], completed["effect_key"]), (receipt["id"], receipt["effect_key"]))
        transitions = [(1, "retryable"), (2, "completed")] if retry else [(1, "scheduled"), (1, "completed")]
        attempts = self.expect(completed, transitions)
        require_equal("second claim uses requeue due time", attempts[1]["context"]["scheduled_at_ms"],
                      intermediate["scheduled_at_ms"])
        require_equal("second claim not early", completed["attempted_at_ms"] >= intermediate["scheduled_at_ms"], True)
        require_equal("error history preserved", completed["errors"], intermediate["errors"])
        if not retry:
            require_equal("snooze flag in actual second invocation", attempts[1]["context"]["metadata"]["snoozed"], 1)
            require_equal("snooze budget unchanged", completed["max_attempts"], 1)
        self.passed("retry_after" if retry else "snooze", requeued=intermediate,
                    completed=completed, attempts=attempts)

    def cron_and_timeout(self, runner, queue_config):
        process, markers = runner
        receipt = self.command("enqueue", spec("long-timeout", timeout_ms=FEATURE_TIMEOUT_MS, max_attempts=1))
        executing = self.state("long-timeout", "executing")
        self.wait("long handler entered", lambda: self.attempts(receipt["id"]))
        require_equal("timeout_ms persisted", executing["timeout_ms"], FEATURE_TIMEOUT_MS)
        children = self.attempt_children(process)
        require_equal("fresh attempt runs in separate OS process", len(children), 1)

        # Use two consecutive UTC minute occurrences; cron runs concurrently with the
        # 70s handler. No direct writes to the scheduler cursor or due times.
        cron = dict(action="schedule", name="every-minute", expression="* * * * *",
                    timezone="Etc/UTC", job=spec("cron"))
        schedule = self.command("control", cron)
        require_equal("schedule registered", schedule["expression"], cron["expression"])
        require_equal("schedule timezone", schedule["timezone"], "Etc/UTC")
        listed = self.command("control", dict(action="list_schedules"))
        require_equal("schedule visible via control", listed[0]["id"], schedule["id"])
        occurrences = self.wait("two calendar cron occurrences",
                                lambda: rows if len(rows := self.jobs("cron")) >= 2 else None,
                                timeout=85)
        unscheduled = self.command("control", dict(action="unschedule", name=cron["name"]))
        require_equal("cron unscheduled", unscheduled["removed"], True)
        require_equal("schedule gone", self.command("control", dict(action="list_schedules")), [])

        def cron_completed():
            rows = self.jobs("cron")
            require_equal("exactly two cron occurrences", len(rows), 2)
            return rows if all(row["state"] == "completed" for row in rows) else None

        jobs = self.wait("cron handlers completed", cron_completed)
        require_equal("cron intervals", jobs[1]["scheduled_at_ms"] - jobs[0]["scheduled_at_ms"], 60000)
        require_equal("cron UTC minute alignment", [j["scheduled_at_ms"] % 60000 for j in jobs], [0, 0])
        require_equal("same two generated job IDs", [j["id"] for j in jobs], [j["id"] for j in occurrences])
        for job in jobs:
            self.expect(job, [(1, "completed")])
        self.passed("cron", schedule=schedule, occurrences=jobs, unscheduled=unscheduled)

        completed = self.state("long-timeout", "completed", timeout=90)
        attempts = self.expect(completed, [(1, "completed")])
        require_equal("long timeout job identity", completed["id"], receipt["id"])
        require_equal("long timeout effect key", completed["effect_key"], receipt["effect_key"])
        require_equal("completed timeout_ms", completed["timeout_ms"], FEATURE_TIMEOUT_MS)
        require_equal("long timeout job did not retry", completed["errors"], [])
        duration = completed["finished_at_ms"] - completed["attempted_at_ms"]
        require_equal("handler survives default 60s limit but not beyond configured ceiling",
                      60000 < duration < FEATURE_TIMEOUT_MS, True)
        require_equal("first cron handler ran while the long handler was executing",
                      jobs[0]["attempted_at_ms"] < completed["finished_at_ms"], True)
        self.passed("timeout_ms_150000", job=completed, elapsed_ms=duration, attempts=attempts)
        self.passed("fresh_process", runner_pid=process.pid, attempt_children=children,
                    durable_queue=queue_config)

    def fresh(self):
        receipts = self.conflicts()
        # A runner's local cap is not the durable queue's cap. Configure both
        # before starting the fresh-process lane so cron can run during the
        # long timeout witness.
        queue_config = self.command("control", dict(action="configure", queue="features", concurrency=2))
        require_equal("durable feature queue slots", queue_config,
                      dict(queue="features", concurrency=2, state="active", running=0))
        runner = self.runner("fresh", "fresh_process", {"features": 2}, cron_interval_ms=250)
        for label, receipt in receipts.items():
            job = self.state(label, "completed")
            require_equal("conflict retained original job identity", job["id"], receipt["id"])
            require_equal("conflict retained original effect key", job["effect_key"], receipt["effect_key"])
            self.expect(job, [(1, "completed")])
        self.delayed_outcome("retry")
        self.delayed_outcome("snooze")
        self.cron_and_timeout(runner, queue_config)
        batches = self.stop(runner)
        expected = {job: transitions for job, transitions in self.expected.items()
                    if job != self.receipts["wake-committed"]["id"]}
        events = verify_events(batches, expected)
        require_equal("cron maintenance event count",
                      sum(e["count"] for e in events if e["event"] == "maintenance" and e["operation"] == "cron"), 2)
        long_job_id = self.proof["timeout_ms_150000"]["job"]["id"]
        long_events = [e for e in events if e["event"] == "settlement_committed" and e["attempt"]["job_id"] == long_job_id]
        require_equal("event reports handler duration above default timeout",
                      60000 < long_events[0]["handler_duration_ms"] < FEATURE_TIMEOUT_MS, True)
        self.passed("read_events", fresh_events=events, trusted_events=self.proof.pop("trusted_events"))

    def verify(self):
        require_equal("all feature checks recorded", set(self.proof), ORIGINAL_CHECKS)
        require_equal("all feature assertions passed",
                      {name for name, check in self.proof.items() if check["result"] == "PASS"},
                      ORIGINAL_CHECKS)
        result = json.loads(self.gate.sql("-f", HERE / "feature_verify.sql",
                                          timeout=min(20, self.gate.remaining())))
        self.proof["verify"] = result
        # Eight jobs (two calendar occurrences), ten invocations (retry and snooze).
        expected = dict(jobs=8, counters=8, increments=8, effects=8, attempts=10,
                        incomplete=0, leases=0, counter_violations=0, effect_violations=0,
                        receipts=self.receipts, business=["wake-committed"], schedules=0)
        require_equal("feature expectation ledger", len(self.expected), 8)
        require_equal("feature final census", result, expected)

    def control_stats(self, counts, oldest=None):
        before = self.sql("SELECT mesh_jobs.now_ms()")
        stats = self.command("control", dict(action="queue_stats", queue="controls"))
        after = self.sql("SELECT mesh_jobs.now_ms()")
        require_equal("queue state counts", stats["counts"], counts)
        require_equal("oldest due job timestamp", stats["oldest_due_ms"], oldest)
        age = stats["oldest_due_age_ms"]
        if oldest is None:
            require_equal("no oldest age when no job is due", age, None)
        else:
            require_equal("oldest due age bounded by database clock",
                          type(age) is int and 0 <= before - oldest <= age <= after - oldest, True)
        return stats

    def control_queue(self, action, state):
        command = dict(action=action, queue="controls")
        if action == "configure":
            command["concurrency"] = 1
        result = self.command("control", command)
        require_equal("durable queue control result", result,
                      dict(queue="controls", concurrency=1, state=state, running=0))
        inspected = self.command("control", dict(action="inspect_queue", queue="controls"))
        # The claim may commit between resume and this independent read.
        # Only a paused queue (or the initial configure) must still have no running jobs.
        require_equal("independent queue inspection",
                      {key: value for key, value in inspected.items() if key != "running"},
                      dict(queue="controls", concurrency=1, state=state, namespace_paused=False))
        require_equal("valid running count at inspection",
                      inspected["running"] in ((0, 1) if action == "resume" else (0,)), True)
        return inspected

    def control_enqueue(self, label):
        payload = dict(spec(label, max_attempts=1, request_key=label), queue="controls")
        receipt = self.command("enqueue", payload)
        require_equal("queue control enqueue", (receipt["inserted"], receipt["conflict"], receipt["state"]),
                      (True, False, "available"))
        return payload, receipt

    def control_census(self):
        return self.sql("""
            SELECT jsonb_build_object(
                'states', (SELECT jsonb_object_agg(state, n) FROM
                    (SELECT state, count(*) n FROM mesh_jobs.jobs
                     WHERE namespace = 'bind_features' AND queue = 'controls' GROUP BY state) s),
                'counters', (SELECT jsonb_object_agg(c.job_id, c.value) FROM bind_features.counters c
                    JOIN mesh_jobs.jobs j ON j.id = c.job_id WHERE j.namespace = 'bind_features' AND j.queue = 'controls'),
                'effects', (SELECT jsonb_object_agg(e.effect_key, e.job_id) FROM bind_features.effects e
                    JOIN mesh_jobs.jobs j ON j.id = e.job_id WHERE j.namespace = 'bind_features' AND j.queue = 'controls'),
                'attempts', (SELECT count(*) FROM bind_features.attempts),
                'leases', (SELECT count(*) FROM mesh_jobs.jobs WHERE namespace = 'bind_features'
                    AND (lease_token IS NOT NULL OR lease_expires_at_ms IS NOT NULL)),
                'jobs_total', (SELECT count(*) FROM mesh_jobs.jobs WHERE namespace = 'bind_features'),
                'counters_total', (SELECT count(*) FROM bind_features.counters),
                'increments_total', (SELECT sum(value) FROM bind_features.counters),
                'effects_total', (SELECT count(*) FROM bind_features.effects),
                'receipts', (SELECT jsonb_object_agg(request_key, receipt)
                    FROM mesh_jobs.receipts WHERE namespace = 'bind_features')
            )
        """)

    def controls(self):
        self.control_queue("configure", "active")
        paused = self.control_queue("pause", "paused")
        pause_spec, pause_receipt = self.control_enqueue("admin-pause")
        pause_job = self.job("admin-pause")
        # Enqueue distinct due times using ordinary enqueue, not a modified job clock.
        self.wait("database clock advances past first due time",
                  lambda: self.sql("SELECT mesh_jobs.now_ms()") > pause_job["scheduled_at_ms"])
        cancel_spec, cancel_receipt = self.control_enqueue("admin-cancel")
        cancel_job = self.job("admin-cancel")
        require_equal("first due job is older", pause_job["scheduled_at_ms"] < cancel_job["scheduled_at_ms"], True)
        for job, receipt in ((pause_job, pause_receipt), (cancel_job, cancel_receipt)):
            require_equal("queued job identity", (job["id"], job["effect_key"]),
                          (receipt["id"], receipt["effect_key"]))
            require_equal("due job initially untouched", (job["state"], job["attempt"]), ("available", 0))
        initial = self.control_stats(dict(available=2), pause_job["scheduled_at_ms"])
        runner = self.runner("controls", "fresh_process", {"controls": 1}, listen=True, poll_ms=100)
        process, markers = runner
        scans = self.status(markers)["wakeups"]["fallback_scans"]

        def paused_poll():
            status = self.status(markers)
            require_equal("runner remains live while queue is paused", status["state"], "running")
            require_equal("no claims while paused", status["claimed"], 0)
            require_equal("paused jobs remain untouched",
                          (self.job("admin-pause"), self.job("admin-cancel")), (pause_job, cancel_job))
            require_equal("no handler invocation while paused",
                          (self.attempts(pause_job["id"]), self.attempts(cancel_job["id"])), ([], []))
            return status if status["wakeups"]["fallback_scans"] >= scans + 3 else None

        observation = self.wait("three real polling scans while paused", paused_poll)
        aged = self.control_stats(dict(available=2), pause_job["scheduled_at_ms"])
        require_equal("due age increases while paused", aged["oldest_due_age_ms"] > initial["oldest_due_age_ms"], True)

        cancelled = self.command("control", dict(action="cancel", id=cancel_receipt["id"]))
        require_equal("cancelled control receipt is durable job", cancelled, self.state("admin-cancel", "cancelled"))
        require_equal("cancel keeps queued job identity and never starts it",
                      (cancelled["id"], cancelled["effect_key"], cancelled["attempt"], cancelled["attempted_at_ms"],
                       cancelled["lease_expires_at_ms"], cancelled["errors"]),
                      (cancel_job["id"], cancel_job["effect_key"], 0, None, None, []))
        require_equal("cancellation is terminal", cancelled["finished_at_ms"] >= cancel_job["scheduled_at_ms"], True)
        after_cancel = self.control_stats(dict(available=1, cancelled=1), pause_job["scheduled_at_ms"])
        resumed = self.control_queue("resume", "active")
        completed = self.state("admin-pause", "completed")
        require_equal("resume keeps job identity and effect key", (completed["id"], completed["effect_key"]),
                      (pause_receipt["id"], pause_receipt["effect_key"]))
        pause_attempts = self.expect(completed, [(1, "completed")])
        require_equal("resumed job succeeds without errors", completed["errors"], [])

        retry_spec, retry_receipt = self.control_enqueue("admin-retry")
        failed = self.state("admin-retry", "discarded")
        require_equal("explicit failure exhausts initial attempt", (failed["id"], failed["effect_key"],
                      failed["attempt"], failed["max_attempts"], failed["lease_expires_at_ms"]),
                      (retry_receipt["id"], retry_receipt["effect_key"], 1, 1, None))
        require_equal("durable explicit failure history", failed["errors"],
                      [dict(attempt=1, reason="bind admin retry fixture", at_ms=failed["finished_at_ms"])])
        failed_attempts = self.attempts(failed["id"])
        require_equal("first run failed before applying its effect", len(failed_attempts), 1)
        first = failed_attempts[0]
        require_equal("first run invocation identity",
                      (first["job_id"], first["context"]["id"], first["context"]["effect_key"],
                       first["context"]["attempt"], first["context"]["args"], first["applied"]),
                      (failed["id"], failed["id"], failed["effect_key"], 1, failed["args"], False))
        require_equal("failed handler ran after due time",
                      failed["scheduled_at_ms"] <= first["recorded_at_ms"] <= failed["finished_at_ms"], True)
        failures = self.control_stats(dict(completed=1, cancelled=1, discarded=1))

        self.control_queue("pause", "paused")
        requeued = self.command("control", dict(action="retry", id=failed["id"]))
        require_equal("administrative retry durably requeues same job", requeued, self.job("admin-retry"))
        require_equal("new run and effect key with refreshed attempt budget",
                      (requeued["id"], requeued["run"], requeued["effect_key"], requeued["state"],
                       requeued["attempt"], requeued["max_attempts"], requeued["attempted_at_ms"],
                       requeued["finished_at_ms"], requeued["errors"], requeued["args"]),
                      (failed["id"], failed["run"] + 1, failed["id"] + "/" + str(failed["run"] + 1),
                       "available", 0, 1, None, None, failed["errors"], failed["args"]))
        require_equal("retry has not yet invoked the handler", self.attempts(failed["id"]), failed_attempts)
        after_retry = self.control_stats(dict(completed=1, cancelled=1, available=1), requeued["scheduled_at_ms"])
        self.control_queue("resume", "active")
        retried = self.state("admin-retry", "completed")
        require_equal("retried run completes with its new identity",
                      (retried["id"], retried["run"], retried["effect_key"], retried["attempt"], retried["errors"]),
                      (requeued["id"], requeued["run"], requeued["effect_key"], 1, failed["errors"]))
        attempts = self.attempts(retried["id"])
        require_equal("exactly one new invocation", len(attempts), 2)
        require_equal("failed invocation remains unchanged", attempts[:1], failed_attempts)
        verify_attempts(retried, attempts[1:], [1])
        require_equal("cancelled job never ran after resume", self.job("admin-cancel"), cancelled)
        require_equal("cancelled job has no handler invocation", self.attempts(cancelled["id"]), [])
        final_stats = self.control_stats(dict(completed=2, cancelled=1))

        batches = self.stop(runner)
        events = verify_events(batches, {completed["id"]: [(1, "completed")],
                                        retried["id"]: [(1, "discarded"), (1, "completed")]})
        for payload, receipt in ((pause_spec, pause_receipt), (cancel_spec, cancel_receipt), (retry_spec, retry_receipt)):
            require_equal("request replay preserves initial enqueue receipt", self.command("enqueue", payload), receipt)
            self.receipts[payload["request_key"]] = receipt
        census = self.control_census()
        require_equal("original census plus exact administrative witnesses", census,
                      dict(states=dict(completed=2, cancelled=1),
                           counters={completed["id"]: 1, retried["id"]: 1},
                           effects={completed["effect_key"]: completed["id"], retried["effect_key"]: retried["id"]},
                           jobs_total=11, counters_total=10, increments_total=10, effects_total=10,
                           attempts=13, leases=0, receipts=self.receipts))
        self.passed("queue_pause_resume", paused=paused, observation=observation, resumed=resumed,
                    job=completed, attempts=pause_attempts)
        self.passed("queue_stats", initial=initial, aged=aged, after_cancel=after_cancel,
                    failed=failures, after_retry=after_retry, final=final_stats)
        self.passed("admin_retry", failed=failed, requeued=requeued, completed=retried, attempts=attempts)
        self.passed("admin_cancel", queued=cancel_job, cancelled=cancelled, attempts=[])
        self.proof["control_verify"] = dict(census=census, events=events, runner_pid=process.pid)

    def execute(self):
        self.command("migrate")
        self.gate.sql("-f", HERE / "feature_schema.sql")
        self.rollback_and_wakeup()
        self.fresh()
        self.verify()
        self.controls()
        require_equal("all original and control feature verdicts passed",
                      {name for name, check in self.proof.items() if check.get("result") == "PASS"},
                      REQUIRED_CHECKS)
