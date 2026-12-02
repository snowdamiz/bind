#!/usr/bin/env python3
"""Unit tests for the T2.1.6 differential parser conformance harness."""

from __future__ import annotations

from decimal import Decimal
import os
from pathlib import Path
from subprocess import CompletedProcess
import sys
import tempfile
import unittest
from unittest.mock import patch

_HERE = Path(__file__).resolve().parent
if str(_HERE) not in sys.path:
    sys.path.insert(0, str(_HERE))

from public_checkout import load_public_core, read_pin

load_public_core()

from canonical import (
    INT64_MAX,
    INT64_MIN,
    ValidationError,
    classify_spec_sql_support,
    diff_json_values,
    dumps_lossless,
    float64_to_hex,
    json_values_equal,
    loads_lossless,
    normalize_sql_compile_error,
    validate_field_result,
    validate_float64_hex,
    validate_int64_str,
    validate_int64_value,
    validate_match_result,
)
from comparer import compare_case, compare_field_results, compare_match_results, format_reproducer, minimize_case
from constructed import from_bindings
from cli import DEFAULT_BIND_OSS_REF, build_parser, load_golden_suites, main
from generator import generate_batch, generate_case
from runners import (
    RunnerConfigError,
    SeededMismatchRunner,
    TsRunner,
    _chunk_cases,
    validate_loopback_clickhouse_url,
)


class PinnedContractTests(unittest.TestCase):
    def test_exact_public_ref_and_reject_historical_provenance_override(self) -> None:
        from contextlib import redirect_stderr
        from io import StringIO

        wanted = read_pin()["revision"]
        self.assertEqual(DEFAULT_BIND_OSS_REF, wanted)
        with patch.dict(os.environ, {}, clear=True):
            for lane in ("golden", "fuzz", "self-check", "replay"):
                with self.subTest(lane=lane):
                    argv = [lane, "--suites", "fixture"] if lane == "golden" else [lane]
                    args = build_parser().parse_args(argv)
                    self.assertEqual(args.bind_oss_ref, wanted)
        # Historical seed replay uses the exact current core, not a provenance
        # string which could describe different (or nonexistent) source.
        with patch.dict(os.environ, {"BIND_OSS_REF": "corpus:32b99e0+pr6:f131008"}), redirect_stderr(StringIO()):
            self.assertEqual(main(["replay", "--seed", "bind-t216-v1", "--case-index", "3"]), 2)
        with redirect_stderr(StringIO()), self.assertRaises(SystemExit):
            build_parser().parse_args(["fuzz", "--bind-oss-ref", "0" * 40])
        args = build_parser().parse_args(["fuzz", "--bind-oss-ref", wanted])
        self.assertEqual(args.bind_oss_ref, wanted)

    def test_ts_vector_adapter_preserves_exact_timestamps_and_input_envelope(self) -> None:
        # Current CLI vector output serializes unsafe integer timestamps as
        # JSON integer lexemes, not decimal strings or binary64 approximations.
        # This is an adapter test, not a decision about the shared timestamp
        # domain or a substitute for a run against the pinned TS binary.
        spec = {
            "spec_version": 1,
            "match": {"kind": "object", "shape": ["kind", "object"]},
            "fields": [{
                "name": "v",
                "from": {"path": "object.v"},
                "type": "timestamp",
                "transforms": [{"op": "parse_time", "format": "unix_ms"}],
            }],
        }
        case = {
            "id": "exact",
            "spec": spec,
            "input": {
                "kind": "object",
                "object": {"kind": "object", "object": {"v": str(INT64_MAX), "unused": INT64_MAX}},
            },
            "context": {},
        }
        expected = {
            "matched": True,
            "fields": {"v": {"status": "ok", "type": "timestamp", "value": INT64_MAX}},
        }
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            suite = path / "suite.json"
            suite.write_text(dumps_lossless({
                "schema_version": 1,
                "suite": "adapter-fixture",
                "vectors": [{**case, "expected": expected}],
            }), encoding="utf-8")
            loaded, _ = load_golden_suites([str(suite)])
            self.assertEqual(loaded[0]["expected"], expected)

            cli = path / "cli.js"
            cli.touch()

            def vector_cli(argv, **kwargs):
                self.assertEqual(argv[argv.index("--format") + 1], "vector")
                incoming = loads_lossless(Path(argv[argv.index("--input") + 1]).read_text())
                self.assertEqual(incoming["vectors"][0]["input"], case["input"])
                Path(argv[argv.index("--output") + 1]).write_text(
                    '[{"id":"exact","matched":true,"fields":{"v":{"status":"ok",'
                    '"type":"timestamp","value":9223372036854775807}}}]',
                    encoding="utf-8",
                )
                return CompletedProcess(argv, 0)

            with patch("runners.subprocess.run", side_effect=vector_cli):
                output = TsRunner(cli).run_cases(loaded)["exact"]
            self.assertEqual(output, {"outcome": "evaluated", "result": expected})
            self.assertTrue(compare_case(loaded[0], {"ts": output})["passed"])


class LosslessNumericAndIeeeTests(unittest.TestCase):
    def test_lossless_json_roundtrip_int64_and_decimals(self) -> None:
        raw = (
            '{"min":-9223372036854775808,"max":9223372036854775807,'
            '"unsafe_js":9007199254740993,"neg_zero":-0.0,"sci":6.022e23}'
        )
        parsed = loads_lossless(raw)
        self.assertEqual(parsed["min"], INT64_MIN)
        self.assertEqual(parsed["max"], INT64_MAX)
        self.assertEqual(parsed["unsafe_js"], 9007199254740993)
        self.assertIsInstance(parsed["neg_zero"], Decimal)
        self.assertEqual(str(parsed["neg_zero"]), "-0.0")
        encoded = dumps_lossless(parsed)
        self.assertIn("9223372036854775807", encoded)
        self.assertIn("-9223372036854775808", encoded)
        self.assertIn("9007199254740993", encoded)
        self.assertIn("-0.0", encoded)

    def test_json_equality_distinguishes_int64_from_float64_rounded(self) -> None:
        exact = {"id": 9223372036854775807}
        rounded_by_js = {"id": 9223372036854776000}
        self.assertFalse(json_values_equal(exact, rounded_by_js))
        diffs = diff_json_values(exact, rounded_by_js)
        self.assertEqual(len(diffs), 1)
        self.assertIn("9223372036854775807", diffs[0])
        self.assertIn("9223372036854776000", diffs[0])

    def test_json_equality_distinguishes_bool_from_int(self) -> None:
        self.assertFalse(json_values_equal(True, 1))
        self.assertFalse(json_values_equal(False, 0))
        self.assertTrue(json_values_equal(Decimal("1.0"), 1))
        self.assertTrue(json_values_equal(Decimal("1e2"), 100))

    def test_int64_validation(self) -> None:
        self.assertEqual(validate_int64_str("0"), 0)
        self.assertEqual(validate_int64_str(str(INT64_MIN)), INT64_MIN)
        self.assertEqual(validate_int64_str(str(INT64_MAX)), INT64_MAX)
        for bad in ("-0", "+1", "01", "9223372036854775808", "-9223372036854775809", "1.0", 42):
            with self.assertRaises(ValidationError):
                validate_int64_str(bad)
        with self.assertRaises(ValidationError):
            validate_int64_value(True)
        with self.assertRaises(ValidationError):
            validate_int64_value(1.0)
        self.assertEqual(validate_int64_value(INT64_MAX), INT64_MAX)

    def test_ieee_binary64_bits_distinguish_signed_zero_and_scale_ulp(self) -> None:
        self.assertEqual(float64_to_hex(0.0), "0000000000000000")
        self.assertEqual(float64_to_hex(-0.0), "8000000000000000")
        div_hex = float64_to_hex(1999 / 100)
        mul_hex = float64_to_hex(1999 * 0.01)
        self.assertEqual(div_hex, "4033fd70a3d70a3d")
        self.assertEqual(mul_hex, "4033fd70a3d70a3e")
        self.assertNotEqual(div_hex, mul_hex)

        # Reject NaN / Infinity / uppercase / wrong width
        for bad in ("7ff0000000000000", "fff0000000000000", "7ff8000000000000", "4033FD70A3D70A3D", "00"):
            with self.assertRaises(ValidationError):
                validate_float64_hex(bad)


class StrictNoStatusGuessTests(unittest.TestCase):
    def test_rejects_missing_or_unknown_status_and_shape_violations(self) -> None:
        invalid_entries = [
            {},
            {"value": "abc"},
            {"status": "unknown"},
            {"status": "ok", "type": "string"},
            {"status": "ok", "type": "string", "value": None},
            {"status": "ok", "type": "int", "value": 42},
            {"status": "ok", "type": "bool", "value": 1},
            {"status": "redacted"},
            {"status": "redacted", "token": ""},
            {"status": "parse_error"},
            {"status": "parse_error", "code": ""},
            {"status": "dropped", "value": None},
            {"status": "missing", "token": "<x>"},
        ]
        for entry in invalid_entries:
            with self.assertRaises(ValidationError, msg=f"should reject {entry!r}"):
                validate_field_result(entry)

    def test_unmatched_rejects_fields_key(self) -> None:
        with self.assertRaises(ValidationError):
            validate_match_result({"matched": False, "fields": {}})

    def test_status_drop_vs_missing_detected(self) -> None:
        diffs, _ = compare_field_results(
            "f",
            "mesh",
            {"status": "dropped"},
            "sql",
            {"status": "missing"},
        )
        self.assertEqual(len(diffs), 1)
        self.assertIn("status mismatch", diffs[0])


class SqlRefusalNormalizationTests(unittest.TestCase):
    def _text_spec(self, hole_class: str) -> dict:
        return {
            "spec_version": 1,
            "match": {"kind": "text", "segments": [{"hole": "x", "class": hole_class}]},
            "fields": [],
        }

    def test_classify_sql_support(self) -> None:
        self.assertEqual(classify_spec_sql_support(self._text_spec("word")), {"supported": True})
        self.assertEqual(
            classify_spec_sql_support(self._text_spec("json")),
            {"supported": False, "refusal_code": "unsupported_json_hole"},
        )
        obj_with_msg_json = {
            "spec_version": 1,
            "match": {
                "kind": "object",
                "shape": ["msg"],
                "message": {"path": "msg", "segments": [{"hole": "j", "class": "json"}]},
            },
            "fields": [],
        }
        self.assertEqual(
            classify_spec_sql_support(obj_with_msg_json),
            {"supported": False, "refusal_code": "unsupported_json_hole"},
        )
        # Structured JSON field via from.path is SQL-supported (not a text json hole).
        obj_with_json_field = {
            "spec_version": 1,
            "match": {"kind": "object", "shape": ["payload"]},
            "fields": [{"name": "payload", "type": "json", "from": {"path": "payload"}}],
        }
        self.assertEqual(classify_spec_sql_support(obj_with_json_field), {"supported": True})

    def test_documented_refusal_normalized_while_mesh_and_ts_still_compared(self) -> None:
        case = {"id": "json_case", "spec": self._text_spec("json")}
        sql_refused = normalize_sql_compile_error(
            "unsupported_json_hole: ClickHouse cannot scan a balanced JSON text hole"
        )
        agree = compare_case(
            case,
            {
                "mesh": {"outcome": "evaluated", "result": {"matched": True, "fields": {}}},
                "ts": {"outcome": "evaluated", "result": {"matched": True, "fields": {}}},
                "sql": sql_refused,
            },
        )
        self.assertTrue(agree["passed"])
        self.assertEqual(agree["sql_disposition"], "documented_refusal")

        # Mesh vs TS disagreement MUST still fail even when SQL has a documented refusal.
        disagree = compare_case(
            case,
            {
                "mesh": {"outcome": "evaluated", "result": {"matched": True, "fields": {}}},
                "ts": {"outcome": "evaluated", "result": {"matched": False}},
                "sql": sql_refused,
            },
        )
        self.assertFalse(disagree["passed"])
        self.assertEqual(disagree["sql_disposition"], "documented_refusal")

    def test_unexpected_sql_refusal_never_masked(self) -> None:
        case = {"id": "word_case", "spec": self._text_spec("word")}
        sql_err = normalize_sql_compile_error("unsupported_json_hole: bogus refusal")
        res = compare_case(
            case,
            {
                "mesh": {"outcome": "evaluated", "result": {"matched": True, "fields": {}}},
                "ts": {"outcome": "evaluated", "result": {"matched": True, "fields": {}}},
                "sql": sql_err,
            },
        )
        self.assertFalse(res["passed"])
        self.assertEqual(res["sql_disposition"], "unexpected_sql_refusal")

    def test_missing_expected_sql_refusal_caught(self) -> None:
        case = {"id": "json_case", "spec": self._text_spec("json")}
        res = compare_case(
            case,
            {
                "mesh": {"outcome": "evaluated", "result": {"matched": True, "fields": {}}},
                "ts": {"outcome": "evaluated", "result": {"matched": True, "fields": {}}},
                "sql": {"outcome": "evaluated", "result": {"matched": True, "fields": {}}},
            },
        )
        self.assertFalse(res["passed"])
        self.assertEqual(res["sql_disposition"], "missing_expected_sql_refusal")


class ConstructedOracleTests(unittest.TestCase):
    def test_common_mode_value_error_fails_even_when_every_runtime_agrees(self) -> None:
        spec = {
            "match": {"kind": "text", "segments": [{"lit": "n="}, {"hole": "n", "class": "int"}]},
            "fields": [{"name": "n", "from": {"hole": "n"}, "type": "float",
                        "transforms": [{"op": "scale", "div": 100}]}],
        }
        input_obj = {"kind": "text", "line": "n=1999"}
        oracle = from_bindings(spec, input_obj, {}, {"n": "1999"})
        self.assertEqual(oracle, {"fields": {
            "n": {"status": "ok", "type": "float", "value": "4033fd70a3d70a3d"}},
            "excluded": {}})
        case = {"id": "common-mode", "spec": spec, "input": input_obj,
                "oracle_expect_match": True, "constructed_oracle": oracle}
        wrong = {"outcome": "evaluated", "result": {"matched": True, "fields": {
            "n": {"status": "ok", "type": "float", "value": "4033fd70a3d70a3e"}}}}
        outputs = {name: wrong for name in ("mesh", "ts", "sql")}
        cmp = compare_case(case, outputs, strict_error_codes=True)
        self.assertFalse(cmp["passed"])
        self.assertEqual(len(cmp["diffs"]), 3)
        witness = format_reproducer(case, cmp, outputs)
        restored = loads_lossless(dumps_lossless(witness))
        self.assertEqual(compare_case(restored["case"], outputs, strict_error_codes=True), cmp)

    def test_open_json_numeric_domain_never_waives_pairwise_disagreement(self) -> None:
        case = generate_case("bind-t216-v1", 177)
        oracle = case["constructed_oracle"]
        self.assertEqual(oracle["fields"]["as_int"]["value"], "9007199254740993")
        self.assertEqual(oracle["fields"]["cast_int"]["value"], "9007199254740993")
        self.assertEqual(oracle["excluded"], {"as_json": "structured JSON number precision (#45)"})
        outputs = {}
        for name, value in (("mesh", 9007199254740993), ("ts", 9007199254740992), ("sql", 9007199254740993)):
            outputs[name] = {"outcome": "evaluated", "result": {"matched": True, "fields": {
                **oracle["fields"], "as_json": {"status": "ok", "type": "json", "value": value}}}}

        class FixedRunner:
            def __init__(self, name):
                self.name = name

            def run_cases(self, cases):
                result = outputs[self.name]["result"]
                return {c["id"]: {"outcome": "evaluated", "result": {
                    "matched": True, "fields": {
                        f["name"]: result["fields"][f["name"]] for f in c["spec"]["fields"]}}}
                    for c in cases}

        self.assertFalse(compare_case(case, outputs, strict_error_codes=True)["passed"])
        minimized, cmp, actual = minimize_case(
            case, [FixedRunner(n) for n in outputs], strict_error_codes=True)
        self.assertEqual([f["name"] for f in minimized["spec"]["fields"]], ["as_json"])
        self.assertEqual(minimized["constructed_oracle"]["fields"], {})
        self.assertEqual(minimized["constructed_oracle"]["excluded"], oracle["excluded"])
        self.assertFalse(cmp["passed"])
        self.assertFalse(compare_case(
            format_reproducer(minimized, cmp, actual)["case"], actual)["passed"])

    def test_all_constructed_cases_account_for_fields(self) -> None:
        cases = generate_batch("bind-t216-current", 0, 1000)
        checked = 0
        for case in cases:
            if case["oracle_expect_match"] is not True:
                self.assertNotIn("constructed_oracle", case)
                continue
            oracle = case["constructed_oracle"]
            fields = set(oracle["fields"])
            excluded = set(oracle["excluded"])
            self.assertFalse(fields & excluded)
            self.assertEqual(fields | excluded, {f["name"] for f in case["spec"]["fields"]})
            for name, value in oracle["fields"].items():
                validate_field_result(value, field_name=name)
            checked += len(fields)
        self.assertGreater(checked, 1000)

    def test_literal_collision_is_visible_but_match_and_pairwise_checks_remain(self) -> None:
        spec = {"match": {"kind": "text", "segments": [{"hole": "v", "class": "until"}, {"lit": "X"}]},
                "fields": [{"name": "v", "from": {"hole": "v"}, "type": "string"}]}
        input_obj = {"kind": "text", "line": "aXbX"}
        oracle = from_bindings(spec, input_obj, {}, {"v": "aXb"})
        self.assertEqual(oracle, {"fields": {}, "excluded": {"v": "literal collision"}})
        case = {"id": "collision", "spec": spec, "input": input_obj,
                "oracle_expect_match": True, "constructed_oracle": oracle}
        outputs = {name: {"outcome": "evaluated", "result": {"matched": True, "fields": {
            "v": {"status": "ok", "type": "string", "value": value}}}}
            for name, value in (("mesh", "aXb"), ("ts", "a"), ("sql", "aXb"))}
        self.assertFalse(compare_case(case, outputs)["passed"])


class GeneratorAndRunnerUnitTests(unittest.TestCase):
    def test_generator_determinism_and_direct_replay(self) -> None:
        batch_a = generate_batch("seed-alpha", 0, 50)
        batch_b = generate_batch("seed-alpha", 0, 50)
        self.assertEqual(dumps_lossless(batch_a), dumps_lossless(batch_b))
        # Direct O(1) single-case replay equals batch element byte-for-byte.
        single = generate_case("seed-alpha", 37)
        self.assertEqual(dumps_lossless(single), dumps_lossless(batch_a[37]))

    def test_generator_budget_and_spec_invariants(self) -> None:
        cases = generate_batch("budget-check", 0, 200)
        tricky = sum(1 for c in cases if c["profile"] == "tricky_delimiters")
        # Section 17: ~50% of budget on until/rest/quoted/json next to literals.
        self.assertGreaterEqual(tricky, 80)
        self.assertLessEqual(tricky, 125)

        for case in cases:
            spec = case["spec"]
            self.assertEqual(spec["spec_version"], 1)
            match = spec["match"]
            if match["kind"] == "text":
                segs = match["segments"]
                self.assertGreater(len(segs), 0)
                seen_holes: set[str] = set()
                for idx, seg in enumerate(segs):
                    if "lit" in seg:
                        self.assertGreater(len(seg["lit"]), 0)
                    else:
                        hname = seg["hole"]
                        self.assertNotIn(hname, seen_holes)
                        seen_holes.add(hname)
                        hclass = seg.get("class", "word")
                        if hclass == "until":
                            self.assertLess(idx + 1, len(segs))
                            self.assertIn("lit", segs[idx + 1])
                        if hclass == "rest":
                            self.assertEqual(idx, len(segs) - 1)

    def test_loopback_clickhouse_url_enforcement(self) -> None:
        self.assertEqual(validate_loopback_clickhouse_url("http://127.0.0.1:8123/"), "http://127.0.0.1:8123")
        self.assertEqual(validate_loopback_clickhouse_url("http://localhost:8123"), "http://localhost:8123")
        for bad in ("https://127.0.0.1:8123", "http://10.0.0.5:8123", "http://example.com:8123"):
            with self.assertRaises(RunnerConfigError):
                validate_loopback_clickhouse_url(bad)

    def test_mesh_chunking_respects_byte_and_count_caps(self) -> None:
        cases = generate_batch("chunk-test", 0, 25)
        chunks = _chunk_cases(cases, max_cases=6, max_input_bytes=4000)
        self.assertGreater(len(chunks), 4)
        self.assertEqual(sum(len(ch) for ch in chunks), 25)
        for ch in chunks:
            self.assertLessEqual(len(ch), 6)

    def test_seeded_mismatch_wrapper_triggers_and_is_caught(self) -> None:
        class _FakeRunner:
            def __init__(self, name: str, payload: dict) -> None:
                self.name = name
                self._payload = payload

            def run_cases(self, cases):
                return {c["id"]: self._payload for c in cases}

        case = {
            "id": "c1",
            "spec": {"spec_version": 1, "match": {"kind": "text", "segments": [{"lit": "ok"}]}, "fields": []},
        }
        good = {
            "outcome": "evaluated",
            "result": {
                "matched": True,
                "fields": {
                    "amt": {"status": "ok", "type": "float", "value": "4033fd70a3d70a3d"},
                    "cnt": {"status": "ok", "type": "int", "value": "9223372036854775807"},
                    "sec": {"status": "dropped"},
                },
            },
        }
        for mode in ("float_scale_ulp", "int64_precision_loss", "status_drop_to_missing", "flip_match"):
            wrapped = SeededMismatchRunner(_FakeRunner("ts", good), mode)
            ts_out = wrapped.run_cases([case])["c1"]
            cmp_res = compare_case(case, {"mesh": good, "ts": ts_out})
            self.assertFalse(cmp_res["passed"], msg=f"mode {mode} should produce detected mismatch")
            self.assertEqual(wrapped.injected_case_ids, ["c1"])

    def test_parse_error_code_diagnostic_vs_strict(self) -> None:
        a = {"matched": True, "fields": {"x": {"status": "parse_error", "code": "cast_failed"}}}
        b = {"matched": True, "fields": {"x": {"status": "parse_error", "code": "type_mismatch"}}}
        diffs_default, notes_default = compare_match_results("mesh", a, "ts", b, strict_error_codes=False)
        self.assertEqual(diffs_default, [])
        self.assertEqual(len(notes_default), 1)
        diffs_strict, _ = compare_match_results("mesh", a, "ts", b, strict_error_codes=True)
        self.assertEqual(len(diffs_strict), 1)


if __name__ == "__main__":
    unittest.main()
