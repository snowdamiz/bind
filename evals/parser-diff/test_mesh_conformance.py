"""Offline controls for the conventional Mesh conformance gate."""

from copy import deepcopy
from decimal import Decimal
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from public_checkout import load_public_core, verify_checkout, verify_suite_paths

load_public_core()

from canonical import ValidationError, dumps_lossless, loads_lossless
from mesh_conformance import compare_suite


def ok(kind, value):
    return {"status": "ok", "type": kind, "value": value}


class MeshConformanceTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        root = Path(self.directory.name)
        self.suite_path = root / "suite.json"
        self.results_path = root / "results.json"
        matched = {
            "matched": True,
            "fields": {
                "as_json": ok("json", {
                    "max": 9223372036854775807,
                    "above": 9223372036854775808,
                    "decimal": Decimal("1.000000000000000000001"),
                    "list": [True, 1, "1", None],
                }),
                "i": ok("int", "9223372036854775807"),
                "f": ok("float", "8000000000000000"),
                "t": ok("timestamp", 9007199254740991),
                "str": ok("string", "9223372036854775807"),
                "enum": ok("enum", "one"),
                "bool": ok("bool", True),
                "error": {"status": "parse_error", "code": "invalid_time"},
                "redacted": {"status": "redacted", "token": "<redacted>"},
                "dropped": {"status": "dropped"},
                "missing": {"status": "missing"},
            },
        }
        self.suite = {
            "schema_version": 1, "suite": "exact", "description": "fixture", "context": {},
            "vectors": [
                {"id": "a", "input": {"object": {"v": 1}}, "expected": matched},
                {"id": "b", "expected": {"matched": False}},
            ],
        }
        self.actual = {
            "schema_version": 1, "suite": "exact",
            "results": [{"id": row["id"], "result": deepcopy(row["expected"])}
                        for row in self.suite["vectors"]],
        }

    def write(self, actual=None, suite=None):
        self.suite_path.write_text(
            dumps_lossless(self.suite if suite is None else suite), encoding="utf-8",
        )
        self.results_path.write_text(
            dumps_lossless(self.actual if actual is None else actual), encoding="utf-8",
        )

    def check(self, actual=None, suite=None):
        self.write(actual, suite)
        return compare_suite(self.suite_path, self.results_path)

    def fields(self, actual):
        return actual["results"][0]["result"]["fields"]

    def test_equivalent_exact_json_tokens_and_object_order(self):
        actual = deepcopy(self.actual)
        value = self.fields(actual)["as_json"]["value"]
        value["max"] = Decimal("9223372036854775807.0")
        value["above"] = Decimal("9223372036854775808.0")
        value["decimal"] = Decimal("1.0000000000000000000010")
        value["list"][1] = Decimal("1.0")
        self.fields(actual)["as_json"]["value"] = dict(reversed(list(value.items())))
        self.assertEqual(self.check(actual), 2)

    def test_exact_json_precision_and_source_kind_negative_controls(self):
        for key, value in (
            ("max", 9223372036854775808),  # binary64 rounding of Int64 max
            ("above", 9223372036854775809),  # adjacent exact integer
            ("decimal", Decimal("1.000000000000000000002")),
            ("decimal", 1),  # rounding
            ("max", "9223372036854775807"),
            ("list", [1, 1, "1", None]),
            ("list", [True, True, "1", None]),
            ("list", [True, "1", "1", None]),
            ("list", [True, "1", 1, None]),  # reordered elements
        ):
            with self.subTest(key=key, value=value):
                actual = deepcopy(self.actual)
                self.fields(actual)["as_json"]["value"][key] = value
                with self.assertRaises(ValidationError):
                    self.check(actual)

    def test_typed_fields_remain_exact_and_diagnostics_strict(self):
        for name, field in (
            ("i", ok("int", "9223372036854775806")),
            ("i", ok("int", 9223372036854775807)),
            ("i", ok("int", "9223372036854775807.0")),
            ("f", ok("float", "0000000000000000")),  # positive vs negative zero
            ("t", ok("timestamp", Decimal("9007199254740991.0"))),
            ("t", ok("timestamp", 9007199254740992)),
            ("str", ok("string", "9223372036854775807.0")),
            ("enum", ok("string", "one")),
            ("bool", ok("bool", 1)),
            ("error", {"status": "parse_error", "code": "type_mismatch"}),
            ("redacted", {"status": "redacted", "token": "<other>"}),
            ("dropped", {"status": "missing"}),
        ):
            with self.subTest(name=name, field=field):
                actual = deepcopy(self.actual)
                self.fields(actual)[name] = field
                with self.assertRaises(ValidationError):
                    self.check(actual)

    def test_malformed_results_rejected_even_if_expected_matches(self):
        for field in (
            ok("int", "01"),
            ok("int", "1\n"),
            ok("int", "9223372036854775808"),
            ok("float", "8000000000000000\n"),
            ok("float", "7ff0000000000000"),
            ok("float", "ABCDEF0000000000"),
            {"status": "ok", "type": "json", "value": 1, "code": "extra"},
            {"status": "missing", "value": None},
            {"status": "parse_error"},
            {"status": "redacted", "token": ""},
        ):
            with self.subTest(field=field):
                suite = deepcopy(self.suite)
                actual = deepcopy(self.actual)
                suite["vectors"][0]["expected"]["fields"]["i"] = field
                self.fields(actual)["i"] = field
                with self.assertRaises(ValidationError):
                    self.check(actual, suite)

    def test_missing_extra_fields_and_result_envelope(self):
        for mutate in (
            lambda a: self.fields(a).pop("i"),
            lambda a: self.fields(a).update(extra=ok("string", "x")),
            lambda a: a["results"][0]["result"].update(extra=True),
            lambda a: a["results"][1]["result"].update(fields={}),
            lambda a: a["results"][0].update(extra=1),
            lambda a: a["results"][0].pop("result"),
        ):
            actual = deepcopy(self.actual)
            mutate(actual)
            with self.assertRaises(ValidationError):
                self.check(actual)

    def test_strict_header(self):
        for key, value in (
            ("schema_version", True), ("schema_version", Decimal("1.0")),
            ("schema_version", 2), ("schema_version", "1"),
            ("suite", "other"), ("suite", 1), ("suite", ""),
            ("extra", True), ("results", {}),
        ):
            with self.subTest(key=key, value=value):
                actual = deepcopy(self.actual)
                actual[key] = value
                with self.assertRaises(ValidationError):
                    self.check(actual)
        for key, value in (("schema_version", True), ("suite", "")):
            suite = deepcopy(self.suite)
            suite[key] = value
            with self.assertRaises(ValidationError):
                self.check(suite=suite)

    def test_duplicate_missing_and_reordered_ids(self):
        for mutate in (
            lambda a: a["results"].reverse(),
            lambda a: a["results"].pop(),
            lambda a: a["results"].append({"id": "c", "result": {"matched": False}}),
            lambda a: a["results"][1].update(id="a"),
            lambda a: a["results"][0].update(id="unknown"),
            lambda a: a["results"][0].update(id=True),
            lambda a: a["results"][0].pop("id"),
        ):
            actual = deepcopy(self.actual)
            mutate(actual)
            with self.assertRaises(ValidationError):
                self.check(actual)
        suite = deepcopy(self.suite)
        suite["vectors"][1]["id"] = "a"
        with self.assertRaises(ValidationError):
            self.check(suite=suite)

    def test_invalid_json_nonfinite_duplicate_result_keys_and_unicode(self):
        self.write()
        actual = self.results_path.read_text()
        for malformed in (
            actual.replace("9223372036854775807,", "NaN,", 1),
            actual.replace("9223372036854775807,", "Infinity,", 1),
            actual.replace("9223372036854775807,", "-Infinity,", 1),
            actual + " garbage",
            actual.replace('"id":"a"', '"id":"other","id":"a"', 1),
            actual.replace('"i":{', '"i":{"status":"missing"},"i":{', 1),
            actual.replace('"max":', '"max":1,"max":', 1),
            actual.replace('"schema_version":1', '"schema_version":0,"schema_version":1', 1),
            actual.replace('"suite":"exact"', '"suite":"\\ud800"', 1),
            actual.replace('"value":"one"', '"value":"\\ud800"', 1),
        ):
            with self.subTest(malformed=malformed[:70]):
                self.assertNotEqual(malformed, actual)
                self.results_path.write_text(malformed, encoding="utf-8")
                with self.assertRaises((ValueError, UnicodeError)):
                    compare_suite(self.suite_path, self.results_path)

    def test_raw_duplicate_input_is_not_rewritten_or_rejected(self):
        self.write()
        raw = self.suite_path.read_text().replace('"v":1', '"v":0,"v":1', 1)
        self.suite_path.write_text(raw, encoding="utf-8")
        self.assertEqual(compare_suite(self.suite_path, self.results_path), 2)
        self.assertEqual(self.suite_path.read_text(), raw)
        duplicate_expected = raw.replace('"expected":{', '"expected":{},"expected":{', 1)
        self.suite_path.write_text(duplicate_expected, encoding="utf-8")
        with self.assertRaises(ValidationError):
            compare_suite(self.suite_path, self.results_path)

    def test_cli_returns_failure_for_regression(self):
        cli = Path(__file__).with_name("mesh_conformance.py")
        root, _, _ = verify_checkout()
        paths = verify_suite_paths([root / "spec/vectors/suites"])
        # The CLI must use an actual pinned suite. Unit tests above retain
        # their independently constructed synthetic comparison fixtures.
        suite_path = paths[0]
        suite = loads_lossless(suite_path.read_text(encoding="utf-8"))
        actual = {"schema_version": 1, "suite": suite["suite"], "results": [
            {"id": row["id"], "result": deepcopy(row["expected"])} for row in suite["vectors"]
        ]}
        self.results_path.write_text(dumps_lossless(actual), encoding="utf-8")
        command = [sys.executable, "-B", str(cli), str(suite_path), str(self.results_path)]
        accepted = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(accepted.returncode, 0, accepted.stderr)
        error = next(field for row in actual["results"]
                     for field in row["result"].get("fields", {}).values()
                     if field["status"] == "parse_error")
        error["code"] = "deliberately_different_diagnostic"
        self.results_path.write_text(dumps_lossless(actual), encoding="utf-8")
        rejected = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(rejected.returncode, 1)
        self.assertIn("parse_error code mismatch", rejected.stderr)


if __name__ == "__main__":
    unittest.main()
