"""Focused checks for the correctness harness's bounded HTTP options."""
import contextlib
from decimal import Decimal
import io
from pathlib import Path
import sys
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify


class QueryOptionsTests(unittest.TestCase):
    def test_hosted_timeout_is_applied_to_server_and_client(self):
        with patch.object(verify, "build_opener") as opener:
            response = opener.return_value.open.return_value
            response.read.return_value = b"ok"
            self.assertEqual(verify.query("http://127.0.0.1:8123", "SELECT 1",
                                         {"param_x": "value"}, query_timeout=60), "ok")
            request = opener.return_value.open.call_args.args[0]
            options = parse_qs(urlsplit(request.full_url).query)
            self.assertEqual(options, {"readonly": ["1"], "max_execution_time": ["60"],
                                       "max_threads": ["2"], "param_x": ["value"]})
            self.assertEqual(opener.return_value.open.call_args.kwargs["timeout"], 75)

    def test_default_local_deadlines_unchanged(self):
        with patch.object(verify, "build_opener") as opener:
            response = opener.return_value.open.return_value
            response.read.return_value = b"ok"
            verify.query("http://127.0.0.1:8123", "SELECT 1")
            request = opener.return_value.open.call_args.args[0]
            self.assertEqual(parse_qs(urlsplit(request.full_url).query)["max_execution_time"], ["15"])
            self.assertEqual(opener.return_value.open.call_args.kwargs["timeout"], 30)

    def test_invalid_cli_limits_fail_before_connecting(self):
        for flag, value in (("--workers", "0"), ("--workers", "9"),
                            ("--query-timeout", "0"), ("--query-timeout", "121")):
            with patch.object(sys, "argv", ["verify.py", "--url", "http://127.0.0.1", flag, value]), \
                    patch.object(verify, "query") as query, contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as failure:
                    verify.main()
                self.assertEqual(failure.exception.code, 2)
                query.assert_not_called()


class CanonicalFixtureComparisonTests(unittest.TestCase):
    @staticmethod
    def result(kind, value):
        return {"matched": True, "fields": {
            "x": {"status": "ok", "type": kind, "value": value},
        }}

    def test_former_equality_false_passes_are_rejected(self):
        for kind, wanted, actual in (
            ("json", {"a": [True, {"b": False}]}, {"a": [1, {"b": Decimal("0") }]}),
            ("json", [1, Decimal("0.0")], [True, False]),
            ("bool", True, 1),
            ("timestamp", 1, True),
            ("timestamp", 1, Decimal("1.0")),
        ):
            expected = self.result(kind, wanted)
            observed = self.result(kind, actual)
            with self.subTest(kind=kind, actual=actual):
                self.assertEqual(observed, expected)  # the former comparison
                with self.assertRaises(AssertionError):
                    verify.compare_fixture_result({"id": "negative", "expected": expected}, observed)

    def test_json_numbers_compare_exactly_without_coercing_bools(self):
        expected = self.result("json", {"a": [1, Decimal("0.10"), True]})
        compatible = self.result("json", {"a": [Decimal("1.00"), Decimal("0.1"), True]})
        verify.compare_fixture_result({"id": "positive", "expected": expected}, compatible)
        for value in (Decimal("0.10000000000000001"), False):
            actual = self.result("json", {"a": [1, value, True]})
            with self.assertRaises(AssertionError):
                verify.compare_fixture_result({"id": "negative", "expected": expected}, actual)

    def test_strict_envelope_and_diagnostics(self):
        expected = self.result("bool", True)
        for actual in (
            {"matched": 1, "fields": expected["fields"]},
            {"matched": True, "fields": expected["fields"], "extra": None},
            {"matched": True, "fields": {"x": {"status": "ok", "type": "bool",
                                             "value": True, "code": "type_mismatch"}}},
        ):
            with self.assertRaises(AssertionError):
                verify.compare_fixture_result({"id": "negative", "expected": expected}, actual)
        wrong = {"matched": True, "fields": {"x": {"status": "parse_error", "code": "invalid_time"}}}
        want = {"matched": True, "fields": {"x": {"status": "parse_error", "code": "int_overflow"}}}
        with self.assertRaises(AssertionError):
            verify.compare_fixture_result({"id": "diagnostic", "expected": want}, wrong)

    def test_only_the_four_historical_no_match_expectations_are_projected(self):
        fixtures = {v["id"]: v for v in verify.fixture_vectors()}
        for name in verify.LEGACY_UNMATCHED_FIELDS:
            old = fixtures[name]
            self.assertEqual(set(old["expected"]), {"matched", "fields"})
            verify.compare_fixture_result(old, {"matched": False})
            with self.assertRaises(AssertionError):
                verify.compare_fixture_result(old, {"matched": False, "fields": {}})
            with self.assertRaises(AssertionError):
                verify.compare_fixture_result({"id": "new", "expected": old["expected"]},
                                              {"matched": False})

    def test_raw_sql_integer_projection_is_not_coerced(self):
        vector = {"id": "test", "spec": {}, "input": {"kind": "text", "line": "1"},
                  "sql": {"supported": True}, "expected": self.result("timestamp", 1),
                  "context": {}}
        plan = {"fields": [{"kind": "timestamp", "name": "x", "value_sql": "v",
                            "status_sql": "s", "detail_sql": "d"}],
                "spec_hex": "", "uses_hash": False, "matched_sql": "m",
                "with_sql": "", "from_sql": "input"}
        for raw in ("true", "1.0", "1e0", '"01"'):
            with self.subTest(raw=raw), patch.object(verify, "query", return_value=
                    '{"matched":1,"s0":"ok","v0":' + raw + ',"d0":null}'):
                with self.assertRaises(AssertionError):
                    verify.evaluate("http://127.0.0.1:8123", vector, plan)
        with patch.object(verify, "query", return_value=
                          '{"matched":1,"s0":"ok","v0":"1","d0":null}'):
            self.assertEqual(verify.evaluate("http://127.0.0.1:8123", vector, plan), "evaluated")
        with patch.object(verify, "query", return_value=
                          '{"matched":2,"s0":"ok","v0":"1","d0":null}'):
            with self.assertRaises(AssertionError):
                verify.evaluate("http://127.0.0.1:8123", vector, plan)


if __name__ == "__main__":
    unittest.main()
