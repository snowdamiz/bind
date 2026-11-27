#!/usr/bin/env python3
"""Verify one seven-day field statistics aggregate per scoped event read."""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
import uuid

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
STORAGE = ROOT / "evals/storage"
sys.path.insert(0, str(STORAGE))
from ch_http import CHClient


def verify(ch, role="bind_field_stats_role"):
    assert ch.execute("SELECT version()") == "26.3.72.6"
    ch.execute(f"CREATE USER fixture_stats IDENTIFIED WITH no_password DEFAULT ROLE {role}")
    ch.execute("CREATE USER fixture_stats_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    base = int(time.time()) - 90
    minimum = 9_007_199_254_740_993
    maximum = 9_007_199_254_741_299
    secret = "local-synthetic-value-not-for-statistics"

    def row(index, *, seq=None, offset=None, **updates):
        ts = datetime.fromtimestamp(base + (index if offset is None else offset), timezone.utc)
        when = ts.strftime("%Y-%m-%d %H:%M:%S")
        entry = dict(project_id=1, event_id=1, template_id=10, parser_version=1,
                     ts=when, ingest_ts=when, retention_days=396, rec_seq=index + 1 if seq is None else seq,
                     s01=f"cat{index % 20:02}", s02=f"distinct{index:02}", s03=secret,
                     actor="synthetic-owner" if index < 10 else "",
                     i01=None if index == 5 else minimum + index)
        return entry | updates

    kept = [row(index) for index in range(20)]
    kept[0]["extra"] = {"fld_ratio": "nan"}
    kept[1]["extra"] = {"fld_ratio": "2.5"}
    rows = kept + [
        row(19, seq=990, i01=1, s01="superseded"),
        row(20, seq=990, gen=3, parser_version=2, i01=1,
            extra={"fld_amount": str(maximum), "fld_ratio": "3.5"}),
        row(20, seq=991, i01=1, s01="erased"),
        row(20, seq=992, gen=2, i01=1, s01="pending"),
        row(20, seq=993, gen=4, i01=1, s01="unpublished"),
        row(20, seq=994, project_id=2, i01=1, s01="foreign"),
        row(20, seq=995, event_id=2, i01=1, s01="other-event"),
        row(20, seq=996, offset=-8 * 86_400, i01=1, s01="past-window"),
        row(21, seq=997, i01=1, s01="exclusive-end"),
    ]
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)),
               user="fixture_stats_seed")

    with TemporaryDirectory(prefix="bind-field-statistics-") as scratch:
        binary = Path(scratch) / "fixture"
        meshc = os.environ.get("MESHC") or ROOT / ".build/toolchain/bin/meshc"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)

        def measure(until, project=1):
            env = dict(os.environ, STATS_CLICKHOUSE=ch.url, STATS_PROJECT=str(project),
                       STATS_UNTIL_NS=str(until * 10**9))
            result = subprocess.run([binary], env=env, text=True, capture_output=True, timeout=20)
            assert result.returncode == 0, result
            assert secret not in result.stdout
            return json.loads(result.stdout)

        current = measure(base + 21)
        assert int(current["event_count"]) == 21, current
        assert int(current["last_seen_ms"]) == (base + 20) * 1000, current
        assert (int(current["f0_nulls"]), int(current["f0_cardinality"])) == (1, 20), current
        assert (current["f0_minimum"], current["f0_maximum"]) == (str(minimum), str(maximum)), current
        assert current["f0_percentiles"][0] <= current["f0_percentiles"][1]
        assert [(name, int(count)) for name, count in current["f1_top"]] == [
            ("cat00", 2), ("cat01", 1), ("cat02", 1), ("cat03", 1), ("cat04", 1),
        ], current
        assert current["f2_top"] == [] and int(current["f2_cardinality"]) == 21, current
        assert "f3_top" not in current and int(current["f3_cardinality"]) == 1, current
        assert (int(current["f4_nulls"]), int(current["f4_cardinality"])) == (11, 1), current
        assert int(current["f5_nulls"]) == 19
        assert (float(current["f5_minimum"]), float(current["f5_maximum"])) == (2.5, 3.5)
        assert all(int(current[f"f{idx}_nulls"]) == 21 for idx in range(6, 39))

        empty = measure(base)
        assert int(empty["event_count"]) == 0 and empty["last_seen_ms"] is None, empty
        assert empty["f0_minimum"] is None and empty["f0_percentiles"] == [None, None], empty
        assert empty["f1_top"] == [], empty
        other = measure(base + 21, project=2)
        assert int(other["event_count"]) == 1 and other["f1_top"][0][0] == "foreign", other

    ch.execute("SYSTEM FLUSH LOGS")
    requests = ch.query_json("""
        SELECT query, tables, read_rows
        FROM system.query_log
        WHERE initial_user = 'fixture_stats' AND type = 'QueryFinish'
        ORDER BY query_start_time_microseconds
        """)["data"]
    assert len(requests) == 3, requests
    for request in requests:
        assert request["tables"] == ["bind.events"], request
        assert request["query"].count("FROM bind.events") == 1, request
        assert int(request["read_rows"]) <= 50_000_000, request
    print("PASS one aggregate and one event scan per request with 39 fields and exact visibility")
    print("PASS wide integer extrema, missing and invalid values, entity roles, and stable low-cardinality top values")
    print("PASS cardinality 21, protected fields, empty windows and tenant isolation")


def main():
    project = f"bind-field-statistics-{uuid.uuid4().hex[:10]}"
    compose = ["docker", "compose", "-p", project, "-f", STORAGE / "docker-compose.yml"]
    try:
        subprocess.run([*compose, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "70"],
                       check=True, timeout=90)
        port = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
        endpoint = f"http://{port}"
        migration = runpy.run_path(str(ROOT / "scripts/migrate"))
        migration["migrate_clickhouse"](
            migration["ClickHouse"](endpoint, "bind", "default", ""),
            migration["read_migrations"]("clickhouse", migration["CLICKHOUSE_FILENAME"]),
        )
        verify(CHClient(endpoint))
    finally:
        subprocess.run([*compose, "down", "--volumes"], check=True, timeout=30)


if __name__ == "__main__":
    main()
