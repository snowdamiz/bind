"""Offline tests of the recovered harness only; no ClickHouse or Docker required."""
from __future__ import annotations

from datetime import date
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from ch_http import CHClient, ClickHouseError, fixture_anchor_date
from witness_04_slot_vs_map_equiv import compare_rows, run_timed

HERE = Path(__file__).resolve().parent
MIGRATIONS = HERE.parents[1] / "db/migrations/clickhouse"


class DryPlanTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="bind-storage-offline-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.called = self.root / "docker-called"
        self.out_dir = self.root / "not-created"
        docker = self.root / "docker"
        docker.write_text(f'#!/bin/sh\ntouch "{self.called}"\nexit 99\n')
        docker.chmod(0o755)
        self.env = {
            **os.environ, "PATH": f"{self.root}:{os.environ['PATH']}",
            "GOTOOLCHAIN": "local", "GOWORK": "off", "GOPROXY": "off", "GOSUMDB": "off",
        }

    def runner(self, *args):
        result = subprocess.run(["bash", str(HERE / "run_spike.sh"), *args],
                                env=self.env, text=True, capture_output=True, timeout=120)
        self.assertFalse(self.called.exists(), "offline runner touched Docker")
        self.assertFalse(self.out_dir.exists(), "offline runner wrote reports/data")
        return result

    def test_full_plan_is_offline_and_lists_canonical_migrations(self):
        result = self.runner("--raw-gb", "100", "--anchor-utc", "2026-11-26",
                             "--out-dir", str(self.out_dir))
        self.assertEqual(result.returncode, 0, result.stderr)
        report, _ = json.JSONDecoder().raw_decode(result.stdout)
        self.assertEqual(report["status"], "planned_only")
        self.assertEqual(report["scale_100gb"], "pending")
        self.assertEqual(report["plan"]["rows_per_base_table"], 343_200_000)
        self.assertEqual(report["plan"]["anchor_utc"], "2026-11-26")
        expected = sorted(path.name for path in MIGRATIONS.glob("*.sql"))
        self.assertTrue(expected)
        files = [line.strip() for line in result.stdout.splitlines()
                 if line.startswith("  202") and line.endswith(".sql")]
        self.assertEqual(files, expected)
        self.assertIn("PLANNED ONLY", result.stdout)
        self.assertLess(len(result.stdout), 32_000)

    def test_missing_opt_in_parameters_and_invalid_bounds_fail_before_docker(self):
        for flags in (("--execute",), ("--execute", "--dry-run", "--raw-gb", "1"),
                      ("--raw-gb", "101"), ("--workers", "0"), ("--raw-gb",)):
            with self.subTest(flags=flags):
                self.assertNotEqual(self.runner(*flags,).returncode, 0)

    def test_disk_guard_refuses_execution_before_docker(self):
        result = self.runner("--execute", "--raw-gb", "1", "--min-free-gb", "1000000000",
                             "--out-dir", str(self.out_dir))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("DISK GUARD REFUSED RUN", result.stderr)

    def test_direct_go_default_dry_ignores_url_and_does_not_write_output(self):
        result = subprocess.run(
            ["go", "run", ".", "--url", "http://unused.invalid", "--out-json", str(self.out_dir)],
            cwd=HERE / "bench", env=self.env, text=True, capture_output=True, timeout=120)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["status"], "planned_only")
        self.assertFalse(self.out_dir.exists())


class MeasurementTests(unittest.TestCase):
    def test_fixture_anchor_matches_recorded_date(self):
        with patch.dict(os.environ, {"BIND_STORAGE_ANCHOR_DATE": "2026-11-26"}):
            self.assertEqual(fixture_anchor_date(), date(2026, 11, 26))
        with patch.dict(os.environ, {"BIND_STORAGE_ANCHOR_DATE": "2026-11-99"}):
            with self.assertRaises(ValueError):
                fixture_anchor_date()

    def test_json_response_must_correlate_and_be_successful(self):
        ch = CHClient("http://unused.invalid")
        ids = []

        def reply(sql, *, params, **kwargs):
            self.assertTrue(sql.endswith(" FORMAT JSON"))
            self.assertEqual(params["wait_end_of_query"], 1)
            query_id = params["query_id"]
            ids.append(query_id)
            return 200, '{"data":[{"n":"10"}]}', {"X-ClickHouse-Query-Id": query_id}

        with patch.object(ch, "raw", side_effect=reply):
            first = ch.query_json("SELECT 10 AS n")
            second = ch.query_json("SELECT 10 AS n")
        self.assertNotEqual(ids[0], ids[1])
        self.assertEqual(first["query_id"], ids[0])
        self.assertEqual(second["query_id"], ids[1])
        with patch.object(ch, "raw", return_value=(200, '{"data":[]}', {})):
            with self.assertRaisesRegex(RuntimeError, "Uncorrelated"):
                ch.query_json("SELECT 10 AS n")

        def exception(sql, *, params, **kwargs):
            return 200, "exception", {
                "X-ClickHouse-Query-Id": params["query_id"],
                "X-ClickHouse-Exception-Code": "42",
            }

        with patch.object(ch, "raw", side_effect=exception):
            with self.assertRaises(ClickHouseError):
                ch.query_json("SELECT 10 AS n")

    def test_timed_witness_checks_each_result_and_reports_median_sample(self):
        ch = CHClient("http://unused.invalid")
        def result(i, n=10):
            return {"query_id": f"q{i}", "data": [{"n": n}],
                    "statistics": {"bytes_read": 100+i, "rows_read": 10}}

        with patch.object(ch, "query_json", side_effect=[result(i) for i in range(4)]):
            with patch("witness_04_slot_vs_map_equiv.time.perf_counter", side_effect=[0, 3, 4, 6, 7, 8]):
                timed = run_timed(ch, "SELECT 10 AS n", runs=3)
        self.assertEqual(timed["median_query_id"], "q2")
        self.assertEqual(timed["bytes_read"], 102)
        self.assertEqual(timed["median_ms"], 2000)
        with patch.object(ch, "query_json", side_effect=[result(0), result(1, 11)]):
            with self.assertRaises(AssertionError):
                run_timed(ch, "SELECT 10 AS n", runs=1)
        with self.assertRaises(AssertionError):
            compare_rows([{"n": 10.0}], [{"n": 10.000000001}], "mismatch")


if __name__ == "__main__":
    unittest.main()
