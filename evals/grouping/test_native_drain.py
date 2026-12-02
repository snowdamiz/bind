"""Projection/protocol regressions, plus actual compiled replay when supplied."""

import json
import os
import unittest
from pathlib import Path

from evals.grouping.native_drain import finish, prepare, predict, project, unwrap, wire_id


def literal(text):
    return token("literal", text)


def token(kind, text=""):
    return {"kind": kind, "text": text, "space_before": False}


def spans(body, fragments):
    # Only a test fixture helper: explicitly enumerate the intended native
    # token fragments in source order. The replay itself uses Mesh offsets.
    body = body.encode()
    end = 0
    result = []
    for fragment in fragments:
        fragment = fragment.encode()
        start = body.index(fragment, end)
        end = start + len(fragment)
        result.append({"start": start, "stop": end})
    return result


def trace(id_, group, count, envelope, fragments, pattern):
    return {"id": wire_id(id_), "group": group, "count": count, "tracked": True,
            "pattern": pattern, "spans": spans(envelope.body, fragments)}


class ProjectionTests(unittest.TestCase):
    def test_typed_quoted_json_joined_units_unicode_and_literal_marker(self):
        env = unwrap('résumé\u00a0latency=7µs,quoted="a b" payload={"a":"x,y=z"} <*>', "bare")
        fragments = ["résumé", "latency", "=", "7", "µs", ",", "quoted", "=", '"a b"',
                     "payload", "=", '{"a":"x,y=z"}', "<*>"]
        pattern = [literal("résumé"), literal("latency"), literal("="), token("number"), literal("µs"),
                   literal(","), literal("quoted"), literal("="), token("quoted"), literal("payload"),
                   literal("="), token("json"), literal("<*>")]
        row = trace(1, 1, 1, env, fragments, pattern)
        self.assertEqual(project(env, row, pattern),
                         ["résumé", "latency", None, "quoted", None, None, "payload", None, None, None, "<*>"])

    def test_timestamps_with_internal_delimiters_and_prefix(self):
        env = unwrap("2025-01-01T00:00:00Z WARN at Nov  6 14:38:27 done", "prefix")
        pattern = [literal("at"), token("time"), literal("done")]
        row = trace("id", 1, 1, env, ["at", "Nov  6 14:38:27", "done"], pattern)
        self.assertEqual(project(env, row, pattern), [None, None, "at", None, None, None, "done"])
        stamp = "[26/Nov/2026:14:38:27 +0000]"
        env = unwrap(f"é\u00a0at={stamp},done", "bare")
        pattern = [literal("é"), literal("at"), literal("="), token("time"), literal(","), literal("done")]
        row = trace("id", 1, 1, env, ["é", "at", "=", stamp, ",", "done"], pattern)
        self.assertEqual(row["spans"][3], {"start": 7, "stop": 35})
        self.assertEqual(project(env, row, pattern), ["é", "at", None, None, "done"])

    def test_pino_escaped_message_uses_original_byte_spans(self):
        raw = r'{"level":30,"time":123,"pid":5,"hostname":"demo-host","label":"a b","msg":"log \uD83D\uDE80 \"x y\" prefix=7ms end"}'
        env = unwrap(raw, "pino")
        self.assertEqual(env.body, 'log 🚀 "x y" prefix=7ms end')
        fragments = ["log", "🚀", '"x y"', "prefix", "=", "7", "ms", "end"]
        pattern = [literal("log"), token("wildcard"), token("quoted"), literal("prefix"),
                   literal("="), token("number"), literal("ms"), literal("end")]
        row = trace(1, 1, 1, env, fragments, pattern)
        self.assertEqual(project(env, row, pattern),
                         [None, None, None, '"hostname":"demo-host"', None, None, '"msg":"log',
                          None, None, None, "prefix", None, 'end"}'])

    def test_pino_escaped_separator_is_not_a_raw_scorer_boundary(self):
        env = unwrap(r'{"msg":"ready\n12,done"}', "pino")
        pattern = [literal("ready"), token("number"), literal(","), literal("done")]
        row = trace(1, 1, 1, env, ["ready", "12", ",", "done"], pattern)
        self.assertEqual(project(env, row, pattern), [None, 'done"}'])

    def test_pino_duplicates_and_dynamic_envelope_do_not_split_message_scope(self):
        raw = '{"level":30,"time":123,"pid":5,"hostname":"demo-host","hostname":"dynamic","msg":"payload","msg":"job done"}'
        env = unwrap(raw, "pino")
        other = unwrap('{"level":50,"time":124,"pid":14,"hostname":"demo-host","msg":"job done"}', "pino")
        self.assertEqual(env.scope, other.scope)
        self.assertEqual(env.body, other.body)
        pattern = [literal("job"), literal("done")]
        row = trace(1, 1, 1, env, ["job", "done"], pattern)
        self.assertEqual(project(env, row, pattern),
                         [None, None, None, '"hostname":"demo-host"', None, None, '"msg":"job', 'done"}'])

    def test_object_only_keys_not_values_determine_scope(self):
        bare = unwrap('{"b":"a b","a":{"x":2}}', "bare")
        prefix = unwrap('2025-01-01T00:00:00Z TRACE {"a":8,"b":"another"}', "prefix")
        pino = unwrap('{"level":40,"time":123,"pid":42,"hostname":"demo-host","a":9,"b":"a b"}', "pino")
        self.assertEqual(bare.scope, prefix.scope)
        self.assertEqual(bare.scope, pino.scope)
        self.assertNotEqual(bare.scope, unwrap('{"c":1}', "bare").scope)
        for env, expected in ((bare, [None, None, None]), (prefix, [None, None, None, None]),
                              (pino, [None, None, None, '"hostname":"demo-host"', None, None, None])):
            self.assertEqual(env.body, "")
            row = trace(1, 1, 1, env, [], [])
            self.assertEqual(project(env, row, []), expected)

    def test_runtime_receives_only_observed_evidence_and_opaque_ids(self):
        records = [{"id": 1, "body": "job 12", "truth": "do not pass", "template": "also private"},
                   {"id": "1", "body": "job 42", "callsite": "private"},
                   {"id": 2**70, "body": "job 3"}]
        items, _ = prepare(records, "bare")
        self.assertEqual([json.loads(item["id"]) for item in items], [1, "1", 2**70])
        self.assertTrue(all(set(item) == {"id", "body", "scope"} for item in items))
        with self.assertRaises(ValueError):
            prepare(records + [records[0]], "bare")

    def test_final_cluster_pattern_expands_span_for_all_assigned_members(self):
        records = [{"id": "late-id", "body": "worker failed reason=lost lease host=edge"},
                   {"id": 17, "body": "worker failed reason=timeout host=edge"},
                   {"id": "out of order", "body": "standalone"}]
        _, envs = prepare(records, "bare")
        first = envs[wire_id("late-id")]
        second = envs[wire_id(17)]
        third = envs[wire_id("out of order")]
        old = [literal(x) for x in ["worker", "failed", "reason", "=", "lost", "lease", "host", "=", "edge"]]
        final = [literal(x) for x in ["worker", "failed", "reason", "="]] + [token("span")] + [
            literal(x) for x in ["host", "=", "edge"]]
        rows = [trace("late-id", 1, 1, first, [x["text"] for x in old], old),
                trace(17, 1, 2, second,
                      ["worker", "failed", "reason", "=", "timeout", "host", "=", "edge"], final),
                trace("out of order", 2, 1, third, ["standalone"], [literal("standalone")])]
        self.assertEqual(finish(envs, rows), [
            {"id": "late-id", "group": 1, "tokens": ["worker", "failed", "reason", None, None, "host", "edge"]},
            {"id": 17, "group": 1, "tokens": ["worker", "failed", "reason", None, "host", "edge"]},
            {"id": "out of order", "group": 2, "tokens": ["standalone"]}])

    def test_reject_protocol_gaps_bad_spans_and_conflicting_literals(self):
        _, envs = prepare([{"id": 7, "body": "é literal"}], "bare")
        env = envs[wire_id(7)]
        row = trace(7, 5, 1, env, ["é", "literal"], [literal("é"), literal("literal")])
        for bad in ([], [row, row], [{**row, "id": wire_id(8)}], [{**row, "count": 2}],
                    [{**row, "spans": [{"start": 1, "stop": 2}]}],
                    [{**row, "pattern": [literal("é"), literal("wrong")]}],
                    [{**row, "spans": [{"start": 0, "stop": 2}, {"start": 0, "stop": 10}]}],
                    [{**row, "spans": [{"start": 3, "stop": 10}]}],
                    [{**row, "spans": [{"start": 0, "stop": 2}]}]):
            with self.subTest(rows=bad), self.assertRaises(ValueError):
                finish(envs, bad)
        env = unwrap("a,=b", "bare")
        pattern = [literal("a"), literal("b")]
        row = trace(1, 1, 1, env, ["a", "b"], pattern)
        # The scorer drops comma and equals, but the native trace may not.
        with self.assertRaisesRegex(ValueError, "omitted non-whitespace"):
            project(env, row, pattern)

    def test_oversized_singleton_uses_observed_tokens_not_one_synthetic_token(self):
        env = unwrap("a b,c=d", "bare")
        self.assertEqual(project(env, {"tracked": False, "spans": []}, [token("wildcard")]),
                         [None, None, None, None])

    def test_rejected_singletons_cannot_reuse_or_receive_cluster_ids(self):
        _, envs = prepare([{"id": 1, "body": "first"}, {"id": 2, "body": "second"}], "bare")
        wildcard = [token("wildcard")]
        rows = [trace(i, 7, i, envs[wire_id(i)], [body], wildcard)
                for i, body in ((1, "first"), (2, "second"))]
        # These revision counts are contiguous, so a counts-only
        # validator would silently permit the two records to group.
        for tracked in ((False, False), (False, True), (True, False)):
            malformed = [row if keep else {**row, "tracked": False, "spans": []}
                         for row, keep in zip(rows, tracked)]
            with self.subTest(tracked=tracked), self.assertRaisesRegex(ValueError, "untracked singleton cluster ID"):
                finish(envs, malformed)
        distinct = [{**row, "group": i, "count": 1, "tracked": False, "spans": []}
                    for i, row in enumerate(rows, 1)]
        self.assertEqual(finish(envs, distinct), [
            {"id": 1, "group": 1, "tokens": [None]},
            {"id": 2, "group": 2, "tokens": [None]}])


@unittest.skipUnless(os.environ.get("BIND_DRAIN_BINARY"), "set BIND_DRAIN_BINARY to compiled Mesh replay")
class NativeReplayTests(unittest.TestCase):
    def run_records(self, records, profile="bare", **kwargs):
        return predict(Path(os.environ["BIND_DRAIN_BINARY"]), records, profile, **kwargs)

    def test_final_generalization_eviction_and_id_nonreuse(self):
        records = [{"id": "first", "body": "job red completed"},
                   {"id": 19, "body": "job blue completed"}]
        records.extend({"id": i + 100, "body": json.dumps({f"key{i}": 1})} for i in range(256))
        records.append({"id": "again", "body": "job green completed"})
        result = self.run_records(records)
        self.assertEqual(result[0]["group"], result[1]["group"])
        self.assertEqual(result[0]["tokens"], ["job", None, "completed"])
        self.assertEqual(result[1]["tokens"], ["job", None, "completed"])
        self.assertNotEqual(result[-1]["group"], result[0]["group"])
        self.assertEqual(result[-1]["tokens"], ["job", "green", "completed"])

    def test_actual_span_and_masking_provenance(self):
        records = [{"id": 9, "body": "worker stopped reason=lost lease host=edge"},
                   {"id": "x", "body": "worker stopped reason=timeout host=edge"}]
        result = self.run_records(records)
        self.assertEqual(result[0]["group"], result[1]["group"])
        self.assertEqual(result[0]["tokens"], ["worker", "stopped", "reason", None, None, "host", "edge"])
        self.assertEqual(result[1]["tokens"], ["worker", "stopped", "reason", None, "host", "edge"])
        body = 'résumé\u00a0latency=7µs quoted="a b" payload={"a":"x,y=z"} <*>'
        [result] = self.run_records([{"id": 1, "body": body}])
        self.assertEqual(result["tokens"],
                         ["résumé", "latency", None, "quoted", None, None, "payload", None, None, None, "<*>"])
        [result] = self.run_records([{"id": 1, "body": "literal 42 marker"}], mask=False)
        self.assertEqual(result["tokens"], ["literal", "42", "marker"])

    def test_actual_right_aligned_span_and_final_wildcard_preserve_raw_offsets(self):
        bodies = ["forward résumé text using relay east",
                  "forward noisy line with details using relay west",
                  "forward brief using relay north",
                  "forward résumé using relay shadow using relay east"]
        expected = [["forward", None, None, "using", "relay", None],
                    ["forward", None, None, None, None, "using", "relay", None],
                    ["forward", None, "using", "relay", None],
                    ["forward", None, None, None, None, "using", "relay", None]]
        for order in ([0, 1, 2, 3], [2, 1, 0, 3]):
            records = [{"id": i, "body": bodies[i]} for i in order]
            records.append({"id": 4, "body": "forward brief through relay north"})
            result = self.run_records(records)
            self.assertEqual(len({row["group"] for row in result[:-1]}), 1)
            self.assertNotEqual(result[-1]["group"], result[0]["group"])
            self.assertEqual([row["tokens"] for row in result[:-1]], [expected[i] for i in order])
        records = [{"id": i, "body": json.dumps({"msg": body}, separators=(",", ":"))}
                   for i, body in enumerate(bodies)]
        result = self.run_records(records, "pino")
        self.assertEqual(len({row["group"] for row in result}), 1)
        for row, tokens in zip(result, expected):
            self.assertEqual(row["tokens"], ['{"msg":"forward', *tokens[1:]])

    def test_actual_bracketed_apache_dates_mask_and_group_across_profiles(self):
        stamps = ["[26/Nov/2026:14:38:27 +0000]", "[07/Feb/2025:01:02:03 -0500]"]
        bodies = [f"é\u00a0at={stamp},done" for stamp in stamps]
        cases = [
            ("bare", bodies, ["é", "at", None, None, "done"]),
            ("prefix", [f"2025-01-01T00:00:00Z INFO {body}" for body in bodies],
             [None, None, "é", "at", None, None, "done"]),
            ("pino", [json.dumps({"msg": body}, ensure_ascii=False, separators=(",", ":")) for body in bodies],
             ['{"msg":"é', "at", None, None, 'done"}']),
        ]
        for profile, raw, expected in cases:
            with self.subTest(profile=profile):
                result = self.run_records([{"id": i, "body": body} for i, body in enumerate(raw)], profile)
                self.assertEqual(result[0]["group"], result[1]["group"])
                self.assertEqual([row["tokens"] for row in result], [expected, expected])
        [unmasked] = self.run_records([{"id": 1, "body": bodies[0]}], mask=False)
        self.assertEqual(unmasked["tokens"], ["é", "at", "[26/Nov/2026:14:38:27", "+0000]", "done"])
        # With a timestamp at the head, the Time route itself (not
        # generalized literals in a common tail) must support grouping.
        result = self.run_records([{"id": i, "body": f"{stamp} completed"} for i, stamp in enumerate(stamps)])
        self.assertEqual(result[0]["group"], result[1]["group"])
        self.assertEqual(result[0]["tokens"], [None, None, "completed"])

    def test_actual_malformed_bracketed_dates_keep_literal_text(self):
        for body in ("[app]", "[26/Nov/2026:14:38:27 +0000",
                     "[26/Bad/2026:14:38:27 +0000]", "[26/Nov/2026:14:38:27 +000]",
                     "[26/Nov/2026:14:38:27 +0000]suffix", "[26/Nov/2026:24:38:27 +0000]"):
            # A fresh replay prevents ordinary cluster generalization
            # from masquerading as a class mask in this negative test.
            with self.subTest(body=body):
                [result] = self.run_records([{"id": 1, "body": body}])
                self.assertEqual(result["tokens"][0], body.split()[0])

    def test_actual_prefix_pino_object_only_and_escaped_messages(self):
        pino = [
            {"id": 30, "body": r'{"level":30,"time":123,"pid":5,"hostname":"demo-host","msg":"job \"x y\" done"}'},
            {"id": "30", "body": r'{"level":50,"time":124,"pid":6,"hostname":"demo-host","payload":true,"msg":"job \"z z\" done"}'},
            {"id": 9, "body": '{"level":30,"time":123,"pid":5,"hostname":"demo-host","x":3}'},
            {"id": 4, "body": '{"level":50,"time":125,"pid":6,"hostname":"demo-host","x":"different"}'},
            {"id": 1, "body": '{"level":30,"time":123,"pid":5,"hostname":"demo-host","y":3}'},
        ]
        result = self.run_records(pino, "pino")
        self.assertEqual(result[0]["group"], result[1]["group"])
        self.assertEqual(result[2]["group"], result[3]["group"])
        self.assertNotEqual(result[2]["group"], result[4]["group"])
        self.assertNotEqual(result[0]["group"], result[2]["group"])
        self.assertEqual(result[0]["tokens"],
                         [None, None, None, '"hostname":"demo-host"', '"msg":"job', None, None, 'done"}'])
        self.assertEqual(result[2]["tokens"], [None, None, None, '"hostname":"demo-host"', None])
        raw = r'{"msg":"note \uD83D\uDE80 \"a b\" latency=7µs done"}'
        [unicode] = self.run_records([{"id": 2**70, "body": raw}], "pino")
        self.assertEqual(unicode["id"], 2**70)
        self.assertEqual(unicode["tokens"],
                         ['{"msg":"note', r"\uD83D\uDE80", None, None, "latency", None, 'done"}'])
        [separator] = self.run_records([{"id": "line\u2028id", "body": "notice\u2028value=10"}])
        self.assertEqual(separator["id"], "line\u2028id")
        self.assertEqual(separator["tokens"], ["notice", "value", None])
        prefix = [{"id": 2, "body": "2025-01-01T00:00:00Z INFO job 12 done"},
                  {"id": 1, "body": "2025-01-01T00:00:02Z ERROR job 19 done"}]
        result = self.run_records(prefix, "prefix")
        self.assertEqual(result[0]["group"], result[1]["group"])
        self.assertEqual(result[0]["tokens"], [None, None, "job", None, "done"])
        self.assertEqual(result[1]["tokens"], result[0]["tokens"])

    def test_actual_oversized_token_and_body_rejections(self):
        bodies = ["x " * 129, "a" * 4097]
        result = self.run_records([{"id": i, "body": body} for i, body in enumerate(bodies)])
        self.assertNotEqual(result[0]["group"], result[1]["group"])
        self.assertEqual(result[0]["tokens"], [None] * 129)
        self.assertEqual(result[1]["tokens"], [None])
