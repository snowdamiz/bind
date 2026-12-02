#!/usr/bin/env python3
"""Witness 04: Slot columns vs Map column — exact query equivalence and performance/storage comparison.

Proves Plan §6 & T0.3.8: loads identical synthetic events into `bind.events` (typed slot columns)
and an equivalent `bind._spike_events_map` (`Map(LowCardinality(String), String)`), asserts exact
result equivalence across representative Bind analytics queries, and compares latency, read_bytes,
memory usage, and on-disk compressed bytes.
"""

from __future__ import annotations

import json
import sys
import time
from pathlib import Path
from datetime import timedelta

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ch_http import CHClient, assert_valid_project_id, fixture_anchor_date


def compare_rows(slot_rows: list[dict], map_rows: list[dict], label: str) -> None:
    # Queries already round floating aggregates to the declared precision.
    assert slot_rows and slot_rows == map_rows, f"{label}: exact result mismatch: {slot_rows!r} != {map_rows!r}"


def run_timed(ch: CHClient, sql: str, runs: int = 5, *, user: str | None = None) -> dict[str, object]:
    sql = sql.strip() + " SETTINGS use_query_cache=0, use_query_condition_cache=0, use_uncompressed_cache=0"
    samples = []
    warmup = ch.query_json(sql, user=user)
    for _ in range(runs):
        t0 = time.perf_counter()
        res = ch.query_json(sql, user=user)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        compare_rows(warmup["data"], res["data"], res["query_id"])
        stats = res["statistics"]
        samples.append({
            "query_id": res["query_id"], "wall_ms": dt_ms,
            "bytes_read": int(stats["bytes_read"]), "rows_read": int(stats["rows_read"]),
            "data": res["data"],
        })
    median = sorted(samples, key=lambda row: row["wall_ms"])[len(samples)//2]
    assert median["bytes_read"] > 0
    return {
        "data": warmup["data"],
        "warmup_query_id": warmup["query_id"],
        "samples": samples,
        "median_ms": round(median["wall_ms"], 2),
        "median_query_id": median["query_id"],
        "min_ms": round(min(row["wall_ms"] for row in samples), 2),
        "max_ms": round(max(row["wall_ms"] for row in samples), 2),
        "bytes_read": median["bytes_read"],
        "rows_read": median["rows_read"],
    }


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: witness_04_slot_vs_map_equiv.py <clickhouse_http_url> [row_count]", file=sys.stderr)
        return 2

    ch = CHClient(sys.argv[1], timeout=180.0)
    row_count = int(sys.argv[2]) if len(sys.argv) >= 3 else 1_000_000
    if not 10_000 <= row_count <= 1_000_000:
        print("row_count must be 10000..1000000", file=sys.stderr)
        return 2
    anchor = fixture_anchor_date()
    start = (anchor - timedelta(days=6)).isoformat()
    version = ch.execute("SELECT version()")
    results: dict[str, object] = {
        "clickhouse_version": version,
        "row_count": row_count,
        "anchor_utc": anchor.isoformat(),
        "checks": [],
        "queries": [],
    }

    def record(name: str, passed: bool, detail: str) -> None:
        results["checks"].append({"name": name, "passed": passed, "detail": detail})
        status = "PASS" if passed else "FAIL"
        print(f"  [{status}] {name}: {detail}")
        if not passed:
            raise AssertionError(f"Check failed: {name} -> {detail}")

    print(f"=== Witness 04: Slot Columns vs Map Column Equivalence ({row_count:,} rows, CH {version}) ===")

    pid = assert_valid_project_id(101)
    with ch.ephemeral_admin() as admin_user:
        ch.execute("TRUNCATE TABLE bind.events SYNC")
        ch.execute("DROP TABLE IF EXISTS bind._spike_events_map SYNC")
        ch.execute(
            """
            CREATE TABLE bind._spike_events_map
            (
                project_id      UInt32,
                event_id        UInt64,
                template_id     UInt64 CODEC(ZSTD(1)),
                parser_version  UInt32 CODEC(ZSTD(1)),
                ts              DateTime64(3, 'UTC') CODEC(Delta(8), ZSTD(1)),
                ingest_ts       DateTime64(3, 'UTC') CODEC(Delta(8), ZSTD(1)),
                env             LowCardinality(String),
                service         LowCardinality(String),
                release         LowCardinality(String),
                severity        UInt8 CODEC(ZSTD(1)),
                actor           String CODEC(ZSTD(1)),
                account         String CODEC(ZSTD(1)),
                fields          Map(LowCardinality(String), String) CODEC(ZSTD(1)),
                rec_seq         UInt64 CODEC(Delta(8), ZSTD(1)),
                gen             UInt32 CODEC(ZSTD(1)),
                edge            UInt8 CODEC(ZSTD(1)),
                retention_days  UInt16 CODEC(ZSTD(1))
            )
            ENGINE = ReplicatedMergeTree
            PARTITION BY toMonday(ts)
            ORDER BY (project_id, event_id, ts)
            SETTINGS index_granularity = 8192
            """
        )

        # Populate bind.events with 10 realistic extracted fields across N rows (4 event types, 7 days)
        ch.execute(
            f"""
            INSERT INTO bind.events
                (project_id, event_id, template_id, parser_version, ts, ingest_ts, env, service, release,
                 severity, actor, account,
                 s01, s02, s03, s04, s05,
                 i01, i02, f01, f02, b01,
                 rec_seq, gen, edge, retention_days)
            SELECT
                {pid} + toUInt32(number % 4) AS project_id,
                toUInt64(5001 + (number % 4)) AS event_id,
                toUInt64(1001 + (number % 20)) AS template_id,
                toUInt32(1) AS parser_version,
                toDateTime64('{start} 00:00:00', 3, 'UTC') + toIntervalMillisecond((number % 604800) * 1000) AS ts,
                toDateTime64('{start} 00:00:01', 3, 'UTC') + toIntervalMillisecond((number % 604800) * 1000) AS ingest_ts,
                if(number % 10 = 0, 'staging', 'prod') AS env,
                arrayElement(['api', 'billing', 'checkout', 'worker'], (number % 4) + 1) AS service,
                concat('v2026.11.', toString((number % 10) + 1)) AS release,
                if(number % 25 = 0, 17, 9) AS severity,
                concat('usr_', toString(number % 50000)) AS actor,
                concat('acct_', toString(number % 2500)) AS account,
                concat('ord_', toString(number)) AS s01,
                arrayElement(['USD', 'EUR', 'GBP', 'CAD'], (number % 4) + 1) AS s02,
                arrayElement(['stripe', 'apple_pay', 'paypal', 'invoice'], (number % 4) + 1) AS s03,
                arrayElement(['us-east-1', 'us-west-2', 'eu-central-1'], (number % 3) + 1) AS s04,
                arrayElement(['pro', 'team', 'enterprise', 'free'], (number % 4) + 1) AS s05,
                toInt64(5 + (number % 2500)) AS i01,
                toInt64(1 + (number % 10)) AS i02,
                round(toFloat64(10 + (number % 500)) + (number % 100) / 100.0, 2) AS f01,
                round(toFloat64((number % 50)) / 100.0, 2) AS f02,
                toBool(number % 5 = 0) AS b01,
                number + 1 AS rec_seq,
                toUInt32(0) AS gen,
                toUInt8(0) AS edge,
                toUInt16(396) AS retention_days
            FROM numbers({row_count})
            """,
            user=admin_user,
        )

        # Populate bind._spike_events_map directly from bind.events so BOTH tables hold byte-for-byte identical logical events
        ch.execute(
            """
            INSERT INTO bind._spike_events_map
            SELECT
                project_id, event_id, template_id, parser_version, ts, ingest_ts,
                env, service, release, severity, actor, account,
                map(
                    'order_id', s01,
                    'currency', s02,
                    'payment_method', s03,
                    'region', s04,
                    'plan', s05,
                    'latency_ms', toString(i01),
                    'items_count', toString(i02),
                    'amount_usd', toString(f01),
                    'tax_rate', toString(f02),
                    'is_trial', if(b01, 'true', 'false')
                ) AS fields,
                rec_seq, gen, edge, retention_days
            FROM bind.events
            """,
            user=admin_user,
        )

        ch.execute("OPTIMIZE TABLE bind.events FINAL")
        ch.execute("OPTIMIZE TABLE bind._spike_events_map FINAL")

        # Compare on-disk compressed storage
        sizes = ch.query_json(
            """
            SELECT table, sum(rows) AS rows,
                   sum(data_compressed_bytes) AS compressed_bytes,
                   sum(data_uncompressed_bytes) AS uncompressed_bytes
            FROM system.parts
            WHERE database = 'bind' AND table IN ('events', '_spike_events_map') AND active = 1
            GROUP BY table
            ORDER BY table
            """
        )["data"]
        size_by_tbl = {r["table"]: r for r in sizes}
        assert int(size_by_tbl["events"]["rows"]) == int(size_by_tbl["_spike_events_map"]["rows"]) == row_count
        slot_bytes = int(size_by_tbl["events"]["compressed_bytes"])
        map_bytes = int(size_by_tbl["_spike_events_map"]["compressed_bytes"])
        results["storage_comparison"] = {
            "slot_compressed_bytes": slot_bytes,
            "map_compressed_bytes": map_bytes,
            "slot_bytes_per_row": round(slot_bytes / row_count, 2),
            "map_bytes_per_row": round(map_bytes / row_count, 2),
            "map_to_slot_size_ratio": round(map_bytes / slot_bytes, 2),
        }
        record(
            "storage_size_comparison",
            True,
            f"slots={slot_bytes:,} B ({slot_bytes/row_count:.2f} B/row) vs map={map_bytes:,} B ({map_bytes/row_count:.2f} B/row) -> map is {map_bytes/slot_bytes:.2f}x larger",
        )

        # 5 representative Bind analytics queries: verify EXACT equivalence + measure latency & read_bytes
        query_pairs = [
            (
                "q1_sum_avg_amount_by_day",
                f"""
                SELECT toStartOfDay(ts) AS day, count() AS n, round(sum(f01), 2) AS revenue, round(avg(f01), 4) AS avg_order
                FROM bind.events
                WHERE project_id = {pid} AND event_id = 5001
                GROUP BY day ORDER BY day
                """,
                f"""
                SELECT toStartOfDay(ts) AS day, count() AS n,
                       round(sum(toFloat64(fields['amount_usd'])), 2) AS revenue,
                       round(avg(toFloat64(fields['amount_usd'])), 4) AS avg_order
                FROM bind._spike_events_map
                WHERE project_id = {pid} AND event_id = 5001
                GROUP BY day ORDER BY day
                """,
            ),
            (
                "q2_p95_latency_by_plan",
                f"""
                SELECT s05 AS plan, count() AS n, quantileExact(0.95)(i01) AS p95_ms
                FROM bind.events
                WHERE project_id = {pid} AND event_id = 5001
                GROUP BY plan ORDER BY plan
                """,
                f"""
                SELECT fields['plan'] AS plan, count() AS n, quantileExact(0.95)(toInt64(fields['latency_ms'])) AS p95_ms
                FROM bind._spike_events_map
                WHERE project_id = {pid} AND event_id = 5001
                GROUP BY plan ORDER BY plan
                """,
            ),
            (
                "q3_compound_filter_revenue",
                f"""
                SELECT s03 AS method, count() AS n, round(sum(f01), 2) AS revenue
                FROM bind.events
                WHERE project_id = {pid} AND event_id = 5001 AND s02 = 'USD' AND i01 > 1000 AND b01 = true
                GROUP BY method ORDER BY method
                """,
                f"""
                SELECT fields['payment_method'] AS method, count() AS n,
                       round(sum(toFloat64(fields['amount_usd'])), 2) AS revenue
                FROM bind._spike_events_map
                WHERE project_id = {pid} AND event_id = 5001
                  AND fields['currency'] = 'USD'
                  AND toInt64(fields['latency_ms']) > 1000
                  AND fields['is_trial'] = 'true'
                GROUP BY method ORDER BY method
                """,
            ),
            (
                "q4_single_numeric_field_scan",
                f"""
                SELECT sum(i02) AS total_items, max(i01) AS max_latency_ms
                FROM bind.events
                WHERE project_id = {pid} AND event_id = 5001
                """,
                f"""
                SELECT sum(toInt64(fields['items_count'])) AS total_items,
                       max(toInt64(fields['latency_ms'])) AS max_latency_ms
                FROM bind._spike_events_map
                WHERE project_id = {pid} AND event_id = 5001
                """,
            ),
            (
                "q5_distinct_actors_filtered",
                f"""
                SELECT s04 AS region, uniqExact(actor) AS actors, count() AS events
                FROM bind.events
                WHERE project_id = {pid} AND event_id = 5001 AND f01 >= 250.0
                GROUP BY region ORDER BY region
                """,
                f"""
                SELECT fields['region'] AS region, uniqExact(actor) AS actors, count() AS events
                FROM bind._spike_events_map
                WHERE project_id = {pid} AND event_id = 5001 AND toFloat64(fields['amount_usd']) >= 250.0
                GROUP BY region ORDER BY region
                """,
            ),
        ]

        for qname, slot_sql, map_sql in query_pairs:
            s_res = run_timed(ch, slot_sql, runs=5, user=admin_user)
            m_res = run_timed(ch, map_sql, runs=5, user=admin_user)
            compare_rows(s_res["data"], m_res["data"], qname)
            speedup = round(m_res["median_ms"] / s_res["median_ms"], 2) if s_res["median_ms"] > 0 else 0.0
            bytes_ratio = round(m_res["bytes_read"] / s_res["bytes_read"], 2) if s_res["bytes_read"] > 0 else 0.0
            q_summary = {
                "query": qname,
                "rows_returned": len(s_res["data"]),
                "slot_median_ms": s_res["median_ms"],
                "map_median_ms": m_res["median_ms"],
                "latency_speedup_x": speedup,
                "slot_bytes_read": s_res["bytes_read"],
                "map_bytes_read": m_res["bytes_read"],
                "read_bytes_reduction_x": bytes_ratio,
                "slot_measurements": s_res,
                "map_measurements": m_res,
            }
            results["queries"].append(q_summary)
            record(
                f"equiv_{qname}",
                True,
                f"exact match ({len(s_res['data'])} rows) | slot={s_res['median_ms']}ms ({s_res['bytes_read']:,} B read) vs "
                f"map={m_res['median_ms']}ms ({m_res['bytes_read']:,} B read) -> {speedup}x faster, {bytes_ratio}x fewer bytes read",
            )

        # Cleanup
        ch.execute("DROP TABLE IF EXISTS bind._spike_events_map SYNC")
        ch.execute("TRUNCATE TABLE bind.events SYNC")

    print("WITNESS_04_JSON=" + json.dumps(results))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
