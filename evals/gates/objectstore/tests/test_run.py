"""Offline harness checks. No Docker, HTTP server, cloud or compiler is run."""

from contextlib import nullcontext, redirect_stdout
import errno
import hashlib
import hmac
import io
from pathlib import Path
import subprocess
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import call, patch
import urllib.error
from urllib.parse import quote

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import run as gate


class ExerciseTest(unittest.TestCase):
    def exercise(self, failures=()):
        events = []
        pending = {}
        failures = dict(failures)

        def dispatch(worker, operation, index):
            self.assertNotIn(worker, pending)
            pending[worker] = (operation, index)
            events.append(("dispatch", worker, operation, index))

        def receive(worker):
            operation, index = pending.pop(worker)
            events.append(("receive", worker, operation, index))
            return failures.get((operation, index), "OK 1000000")

        samples = {operation: [] for operation in gate.OPERATIONS}
        errors = []
        with patch.object(gate, "dispatch", dispatch), patch.object(gate, "receive", receive):
            gate.exercise("writer", "observer", 3, samples, errors)
        self.assertFalse(pending)
        return events, samples, errors

    def test_list_after_put_ack_uses_separate_worker_and_overlaps_next_write(self):
        events, samples, errors = self.exercise()
        self.assertEqual(events, [
            ("dispatch", "writer", "PUT", 1),
            ("receive", "writer", "PUT", 1),
            ("dispatch", "observer", "LIST", 1),
            ("dispatch", "writer", "PUT", 2),
            ("receive", "observer", "LIST", 1),
            ("receive", "writer", "PUT", 2),
            ("dispatch", "observer", "LIST", 2),
            ("dispatch", "writer", "PUT", 3),
            ("receive", "observer", "LIST", 2),
            ("receive", "writer", "PUT", 3),
            ("dispatch", "observer", "LIST", 3),
            ("receive", "observer", "LIST", 3),
            ("dispatch", "writer", "GET", 1),
            ("receive", "writer", "GET", 1),
            ("dispatch", "writer", "GET", 2),
            ("receive", "writer", "GET", 2),
            ("dispatch", "writer", "GET", 3),
            ("receive", "writer", "GET", 3),
        ])
        self.assertEqual({op: len(values) for op, values in samples.items()},
                         {"PUT": 3, "GET": 3, "LIST": 3})
        self.assertEqual(errors, [])

    def test_first_list_failure_is_not_retried_and_get_mismatch_fails(self):
        events, samples, errors = self.exercise([
            (("LIST", 1), "ERROR LIST did not return the just-acknowledged key first"),
            (("GET", 3), "ERROR GET content mismatch"),
        ])
        self.assertEqual(events.count(("dispatch", "observer", "LIST", 1)), 1)
        self.assertEqual(len(samples["LIST"]), 2)
        self.assertEqual(len(samples["GET"]), 2)
        self.assertEqual(errors, [
            "LIST 1 (LIST did not return the just-acknowledged key first)",
            "GET 3 (GET content mismatch)",
        ])
        args = gate.argparse.Namespace(r2=False, hosted_smoke=True, report=None)
        with redirect_stdout(io.StringIO()) as output:
            self.assertEqual(gate.report(args, "fixture/", 3, samples, errors, "a" * 40, True), 1)
        self.assertIn("FAIL (local smoke)", output.getvalue())

    def test_failed_put_is_neither_listed_nor_read_and_is_a_failure(self):
        events, samples, errors = self.exercise([
            (("PUT", 2), "ERROR PUT: HTTP 503"),
        ])
        self.assertNotIn(("dispatch", "observer", "LIST", 2), events)
        self.assertNotIn(("dispatch", "writer", "GET", 2), events)
        self.assertEqual({op: len(values) for op, values in samples.items()},
                         {"PUT": 2, "GET": 2, "LIST": 2})
        self.assertEqual(errors, ["PUT 2 (PUT: HTTP 503)"])


class MinioReadinessTest(unittest.TestCase):
    def test_readiness_retries_connection_reset_until_http_200(self):
        with patch.object(gate.urllib.request, "build_opener") as build_opener, \
             patch.object(gate.time, "monotonic", side_effect=[0, 0, 1, 2]), \
             patch.object(gate.time, "sleep"):
            probe = build_opener.return_value.open
            probe.side_effect = [
                ConnectionResetError(errno.ECONNRESET, "synthetic startup reset"),
                nullcontext(SimpleNamespace(status=503)),
                nullcontext(SimpleNamespace(status=200)),
            ]
            gate.await_minio("127.0.0.1:9000", lambda: True)
            self.assertEqual(probe.call_args_list, [
                call("http://127.0.0.1:9000/minio/health/ready", timeout=1),
            ] * 3)

    def test_hosted_repeated_reset_times_out_and_fails_before_bucket(self):
        with patch.dict(gate.os.environ, {"PATH": "/synthetic/bin"}, clear=True), \
             patch.object(sys, "argv", ["run.py", "--hosted-smoke"]), \
             patch.object(gate, "recorded_mesh_pin", return_value="a" * 40), \
             patch.object(gate, "require_mesh_pin"), \
             patch.object(gate.subprocess, "run", return_value=subprocess.CompletedProcess(
                 [], 0, stdout="", stderr="")) as run, \
             patch.object(gate.subprocess, "check_output", return_value="127.0.0.1:9000\n"), \
             patch.object(gate, "create_bucket") as create, \
             patch.object(gate, "worker") as worker, \
             patch.object(gate.urllib.request, "build_opener") as build_opener, \
             patch.object(gate.time, "monotonic", side_effect=[0, 0, 10, 29.9, 30]), \
             patch.object(gate.time, "sleep") as sleep, \
             redirect_stdout(io.StringIO()) as output:
            probe = build_opener.return_value.open
            probe.side_effect = ConnectionResetError(errno.ECONNRESET, "synthetic private reset")
            self.assertEqual(gate.main(), 1)
        self.assertEqual(probe.call_count, 3)
        self.assertEqual(sleep.call_count, 3)
        create.assert_not_called()
        worker.assert_not_called()
        commands = [entry.args[0] for entry in run.call_args_list]
        self.assertEqual(commands[-1][-3:-1], ["rm", "--force"])
        self.assertEqual(commands[-1][-1], commands[-2][commands[-2].index("--name") + 1])
        result = output.getvalue()
        self.assertIn("disposable MinIO readiness timeout", result)
        self.assertNotIn("synthetic private reset", result)
        self.assertIn("**FAIL (local smoke)**", result)
        self.assertIn("Full T0.3.4 acceptance: **PENDING**", result)
        for operation in gate.OPERATIONS:
            self.assertIn(f"| {operation} | 0 | — | — |", result)

    def test_readiness_requires_http_200_before_deadline(self):
        for outcome in [
            urllib.error.URLError(ConnectionRefusedError(errno.ECONNREFUSED, "synthetic refusal")),
            nullcontext(SimpleNamespace(status=503)),
        ]:
            with self.subTest(outcome=type(outcome).__name__), \
                 patch.object(gate.urllib.request, "build_opener") as build_opener, \
                 patch.object(gate.time, "monotonic", side_effect=[0, 0, 29.9, 30]), \
                 patch.object(gate.time, "sleep"):
                probe = build_opener.return_value.open
                probe.side_effect = [outcome, outcome]
                with self.assertRaisesRegex(gate.GateError, "readiness timeout"):
                    gate.await_minio("127.0.0.1:9000", lambda: True)
                self.assertEqual(probe.call_count, 2)

    def test_readiness_dead_server_fails_before_probe(self):
        with patch.object(gate.urllib.request, "build_opener") as build_opener, \
             patch.object(gate.time, "monotonic", side_effect=[0, 0]):
            with self.assertRaisesRegex(gate.GateError, "exited during startup"):
                gate.await_minio("127.0.0.1:9000", lambda: False)
            build_opener.return_value.open.assert_not_called()

    def test_readiness_nontransient_error_retains_phase_diagnostic(self):
        with patch.object(gate.urllib.request, "build_opener") as build_opener, \
             patch.object(gate.time, "monotonic", side_effect=[0, 0]), \
             patch.object(gate.time, "sleep") as sleep:
            probe = build_opener.return_value.open
            probe.side_effect = PermissionError(errno.EACCES, "synthetic private permission failure")
            with self.assertRaisesRegex(gate.GateError,
                    rf"disposable MinIO readiness \(PermissionError, errno={errno.EACCES}\)") as error:
                with gate.subprocess_phase("disposable MinIO readiness"):
                    gate.await_minio("127.0.0.1:9000", lambda: True)
            self.assertNotIn("synthetic private permission failure", str(error.exception))
            probe.assert_called_once()
            sleep.assert_not_called()


class ReportAndFixtureTest(unittest.TestCase):
    def test_nearest_rank_percentiles(self):
        samples = [item * 1_000_000 for item in range(100, 0, -1)]
        self.assertEqual(gate.percentile(samples, 50), "50.000 ms")
        self.assertEqual(gate.percentile(samples, 99), "99.000 ms")
        self.assertEqual(gate.percentile([], 50), "—")

    def test_hosted_success_is_only_local_smoke_and_records_compiler(self):
        args = gate.argparse.Namespace(r2=False, hosted_smoke=True, report=None)
        samples = {op: [1_000_000] * gate.HOSTED_COUNT for op in gate.OPERATIONS}
        with redirect_stdout(io.StringIO()) as output:
            status = gate.report(args, "fixture/", gate.HOSTED_COUNT, samples, [], "a" * 40, True)
        self.assertEqual(status, 0)
        self.assertIn("8 objects × 8,000,000 bytes", output.getvalue())
        self.assertIn("PASS (local smoke)", output.getvalue())
        self.assertIn("Live US-jurisdiction R2 acceptance remains pending", output.getvalue())
        self.assertIn(gate.MINIO_IMAGE, output.getvalue())
        self.assertIn("a" * 40, output.getvalue())
        with redirect_stdout(io.StringIO()):
            self.assertEqual(gate.report(args, "fixture/", 8, samples, [], None, False), 1)

    def test_full_r2_bulk_report_never_claims_full_task_acceptance(self):
        args = gate.argparse.Namespace(r2=True, hosted_smoke=False, report=None)
        complete = {op: [1_000_000] * gate.R2_COUNT for op in gate.OPERATIONS}
        incomplete = {**complete, "LIST": complete["LIST"][:-1]}
        for samples, errors, compiler_verified, expected in [
            (complete, [], True, 0),
            (incomplete, [], True, 1),
            (complete, ["GET content mismatch"], True, 1),
            (complete, [], False, 1),
        ]:
            with self.subTest(errors=errors, compiler_verified=compiler_verified,
                              listing_count=len(samples["LIST"])):
                with redirect_stdout(io.StringIO()) as output:
                    status = gate.report(args, "fixture/", gate.R2_COUNT, samples,
                                         errors, "a" * 40, compiler_verified)
                self.assertEqual(status, expected)
                text = output.getvalue()
                outcome = "PASS" if expected == 0 else "FAIL"
                self.assertIn("# Signed object-store bulk gate (T0.3.4 component)", text)
                self.assertIn(f"- Bulk PUT/LIST/GET result: **{outcome}**", text)
                self.assertIn("- Full T0.3.4 acceptance: **PENDING**", text)
                self.assertIn("conditional writes", text)
                self.assertIn("close-sentinel", text)
                self.assertIn("retirement-marker", text)
                self.assertNotIn("- Result:", text)
                self.assertNotIn("Full T0.3.4 acceptance: **PASS**", text)

    def test_smoke_sized_samples_cannot_be_reported_as_full_r2_pass(self):
        samples = {op: [1_000_000] * gate.HOSTED_COUNT for op in gate.OPERATIONS}
        args = gate.argparse.Namespace(r2=True, hosted_smoke=False, report=None)
        with redirect_stdout(io.StringIO()) as output:
            self.assertEqual(
                gate.report(args, "fixture/", gate.HOSTED_COUNT, samples, [], "a" * 40, True), 1
            )
        self.assertIn("**FAIL**", output.getvalue())

    def test_hosted_workload_cannot_be_overridden(self):
        with patch.object(sys, "argv", ["run.py", "--hosted-smoke", "--smoke-count", "999"]), \
             patch.object(gate.subprocess, "run") as run, \
             patch.object(sys, "stderr", io.StringIO()):
            with self.assertRaises(SystemExit) as error:
                gate.main()
        self.assertEqual(error.exception.code, 2)
        run.assert_not_called()

    def test_hosted_refuses_r2_configuration_before_starting_any_subprocess(self):
        with patch.dict(gate.os.environ, {"BIND_R2_BUCKET": "synthetic-only"}, clear=True), \
             patch.object(sys, "argv", ["run.py", "--hosted-smoke"]), \
             patch.object(gate.subprocess, "run") as run, \
             redirect_stdout(io.StringIO()) as output:
            self.assertEqual(gate.main(), 1)
        run.assert_not_called()
        self.assertIn("hosted smoke must not receive R2 credentials", output.getvalue())

    def test_hosted_subprocess_failure_reports_phase_and_safe_details(self):
        private_detail = "synthetic-private-subprocess-detail"
        for failure in ("bucket", "port", "writer"):
            with self.subTest(failure=failure), \
                 patch.dict(gate.os.environ, {"PATH": "/synthetic/bin"}, clear=True), \
                 patch.object(sys, "argv", ["run.py", "--hosted-smoke"]), \
                 patch.object(gate, "recorded_mesh_pin", return_value="a" * 40), \
                 patch.object(gate, "require_mesh_pin"), \
                 patch.object(gate, "await_minio"), \
                 patch.object(gate.secrets, "token_bytes", return_value=b""), \
                 patch.object(Path, "write_bytes"), \
                 patch.object(gate.subprocess, "run") as run, \
                 patch.object(gate.subprocess, "check_output") as check_output, \
                 patch.object(gate.subprocess, "Popen") as popen, \
                 redirect_stdout(io.StringIO()) as output:
                def run_command(argv, **kwargs):
                    if failure == "bucket" and argv[0] == "aws":
                        raise FileNotFoundError(2, private_detail, "/synthetic/aws")
                    return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")

                run.side_effect = run_command
                check_output.return_value = "127.0.0.1:9000\n"
                if failure == "port":
                    check_output.side_effect = subprocess.CalledProcessError(
                        17, [private_detail], stderr=private_detail)
                if failure == "writer":
                    popen.side_effect = PermissionError(13, private_detail)

                self.assertEqual(gate.main(), 1)
                text = output.getvalue()
                expected = {
                    "bucket": "disposable bucket creation (FileNotFoundError, errno=2)",
                    "port": "disposable MinIO port lookup (CalledProcessError, exit=17)",
                    "writer": "Mesh writer startup (PermissionError, errno=13)",
                }
                self.assertIn(expected[failure], text)
                self.assertNotIn(private_detail, text)
                self.assertIn("FAIL (local smoke)", text)
                self.assertIn("Full T0.3.4 acceptance: **PENDING**", text)
                self.assertEqual(run.call_args_list[-1].args[0][-3:-1], ["rm", "--force"])

    def test_compiler_pin_mismatch_fails(self):
        with patch.object(gate.subprocess, "run", return_value=subprocess.CompletedProcess(
            [], 0, stdout="meshc 0.1.8 (git " + "b" * 40 + ")\n"
        )):
            with self.assertRaisesRegex(gate.GateError, "does not match"):
                gate.require_mesh_pin("meshc", "a" * 40, {})

    def test_hosted_port_must_be_loopback_and_cleanup_runs_on_refusal(self):
        with patch.object(gate.subprocess, "run", return_value=subprocess.CompletedProcess(
            [], 0, stdout="", stderr=""
        )) as run, patch.object(gate.subprocess, "check_output", return_value="0.0.0.0:9000\n"), \
             patch.object(gate, "await_minio") as ready, patch.object(gate, "create_bucket") as create:
            with self.assertRaisesRegex(gate.GateError, "loopback"):
                with gate.hosted_minio_config(Path("/synthetic")):
                    self.fail("non-loopback server was accepted")
        ready.assert_not_called()
        create.assert_not_called()
        commands = [call.args[0] for call in run.call_args_list]
        self.assertIn("--pull=never", commands[0])
        self.assertIn("127.0.0.1::9000", commands[0])
        self.assertIn(gate.MINIO_IMAGE, commands[0])
        self.assertEqual(commands[1][-3:-1], ["rm", "--force"])
        self.assertEqual(commands[1][-1], commands[0][commands[0].index("--name") + 1])

    def test_fixed_signature_vector_independent_of_mesh(self):
        # No credentials, network, or object-store calls. This independently
        # reproduces the one synthetic historical Mesh test constant.
        pairs = [("z", "a b"), ("a-", "x/y"), ("a", "a"), ("a", "+"), ("é", ""), ("a", "")]
        query = "&".join(f"{name}={value}" for name, value in sorted(
            (quote(name, safe=""), quote(value, safe="")) for name, value in pairs))
        uri = quote("/bucket/a b//café+%2F~?", safe="/")
        self.assertEqual(query, "%C3%A9=&a=&a=%2B&a=a&a-=x%2Fy&z=a%20b")
        self.assertEqual(uri, "/bucket/a%20b//caf%C3%A9%2B%252F~%3F")
        payload_hash = hashlib.sha256(bytes.fromhex("62696e6400766563746f720a")).hexdigest()
        self.assertEqual(payload_hash, "585d79a218f3902080026d85e043056855047d617b2ec1f29483e7048b25116e")
        canonical = "\n".join([
            "PUT", uri, query,
            "host:example.us.r2.cloudflarestorage.com\n"
            f"x-amz-content-sha256:{payload_hash}\nx-amz-date:20261126T123456Z\n",
            "host;x-amz-content-sha256;x-amz-date", payload_hash,
        ])
        scope = "20261126/auto/s3/aws4_request"
        signing_input = "\n".join([
            "AWS4-HMAC-SHA256", "20261126T123456Z", scope,
            hashlib.sha256(canonical.encode()).hexdigest(),
        ])
        key = ("AWS4" + hashlib.sha256(b"bind-signature-fixture").hexdigest()).encode()
        for name in scope.split("/"):
            key = hmac.digest(key, name.encode(), "sha256")
        self.assertEqual(hmac.digest(key, signing_input.encode(), "sha256").hex(),
                         "9cc0cadea0a5db4510ffda4ef64521f7f0df486e3a90611df3a9d3c8156370e5")


if __name__ == "__main__":
    unittest.main()
