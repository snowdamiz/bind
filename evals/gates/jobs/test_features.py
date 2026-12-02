"""Focused verifier tests; these do not execute the Mesh or PostgreSQL gate."""
from copy import deepcopy
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from features import verify_attempts, verify_events
import run as gate_runner


class AttemptAssertions(unittest.TestCase):
    def setUp(self):
        self.job = {"id": "job", "effect_key": "job/1", "args": {"label": "snooze"}}
        self.attempts = [
            dict(job_id="job", applied=True, recorded_at_ms=200,
                 context=dict(self.job, attempt=1, scheduled_at_ms=100)),
            dict(job_id="job", applied=False, recorded_at_ms=4300,
                 context=dict(self.job, attempt=1, scheduled_at_ms=4200)),
        ]

    def test_snooze_reuses_attempt_number_not_side_effect(self):
        verify_attempts(self.job, self.attempts, [1, 1])

    def test_replayed_effect_fails(self):
        self.attempts[1]["applied"] = True
        with self.assertRaisesRegex(RuntimeError, "idempotent applications"):
            verify_attempts(self.job, self.attempts, [1, 1])

    def test_early_retry_fails(self):
        self.attempts[1]["recorded_at_ms"] = 4199
        with self.assertRaisesRegex(RuntimeError, "not run before due time"):
            verify_attempts(self.job, self.attempts, [1, 1])

    def test_changed_effect_key_fails(self):
        self.attempts[1]["context"]["effect_key"] = "job/2"
        with self.assertRaisesRegex(RuntimeError, "stable effect key"):
            verify_attempts(self.job, self.attempts, [1, 1])

    def test_missing_invocation_fails(self):
        with self.assertRaisesRegex(RuntimeError, "attempt numbers"):
            verify_attempts(self.job, self.attempts[:1], [1, 1])


class EventAssertions(unittest.TestCase):
    def setUp(self):
        def event(name, **fields):
            return dict(event=name, runner_id=1, version=1, **fields)

        self.expected = {"snoozed": [(1, "scheduled"), (1, "completed")]}
        self.events = [event("runner_started")]
        for attempt_id, settlement in (("one", "scheduled"), ("two", "completed")):
            identity = dict(job_id="snoozed", attempt_id=attempt_id, attempt_number=1, queue_wait_ms=5)
            self.events.extend([
                event("attempt_started", attempt=identity),
                event("settlement_committed", attempt=deepcopy(identity), settlement=settlement,
                      handler_duration_ms=10),
            ])
        self.events.append(event("runner_stopped"))
        self.batches = [dict(events=self.events[:3], closed=False, dropped=0),
                        dict(events=self.events[3:], closed=True, dropped=0)]

    def test_matches_snoozed_attempts_by_unique_invocation_id(self):
        self.assertEqual(verify_events(self.batches, self.expected), self.events)

    def test_missing_settlement_fails(self):
        self.batches[-1]["events"].pop(1)
        with self.assertRaisesRegex(RuntimeError, "event count"):
            verify_events(self.batches, self.expected)

    def test_wrong_settlement_fails(self):
        self.events[2]["settlement"] = "retryable"
        with self.assertRaisesRegex(RuntimeError, "event settlement"):
            verify_events(self.batches, self.expected)

    def test_reused_attempt_identity_fails(self):
        self.events[3]["attempt"]["attempt_id"] = "one"
        self.events[4]["attempt"]["attempt_id"] = "one"
        with self.assertRaisesRegex(RuntimeError, "new attempt ID"):
            verify_events(self.batches, self.expected)

    def test_dropped_events_fail(self):
        self.batches[-1]["dropped"] = 1
        with self.assertRaisesRegex(RuntimeError, "no dropped"):
            verify_events(self.batches, self.expected)

    def test_unclosed_reader_fails(self):
        self.batches[-1]["closed"] = False
        with self.assertRaisesRegex(RuntimeError, "closed after join"):
            verify_events(self.batches, self.expected)

    def test_missing_duration_fails(self):
        self.events[2]["handler_duration_ms"] = None
        with self.assertRaisesRegex(RuntimeError, "handler duration"):
            verify_events(self.batches, self.expected)


class LaneAssertions(unittest.TestCase):
    def run_lane(self, lane, jobs=100000, feature_error=None):
        calls = []
        with tempfile.TemporaryDirectory() as directory:
            args = SimpleNamespace(mesh_revision=gate_runner.MESH_REVISION, profile="debug",
                                   lane=lane, jobs=jobs, timeout=2400, concurrency=8, pg_bin=Path("/unused"))
            soak = gate_runner.Soak(args, Path(directory))
            for name in ("build", "start_postgres", "seed", "inject_kills", "drain", "verify", "cleanup"):
                setattr(soak, name, lambda *args, name=name: calls.append(name))

            def features():
                calls.append("features")
                if feature_error:
                    raise RuntimeError(feature_error)

            with patch.object(gate_runner, "FeatureGate") as gate, redirect_stdout(io.StringIO()):
                gate.return_value.execute.side_effect = features
                code = soak.execute()
            proof = json.loads((Path(directory) / "result.json").read_text())
        return code, proof, calls

    def test_complete_gate_requires_soak_and_features_in_order(self):
        code, proof, calls = self.run_lane("all")
        self.assertEqual(code, 0)
        self.assertEqual(proof["result"], "PASS")
        self.assertEqual(calls, ["build", "start_postgres", "seed", "inject_kills",
                                 "drain", "verify", "features", "cleanup"])

    def test_feature_failure_invalidates_soak_pass(self):
        code, proof, calls = self.run_lane("all", feature_error="bad feature")
        self.assertEqual(code, 1)
        self.assertEqual(proof["result"], "FAIL")
        self.assertEqual(proof["error"], "bad feature")
        self.assertEqual(calls[-1], "cleanup")

    def test_feature_only_is_not_full_gate(self):
        code, proof, calls = self.run_lane("features")
        self.assertEqual((code, proof["result"]), (0, "PASS (features only)"))
        self.assertEqual(calls, ["build", "start_postgres", "features", "cleanup"])

    def test_soak_only_is_not_full_gate(self):
        code, proof, calls = self.run_lane("soak")
        self.assertEqual((code, proof["result"]), (0, "PASS (soak only)"))
        self.assertNotIn("features", calls)

    def test_partial_combined_smoke_is_not_full_gate(self):
        code, proof, _ = self.run_lane("all", jobs=200)
        self.assertEqual((code, proof["result"]), (0, "PASS (partial workload)"))


if __name__ == "__main__":
    unittest.main()
