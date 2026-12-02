"""Offline byte-level transport controls against the actual pinned public corpus.

The independent recursive span oracle below walks containers itself (unlike the
adapter, which delegates complete nested values to raw_decode). It inspects
actual runner input files and SQL hex literals, not the adapter's span map.
No mocked output is evidence of runtime conformance.
"""
from collections import Counter
from copy import deepcopy
from dataclasses import dataclass
from decimal import Decimal
import json
from pathlib import Path
import re
from subprocess import CompletedProcess
import sys
import tempfile
import unittest
from unittest.mock import patch

from cli import format_reproducer, load_golden_suites, main, minimize_case
from canonical import ValidationError, dumps_lossless, loads_lossless
from comparer import compare_case, serialize_report
from generator import generate_batch
from input_transport import RAW_INPUT, input_json, load_suite, read_reproducer, sql_input
from public_checkout import verify_checkout, verify_suite_paths
from runners import MeshRunner, RunnerConfigError, SqlRunner, TsRunner, _chunk_cases, _suite_payload

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "lib/parser_sql/tests/clickhouse"))
import verify


@dataclass
class Span:
    raw: str
    children: list
    number: bool = False

    def member(self, key):
        return next((node for name, node in self.children if name == key), None)

    def numbers(self):
        if self.number:
            return [self.raw]
        return [n for _, child in self.children for n in child.numbers()]


def span_tree(text):
    """Independent span oracle: recursive containers, scalar-only raw_decode."""
    decoder = json.JSONDecoder(parse_float=Decimal)
    pos = 0

    def whitespace():
        nonlocal pos
        while pos < len(text) and text[pos] in " \t\r\n":
            pos += 1

    def parse():
        nonlocal pos
        whitespace()
        start = pos
        first = text[pos]
        children = []
        if first in "{[":
            end = "}" if first == "{" else "]"
            pos += 1
            whitespace()
            while text[pos] != end:
                name = None
                if first == "{":
                    name, pos = decoder.raw_decode(text, pos)
                    assert isinstance(name, str)
                    whitespace()
                    assert text[pos] == ":"
                    pos += 1
                children.append((name, parse()))
                whitespace()
                if text[pos] == end:
                    break
                assert text[pos] == ","
                pos += 1
                whitespace()
            pos += 1
        else:
            _, pos = decoder.raw_decode(text, pos)
        return Span(text[start:pos], children, first in "-0123456789")

    root = parse()
    whitespace()
    assert pos == len(text)
    return root


def vectors_from_text(text):
    return [(json.loads(vec.member("id").raw), vec.member("input"))
            for _, vec in span_tree(text).member("vectors").children]


def source_sql(node):
    kind = json.loads(node.member("kind").raw)
    line, obj, args = (node.member(name) for name in ("line", "object", "args"))
    body = json.loads(line.raw) if kind == "text" and line else (
        "" if kind == "text" else obj.raw if obj else "null")
    return (kind, body, args.raw if args else "[]")


PLAN = {"spec_hex": "", "uses_hash": False, "matched_sql": "0",
        "with_sql": "", "from_sql": "parser_input", "fields": []}


class LandedTransportTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        root, _, _ = verify_checkout()
        cls.paths = verify_suite_paths([root / "spec/vectors/suites"])
        cls.sources = {}
        cls.original_expected = {}
        cls.suite10 = set()
        for path in cls.paths:
            text = path.read_bytes().decode("utf-8")
            rows = vectors_from_text(text)
            cls.sources.update(rows)
            cls.original_expected.update((v["id"], v["expected"])
                                         for v in json.loads(text, parse_float=Decimal)["vectors"])
            if path.name.startswith("10-"):
                cls.suite10.update(cid for cid, _ in rows)
        cls.cases, _ = load_golden_suites(cls.paths)
        cls.conventional = verify.load_golden_vectors(cls.paths)

    def test_complete_corpus_and_original_numeric_and_duplicate_members(self):
        self.assertEqual(len(self.sources), 933)
        self.assertEqual([c["id"] for c in self.cases], list(self.sources))
        self.assertEqual([c["id"] for c in self.conventional], list(self.sources))
        self.assertEqual(Counter(c["input"]["kind"] for c in self.cases),
                         {"text": 580, "object": 188, "args": 165})
        self.assertEqual(sum(c["sql"]["supported"] for c in self.cases), 905)
        changed = {}
        for case, conventional in zip(self.cases, self.conventional):
            cid = case["id"]
            original = self.sources[cid]
            self.assertEqual(case[RAW_INPUT], original.raw)
            self.assertEqual(conventional[RAW_INPUT], original.raw)
            for loaded in (case, conventional):
                self.assertEqual(dumps_lossless(loaded["expected"]),
                                 dumps_lossless(self.original_expected[cid]))
            self.assertEqual(sql_input(case), source_sql(original)[1:])
            self.assertEqual(sql_input(conventional, encode=verify.encode, private_fixture=True),
                             source_sql(original)[1:])
            if cid in self.suite10 and case["input"]["kind"] != "text":
                old = span_tree(dumps_lossless(case["input"])).numbers()
                new = original.numbers()
                if old != new:
                    changed[cid] = (old, new)
        expected_suffixes = {"scientific_tie", "negative_scientific_tie", "subnormal",
                             "negative_subnormal", "fixed_window", "scientific_window",
                             "exponent", "nested_record"}
        self.assertEqual(set(changed), {
            f"vec_float_json_{kind}_{suffix}" for kind in ("object", "args")
            for suffix in expected_suffixes})
        for kind in ("object", "args"):
            old, new = changed[f"vec_float_json_{kind}_nested_record"]
            self.assertEqual(sum(a != b for a, b in zip(old, new)), 3)
        for name in ("last_wins", "reverse"):
            cid = f"vec_structured_int64_object_duplicate_{name}"
            node = self.sources[cid].member("object").member("payload")
            self.assertEqual([key for key, _ in node.children], ["v", "v"])
            self.assertEqual(len(node.numbers()), 2)
            self.assertEqual(len(span_tree(dumps_lossless(loads_lossless(node.raw))).numbers()), 1)

    def test_mesh_and_ts_actual_payloads_preserve_all_source_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            dummy = Path(directory) / "runner"
            dummy.touch()
            dummy.chmod(0o700)
            for runner, limit in ((MeshRunner(dummy), 1_500_000), (TsRunner(dummy), 4_000_000)):
                seen = []
                def run(argv, **kwargs):
                    is_mesh = runner.name == "mesh"
                    path = Path(argv[1] if is_mesh else argv[argv.index("--input") + 1])
                    out = Path(argv[2] if is_mesh else argv[argv.index("--output") + 1])
                    payload = path.read_bytes()
                    self.assertLessEqual(len(payload), limit)
                    rows = vectors_from_text(payload.decode("utf-8"))
                    for cid, original in rows:
                        self.assertEqual(original.raw.encode("utf-8"),
                                         self.sources[cid].raw.encode("utf-8"), cid)
                        seen.append(cid)
                    if is_mesh:
                        response = {"results": [{"id": cid, "result": {"matched": False}} for cid, _ in rows]}
                    else:
                        response = [{"id": cid, "matched": False} for cid, _ in rows]
                    out.write_text(json.dumps(response))
                    return CompletedProcess(argv, 0)
                with self.subTest(runner=runner.name), patch("runners.subprocess.run", side_effect=run):
                    result = runner.run_cases(self.cases)
                    self.assertEqual(seen, list(self.sources))
                    self.assertEqual(len(result), 933)

    def test_sql_actual_hex_literals_and_conventional_fixture_queries(self):
        with tempfile.TemporaryDirectory() as directory:
            dummy = Path(directory) / "compiler"
            dummy.touch()
            dummy.chmod(0o700)
            runner = SqlRunner(dummy, "http://localhost:8123")
            seen = []
            def decode_hex(groups):
                return tuple(bytes.fromhex(value).decode("utf-8") for value in groups)

            # Deliberately inspect the transport for every vector, even the
            # 28 whose real SQL compiler is expected to refuse them.
            for offset in range(0, len(self.cases), 16):
                batch = self.cases[offset:offset + 16]
                def query(sql, params):
                    tuples = re.findall(r"\(\d+::Int64, unhex\('([0-9a-f]*)'\), "
                                        r"unhex\('([0-9a-f]*)'\), unhex\('([0-9a-f]*)'\),", sql)
                    self.assertEqual(len(tuples), len(batch))
                    for case, raw in zip(batch, tuples):
                        cid = case["id"]
                        self.assertEqual(decode_hex(raw), source_sql(self.sources[cid]), cid)
                        seen.append(cid)
                    return "\n".join(json.dumps({"parser_row_id": i, "matched": False})
                                     for i in range(len(batch)))
                with patch.object(runner, "_query", side_effect=query):
                    self.assertEqual(len(runner._eval_batch(PLAN, batch, "", "")), len(batch))
            self.assertEqual(seen, list(self.sources))

        evaluated, refused = 0, 0
        for vector in self.conventional:
            cid = vector["id"]
            if not vector["sql"]["supported"]:
                with patch.object(verify, "query") as query:
                    plan = {"error": vector["sql"]["refusal_code"] + ": offline refusal control"}
                    self.assertEqual(verify.evaluate("http://localhost:8123", vector, plan), "refused")
                    query.assert_not_called()
                refused += 1
                continue

            def query(url, sql, params, **kwargs):
                match = re.search(r"arrayJoin\(\[\(unhex\('([0-9a-f]*)'\), "
                                  r"unhex\('([0-9a-f]*)'\), unhex\('([0-9a-f]*)'\),", sql)
                self.assertIsNotNone(match)
                self.assertEqual(decode_hex(match.groups()), source_sql(self.sources[cid]), cid)
                return '{"matched":false}'

            # This checks the real SQL query construction, not SQL outputs;
            # existing strict comparator and diagnostics tests are separate.
            with patch.object(verify, "query", side_effect=query), patch.object(verify, "compare_fixture_result") as compare:
                self.assertEqual(verify.evaluate("http://localhost:8123", vector, PLAN), "evaluated")
                compare.assert_called_once_with(vector, {"matched": False})
            evaluated += 1
        self.assertEqual((evaluated, refused), (905, 28))

    def test_golden_reproducer_roundtrip_through_actual_replay_entrypoint(self):
        selected = [case for case in self.cases if case["id"] in {
            "vec_float_json_args_nested_record", "vec_float_json_object_exponent",
            "vec_structured_int64_object_duplicate_last_wins"}]
        self.assertEqual(len(selected), 3)
        for case in selected:
            outputs = {"mesh": {"outcome": "evaluated", "result": {"matched": False}}}
            comparison = compare_case(case, outputs, strict_error_codes=True)
            self.assertFalse(comparison["passed"])
            artifact = format_reproducer(case, comparison, outputs)
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "failure.json"
                replay_out = Path(directory) / "replay.json"
                path.write_text(serialize_report(artifact), encoding="utf-8")
                self.assertEqual(input_json(read_reproducer(path)), self.sources[case["id"]].raw)

                class RecordingRunner:
                    name = "mesh"
                    def run_cases(self, cases):
                        self_outer.assertEqual(len(cases), 1)
                        self_outer.assertEqual(input_json(cases[0]), self_outer.sources[case["id"]].raw)
                        self_outer.assertEqual(sql_input(cases[0]), source_sql(self_outer.sources[case["id"]])[1:])
                        return {case["id"]: outputs["mesh"]}
                self_outer = self
                with patch("cli._build_runners", return_value=([RecordingRunner()], "offline", {})):
                    self.assertEqual(main(["replay", "--strict-error-codes", "--reproducer", str(path),
                                           "--out-file", str(replay_out)]), 1)
                self.assertEqual(input_json(read_reproducer(replay_out)), self.sources[case["id"]].raw)
                # A normalized pre-fix golden artifact cannot prove which
                # lexical record was tested; do not replay it silently.
                del artifact["case"][RAW_INPUT]
                path.write_text(serialize_report(artifact), encoding="utf-8")
                with self.assertRaises(ValidationError):
                    read_reproducer(path)
            with self.assertRaises(ValidationError):
                minimize_case(case, [])


class TransportValidationTests(unittest.TestCase):
    def case(self, raw='{"kind":"object","object":{"v":4.2e1,"v":42.00,"é":"\\u00e9"}}'):
        return {"id": "sample", "spec": {}, "input": loads_lossless(raw), RAW_INPUT: raw}

    def test_metadata_is_strict_and_math_type_bound(self):
        case = self.case()
        self.assertEqual(input_json(case), case[RAW_INPUT])
        equivalent = deepcopy(case)
        equivalent["input"]["object"]["v"] = 42
        self.assertEqual(input_json(equivalent), case[RAW_INPUT])
        for raw in (None, 42, "[]", "{}[]", case[RAW_INPUT] + "{}", '{"kind":"object",}',
                    '{"kind":"object","object":{"v":NaN}}', '{"kind":"object","object":{"v":01}}',
                    '{"kind":"object","k\\u0069nd":"object","object":{"v":42,"é":"é"}}',
                    '{"kind":"object","object":{"v":43,"é":"é"}}',
                    '{"kind":"object","object":{"v":true,"é":"é"}}'):
            with self.subTest(raw=raw):
                stale = {**case, RAW_INPUT: raw}
                for transport in (input_json, sql_input):
                    with self.assertRaises(ValidationError):
                        transport(stale)
                with self.assertRaises(ValidationError):
                    format_reproducer(stale, {}, {})
                with self.assertRaises(ValidationError):
                    minimize_case(stale, [])
                with tempfile.TemporaryDirectory() as directory:
                    path = Path(directory) / "replay.json"
                    path.write_text(dumps_lossless({"case": stale}))
                    with self.assertRaises(ValidationError):
                        read_reproducer(path)
        bool_case = self.case('{"kind":"args","args":[true,{"v":false}]}')
        bool_case[RAW_INPUT] = '{"kind":"args","args":[1,{"v":0}]}'
        with self.assertRaises(ValidationError):
            input_json(bool_case)

    def test_invalid_metadata_rejected_before_runner_or_refusal(self):
        case = self.case() | {"sql": {"supported": False, "refusal_code": "unsupported_json_hole"},
                              RAW_INPUT: '{"kind":"object","object":{"v":true}}'}
        with tempfile.TemporaryDirectory() as directory:
            dummy = Path(directory) / "runner"
            dummy.touch()
            dummy.chmod(0o700)
            for runner in (MeshRunner(dummy), TsRunner(dummy)):
                with patch("runners.subprocess.run") as run, self.assertRaises(ValidationError):
                    runner.run_cases([case])
                run.assert_not_called()
            runner = SqlRunner(dummy, "http://localhost:8123")
            with patch.object(runner, "_compile_specs") as compile_specs, self.assertRaises(ValidationError):
                runner.run_cases([case])
            compile_specs.assert_not_called()
            with patch.object(verify, "query") as query, self.assertRaises(ValidationError):
                verify.evaluate("http://localhost:8123", case, {"error": "unsupported_json_hole: offline"})
            query.assert_not_called()
            path = Path(directory) / "replay.json"
            path.write_text(dumps_lossless({"case": case}))
            with patch("cli._build_runners") as build:
                self.assertEqual(main(["replay", "--reproducer", str(path)]), 2)
                build.assert_not_called()

    def test_source_envelopes_are_complete_and_unique(self):
        case = self.case()
        good = '{"vectors":[{"id":"sample","input":' + case[RAW_INPUT] + '}]}'
        for bad in (
            good + ' false', good[:-1], good.replace('"vectors":', '"vectors":[],"vectors":'),
            good.replace('"id":"sample"', '"id":"sample","i\\u0064":"other"'),
            good.replace('"input":', '"input":{},"input":'),
            good.replace('"kind":"object"', '"kind":"text","kind":"object"'),
            good.replace('"id":"sample"', '"id":"sample","raw_input_json":"{}"'),
            good.replace('42.00', 'Infinity'), '{"vectors":{}}', '{"vectors":[{}]}',
        ):
            with self.subTest(bad=bad), tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "suite.json"
                path.write_bytes(bad.encode("utf-8"))
                with self.assertRaises(ValidationError):
                    load_suite(path)
        for raw in (
            '{"case":{},"case":' + dumps_lossless(case) + '}',
            '{"case":' + dumps_lossless(case)[:-1] + ',"raw_input_json":"{}"}}',
            '{"case":' + dumps_lossless(case) + '} trailing',
            '{"raw_input_json":"{}","case":' + dumps_lossless(case) + '}',
        ):
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "replay.json"
                path.write_text(raw)
                with self.assertRaises(ValidationError):
                    read_reproducer(path)

    def test_exact_utf8_and_wrapper_bytes_count_toward_chunk_limit(self):
        raw = '{"kind":"object","object":{"v":4.2e1,"v":42.00,"é":"' + "é" * 300 + '"}}'
        cases = [self.case(raw) | {"id": str(index)} for index in range(3)]
        single = len(_suite_payload(0, cases[:1]).encode("utf-8"))
        self.assertGreater(single, len(_suite_payload(0, cases[:1])))
        chunks = _chunk_cases(cases, max_cases=3, max_input_bytes=single)
        self.assertEqual([len(chunk) for chunk in chunks], [1, 1, 1])
        for i, chunk in enumerate(chunks):
            self.assertEqual(len(_suite_payload(i, chunk).encode()), single)
        with self.assertRaises(RunnerConfigError):
            _chunk_cases(cases, max_cases=3, max_input_bytes=single - 1)
        # Whitespace counts too, even when the comparison value is tiny.
        gap = self.case('{"kind":"object","object":{"v":' + ' ' * 1000 + '42}}')
        with self.assertRaises(RunnerConfigError):
            _chunk_cases([gap], max_cases=1, max_input_bytes=300)

    def test_generated_payload_reproducer_and_private_fixture_overrides_unchanged(self):
        cases = generate_batch("bind-t216-v3", 0, 20)
        expected = {"schema_version": 1, "suite": "diff-chunk-0000", "context": {},
                    "vectors": [{k: case[k] for k in ("id", "spec", "input", "context")}
                                for case in cases]}
        self.assertEqual(_suite_payload(0, cases), dumps_lossless(expected))
        case = cases[0]
        outputs = {"mesh": {"outcome": "evaluated", "result": {"matched": False}}}
        report = format_reproducer(case, compare_case(case, outputs), outputs)
        self.assertNotIn(RAW_INPUT, report["case"])
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "generated.json"
            path.write_text(serialize_report(report))
            self.assertEqual(input_json(read_reproducer(path)), dumps_lossless(case["input"]))
        with patch("cli.public_minimize_case", return_value=(case, {}, {})) as minimize:
            self.assertEqual(minimize_case(case, []), (case, {}, {}))
            minimize.assert_called_once_with(case, [])
        fixtures = list(verify.fixture_vectors())
        self.assertEqual(len(fixtures), 522)
        for fixture in fixtures:
            self.assertNotIn(RAW_INPUT, fixture)
            if "spec_json" in fixture:
                self.assertEqual(verify.spec_source(fixture), fixture["spec_json"])
            else:
                self.assertEqual(verify.spec_source(fixture), verify.encode(fixture["spec"]))
            if "input" not in fixture:
                self.assertEqual(fixture["id"], "duplicate_spec_literal")
                self.assertFalse(fixture["sql"]["supported"])
                continue
            data = fixture["input"]
            body = data.get("line", "") if data["kind"] == "text" else data.get("body_json", verify.encode(data.get("object")))
            args = data.get("args_json", verify.encode(data.get("args", [])))
            self.assertEqual(sql_input(fixture, encode=verify.encode, private_fixture=True), (body, args))
