"""Synthetic receipt metadata controls; these are not execution evidence."""
import json
from pathlib import Path
import tempfile
import unittest

from aggregate_receipts import aggregate, STARTS, SHARD_SIZE
from scenarios import CASES, CONTROLS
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
                missing_coverage=[], missing_profiles=[])
            self.receipts[start] = record
            self.write(f"seed-{start}.txt", record)
        named = self.receipt("named", schedules=len(CASES), checkpoints=len(CASES),
                             cases=[{"case": name, "checkpoints": 1} for name in CASES])
        controls = self.receipt("controls", controls=len(CONTROLS),
                               detections=[{"defect": name} for name in CONTROLS])
        self.write("named-controls.txt", named, controls)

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


if __name__ == "__main__":
    unittest.main()
