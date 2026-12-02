"""Synthetic receipt metadata controls; these are not execution evidence."""
from copy import deepcopy
import json
from pathlib import Path
import tempfile
import unittest

from aggregate_receipts import aggregate, STARTS, SHARD_SIZE
from scenarios import BLOCKED_CASES, CASES, CONTROLS
from verify import CRITICAL_COVERAGE, REQUIRED_PROFILES, SOURCE_FILES


class ReceiptChecks(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.commit, self.mesh = "a" * 40, "b" * 40
        self.source = {name: "c" * 64 for name in SOURCE_FILES}
        self.python = "3.12.3"
        self.receipts = {}
        for start in STARTS:
            record = self.receipt("campaign", start=start, stop=start + SHARD_SIZE,
                schedules=SHARD_SIZE, checkpoints=SHARD_SIZE * 10,
                profiles={str(i): 1 if i else SHARD_SIZE - len(REQUIRED_PROFILES) + 1
                          for i in REQUIRED_PROFILES},
                coverage={name: 1 for name in CRITICAL_COVERAGE},
                critical_coverage=sorted(CRITICAL_COVERAGE), required_profiles=sorted(REQUIRED_PROFILES),
                missing_coverage=[], missing_profiles=[],
                outcomes={"drained": SHARD_SIZE - 2, "metadata-blocked": 1, "privacy-blocked": 1})
            self.receipts[start] = record
            self.write(f"seed-{start}.txt", record)
        self.named = self.receipt("named", schedules=len(CASES), checkpoints=len(CASES),
                                  cases=[{"case": name, "checkpoints": 1,
                                          "outcome": f"{BLOCKED_CASES[name]}-blocked" if name in BLOCKED_CASES else "drained"}
                                         for name in CASES])
        self.controls = self.receipt("controls", controls=len(CONTROLS),
            detections=[{"defect": name, "case": case, "invariant": invariant,
                         "expected_invariant": invariant, "detail": detail,
                         "expected_detail_prefix": detail, "checkpoint": checkpoint}
                        for name, (case, invariant, detail, checkpoint) in CONTROLS.items()],
            baseline_schedules=sorted({case[0] for case in CONTROLS.values()}))
        self.write("named-controls.txt", self.named, self.controls)

    def receipt(self, kind, **fields):
        return {"kind": kind, "status": "pass", "schema_version": 1, "python": self.python,
                "source_sha256": self.source, **fields}

    def write(self, name, *records, provenance=None):
        p = provenance or (self.commit, self.mesh, f"Python {self.python}")
        (self.root / name).write_text("\n".join([*p, *("RECEIPT " + json.dumps(x) for x in records), "PASS test fixture"]) + "\n")

    def read(self):
        return aggregate(self.root, self.commit, self.mesh, self.source)

    def test_four_complete_shards(self):
        self.assertEqual(self.read()["schedules"], 1_000_000)

    def test_bad_interval_coverage_source_or_verdict(self):
        original = self.receipts[0]
        for mutation in ({"stop": SHARD_SIZE - 1}, {"status": "fail"},
                         {"source_sha256": {}}, {"coverage": {}},
                         {"profiles": {"0": SHARD_SIZE}}, {"missing_coverage": ["x"]}):
            with self.subTest(mutation=mutation):
                self.write("seed-0.txt", {**original, **mutation})
                with self.assertRaises(ValueError):
                    self.read()
        self.write("seed-0.txt", original)
        self.assertEqual(self.read()["schedules"], 1_000_000)

    def test_mismatched_revision_or_duplicate_receipt(self):
        self.write("seed-0.txt", self.receipts[0],
                   provenance=("different", self.mesh, f"Python {self.python}"))
        with self.assertRaises(ValueError):
            self.read()
        self.write("seed-0.txt", self.receipts[0], self.receipts[0])
        with self.assertRaises(ValueError):
            self.read()

    def test_shard_counts_must_be_integers_and_possible(self):
        original = self.receipts[0]
        # Include a later shard, so a high total across the four shards
        # cannot make an individual undercount pass.
        start = STARTS[1]
        for mutation in ({"schema_version": True}, {"start": float(start)},
                         {"stop": float(start + SHARD_SIZE)}, {"schedules": float(SHARD_SIZE)},
                         {"checkpoints": SHARD_SIZE - 1}, {"checkpoints": True},
                         {"checkpoints": float(SHARD_SIZE)},
                         {"required_profiles": [False, *sorted(REQUIRED_PROFILES - {0})]}):
            with self.subTest(mutation=mutation):
                self.write(f"seed-{start}.txt", {**self.receipts[start], **mutation})
                with self.assertRaises(ValueError):
                    self.read()
        self.write(f"seed-{start}.txt", self.receipts[start])
        self.write("seed-0.txt", {**original, "start": False, "checkpoints": SHARD_SIZE})
        with self.assertRaises(ValueError):
            self.read()
        self.write("seed-0.txt", {**original, "checkpoints": SHARD_SIZE})
        self.assertEqual(self.read()["schedules"], 1_000_000)

    def test_coverage_counts_bounded_including_noncritical(self):
        original = self.receipts[0]
        critical = next(iter(sorted(CRITICAL_COVERAGE)))
        for key, counts in ((critical, (0, -1, True, 1.0, SHARD_SIZE + 1)),
                            ("optional", (-1, False, 0.0, SHARD_SIZE + 1))):
            for value in counts:
                with self.subTest(key=key, value=value):
                    record = {**original, "coverage": {**original["coverage"], key: value}}
                    self.write("seed-0.txt", record)
                    with self.assertRaises(ValueError):
                        self.read()
        self.write("seed-0.txt", {**original, "coverage": {
            **original["coverage"], critical: SHARD_SIZE, "optional": 0}})
        self.assertEqual(self.read()["coverage"][critical], SHARD_SIZE + 3)

    def test_profile_counts_exact_even_when_total_matches(self):
        original = self.receipts[0]
        for value in (True, 1.0, 0, -1, SHARD_SIZE + 1):
            with self.subTest(value=value):
                counts = original["profiles"].copy()
                # Keep the arithmetic sum equal to the interval size.
                counts["0"] += counts["1"] - value
                counts["1"] = value
                self.write("seed-0.txt", {**original, "profiles": counts})
                with self.assertRaises(ValueError):
                    self.read()
        noncanonical = original["profiles"].copy()
        noncanonical["01"] = noncanonical.pop("1")
        self.write("seed-0.txt", {**original, "profiles": noncanonical})
        with self.assertRaises(ValueError):
            self.read()

    def test_interruption_counts_bounded(self):
        for value in (-1, True, 1.0, SHARD_SIZE + 1):
            with self.subTest(value=value):
                self.write("seed-0.txt", {**self.receipts[0], "interruptions": [
                    {"boundary": "claim", "fault": "crash", "schedules": value}]})
                with self.assertRaises(ValueError):
                    self.read()

    def test_blocked_schedules_cannot_be_reported_as_drained(self):
        original = self.receipts[0]
        self.write("seed-0.txt", {**original, "outcomes": {
            "drained": SHARD_SIZE, "metadata-blocked": 0, "privacy-blocked": 0}})
        with self.assertRaises(ValueError):
            self.read()
        self.write("seed-0.txt", original)
        named = deepcopy(self.named)
        next(case for case in named["cases"] if case["case"] in BLOCKED_CASES)["outcome"] = "drained"
        self.write("named-controls.txt", named, self.controls)
        with self.assertRaises(ValueError):
            self.read()

    def test_named_counts_must_be_positive_integers(self):
        for value in (0, -1, True, 1.0):
            with self.subTest(value=value):
                named = deepcopy(self.named)
                named["cases"][0]["checkpoints"] = value
                if type(value) is int:
                    # Keep the total both exact and >= schedules.
                    named["cases"][1]["checkpoints"] += 1 - value
                self.write("named-controls.txt", named, self.controls)
                with self.assertRaises(ValueError):
                    self.read()
        for field in ("schedules", "checkpoints"):
            with self.subTest(field=field):
                self.write("named-controls.txt",
                           {**self.named, field: float(self.named[field])}, self.controls)
                with self.assertRaises(ValueError):
                    self.read()

    def test_control_detections_must_match_definitions(self):
        # An I1 control tests True vs 1 equality as well as mismatched values.
        index = next(i for i, x in enumerate(self.controls["detections"]) if x["invariant"] == 1)
        original = self.controls["detections"][index]
        for mutation in ({"case": next(name for name in CASES if name != original["case"])},
                         {"invariant": 2}, {"invariant": True}, {"invariant": 1.0},
                         {"expected_invariant": 2}, {"expected_invariant": True},
                         {"expected_invariant": 1.0}, {"expected_detail_prefix": ""},
                         {"detail": "unrelated violation"},
                         {"expected_detail_prefix": "forged", "detail": "forged"},
                         {"checkpoint": 0}, {"checkpoint": -1}, {"checkpoint": True},
                         {"checkpoint": original["checkpoint"] + 1},
                         {"checkpoint": float(original["checkpoint"])}):
            with self.subTest(mutation=mutation):
                controls = deepcopy(self.controls)
                controls["detections"][index].update(mutation)
                self.write("named-controls.txt", self.named, controls)
                with self.assertRaises(ValueError):
                    self.read()
        for field in ("checkpoint", "case", "invariant", "expected_invariant",
                      "detail", "expected_detail_prefix"):
            with self.subTest(missing=field):
                controls = deepcopy(self.controls)
                del controls["detections"][index][field]
                self.write("named-controls.txt", self.named, controls)
                with self.assertRaises(ValueError):
                    self.read()
        for mutation in ({"controls": float(len(CONTROLS))}, {"baseline_schedules": []}):
            with self.subTest(mutation=mutation):
                self.write("named-controls.txt", self.named, {**self.controls, **mutation})
                with self.assertRaises(ValueError):
                    self.read()
        controls = deepcopy(self.controls)
        controls["detections"][index]["detail"] += " optional dynamic suffix"
        self.write("named-controls.txt", self.named, controls)
        self.assertEqual(self.read()["controls"], len(CONTROLS))


if __name__ == "__main__":
    unittest.main()
