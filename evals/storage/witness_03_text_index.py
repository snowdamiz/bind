#!/usr/bin/env python3
"""Witness 03: GA `text` index on `bind.logs` (`lower(body)`) and `set` index on `template_id`.

Proves Plan §6 and T0.3.8: confirms the GA `text` index prunes granules in `EXPLAIN indexes = 1`,
returns identical results to a full scan (`use_skip_indexes = 0`), and reports index size.
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ch_http import CHClient, assert_valid_project_id, fixture_anchor_date


def parse_granules(explain_text: str, index_name: str) -> tuple[int, int] | None:
    lines = explain_text.splitlines()
    for i, line in enumerate(lines):
        if f"Name: {index_name}" in line:
            for sub in lines[i : i + 8]:
                m = re.search(r"Granules:\s+(\d+)/(\d+)", sub)
                if m:
                    return int(m.group(1)), int(m.group(2))
    return None


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: witness_03_text_index.py <clickhouse_http_url>", file=sys.stderr)
        return 2

    ch = CHClient(sys.argv[1])
    version = ch.execute("SELECT version()")
    anchor = fixture_anchor_date().isoformat()
    results: dict[str, object] = {"clickhouse_version": version, "anchor_utc": anchor, "checks": [], "queries": []}

    def record(name: str, passed: bool, detail: str) -> None:
        results["checks"].append({"name": name, "passed": passed, "detail": detail})
        status = "PASS" if passed else "FAIL"
        print(f"  [{status}] {name}: {detail}")
        if not passed:
            raise AssertionError(f"Check failed: {name} -> {detail}")

    print(f"=== Witness 03: GA TEXT Index & Set Index (ClickHouse {version}) ===")

    pid = assert_valid_project_id(101)
    with ch.ephemeral_admin() as admin_user:
        ch.execute("TRUNCATE TABLE bind.logs SYNC")
        ch.execute("TRUNCATE TABLE bind.template_counts_1m SYNC")

        # Insert 163,840 rows (20 granules of 8,192 rows) into one daily partition.
        # Plant 3 rare needle records inside granule #10 (number in 82000..82002).
        ch.execute(
            f"""
            INSERT INTO bind.logs
                (project_id, env, service, release, ts, ingest_ts, severity, template_id, event_id,
                 parser_version, body, args, src, attrs, callsite_id, trace_id, span_id, rec_seq, retention_days)
            SELECT
                {pid},
                'prod',
                'checkout',
                '2026.11.26',
                toDateTime64('{anchor} 00:00:00', 9, 'UTC') + toIntervalMillisecond(number * 50),
                toDateTime64('{anchor} 00:00:01', 3, 'UTC') + toIntervalMillisecond(number * 50),
                if(number BETWEEN 82000 AND 82002, 17, 9),
                if(number BETWEEN 82000 AND 82002, 99999, (number % 50) + 1),
                if(number BETWEEN 82000 AND 82002, 88888, (number % 10) + 1),
                1,
                if(
                    number BETWEEN 82000 AND 82002,
                    concat('StripeWebhookTimeout invoice_id=INV_884210 attempt=', toString(number - 81999), ' customer=Acct_Alpha'),
                    concat('HTTP GET /api/v1/items/', toString(number % 1000), ' status=200 latency_ms=', toString((number % 95) + 5), ' req_id=req_', toString(number))
                ),
                '',
                0,
                map('region', 'us-east-1'),
                1001,
                concat('tr_', toString(number)),
                concat('sp_', toString(number)),
                number + 1,
                30
            FROM numbers(163840)
            """,
            user=admin_user,
        )
        ch.execute("OPTIMIZE TABLE bind.logs FINAL", user=admin_user)

        idx_meta = ch.query_json(
            """
            SELECT name, type, expr, data_compressed_bytes, data_uncompressed_bytes, marks_bytes
            FROM system.data_skipping_indices
            WHERE database = 'bind' AND table = 'logs'
            ORDER BY name
            """
        )["data"]
        assert {r["name"] for r in idx_meta} == {"idx_body_text", "idx_template_id"}, idx_meta
        record("indices_registered_and_materialized", True, json.dumps(idx_meta))

        # Note: splitByNonAlpha splits on non-alphanumeric separators including `_`,
        # so `INV_884210` tokenizes as ['inv', '884210'] and string-needle `hasAllTokens`
        # applies the same splitByNonAlpha tokenization automatically.
        predicates = [
            ("hasToken_case_folded", "idx_body_text", "hasToken(lower(body), 'stripewebhooktimeout')", 3),
            ("hasAllTokens_array", "idx_body_text", "hasAllTokens(lower(body), ['stripewebhooktimeout', 'inv', '884210', 'alpha'])", 3),
            ("hasAllTokens_string_auto_tokenized", "idx_body_text", "hasAllTokens(lower(body), 'stripewebhooktimeout inv_884210 acct_alpha')", 3),
            ("hasAnyTokens_disjunction", "idx_body_text", "hasAnyTokens(lower(body), ['stripewebhooktimeout', 'nonexistentneedle999'])", 3),
            ("set_index_template_id", "idx_template_id", "template_id = 99999", 3),
        ]
        for name, idx_name, pred, expected_cnt in predicates:
            # Compare exact identities, not merely cardinalities. Disable result
            # caches and direct index projection so the scan is a genuine control.
            query = f"SELECT rec_seq FROM bind.logs WHERE project_id = {pid} AND {pred} ORDER BY rec_seq LIMIT 4"
            common = "use_query_cache=0, use_query_condition_cache=0, query_plan_direct_read_from_text_index=0, use_skip_indexes_on_data_read=0"
            indexed = ch.query_json(f"{query} SETTINGS {common}, use_skip_indexes=1", user=admin_user)
            full = ch.query_json(f"{query} SETTINGS {common}, use_skip_indexes=0", user=admin_user)
            expected_ids = [82001, 82002, 82003]
            indexed_ids = [int(row["rec_seq"]) for row in indexed["data"]]
            full_ids = [int(row["rec_seq"]) for row in full["data"]]
            assert indexed_ids == full_ids == expected_ids and len(indexed_ids) == expected_cnt
            cnt_indexed, cnt_full = len(indexed_ids), len(full_ids)
            results["queries"].append({
                "name": name, "expected_rec_seq": expected_ids,
                "indexed": indexed, "full_scan": full,
            })

            exp = ch.execute(
                f"EXPLAIN indexes = 1 SELECT count() FROM bind.logs WHERE project_id = {pid} AND {pred} SETTINGS {common}, use_skip_indexes=1",
                user=admin_user,
            )
            gran = parse_granules(exp, idx_name)
            assert gran is not None, f"Index {idx_name} not found in EXPLAIN:\n{exp}"
            selected, total = gran
            assert total >= 15 and selected < total and selected <= 4, f"Expected strong pruning for {name}, got {selected}/{total}"
            record(
                name,
                True,
                f"count={cnt_indexed} (exact match vs full scan={cnt_full}), {idx_name} pruned granules to {selected}/{total}",
            )

        # Cleanup
        ch.execute("TRUNCATE TABLE bind.logs SYNC")
        ch.execute("TRUNCATE TABLE bind.template_counts_1m SYNC")

    print("WITNESS_03_JSON=" + json.dumps(results))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
