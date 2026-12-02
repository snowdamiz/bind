"""Focused protocol and comparison regressions; compiled replay is opt-in."""

import json
import os
import subprocess
import unittest
from pathlib import Path

from .compare_brain import (PROFILES, SHUFFLE_SEEDS, cost_scores, parse_timing, permutation,
                            ship_decision, split_sites, summarize, SUMMARY_KEYS)
from .corpus import DEFAULT_CALLSITES, DEFAULT_LINES, generate, load_callsites
from .native_brain import (ARRIVAL_INTERVAL_NS, WINDOW_NS, BrainParameters, decode_assignments,
                           finish_brain, native_env, ndjson, predict, prepare_arrivals, window_layout)


def literal(text, space_before=False):
    return {"kind": "literal", "text": text, "space_before": space_before}


def assignment(item, group, count, pattern=None):
    # Explicit wire fixture only; this is not a miner.
    return {"id": item["id"], "group": group, "count": count, "tracked": True,
            "pattern": pattern if pattern is not None else [literal(item["body"])],
            "spans": [{"start": 0, "stop": len(item["body"].encode())}]}


class ProtocolTests(unittest.TestCase):
    def test_clock_depends_only_on_position_and_preserves_opaque_id(self):
        raw = [
            {"id": 2**70, "body": "one", "seen_ns": 900, "template": "secret"},
            {"id": "1", "body": "two", "observed_ts": 123, "callsite": "private"},
            {"id": 1, "body": "three", "truth": "not input"},
        ]
        items, _ = prepare_arrivals(raw, "bare")
        self.assertEqual([r["seen_ns"] for r in items], [0, ARRIVAL_INTERVAL_NS, 2 * ARRIVAL_INTERVAL_NS])
        self.assertEqual([json.loads(r["id"]) for r in items], [2**70, "1", 1])
        self.assertTrue(all(set(r) == {"id", "body", "scope", "seen_ns"} for r in items))
        reversed_items, _ = prepare_arrivals(list(reversed(raw)), "bare")
        self.assertEqual([r["seen_ns"] for r in reversed_items], [r["seen_ns"] for r in items])
        self.assertEqual([r["id"] for r in reversed_items], [r["id"] for r in reversed(items)])
        with self.assertRaises(ValueError):
            prepare_arrivals(raw + [raw[0]], "bare")

    def test_window_duration_is_fixed_and_default_replay_rolls_over(self):
        items, _ = prepare_arrivals([{"id": index, "body": "same"} for index in range(4000)], "bare")
        membership, counts = window_layout(items)
        self.assertEqual(ARRIVAL_INTERVAL_NS, 25_000_000)
        self.assertEqual(WINDOW_NS, 60_000_000_000)
        self.assertEqual(counts, [2400, 1600])
        self.assertEqual(items[2400]["seen_ns"], WINDOW_NS)
        self.assertEqual(membership["2399"], 0)
        self.assertEqual(membership["2400"], 1)
        self.assertEqual(items[-1]["seen_ns"], 99_975_000_000)
        self.assertEqual(window_layout([]), ({}, []))
        for times in ((-1,), (3, 2), (False,), (2**63,)):
            invalid = [{"id": str(i), "seen_ns": seen} for i, seen in enumerate(times)]
            with self.subTest(times=times), self.assertRaises(ValueError):
                window_layout(invalid)

    def test_boundary_anchors_next_window_at_first_arrival_even_after_gap(self):
        times = [42, WINDOW_NS + 41, WINDOW_NS + 42, 4 * WINDOW_NS, 5 * WINDOW_NS - 1]
        items = [{"id": str(i), "seen_ns": seen} for i, seen in enumerate(times)]
        self.assertEqual(window_layout(items), ({"0": 0, "1": 0, "2": 1, "3": 2, "4": 2}, [2, 1, 2]))

    def test_projection_refuses_cross_window_ids_and_changing_final_pattern(self):
        items, envs = prepare_arrivals([{"id": 1, "body": "word"}, {"id": "1", "body": "word"}], "bare")
        rows = [assignment(items[0], 1, 1), assignment(items[1], 1, 2)]
        self.assertEqual(finish_brain(items, envs, rows), [
            {"id": 1, "group": 1, "tokens": ["word"]},
            {"id": "1", "group": 1, "tokens": ["word"]},
        ])
        wildcard = {"kind": "wildcard", "text": "", "space_before": False}
        with self.assertRaisesRegex(ValueError, "different final patterns"):
            finish_brain(items, envs, [rows[0], {**rows[1], "pattern": [wildcard]}])
        items[1]["seen_ns"] = WINDOW_NS
        with self.assertRaisesRegex(ValueError, "across arrival windows"):
            finish_brain(items, envs, rows)
        self.assertEqual(finish_brain(items, envs, [rows[0], {**rows[1], "group": 2, "count": 1}])[1]["group"], 2)

    def test_projection_rejects_span_and_uses_current_validator(self):
        items, envs = prepare_arrivals([{"id": 1, "body": "word"}], "bare")
        row = assignment(items[0], 1, 1)
        with self.assertRaisesRegex(ValueError, "exact-width"):
            finish_brain(items, envs, [{**row, "pattern": [{"kind": "span", "text": "", "space_before": False}]}])
        for invalid in ([], [row, row], [{**row, "count": 2}], [{**row, "pattern": [literal("wrong")]}]):
            with self.subTest(rows=invalid), self.assertRaises(ValueError):
                finish_brain(items, envs, invalid)

    def test_rejected_message_projection_preserves_only_separate_wrapper_tokens(self):
        message = "x " * 128 + "x"
        for raw, expected in (
            (json.dumps({"msg": message}), ['{"msg":'] + [None] * 129),
            (json.dumps({"msg": message}, separators=(",", ":")), [None] * 129),
        ):
            with self.subTest(raw_prefix=raw[:12]):
                items, envs = prepare_arrivals([{"id": 7, "body": raw}], "pino")
                self.assertEqual(items[0]["body"], message)
                rejected = {
                    "id": items[0]["id"], "group": 1, "count": 1, "tracked": False,
                    "pattern": [{"kind": "wildcard", "text": "", "space_before": False}],
                    "spans": [],
                }
                self.assertEqual(finish_brain(items, envs, [rejected]), [
                    {"id": 7, "group": 1, "tokens": expected},
                ])

    def test_physical_ndjson_and_config(self):
        self.assertEqual(decode_assignments('{"id":"a\u2028b"}\n'), [{"id": "a\u2028b"}])
        for args in ((-1, 2), (101, 2), (75, 1), (75, 2**63), (True, 3), (75, 3.5)):
            with self.subTest(args=args), self.assertRaises(ValueError):
                BrainParameters(*args)


class ComparisonTests(unittest.TestCase):
    def test_repo_disjoint_split_and_paired_clock_across_profiles(self):
        sites = split_sites(load_callsites(DEFAULT_CALLSITES))
        self.assertFalse({r["repo_id"] for r in sites["training"]} & {r["repo_id"] for r in sites["held_out"]})
        self.assertEqual(len(sites["training"]) + len(sites["held_out"]), len(sites["full"]))
        corpus = generate(sites["held_out"], seed=1729, line_count=64)
        orders = []
        for seed in SHUFFLE_SEEDS:
            streams = [permutation(corpus, profile, seed) for profile in PROFILES]
            ids = [item["id"] for item in streams[0][0]]
            times = [item["seen_ns"] for item in streams[0][0]]
            orders.append(tuple(ids))
            for items, _, replay in streams:
                self.assertEqual([item["id"] for item in items], ids)
                self.assertEqual([item["seen_ns"] for item in items], times)
                self.assertEqual(replay["lines_per_window"], [64])
                self.assertEqual(replay["truth_templates_crossing_windows"], 0)
        self.assertEqual(len(set(orders)), 5)

    def test_split_merge_incidence_and_range_are_not_cluster_ratio(self):
        truth = [{"id": 0, "template": "A"}, {"id": 1, "template": "A"}, {"id": 2, "template": "B"}]
        predictions = [{"id": 0, "group": 1}, {"id": 1, "group": 2}, {"id": 2, "group": 2}]
        self.assertEqual(cost_scores(truth, predictions), {
            "jobs_per_template": 1.5, "templates_per_cluster": 1.5, "split_templates": 1, "merged_clusters": 1,
        })
        self.assertEqual(summarize([{key: value for key in SUMMARY_KEYS} for value in [1, 5, 2, 4, 3]])["FGA"],
                         {"median": 3, "min": 1, "max": 5, "range": 4})

    def test_timing_units_and_unavailable_statistics(self):
        self.assertEqual(parse_timing("BIND_NATIVE_TIME 1024 1.5 0.5\n", "linux"), (1048576, 2))
        self.assertEqual(parse_timing("  2.00 real  1.50 user  0.50 sys\n  1048576 maximum resident set size\n",
                                      "darwin"), (1048576, 2))
        with self.assertRaises(RuntimeError):
            parse_timing("unexpected", "linux")

    def fixture_results(self, *, brain_fga=(0.9,) * 5, drain_fga=(0.7,) * 5,
                        brain_jobs=(1,) * 5, drain_jobs=(2,) * 5, rate=200, lines=DEFAULT_LINES):
        # Pure decision fixtures; no prediction or score stand-in.
        rows = []
        for name, profile, mask, seeds in [
            *((name, profile, True, SHUFFLE_SEEDS) for name in ("held_out", "full") for profile in PROFILES),
            ("held_out", "bare", False, (0,)),
        ]:
            runs = {}
            for miner, fgas, jobs in (("brain", brain_fga, brain_jobs), ("drain", drain_fga, drain_jobs)):
                runs[miner] = [
                    {**{key: 1 for key in SUMMARY_KEYS}, "shuffle_seed": seed, "FGA": fgas[index], "lines": lines,
                     "jobs_per_template": jobs[index], "lines_per_second": rate,
                     "meets_standalone_targets": fgas[index] >= 0.60}
                    for index, seed in enumerate(seeds)
                ]
            rows.append({"corpus": name, "profile": profile, "mask": mask, "runs": runs,
                         **{miner: summarize(runs[miner]) for miner in runs}})
        return rows

    def test_switch_requires_every_profile_cost_variation_and_measured_rate(self):
        rows = self.fixture_results()
        self.assertEqual(ship_decision(rows)["ship"], "drain")
        self.assertEqual(ship_decision(rows, 100)["ship"], "drain")
        self.assertEqual(ship_decision(rows, 100, "measured fixture")["ship"], "brain")
        self.assertEqual(ship_decision(rows, 100, "measured fixture", seed=1)["ship"], "drain")
        self.assertEqual(ship_decision(self.fixture_results(lines=1000), 100, "measured fixture")["ship"], "drain")
        self.assertEqual(ship_decision(rows, 201, "measured fixture")["ship"], "drain")
        self.assertEqual(ship_decision(rows[:-1], 100, "measured fixture")["ship"], "drain")
        self.assertEqual(ship_decision([], 100, "measured fixture")["ship"], "drain")
        self.assertEqual(ship_decision(self.fixture_results(brain_fga=(0.6, 0.9, 0.9, 0.9, 0.95)),
                                       100, "measured fixture")["ship"], "drain")
        self.assertEqual(ship_decision(self.fixture_results(brain_fga=(0.74,) * 5),
                                       100, "measured fixture")["ship"], "drain")
        self.assertEqual(ship_decision(self.fixture_results(brain_fga=(0.75,) * 5),
                                       100, "measured fixture")["ship"], "drain")
        self.assertEqual(ship_decision(self.fixture_results(brain_jobs=(1, 1, 1, 1, 3)),
                                       100, "measured fixture")["ship"], "drain")


@unittest.skipUnless(os.environ.get("BIND_BRAIN_BINARY"), "set BIND_BRAIN_BINARY to compiled Mesh Brain replay")
class NativeReplayTests(unittest.TestCase):
    def binary(self):
        return Path(os.environ["BIND_BRAIN_BINARY"]).resolve()

    def replay(self, records, profile="bare", **kwargs):
        return predict(self.binary(), records, profile, **kwargs)

    def direct(self, items):
        return subprocess.run([str(self.binary())], input=ndjson(items), capture_output=True,
                              encoding="utf-8", env=native_env(True, BrainParameters()), timeout=300)

    def test_actual_boundary_and_eof_never_reuse_group_id(self):
        records = [{"id": id_, "body": "job 12 done"} for id_ in (2**70, "1", 1, 9, 12)]
        items, envs = prepare_arrivals(records, "bare")
        for item, seen in zip(items, (42, WINDOW_NS + 41, WINDOW_NS + 42, 4 * WINDOW_NS, 5 * WINDOW_NS - 1)):
            item["seen_ns"] = seen
        proc = self.direct(items)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        predictions = finish_brain(items, envs, decode_assignments(proc.stdout))
        self.assertEqual([row["id"] for row in predictions], [r["id"] for r in records])
        self.assertEqual([row["group"] for row in predictions], [1, 1, 3, 4, 4])
        self.assertTrue(all(row["tokens"] == ["job", None, "done"] for row in predictions))
        empty = self.direct([])
        self.assertEqual(empty.returncode, 0, empty.stderr)
        self.assertEqual(decode_assignments(empty.stdout), [])

    def test_actual_rejects_invalid_arrival_times(self):
        items, _ = prepare_arrivals([{"id": 1, "body": "job"}, {"id": 2, "body": "job"}], "bare")
        for invalid in ([{**items[0], "seen_ns": -1}, items[1]],
                        [{**items[0], "seen_ns": 2}, {**items[1], "seen_ns": 1}],
                        [{k: v for k, v in items[0].items() if k != "seen_ns"}]):
            proc = self.direct(invalid)
            self.assertNotEqual(proc.returncode, 0, proc.stderr)

    def test_actual_current_apache_mask_and_exact_projection_all_profiles(self):
        bodies = ["é\u00a0at=[26/Nov/2026:14:38:27 +0000],done", "é\u00a0at=[07/Feb/2025:01:02:03 -0500],done"]
        cases = (
            ("bare", bodies, ["é", "at", None, None, "done"]),
            ("prefix", [f"2025-01-01T00:00:00Z INFO {body}" for body in bodies],
             [None, None, "é", "at", None, None, "done"]),
            ("pino", [json.dumps({"msg": body}, ensure_ascii=False, separators=(",", ":")) for body in bodies],
             ['{"msg":"é', "at", None, None, 'done"}']),
        )
        for profile, raw, expected in cases:
            with self.subTest(profile=profile):
                result = self.replay([{"id": i, "body": body} for i, body in enumerate(raw)], profile)
                self.assertEqual(result[0]["group"], result[1]["group"])
                self.assertEqual([r["tokens"] for r in result], [expected, expected])
        [plain] = self.replay([{"id": 0, "body": bodies[0]}], mask=False)
        self.assertEqual(plain["tokens"], ["é", "at", "[26/Nov/2026:14:38:27", "+0000]", "done"])

    def test_actual_scope_width_empty_and_rejected_singletons(self):
        records = [
            {"id": 1, "body": r'{"msg":"job \"a b\" done"}'},
            {"id": 2, "body": r'{"msg":"job \"c d\" done"}'},
            {"id": 3, "body": '{"msg":"job red extra done"}'},
            {"id": 4, "body": '{"x":1}'},
            {"id": 5, "body": '{"x":2}'},
            {"id": 6, "body": '{"z":1}'},
            {"id": 7, "body": json.dumps({"msg": "x " * 128 + "x"})},
            {"id": 8, "body": json.dumps({"msg": "x " * 128 + "x"})},
        ]
        items, envs = prepare_arrivals(records, "pino")
        proc = self.direct(items)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        assignments = decode_assignments(proc.stdout)
        result = finish_brain(items, envs, assignments)
        groups = [row["group"] for row in result]
        self.assertEqual(groups[0], groups[1])
        self.assertNotEqual(groups[0], groups[2])
        self.assertEqual(groups[3], groups[4])
        self.assertNotEqual(groups[3], groups[5])
        self.assertEqual(len(set(groups)), 6)
        self.assertEqual(result[0]["tokens"], ['{"msg":"job', None, None, 'done"}'])
        self.assertEqual(result[3]["tokens"], [None])
        # The default JSON separator leaves the key outside the message
        # value as a separate static scorer token. Every message token
        # must still be dynamic for each independent untracked singleton.
        for row in result[6:]:
            self.assertEqual(row["tokens"], ['{"msg":'] + [None] * 129)
        by_id = {row["id"]: row for row in assignments}
        for item in items[6:]:
            rejected = by_id[item["id"]]
            self.assertFalse(rejected["tracked"])
            self.assertEqual(rejected["spans"], [])


if __name__ == "__main__":
    unittest.main()
