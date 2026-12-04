#!/usr/bin/env python3
"""Witness 05: Load units (batched sync inserts) vs `async_insert=1, wait_for_async_insert=1`.

Proves Plan §6 (line 167) and §15 (line 185): compares part counts, insert latency, and
replay deduplication at low volume (simulating gateway segments arriving every 500 ms).
"""

from __future__ import annotations

import json
import statistics
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ch_http import CHClient, assert_valid_project_id, fixture_anchor_date

LOG_COLUMNS = (
    "project_id, env, service, release, ts, ingest_ts, severity, template_id, event_id, "
    "parser_version, body, args, src, parse_origin, attrs, callsite_id, trace_id, span_id, "
    "rec_seq, retention_days"
)


def make_rows_tsv(project_id: int, start_seq: int, count: int, ts_base: str) -> str:
    lines = []
    for i in range(count):
        seq = start_seq + i
        lines.append(
            f"{project_id}\tprod\tapi\tv1\t{ts_base}\t{ts_base}\t9\t1001\t5001\t1\t"
            f"request handled id=req_{seq} ms=12\t\t0\t0\t{{}}\t1\ttr_{seq}\tsp_{seq}\t{seq}\t30"
        )
    return "\n".join(lines) + "\n"


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: witness_05_ingest_strategy.py <clickhouse_http_url>", file=sys.stderr)
        return 2

    ch = CHClient(sys.argv[1])
    version = ch.execute("SELECT version()")
    pid = assert_valid_project_id(101)
    results: dict[str, object] = {"clickhouse_version": version, "checks": []}

    def record(name: str, passed: bool, detail: str) -> None:
        results["checks"].append({"name": name, "passed": passed, "detail": detail})
        status = "PASS" if passed else "FAIL"
        print(f"  [{status}] {name}: {detail}")
        if not passed:
            raise AssertionError(f"Check failed: {name} -> {detail}")

    print(f"=== Witness 05: Load Units vs Async Insert (ClickHouse {version}) ===")

    for name in ("_spike_ingest_units", "_spike_ingest_async"):
        ch.execute(f"DROP TABLE IF EXISTS bind.{name} SYNC")
        ch.execute(
            f"""
            CREATE TABLE bind.{name} AS bind.logs
            ENGINE = ReplicatedMergeTree('/clickhouse/tables/{{shard}}/bind/{name}', '{{replica}}')
            PARTITION BY toDate(ts)
            ORDER BY (project_id, env, service, ts)
            """
        )
        ch.execute(f"SYSTEM STOP MERGES bind.{name}")

    # Simulate low-volume traffic: 40 small segments of 250 rows each = 10,000 rows total
    segments = 40
    rows_per_seg = 250
    ts_base = f"{fixture_anchor_date().isoformat()} 12:00:00.000"
    results["fixture_ts_utc"] = ts_base

    # Strategy A: Load units (group every 8 segments = 2,000 rows per block -> 5 blocks, explicit dedup token)
    unit_latencies: list[float] = []
    segs_per_unit = 8
    for u in range(segments // segs_per_unit):
        payload = make_rows_tsv(pid, u * segs_per_unit * rows_per_seg + 1, segs_per_unit * rows_per_seg, ts_base)
        sql = f"INSERT INTO bind._spike_ingest_units ({LOG_COLUMNS}) FORMAT TabSeparated\n{payload}"
        params = {
            "async_insert": "0",
            "insert_deduplication_token": f"unit-{u}-chunk-0-logs",
        }
        t0 = time.perf_counter()
        ch.execute(sql, params=params)
        unit_latencies.append((time.perf_counter() - t0) * 1000.0)
        if u == 0:
            ch.execute(sql, params=params)  # replay unit 0 to prove dedup

    unit_rows = int(ch.execute("SELECT count() FROM bind._spike_ingest_units"))
    unit_parts = int(
        ch.execute("SELECT count() FROM system.parts WHERE database = 'bind' AND table = '_spike_ingest_units' AND active = 1")
    )
    assert unit_rows == segments * rows_per_seg, f"Expected {segments * rows_per_seg} rows after replay, got {unit_rows}"

    # Strategy B: async_insert=1, wait_for_async_insert=1, async_insert_deduplicate=1
    # Send 40 small 250-row segments sequentially (waiting for ack like a single-shard loader)
    async_latencies: list[float] = []
    for s in range(segments):
        payload = make_rows_tsv(pid, s * rows_per_seg + 1, rows_per_seg, ts_base)
        sql = f"INSERT INTO bind._spike_ingest_async ({LOG_COLUMNS}) FORMAT TabSeparated\n{payload}"
        params = {
            "async_insert": "1",
            "wait_for_async_insert": "1",
            "async_insert_deduplicate": "1",
            "async_insert_busy_timeout_max_ms": "1000",
            "async_insert_busy_timeout_min_ms": "500",
            "insert_deduplication_token": f"seg-{s}-logs",
        }
        t0 = time.perf_counter()
        ch.execute(sql, params=params)
        async_latencies.append((time.perf_counter() - t0) * 1000.0)
        if s == 0:
            ch.execute(sql, params=params)  # replay segment 0 to prove async dedup

    async_rows = int(ch.execute("SELECT count() FROM bind._spike_ingest_async"))
    async_parts = int(
        ch.execute("SELECT count() FROM system.parts WHERE database = 'bind' AND table = '_spike_ingest_async' AND active = 1")
    )
    assert async_rows == segments * rows_per_seg, f"Expected {segments * rows_per_seg} rows after async replay, got {async_rows}"

    results["comparison"] = {
        "total_rows": segments * rows_per_seg,
        "segments": segments,
        "rows_per_segment": rows_per_seg,
        "load_units": {
            "inserts": segments // segs_per_unit,
            "parts_created": unit_parts,
            "median_insert_ms": round(statistics.median(unit_latencies), 2),
            "replay_dedup_exact": unit_rows == segments * rows_per_seg,
        },
        "async_insert": {
            "inserts": segments,
            "parts_created": async_parts,
            "median_insert_ms": round(statistics.median(async_latencies), 2),
            "replay_dedup_exact": async_rows == segments * rows_per_seg,
        },
        "recommendation": "load_units" if unit_parts <= async_parts else "async_insert",
    }
    record(
        "load_units_vs_async_insert",
        True,
        f"load_units created {unit_parts} parts (median {statistics.median(unit_latencies):.1f}ms, replay dedup exact) vs "
        f"async_insert(wait=1, dedup=1) created {async_parts} parts (median {statistics.median(async_latencies):.1f}ms, replay dedup exact) "
        f"-> winner: {results['comparison']['recommendation']}",
    )

    for name in ("_spike_ingest_units", "_spike_ingest_async"):
        ch.execute(f"SYSTEM START MERGES bind.{name}")
        ch.execute(f"DROP TABLE IF EXISTS bind.{name} SYNC")

    print("WITNESS_05_JSON=" + json.dumps(results))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
