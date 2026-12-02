import copy
import ipaddress
import json
import random
import subprocess
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path
from uuid import UUID

from evals.grouping.corpus import DEFAULT_CALLSITES, VARIANTS, generate, load_callsites, parse_sites, read_jsonl, write_jsonl, zipf_counts
from evals.grouping.drain import Drain, mask_tokens, predict
from evals.grouping.metrics import score
from evals.grouping.tokens import render, tokenize
from evals.grouping.values import CLASSES, choose_class, value_for

VARIANT = "mined/bare"


def gold(line, template, tokens):
    return {"id": line, "template": template, "tokens": {VARIANT: tokens}}


def guess(line, group, tokens):
    return {"id": line, "group": group, "tokens": tokens}


class MetricTests(unittest.TestCase):
    def setUp(self):
        self.truth = [
            gold(0, "a", ["order", None]), gold(1, "a", ["order", None]),
            gold(2, "b", ["open"]), gold(3, "c", ["close"]),
        ]
        self.perfect = [
            guess(0, 99, ["order", None]), guess(1, 99, ["order", None]),
            guess(2, 11, ["open"]), guess(3, 42, ["close"]),
        ]

    def scores(self, predictions):
        result = score(self.truth, predictions, VARIANT)
        return tuple(result[key] for key in ("GA", "PA", "FGA", "FTA"))

    def test_permuted_ids_and_order_score_perfectly(self):
        self.assertEqual(self.scores(self.perfect[::-1]), (1, 1, 1, 1))

    def test_split_group_costs_every_line_in_group_even_if_parsed_correctly(self):
        split = copy.deepcopy(self.perfect)
        split[1]["group"] = 100
        self.assertEqual(self.scores(split), (0.5, 1, 4 / 7, 4 / 7))

    def test_merge_group_costs_every_line_even_if_parsed_correctly(self):
        merged = copy.deepcopy(self.perfect)
        merged[3]["group"] = 11
        self.assertEqual(self.scores(merged), (0.5, 1, 2 / 5, 2 / 5))

    def test_correct_membership_but_one_wrong_parse_reduces_only_PA_and_FTA(self):
        wrong = copy.deepcopy(self.perfect)
        wrong[0]["tokens"] = ["order", "amber"]
        self.assertEqual(self.scores(wrong), (1, 0.75, 1, 4 / 6))

    def test_parse_accuracy_compares_literals_and_wildcards_at_every_position(self):
        truth = [gold(0, "a", ["<*>", None])]
        self.assertEqual(score(truth, [guess(0, "g", [None, None])], VARIANT)["PA"], 0)
        self.assertEqual(score(truth, [guess(0, "g", ["<*>", "value"])], VARIANT)["FTA"], 0)
        self.assertEqual(score(truth, [guess(0, "g", ["<*>", None])], VARIANT)["PA"], 1)

    def test_variable_length_parsing_is_per_observed_token(self):
        truth = [gold(0, "a", ["note", None]), gold(1, "a", ["note", None, None])]
        result = score(truth, [guess(0, "g", ["note", None]), guess(1, "g", ["note", None])], VARIANT)
        self.assertEqual((result["GA"], result["PA"], result["FGA"], result["FTA"]), (1, 0.5, 1, 0))

    def test_no_exact_group_scores_zero_not_division_error(self):
        result = score(self.truth, [guess(row["id"], 0, []) for row in self.truth], VARIANT)
        self.assertEqual((result["GA"], result["PA"], result["FGA"], result["FTA"]), (0, 0, 0, 0))

    def test_reject_duplicate_missing_or_extra_predictions_and_empty_corpus(self):
        for predictions in (self.perfect[:-1], self.perfect + [self.perfect[0]],
                            self.perfect + [guess(100, 11, ["hello"])]):
            with self.subTest(predictions=predictions), self.assertRaises(ValueError):
                self.scores(predictions)
        with self.assertRaises(ValueError):
            score([], [], VARIANT)
        with self.assertRaises(ValueError):
            score([self.truth[0], self.truth[0]], [self.perfect[0]], VARIANT)


class CorpusTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rows = load_callsites(DEFAULT_CALLSITES)
        cls.corpus = generate(cls.rows, seed=1729, line_count=4000)
        cls.sites = {s.source["site_id"]: s for s in parse_sites(cls.rows)}

    def test_seed_reproduces_corpus_and_zipf_allocates_every_template(self):
        a = generate(self.rows, seed=123, line_count=100)
        b = generate(self.rows[::-1], seed=123, line_count=100)
        self.assertEqual(a, b)
        self.assertNotEqual(a.truth, generate(self.rows, seed=124, line_count=100).truth)
        counts = self.corpus.metadata["template_volumes"]
        self.assertEqual(Counter(row["template"] for row in self.corpus.truth), counts)
        self.assertEqual(sum(counts.values()), 4000)
        ranked = list(counts.values())
        self.assertEqual(ranked, sorted(ranked, reverse=True))
        self.assertGreater(ranked[0], 10 * ranked[-1])
        self.assertEqual(set(zipf_counts(["a", "b", "c"], 3, random.Random(0)).values()), {1})

    def test_all_conditions_align_by_ID_and_do_not_leak_truth(self):
        c = self.corpus
        ids = [row["id"] for row in c.truth]
        self.assertEqual(set(c.inputs), set(VARIANTS))
        self.assertEqual(len(set(ids)), 4000)
        frequent = c.metadata["template_volumes"]
        largest = max(frequent, key=frequent.get)
        largest_ids = [row["id"] for row in c.truth if row["template"] == largest]
        self.assertGreater(max(largest_ids) - min(largest_ids), len(largest_ids))
        for variant, records in c.inputs.items():
            self.assertEqual([row["id"] for row in records], ids)
            for row in records:
                expected_keys = {
                    "sdk": {"id", "body", "tpl", "callsite"},
                    "otel": {"id", "body", "attrs"},
                }.get(variant, {"id", "body"})
                self.assertEqual(set(row), expected_keys)
        for profile in ("bare", "pino", "prefix"):
            self.assertEqual(c.inputs[f"text/{profile}"], c.inputs[f"mined/{profile}"])
        for actual, sdk, otel in zip(c.truth, c.inputs["sdk"], c.inputs["otel"]):
            site = self.sites[actual["callsite"]["site_id"]]
            self.assertEqual(sdk["callsite"]["file"], site.source["path"])
            self.assertEqual(sdk["callsite"]["line"], site.source["line"])
            self.assertEqual(otel["attrs"], {
                "code.file.path": site.source["path"],
                "code.line.number": str(site.source["line"]),
            })
            self.assertEqual(otel["body"], sdk["body"])
            self.assertEqual(sdk["tpl"]["strings"], list(site.strings))
            self.assertEqual(sdk["tpl"]["args"], [actual["fields"][str(n)]["capture"] for n in site.numbers])
            reconstructed = site.strings[0] + "".join(
                actual["fields"][str(n)]["text"] + lit
                for n, lit in zip(site.numbers, site.strings[1:])
            )
            self.assertEqual(sdk["body"], reconstructed)
            self.assertEqual(actual["callsite"]["commit_sha"], site.source["commit_sha"])

    def test_sdk_json_stringify_captures_serialized_strings_not_normalized_objects(self):
        count = 0
        for truth, sdk in zip(self.corpus.truth, self.corpus.inputs["sdk"]):
            site = self.sites[truth["callsite"]["site_id"]]
            if site.source["symbol"] != "Shapes.json":
                continue
            count += 1
            field = truth["fields"]["0"]
            self.assertEqual(field["class"], "json")
            self.assertIsInstance(field["value"], (dict, list))
            self.assertIsInstance(sdk["tpl"]["args"][0], str)
            self.assertEqual(sdk["tpl"]["args"][0], field["capture"])
            self.assertEqual(field["capture"], field["text"])
            self.assertEqual(json.loads(field["capture"]), field["value"])
            self.assertIn(field["text"], sdk["body"])
        self.assertGreater(count, 0)

    def test_formatters_and_token_annotations_match_rendered_bodies(self):
        c = self.corpus
        times = []
        for row, bare, pino, prefix in zip(c.truth, c.inputs["mined/bare"], c.inputs["mined/pino"], c.inputs["mined/prefix"]):
            formatted = json.loads(pino["body"])
            self.assertEqual(formatted["msg"], bare["body"])
            self.assertIsInstance(formatted["time"], int)
            times.append(formatted["time"])
            for key, value in row["payload_captures"].items():
                self.assertEqual(formatted[key], value)
            self.assertEqual(prefix["body"].split(" ", 2)[2], bare["body"])
            for variant, record in (("mined/bare", bare), ("mined/pino", pino), ("mined/prefix", prefix)):
                observed = tokenize(record["body"])
                labeled = row["tokens"][variant]
                self.assertEqual(len(observed), len(labeled))
                self.assertTrue(all(t is None or t == obs for t, obs in zip(labeled, observed)))
        self.assertEqual(times, [1735689600000 + 1000 * i for i in range(4000)])

    def test_every_class_and_literal_collision_are_exercised(self):
        c = self.corpus
        self.assertEqual({value["class"] for row in c.truth for value in row["fields"].values()}, CLASSES)
        injected = 0
        for row in c.truth:
            site = self.sites[row["callsite"]["site_id"]]
            for n in row["injected_collisions"]:
                literal = row["injected_literals"][str(n)]
                self.assertIn(literal, site.next_literals[n])
                self.assertIn(literal, row["fields"][str(n)]["text"])
                injected += 1
        self.assertEqual(injected, c.metadata["collision_target"])
        self.assertEqual(injected, c.metadata["injected_collisions"])
        self.assertEqual(injected, c.metadata["observed_collisions"])
        self.assertAlmostEqual(injected / c.metadata["hole_values"], 0.02, places=3)
        lengths = {len(tokenize(row["fields"]["0"]["text"])) for row in c.truth
                   if "0" in row["fields"] and row["fields"]["0"]["class"] == "rest"}
        self.assertGreater(len(lengths), 1)

    def test_identical_skeletons_share_template_without_losing_callsite(self):
        by_template = {}
        for row in self.corpus.truth:
            by_template.setdefault(row["template"], set()).add(row["callsite"]["site_id"])
        self.assertEqual(len(by_template), 28)
        self.assertEqual(sum(len(s) for s in by_template.values()), 30)
        self.assertEqual(sum(len(s) > 1 for s in by_template.values()), 2)
        self.assertTrue(all(int(site) > 2**53 for site in self.sites))

    def test_minimum_line_budget_covers_every_emitter_not_just_every_template(self):
        with self.assertRaisesRegex(ValueError, "every emitting CallSite"):
            generate(self.rows, line_count=29)
        c = generate(self.rows, line_count=30)
        self.assertEqual(c.metadata["emitted_callsites"], 30)
        self.assertEqual(len({(r["callsite"]["repo_id"], r["callsite"]["site_id"]) for r in c.truth}), 30)
        self.assertEqual(sorted(c.metadata["template_volumes"].values()), [1] * 26 + [2, 2])

    def test_object_only_shapes_are_distinct_and_rendered_in_all_conditions(self):
        fields = [
            {"key": "units", "type_hint": "Int"},
            {"key": "detail", "expr": "JSON.stringify(payload)"},
        ]
        rows = [
            {**self.rows[0], "kind": "object", "skeleton": [], "holes": [], "payload_keys": fields},
            {**self.rows[1], "kind": "object", "skeleton": [], "holes": [], "payload_keys": fields[::-1]},
            {**self.rows[2], "kind": "object", "skeleton": [], "holes": [],
             "payload_keys": [{"key": "status", "type_hint": "String"}]},
        ]
        sites = parse_sites(rows)
        self.assertEqual(sites[0].template, sites[1].template)
        self.assertNotEqual(sites[0].template, sites[2].template)
        c = generate(rows, line_count=9)
        self.assertEqual(c, generate(rows[::-1], line_count=9))
        self.assertEqual(c.metadata["templates"], 2)
        self.assertEqual(c.metadata["emitted_callsites"], 3)
        for i, truth in enumerate(c.truth):
            captured = truth["payload_captures"]
            sdk = c.inputs["sdk"][i]
            # The synthetic SDK interpolation consists of the actual source
            # key spellings and JSON-serialized argument fragments.
            strings = sdk["tpl"]["strings"]
            args = sdk["tpl"]["args"]
            self.assertEqual(len(args), len(captured))
            self.assertTrue(all(isinstance(arg, str) for arg in args))
            self.assertEqual(strings[0] + "".join(a + s for a, s in zip(args, strings[1:])), sdk["body"])
            self.assertEqual(json.loads(sdk["body"]), captured)
            if "detail" in captured:
                self.assertEqual(strings, ['{"detail":', ',"units":', '}'])
                self.assertEqual(json.loads(captured["detail"]), truth["payload_fields"]["detail"])
                self.assertIsInstance(captured["units"], int)
            self.assertEqual(c.inputs["otel"][i]["body"], sdk["body"])
            for condition in ("text", "mined"):
                self.assertEqual(c.inputs[f"{condition}/bare"][i]["body"], sdk["body"])
                self.assertEqual(c.inputs[f"{condition}/prefix"][i]["body"].split(" ", 2)[2], sdk["body"])
                pino = json.loads(c.inputs[f"{condition}/pino"][i]["body"])
                self.assertNotIn("msg", pino)
                self.assertEqual({key: pino[key] for key in captured}, captured)
            for variant in VARIANTS:
                tokens = tokenize(c.inputs[variant][i]["body"])
                labeled = truth["tokens"][variant]
                self.assertEqual(len(labeled), len(tokens))
                self.assertIn(None, labeled)
                self.assertTrue(all(t is None or t == obs for t, obs in zip(labeled, tokens)))

    def test_object_only_without_known_keys_is_rejected(self):
        row = {**self.rows[0], "kind": "object", "skeleton": [], "holes": [], "payload_keys": []}
        with self.assertRaisesRegex(ValueError, "object-only CallSite requires known payload_keys"):
            generate([row], line_count=1)

    def test_reject_invalid_pin_and_unknown_holes(self):
        for bad in ({"commit_sha": "main"}, {"holes": []}, {"site_id": 2**64}):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                generate([{**self.rows[0], **bad}], line_count=2)
        other_commit = {**self.rows[1], "commit_sha": "0" * 40}
        with self.assertRaisesRegex(ValueError, "pinned commit"):
            generate([self.rows[0], other_commit], line_count=2)

    def test_numeric_only_corpus_reports_unattainable_collision_target(self):
        row = next(row for row in self.rows if row["symbol"] == "Shapes.prefixInt")
        c = generate([row], line_count=100)
        self.assertEqual(c.metadata["collision_target"], 2)
        self.assertEqual(c.metadata["injected_collisions"], 0)
        self.assertEqual(c.metadata["eligible_hole_values"], 0)

    def test_repeated_and_noncontiguous_holes_render_with_correct_values(self):
        row = {
            **self.rows[0],
            "skeleton": [{"lit": "value="}, {"hole": 7}, {"lit": " duplicate="}, {"hole": 7}],
            "holes": [{"n": 7, "class_hint": "int"}],
        }
        c = generate([row], line_count=2)
        for truth, sdk in zip(c.truth, c.inputs["sdk"]):
            field = truth["fields"]["7"]
            self.assertEqual(sdk["tpl"]["args"], [field["value"]] * 2)
            self.assertEqual(sdk["body"], f"value={field['text']} duplicate={field['text']}")
            self.assertEqual(truth["tokens"]["sdk"], ["value", None, "duplicate", None])

    def test_repeated_hole_checks_every_following_literal_but_counts_one_value(self):
        row = {
            **self.rows[0],
            "skeleton": [{"hole": 7}, {"lit": " first marker "}, {"hole": 7}, {"lit": "#a#"},
                         {"hole": 7}, {"lit": "a"}],
            "holes": [{"n": 7, "class_hint": "word"}],
        }
        site = parse_sites([row])[0]
        literals = site.next_literals[7]
        self.assertEqual(literals, (" first marker ", "#a#", "a"))
        c = generate([row], seed=1729, line_count=100)
        self.assertEqual(c.metadata["hole_values"], 100)
        self.assertEqual(c.metadata["eligible_hole_values"], 100)
        self.assertEqual(c.metadata["injected_collisions"], 2)
        observed = 0
        occurrence_hits = 0
        second_only_hits = 0
        for truth in c.truth:
            text = truth["fields"]["7"]["text"]
            hits = sum(literal in text for literal in literals)
            observed += bool(hits)
            occurrence_hits += hits
            if truth["injected_collisions"]:
                self.assertEqual(truth["injected_collisions"], [7])
                self.assertEqual(truth["injected_literals"], {"7": "#a#"})
                self.assertIn("#a#", text)
            elif "a" in text:
                self.assertNotIn("#a#", text)
                second_only_hits += 1
        self.assertGreater(second_only_hits, 0)
        self.assertGreater(occurrence_hits, observed)
        self.assertEqual(c.metadata["observed_collisions"], observed)

    def test_unicode_separators_survive_ndjson_input_export_and_cli_score(self):
        rows = [
            {**self.rows[0], "path": "unicode\u2028line\u2029paragraph.ts",
             "skeleton": [{"lit": "before\u2028middle\u2029after"}], "holes": []},
            self.rows[1],
        ]
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as temp:
            out = Path(temp)
            source = out / "source.ndjson"
            write_jsonl(source, rows)
            self.assertEqual(load_callsites(source), rows)
            self.assertIn("\u2028", source.read_text(encoding="utf-8"))
            command = [sys.executable, "-B", "-m", "evals.grouping"]
            subprocess.run(command + ["generate", "--lines", "4", "--callsites", str(source),
                                      "--out", str(out)], check=True, capture_output=True)
            truth_path = out / "truth.jsonl"
            truth = read_jsonl(truth_path)
            self.assertIn(rows[0]["path"], {r["callsite"]["file"] for r in truth})
            self.assertIn("before\u2028middle\u2029after", {r["body"] for r in read_jsonl(out / "sdk.jsonl")})
            pred_path = out / "predictions.jsonl"
            write_jsonl(pred_path, [guess(r["id"], r["template"] + "\u2028\u2029", r["tokens"][VARIANT]) for r in truth])
            result = subprocess.run(command + ["score", "--truth", str(truth_path),
                                                "--predictions", str(pred_path), "--variant", VARIANT],
                                    check=True, capture_output=True, text=True)
            self.assertEqual([json.loads(result.stdout)[k] for k in ("GA", "PA", "FGA", "FTA")], [1] * 4)

    def test_cli_exports_and_scores_external_predictions(self):
        # Tiny on-disk test, under the assigned directory, cleaned on exit.
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as temp:
            out = Path(temp)
            command = [sys.executable, "-B", "-m", "evals.grouping"]
            subprocess.run(command + ["generate", "--lines", "75", "--out", str(out)], check=True, capture_output=True)
            metadata = json.loads((out / "manifest.json").read_text())
            truth = read_jsonl(out / "truth.jsonl")
            predictions = [guess(r["id"], r["template"], r["tokens"][VARIANT]) for r in truth]
            pred_path = out / "predictions.jsonl"
            pred_path.write_text("".join(json.dumps(p) + "\n" for p in predictions))
            self.assertEqual(metadata["lines_per_variant"], 75)
            self.assertEqual(len(load_callsites(out / "callsites.json")), 30)
            for variant in VARIANTS:
                self.assertEqual(len(read_jsonl(out / (variant.replace("/", "-") + ".jsonl"))), 75)
            result = subprocess.run(command + [
                "score", "--truth", str(out / "truth.jsonl"), "--predictions", str(pred_path),
                "--variant", VARIANT,
            ], check=True, capture_output=True, text=True)
            self.assertEqual([json.loads(result.stdout)[k] for k in ("GA", "PA", "FGA", "FTA")], [1] * 4)

    def test_cli_runs_reference_drain_and_exports_real_predictions(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as temp:
            out = Path(temp)
            result = subprocess.run([
                sys.executable, "-B", "-m", "evals.grouping", "run",
                "--lines", "75", "--out", str(out),
            ], check=True, capture_output=True, text=True)
            truth = read_jsonl(out / "truth.jsonl")
            for profile in ("bare", "pino", "prefix"):
                variant = f"mined/{profile}"
                records = read_jsonl(out / f"mined-{profile}.jsonl")
                predictions = read_jsonl(out / f"drain-mined-{profile}.predictions.jsonl")
                self.assertEqual(predictions, predict(records))
                scores = score(truth, predictions, variant)
                printed = next(line for line in result.stdout.splitlines() if line.startswith(variant))
                self.assertEqual(printed.split()[1:5], [f"{scores[k]:.4f}" for k in ("GA", "PA", "FGA", "FTA")])


class TokenAndValueTests(unittest.TestCase):
    def test_truth_spans_preserve_static_repetition_and_delimiters(self):
        text, tokens = render([("copy amber to ", False), ("amber to branch", True), (" to", False)])
        self.assertEqual(text, "copy amber to amber to branch to")
        self.assertEqual(tokens, ["copy", "amber", "to", None, None, None, "to"])
        self.assertEqual(render([("x=", False), ("42", True), ("ms,\u3000<*>", False)])[1], ["x", None, "<*>"])

    def test_class_evidence_precedence_and_value_syntax(self):
        self.assertEqual(choose_class({"class_hint": "uuid", "type_hint": "int"}, None), "uuid")
        self.assertEqual(choose_class({"type_hint": "Int", "expr": "err.message"}, None), "int")
        self.assertEqual(choose_class({"expr": "42"}, None), "int")
        self.assertEqual(choose_class({"expr": "'hello world'"}, None), "rest")
        self.assertEqual(choose_class({"expr": "orderUUID"}, None), "uuid")
        self.assertEqual(choose_class({"expr": "err.message"}, " ended"), "until")
        self.assertEqual(choose_class({"expr": "err.message"}, None), "rest")
        rng = random.Random(11)
        for _ in range(20):
            self.assertEqual(str(UUID(value_for(rng, "uuid", {}).text)).count("-"), 4)
            self.assertIsNotNone(ipaddress.ip_address(value_for(rng, "ip", {}).text))
            self.assertIsInstance(json.loads(value_for(rng, "json", {}).text), (dict, list))
            self.assertIsInstance(json.loads(value_for(rng, "quoted", {}).text), str)
            flag = value_for(rng, "word", {"type_hint": "bool"})
            self.assertEqual(json.loads(flag.text), flag.value)
            self.assertTrue(0 <= value_for(rng, "int", {"type_hint": "UInt8"}).value < 256)
            self.assertTrue(-128 <= value_for(rng, "int", {"type_hint": "Int8"}).value < 128)

    def test_string_annotations_and_literals_win_over_weak_number_json_and_name_hints(self):
        rng = random.Random(12)
        for hole in (
            {"type_hint": "String", "expr": "retryCount"},
            {"type_hint": "string?", "expr": "payloadJson"},
            {"type_hint": "String", "expr": "durationMs"},
            {"type_hint": "String", "expr": "userUUID"},
            {"type_hint": "String", "expr": "true"},
            {"expr": '"count"', "name_hint": "durationMs"},
            {"expr": "'json'", "name_hint": "timestamp"},
            {"expr": '"ip"', "name_hint": "remoteIp"},
            {"expr": '"error"'},
        ):
            with self.subTest(hole=hole):
                self.assertEqual(choose_class(hole, None), "word")
                value = value_for(rng, choose_class(hole, None), hole)
                self.assertIsInstance(value.value, str)
                self.assertIsInstance(value.capture, str)
        self.assertEqual(choose_class({"expr": '"retry count"'}, " ended"), "until")
        self.assertEqual(choose_class({"type_hint": "String", "expr": "error.message"}, None), "rest")
        self.assertEqual(choose_class({"type_hint": "String", "class_hint": "uuid"}, None), "uuid")

    def test_json_lexical_class_has_distinct_native_and_string_captures(self):
        rng = random.Random(13)
        for hole in (
            {"expr": "JSON.stringify(payload)"},
            {"type_hint": "String", "expr": "JSON.stringify(payload)"},
            {"type_hint": "String", "class_hint": "json", "expr": "serialized"},
        ):
            with self.subTest(hole=hole):
                self.assertEqual(choose_class(hole, None), "json")
                value = value_for(rng, "json", hole)
                self.assertIsInstance(value.value, (list, dict))
                self.assertIsInstance(value.capture, str)
                self.assertEqual(value.capture, value.text)
                self.assertEqual(json.loads(value.capture), value.value)
        native = value_for(rng, "json", {"type_hint": "object", "expr": "payload"})
        self.assertIsInstance(native.capture, (list, dict))
        self.assertEqual(native.capture, native.value)
        self.assertEqual(json.loads(native.text), native.value)

    def test_masking_class_tokens_including_multi_token_dates(self):
        self.assertEqual(mask_tokens(tokenize(
            "-42 +1.2e-3 550e8400-e29b-41d4-a716-446655440000 0xABCD 192.0.2.9 "
            "2001:db8::a 2025-03-22T01:02:03Z Jan  5 03:04:05 [05/Jan/2025:03:04:05 +0000] marker"
        )), [None] * 12 + ["marker"])
        self.assertEqual(mask_tokens(["version2", "marker"]), ["version2", "marker"])


class DrainTests(unittest.TestCase):
    def test_reference_baseline_clusters_and_emits_final_template(self):
        records = [{"id": i, "body": s} for i, s in enumerate([
            "request received from amber", "request received from coral", "request ended",
            "request received from elm", "request ended",
        ])]
        predictions = predict(records)
        self.assertEqual(predictions[0]["group"], predictions[1]["group"])
        self.assertEqual(predictions[0]["group"], predictions[3]["group"])
        self.assertNotEqual(predictions[0]["group"], predictions[2]["group"])
        self.assertEqual(predictions[2]["group"], predictions[4]["group"])
        for i in (0, 1, 3):
            self.assertEqual(predictions[i]["tokens"], ["request", "received", "from", None])
        truth = [
            gold(0, "a", ["request", "received", "from", None]),
            gold(1, "a", ["request", "received", "from", None]),
            gold(2, "b", ["request", "ended"]),
            gold(3, "a", ["request", "received", "from", None]),
            gold(4, "b", ["request", "ended"]),
        ]
        result = score(truth, predictions, VARIANT)
        self.assertEqual([result[k] for k in ("GA", "PA", "FGA", "FTA")], [1] * 4)

    def test_mask_before_routing_handles_variable_first_numeric_token(self):
        miner = Drain()
        first = miner.add("0xdead request complete")
        second = miner.add("192.0.2.4 request complete")
        self.assertEqual(first.id, second.id)
        self.assertEqual(first.tokens, [None, "request", "complete"])

    def test_length_routes_separately_and_no_mask_keeps_known_scalar_literal(self):
        miner = Drain(mask=False)
        first = miner.add("request received 42")
        self.assertEqual(first.tokens[-1], "42")
        self.assertNotEqual(first.id, miner.add("request received 42 now").id)

    def test_wildcard_child_handles_overflow_and_search_fallback(self):
        miner = Drain(max_children=2, depth=3)
        first = miner.add("amber connection complete")
        second = miner.add("birch connection complete")
        third = miner.add("coral connection complete")
        self.assertNotEqual(first.id, second.id)
        self.assertEqual(second.id, third.id)
        self.assertEqual(second.tokens, [None, "connection", "complete"])
        self.assertLessEqual(len(miner.roots[3].children), 2)

    def test_short_or_empty_body_does_not_create_duplicate_exact_clusters(self):
        miner = Drain()
        self.assertEqual(miner.add("").id, miner.add("").id)
        self.assertEqual(miner.add("marker").id, miner.add("marker").id)


if __name__ == "__main__":
    unittest.main()
