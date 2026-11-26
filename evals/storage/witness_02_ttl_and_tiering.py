#!/usr/bin/env python3
"""Witness 02: Column-based TTL, mixed-tenant retention, ttl_only_drop_parts verification,
lightweight UPDATE for plan upgrades/changes, and 60-day cold-volume tiering on `bind.events`.

Proves Plan §6 (Retention, Hot and cold storage) and §15 (Retention merges) on ClickHouse 26.3.72.6.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ch_http import CHClient, assert_valid_project_id


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: witness_02_ttl_and_tiering.py <clickhouse_http_url>", file=sys.stderr)
        return 2

    ch = CHClient(sys.argv[1])
    version = ch.execute("SELECT version()")
    results: dict[str, object] = {"clickhouse_version": version, "checks": []}

    def record(name: str, passed: bool, detail: str) -> None:
        results["checks"].append({"name": name, "passed": passed, "detail": detail})
        status = "PASS" if passed else "FAIL"
        print(f"  [{status}] {name}: {detail}")
        if not passed:
            raise AssertionError(f"Check failed: {name} -> {detail}")

    print(f"=== Witness 02: Column-Based TTL & Cold Tiering (ClickHouse {version}) ===")

    p_free = assert_valid_project_id(101)       # 7d logs, 30d events
    p_paid = assert_valid_project_id(202)       # 30d logs, 396d events
    p_upgraded = assert_valid_project_id(303)   # 6d old, starts 7d -> lightweight UPDATE to 30d
    p_shortened = assert_valid_project_id(404)  # 10d old, starts 15d (alive) -> lightweight UPDATE to 7d (expires!)

    with ch.ephemeral_admin() as admin_user:
        for tbl in ("bind.logs", "bind.template_counts_1m", "bind.events", "bind.event_counts_1m"):
            ch.execute(f"TRUNCATE TABLE {tbl} SYNC")

        ch.execute(
            f"""
            INSERT INTO bind.logs
                (project_id, env, service, release, ts, ingest_ts, severity, template_id, event_id,
                 parser_version, body, args, src, attrs, callsite_id, trace_id, span_id, rec_seq, retention_days)
            VALUES
                ({p_free},      'prod', 'api', 'v1', now() - INTERVAL 10 DAY, now(), 9, 1, 1, 1, 'old free log',       '', 0, {{}}, 0, '', '', 1, 7),
                ({p_paid},      'prod', 'api', 'v1', now() - INTERVAL 10 DAY, now(), 9, 1, 1, 1, 'old paid log',       '', 0, {{}}, 0, '', '', 2, 30),
                ({p_shortened}, 'prod', 'api', 'v1', now() - INTERVAL 10 DAY, now(), 9, 1, 1, 1, 'shortened ttl log',  '', 0, {{}}, 0, '', '', 3, 15),
                ({p_upgraded},  'prod', 'api', 'v1', now() - INTERVAL 6 DAY,  now(), 9, 1, 1, 1, 'upgraded plan log',  '', 0, {{}}, 0, '', '', 4, 7),
                ({p_free},      'prod', 'api', 'v1', now() - INTERVAL 40 DAY, now(), 9, 1, 1, 1, 'expired 40d free',   '', 0, {{}}, 0, '', '', 5, 7),
                ({p_paid},      'prod', 'api', 'v1', now() - INTERVAL 40 DAY, now(), 9, 1, 1, 1, 'expired 40d paid',   '', 0, {{}}, 0, '', '', 6, 30),
                ({p_free},      'prod', 'api', 'v1', now() - INTERVAL 1 DAY,  now(), 9, 1, 1, 1, 'fresh free log',     '', 0, {{}}, 0, '', '', 7, 7),
                ({p_paid},      'prod', 'api', 'v1', now() - INTERVAL 1 DAY,  now(), 9, 1, 1, 1, 'fresh paid log',     '', 0, {{}}, 0, '', '', 8, 30)
            """,
            user=admin_user,
        )

        assert int(ch.execute(f"SELECT retention_days FROM bind.logs WHERE project_id = {p_upgraded}", user=admin_user)) == 7
        assert int(ch.execute(f"SELECT retention_days FROM bind.logs WHERE project_id = {p_shortened}", user=admin_user)) == 15

        # 2. Lightweight UPDATE on retention_days (§6 Retention): upgrade p_upgraded 7->30, shorten p_shortened 15->7
        ch.execute(f"UPDATE bind.logs SET retention_days = 30 WHERE project_id = {p_upgraded}", user=admin_user)
        ch.execute(f"UPDATE bind.logs SET retention_days = 7 WHERE project_id = {p_shortened}", user=admin_user)
        assert int(ch.execute(f"SELECT retention_days FROM bind.logs WHERE project_id = {p_upgraded}", user=admin_user)) == 30
        assert int(ch.execute(f"SELECT retention_days FROM bind.logs WHERE project_id = {p_shortened}", user=admin_user)) == 7
        record(
            "lightweight_update_retention_days",
            True,
            f"Lightweight UPDATE modified retention_days in place (project {p_upgraded}: 7->30, project {p_shortened}: 15->7)",
        )

        # Apply patch parts & materialize TTL on bind.logs
        ch.execute("OPTIMIZE TABLE bind.logs FINAL", user=admin_user)
        ch.execute("ALTER TABLE bind.logs MATERIALIZE TTL SETTINGS mutations_sync = 1", user=admin_user)
        ch.execute("OPTIMIZE TABLE bind.logs FINAL", user=admin_user)

        remaining_logs = ch.query_json(
            """
            SELECT project_id, retention_days, body, dateDiff('day', ts, now()) AS age_days
            FROM bind.logs
            ORDER BY age_days, project_id
            """,
            user=admin_user,
        )["data"]
        remaining_keys = {(int(r["project_id"]), int(r["retention_days"]), r["body"]) for r in remaining_logs}
        expected_keys = {
            (p_free, 7, "fresh free log"),
            (p_paid, 30, "fresh paid log"),
            (p_upgraded, 30, "upgraded plan log"),
            (p_paid, 30, "old paid log"),
        }
        assert remaining_keys == expected_keys, f"Expected {expected_keys}, got {remaining_keys}"
        record(
            "logs_column_ttl_mixed_tenants_and_lightweight_update",
            True,
            f"10d free row expired, 10d shortened-to-7d row expired after lightweight UPDATE, 40d partition dropped; "
            f"10d paid + 6d upgraded-to-30d + 1d fresh rows survived ({len(remaining_logs)} rows)",
        )

        # 3. Empirical proof that ttl_only_drop_parts = 1 fails mixed-tenant retention
        ch.execute("DROP TABLE IF EXISTS bind._ttl_drop_parts_ctrl SYNC")
        ch.execute(
            """
            CREATE TABLE bind._ttl_drop_parts_ctrl (
                project_id UInt32,
                ts DateTime64(9, 'UTC'),
                retention_days UInt16
            ) ENGINE = MergeTree
            PARTITION BY toDate(ts)
            ORDER BY (project_id, ts)
            TTL toDateTime(ts) + toIntervalDay(retention_days)
            SETTINGS ttl_only_drop_parts = 1
            """
        )
        ch.execute(
            f"INSERT INTO bind._ttl_drop_parts_ctrl VALUES ({p_free}, now() - INTERVAL 10 DAY, 7), ({p_paid}, now() - INTERVAL 10 DAY, 30)"
        )
        ch.execute("ALTER TABLE bind._ttl_drop_parts_ctrl MATERIALIZE TTL SETTINGS mutations_sync = 1")
        ctrl_rows = ch.query_json("SELECT project_id, retention_days FROM bind._ttl_drop_parts_ctrl ORDER BY project_id")["data"]
        ch.execute("DROP TABLE IF EXISTS bind._ttl_drop_parts_ctrl SYNC")
        assert len(ctrl_rows) == 2, f"Expected ttl_only_drop_parts=1 to retain expired row in mixed part, got {ctrl_rows}"
        record(
            "ttl_only_drop_parts_1_hazard_verified",
            True,
            "Confirmed ttl_only_drop_parts=1 retains expired 7d rows inside mixed 30d parts -> DDL MUST keep ttl_only_drop_parts=0",
        )

        # 4. bind.events: 60-day TO VOLUME 'cold' move + per-row DELETE TTL
        ch.execute(
            f"""
            INSERT INTO bind.events
                (project_id, event_id, template_id, parser_version, ts, ingest_ts, env, service, release,
                 severity, actor, account, s01, f01, rec_seq, gen, edge, retention_days)
            VALUES
                ({p_free}, 5001, 1001, 1, now() - INTERVAL 75 DAY, now(), 'prod', 'api', 'v1', 9, 'u_f', 'a_f', 'ord_f75', 10.0, 101, 0, 0, 30),
                ({p_paid}, 5001, 1001, 1, now() - INTERVAL 75 DAY, now(), 'prod', 'api', 'v1', 9, 'u_p', 'a_p', 'ord_p75', 250.0, 102, 0, 0, 396),
                ({p_free}, 5001, 1001, 1, now() - INTERVAL 10 DAY, now(), 'prod', 'api', 'v1', 9, 'u_f', 'a_f', 'ord_f10', 20.0, 103, 0, 0, 30),
                ({p_paid}, 5001, 1001, 1, now() - INTERVAL 10 DAY, now(), 'prod', 'api', 'v1', 9, 'u_p', 'a_p', 'ord_p10', 500.0, 104, 0, 0, 396),
                ({p_paid}, 5001, 1001, 1, now() - INTERVAL 420 DAY, now(), 'prod', 'api', 'v1', 9, 'u_p', 'a_p', 'ord_p420', 999.0, 105, 0, 0, 396)
            """,
            user=admin_user,
        )

        ch.execute("ALTER TABLE bind.events MATERIALIZE TTL SETTINGS mutations_sync = 1", user=admin_user)
        ch.execute("OPTIMIZE TABLE bind.events FINAL", user=admin_user)

        remaining_events = ch.query_json(
            """
            SELECT project_id, s01, f01, retention_days, dateDiff('day', ts, now()) AS age_days
            FROM bind.events
            ORDER BY age_days, project_id
            """,
            user=admin_user,
        )["data"]
        ev_keys = {(int(r["project_id"]), r["s01"]) for r in remaining_events}
        expected_ev_keys = {(p_free, "ord_f10"), (p_paid, "ord_p10"), (p_paid, "ord_p75")}
        assert ev_keys == expected_ev_keys, f"Expected {expected_ev_keys}, got {ev_keys}"

        parts_info = ch.query_json(
            """
            SELECT partition, disk_name, sum(rows) AS rows
            FROM system.parts
            WHERE database = 'bind' AND table = 'events' AND active = 1
            GROUP BY partition, disk_name
            ORDER BY partition
            """
        )["data"]
        non_empty = [(p["partition"], p["disk_name"], int(p["rows"])) for p in parts_info if int(p["rows"]) > 0]
        assert len(non_empty) == 2, f"Expected 2 non-empty weekly partitions (1 cold, 1 hot), got {parts_info}"
        assert non_empty[0][1] == "cold_disk" and non_empty[0][2] == 1, non_empty
        assert non_empty[1][1] == "default" and non_empty[1][2] == 2, non_empty
        cold_val = float(ch.execute(f"SELECT f01 FROM bind.events WHERE project_id = {p_paid} AND s01 = 'ord_p75'", user=admin_user))
        assert cold_val == 250.0, cold_val

        record(
            "events_ttl_delete_and_60d_cold_volume_move",
            True,
            f"75d free row deleted, 420d row deleted (0 rows), 75d paid part moved to cold_disk and remains queryable (f01={cold_val}); 10d part stays on default (hot). Non-empty parts: {non_empty}",
        )

        # Cleanup
        for tbl in ("bind.logs", "bind.template_counts_1m", "bind.events", "bind.event_counts_1m"):
            ch.execute(f"TRUNCATE TABLE {tbl} SYNC")

    print("WITNESS_02_JSON=" + json.dumps(results))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
