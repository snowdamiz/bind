"""Offline focused tests; never launch psql, PostgreSQL, or Mesh."""
import itertools
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import run


COMPLETE = "200|200|200|200|0"
EARLY = "200|65|200|66|0"  # Retained hosted census.


class Clock:
    def __init__(self):
        self.now = 0.0

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        assert seconds > 0
        self.now += seconds


def parsed(raw):
    return dict(zip(run.OPEN_FIELDS, map(int, raw.split("|"))))


class ObservationTests(unittest.TestCase):
    def setUp(self):
        self.clock = Clock()
        self.child = Mock(returncode=None)
        self.child.poll.return_value = None
        self.receipt = {}
        self.deadline = self.clock.now + run.OPEN_OBSERVATION_TIMEOUT_S
        self.pg_bin = Path("/unused/pg")
        self.work = Path("/unused/work")
        clock_patch = patch.object(run, "time", self.clock)
        clock_patch.start()
        self.addCleanup(clock_patch.stop)
        psql_patch = patch.object(run, "psql")
        self.psql = psql_patch.start()
        self.addCleanup(psql_patch.stop)

    def await_open(self):
        return run.await_open(self.child, self.pg_bin, self.work, 1,
                              self.receipt, self.deadline)

    def evidence(self):
        return self.receipt["before_commit_observation"]

    def assert_census(self, first, last, attempts):
        self.assertEqual(self.evidence(), dict(
            attempts=attempts, first=parsed(first), last=parsed(last),
            timeout_s=run.OPEN_OBSERVATION_TIMEOUT_S,
        ))
        self.assertEqual(self.receipt["before_commit"], parsed(last))

    def test_complete_first_observation(self):
        self.psql.return_value = COMPLETE
        self.assertEqual(self.await_open(), parsed(COMPLETE))
        self.assert_census(COMPLETE, COMPLETE, 1)
        self.psql.assert_called_once_with(
            self.pg_bin, self.work, 1, "bind_gate", run.OBSERVATION_SQL,
            timeout=run.OPEN_OBSERVATION_TIMEOUT_S,
        )

    def test_hosted_undercount_then_one_complete_observation(self):
        self.psql.side_effect = [EARLY, COMPLETE]
        self.assertEqual(self.await_open(), parsed(COMPLETE))
        self.assert_census(EARLY, COMPLETE, 2)
        first, second = self.psql.call_args_list
        self.assertEqual(first.args, second.args)
        self.assertEqual(first.args[-1], run.OBSERVATION_SQL)
        self.assertGreater(first.kwargs["timeout"], second.kwargs["timeout"])
        self.assertGreater(second.kwargs["timeout"], 0)

    def test_never_combines_partial_observations(self):
        self.psql.side_effect = itertools.cycle(
            ["200|200|200|66|0", "200|65|200|200|0"])
        with self.assertRaisesRegex(RuntimeError, "timed out"):
            self.await_open()
        self.assertEqual(self.evidence()["first"], parsed("200|200|200|66|0"))
        self.assertNotEqual(self.evidence()["last"], parsed(COMPLETE))
        self.assertEqual(self.evidence()["attempts"], self.psql.call_count)
        self.assertEqual(self.clock.now, self.deadline)
        for call in self.psql.call_args_list:
            self.assertGreater(call.kwargs["timeout"], 0)
            self.assertLessEqual(call.kwargs["timeout"], run.OPEN_OBSERVATION_TIMEOUT_S)

    def test_census_contradictions_fail_immediately(self):
        for raw in ("200|200|200|200|1", "199|199|199|199|0",
                    "201|200|200|200|0", "200|200|199|200|0",
                    "200|200|201|200|0", "200|201|200|200|0",
                    "200|200|200|201|0"):
            with self.subTest(raw=raw):
                self.psql.reset_mock()
                self.psql.side_effect = [raw, COMPLETE]
                with self.assertRaisesRegex(RuntimeError, "expected PostgreSQL observation"):
                    self.await_open()
                self.psql.assert_called_once()
                self.assert_census(raw, raw, 1)

    def test_visible_rows_after_partial_are_fatal(self):
        visible = "200|200|200|200|1"
        self.psql.side_effect = [EARLY, visible, COMPLETE]
        with self.assertRaisesRegex(RuntimeError, "expected PostgreSQL observation"):
            self.await_open()
        self.assert_census(EARLY, visible, 2)

    def test_child_must_be_alive_before_and_after_observation(self):
        for code in (0, 1):
            with self.subTest(code=code):
                self.child.returncode = code
                self.child.poll.return_value = code
                with self.assertRaisesRegex(RuntimeError, "Mesh exited"):
                    self.await_open()
                self.psql.assert_not_called()
                self.assertEqual(self.evidence()["attempts"], 0)
                self.assertIsNone(self.evidence()["first"])

                self.child.poll.side_effect = [None, code]
                self.psql.return_value = COMPLETE
                with self.assertRaisesRegex(RuntimeError, "Mesh exited"):
                    self.await_open()
                self.assert_census(COMPLETE, COMPLETE, 1)
                self.child.poll.side_effect = None
                self.psql.reset_mock()

    def test_late_complete_snapshot_is_rejected(self):
        def late(*_args, timeout):
            self.clock.sleep(timeout)
            return COMPLETE

        self.psql.side_effect = late
        with self.assertRaisesRegex(RuntimeError, "timed out"):
            self.await_open()
        self.assert_census(COMPLETE, COMPLETE, 1)

    def test_query_timeout_fails_closed_and_retains_prior_sample(self):
        self.psql.side_effect = [EARLY, subprocess.TimeoutExpired("mock-psql", 1), COMPLETE]
        with self.assertRaises(subprocess.TimeoutExpired):
            self.await_open()
        self.assert_census(EARLY, EARLY, 2)

    def test_malformed_sample_fails_closed(self):
        self.psql.side_effect = ["200|200|200|200", COMPLETE]
        with self.assertRaisesRegex(RuntimeError, "unexpected PostgreSQL observation"):
            self.await_open()
        self.assertEqual(self.evidence()["attempts"], 1)
        self.assertIsNone(self.evidence()["last"])

    def test_psql_preserves_existing_invocation_and_forwards_time_budget(self):
        # psql was patched for all other tests; call original via a separately
        # saved reference, with the process-launching wrapper also mocked.
        with patch.object(run, "pg", return_value=COMPLETE) as pg:
            original_psql(self.pg_bin, self.work, 1, "bind_gate",
                          run.OBSERVATION_SQL, timeout=0.25)
        self.assertEqual(pg.call_args.args, (
            self.pg_bin, "psql", "-XAtw", "--set", "ON_ERROR_STOP=1",
            "--host", self.work / "socket", "--port", "1",
            "--username", "bind_gate_admin", "--dbname", "bind_gate",
        ))
        self.assertEqual(pg.call_args.kwargs, dict(
            input_text=run.OBSERVATION_SQL, timeout=0.25))


original_psql = run.psql


class ReleaseTests(unittest.TestCase):
    def exercise(self, snapshots, *, error=None, expire_at_release=False,
                 child_exits=False, delayed_detection=False, exit_at_release=False,
                 completion=str(run.TRANSACTIONS)):
        # All effects are fake except temporary local marker and log files.
        # The fake child confirms the release marker exists before returning
        # exact synthetic commit receipts.
        clock = Clock()
        receipt = {}
        with tempfile.TemporaryDirectory(prefix="gate-observation-test-") as folder:
            work = Path(folder)
            markers = work / "markers"
            release = markers / "release"
            child = Mock(returncode=None)
            child.poll.side_effect = lambda: child.returncode

            def start(*_args, **_kwargs):
                (markers / "ready").write_text(str(run.TRANSACTIONS))
                if delayed_detection:
                    clock.sleep(run.OPEN_OBSERVATION_TIMEOUT_S)
                if child_exits:
                    child.returncode = 0
                return child

            def sample(*_args, **_kwargs):
                self.assertFalse(release.exists())
                return next(snapshots)

            def finish(*_args, **_kwargs):
                if release.exists():
                    (work / "mesh.stdout").write_text("".join(
                        f"COMMIT {i} 2 1\n" for i in range(1, run.TRANSACTIONS + 1)))
                    if completion is not None:
                        (markers / "finished").write_text(completion)
                else:
                    self.assertTrue(child.kill.called)
                child.returncode = 0 if release.exists() else -9

            def print_output(*args, **_kwargs):
                if args[0].startswith("OPEN "):
                    if expire_at_release:
                        clock.sleep(run.OPEN_OBSERVATION_TIMEOUT_S)
                    if exit_at_release:
                        child.returncode = 0

            child.wait.side_effect = finish
            with (patch.object(run, "time", clock),
                  patch.object(run.subprocess, "Popen", side_effect=start),
                  patch.object(run, "psql", side_effect=sample),
                  patch.object(run, "observe_persisted", return_value=dict(
                      count=run.TRANSACTIONS, exact_ids=True)) as persisted,
                  patch.object(run, "print", side_effect=print_output, create=True)):
                if error:
                    with self.assertRaisesRegex(RuntimeError, error):
                        run.run_transactions("fake-mesh", Path("/unused"), work, 1,
                                             "unused", receipt)
                    persisted.assert_not_called()
                    if completion != str(run.TRANSACTIONS):
                        self.assertTrue(release.exists())
                        self.assertNotIn("coordinator_completed", receipt)
                        child.kill.assert_not_called()
                    elif child_exits or exit_at_release:
                        self.assertFalse(release.exists())
                        child.kill.assert_not_called()
                    else:
                        self.assertFalse(release.exists())
                        child.kill.assert_called_once()
                else:
                    run.run_transactions("fake-mesh", Path("/unused"), work, 1,
                                         "unused", receipt)
                    self.assertTrue(release.exists())
                    persisted.assert_called_once()
                    child.kill.assert_not_called()
                    self.assertTrue(receipt["coordinator_completed"])
                    self.assertEqual(receipt["before_commit"], parsed(COMPLETE))
                    self.assertEqual(len(receipt["commit_receipts"]), run.TRANSACTIONS)

    def test_release_only_after_exact_observation(self):
        self.exercise(iter([EARLY, COMPLETE]))

    def test_timeout_does_not_release(self):
        self.exercise(itertools.repeat(EARLY), error="timed out")

    def test_visible_writes_do_not_release(self):
        self.exercise(iter([EARLY, "200|200|200|200|1", COMPLETE]),
                      error="expected PostgreSQL observation")

    def test_no_release_if_deadline_passes_after_exact_census(self):
        self.exercise(iter([COMPLETE]), error="timed out", expire_at_release=True)

    def test_no_release_if_child_has_already_exited(self):
        self.exercise(iter([COMPLETE]), error="Mesh exited", child_exits=True)

    def test_no_release_if_child_exits_after_exact_census(self):
        self.exercise(iter([COMPLETE]), error="Mesh exited", exit_at_release=True)

    def test_delayed_ready_detection_does_not_extend_deadline(self):
        self.exercise(iter([]), error="timed out", delayed_detection=True)

    def test_child_success_without_coordinator_completion_is_rejected(self):
        for completion in (None, "199"):
            with self.subTest(completion=completion):
                self.exercise(iter([COMPLETE]), error="missing or invalid Mesh completion marker",
                              completion=completion)


if __name__ == "__main__":
    unittest.main()
