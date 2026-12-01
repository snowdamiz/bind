"""Small host-side regressions for the runner; not matcher throughput evidence."""

from contextlib import redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import run


class RunnerTests(unittest.TestCase):
    def test_original_catalog_and_selected_rows(self):
        catalog = list(run.template_rows())
        self.assertEqual(len(catalog), 500)
        self.assertEqual(catalog[0], "1\torders worker0 route0 order @word result @int\n")
        self.assertEqual(catalog[-1], "500\torders worker9 route9 order @word message @until status @int done\n")
        self.assertEqual(run.generate_line(0), (
            "orders worker8 route7 order=ord_613021 result=+250489",
            "391\ts:ord_613021\ti:250489", 391))
        self.assertEqual(run.generate_line(1), (
            "orders worker2 route8 order=ord_644358\tmessage=retry after peer timeout status=200 done",
            "415\ts:ord_644358\ts:retry after peer timeout\ti:200", 415))
        self.assertEqual(run.generate_line(3), (
            "orders worker2 route9 order=ord_707032 result=113285.5",
            "462\ts:ord_707032\tf:113285.5", 462))

    def test_small_smoke_keeps_catalog_and_all_workload_variants(self):
        with tempfile.TemporaryDirectory() as temp, redirect_stdout(io.StringIO()):
            directory = Path(temp)
            manifest = run.generate_corpus(directory, smoke=True)
            self.assertEqual(sorted(p.name for p in directory.iterdir()), ["0.log", "0.tsv", "templates.tsv"])
            self.assertEqual(len((directory / "templates.tsv").read_text().splitlines()), 500)
            gold = (directory / "0.tsv").read_bytes()
            rows = gold.decode().splitlines()
            self.assertEqual(len(rows), 100)
            self.assertEqual(len((directory / "0.log").read_bytes().splitlines()), 100)
            self.assertEqual(manifest, [(99, 1, hashlib.sha256(gold).hexdigest())])
            self.assertEqual({(int(row.split("\t")[0]) - 1) % 5 for row in rows if row != "-"}, set(range(5)))

    def result(self, label="production", hits=99, misses=1, errors=0, nanos=1000, digest="a" * 64, rc=0):
        return subprocess.CompletedProcess([], rc, f"{label} 100 {hits} {misses} {errors} {nanos} {digest}\n", "")

    def test_exact_manifest_and_executable_label_are_required(self):
        expected = (99, 1, "a" * 64)
        self.assertEqual(run.checked_shard(self.result(), "production", 0, expected),
                         (100, 99, 1, 1000, "a" * 64))
        for result in (
            self.result(label="simple"), self.result(errors=1), self.result(hits=98, misses=2),
            self.result(digest="b" * 64), self.result(digest="not-a-digest"),
            self.result(nanos=0), self.result(rc=1),
        ):
            with self.subTest(result=result), self.assertRaises(ValueError):
                run.checked_shard(result, "production", 0, expected)

    def test_negative_control_demands_real_mismatch_and_restores_manifest(self):
        with tempfile.TemporaryDirectory() as temp, redirect_stdout(io.StringIO()):
            directory = Path(temp)
            manifest = run.generate_corpus(directory, smoke=True)
            original = (directory / "0.tsv").read_bytes()
            digest = manifest[0][2]

            def corrupted_result(*args):
                altered = (directory / "0.tsv").read_bytes()
                self.assertNotEqual(altered, original)
                differences = [(a, b) for a, b in zip(original.splitlines(), altered.splitlines()) if a != b]
                self.assertEqual(len(differences), 1)
                before, after = differences[0]
                self.assertEqual(before.split(b"\t")[:-1], after.split(b"\t")[:-1])
                self.assertEqual(int(after.split(b"\ti:")[-1]), int(before.split(b"\ti:")[-1]) + 1)
                return self.result(errors=1, digest=digest)

            with patch.object(run, "run_shard", side_effect=corrupted_result):
                run.negative_control("binary", directory, manifest, "production", None)
            self.assertEqual((directory / "0.tsv").read_bytes(), original)
            with patch.object(run, "run_shard", return_value=self.result(digest=digest)):
                with self.assertRaisesRegex(ValueError, "negative control"):
                    run.negative_control("binary", directory, manifest, "production", None)
            self.assertEqual((directory / "0.tsv").read_bytes(), original)

    def test_five_round_median_fails_explicitly_and_baseline_cannot_qualify(self):
        cases = [
            ("production", [40_000, 49_999, 49_999, 75_000, 90_000], True, False, 1, "gate=fail"),
            ("production", [40_000, 49_999, 50_000, 75_000, 90_000], True, False, 0, "gate=pass"),
            ("simple", [60_000] * 5, True, False, 0, "gate=baseline-only"),
            ("simple", [23_844] * 5, True, False, 1, "single_core_threshold=fail"),
            ("production", [60_000] * 5, False, False, 1, "gate=environment-only"),
            ("production", [60_000], True, False, 0, "gate=development-only"),
            ("production", [60_000], True, True, 0, "gate=development-only"),
        ]
        for implementation, rates, environment, smoke, status, marker in cases:
            with self.subTest(implementation=implementation, rates=rates, environment=environment):
                out = io.StringIO()
                self.assertEqual(status, self.verdict_output(out, implementation, rates, environment, smoke))
                self.assertIn(marker, out.getvalue())
                if marker != "gate=pass":
                    self.assertNotIn("gate=pass", out.getvalue())

    @staticmethod
    def verdict_output(out, *args):
        with redirect_stdout(out):
            return run.verdict(*args)

    @unittest.skipUnless(sys.platform == "linux", "Linux affinity is the qualification environment")
    def test_child_limits_really_pin_process_to_one_cpu(self):
        cpu = min(os.sched_getaffinity(0))
        output = subprocess.check_output([
            sys.executable, "-B", "-c",
            "import json, os, resource; print(json.dumps([sorted(os.sched_getaffinity(0)), "
            "resource.getrlimit(resource.RLIMIT_AS)]))",
        ], preexec_fn=lambda: run.child_limits(cpu), text=True)
        self.assertEqual(json.loads(output), [[cpu], [run.ADDRESS_SPACE, run.ADDRESS_SPACE]])
        # The parent must retain its own affinity mask.
        self.assertIn(cpu, os.sched_getaffinity(0))


if __name__ == "__main__":
    unittest.main()
