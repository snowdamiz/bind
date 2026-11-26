#!/usr/bin/env python3
"""Witness 01: Multi-tenant isolation, readonly=1 + custom setting row policies,
UInt32-compatible project_id range enforcement, quotas, and EXPLAIN AST golden nodes.

Proves Plan §6 (Multi-tenancy) and §9 (Layers 2, 3, 4) on pinned ClickHouse 26.3.72.6.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ch_http import CHClient, UINT32_MAX, assert_valid_project_id


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: witness_01_tenant_isolation.py <clickhouse_http_url>", file=sys.stderr)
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

    print(f"=== Witness 01: Tenant Isolation & readonly=1 (ClickHouse {version}) ===")

    # Assert fixture project_ids are positive UInt32-compatible (matching Postgres bigint -> CH UInt32)
    p_a = assert_valid_project_id(101)
    p_b = assert_valid_project_id(202)
    p_max = assert_valid_project_id(UINT32_MAX)  # 4294967295
    record(
        "fixture_project_ids_uint32_range",
        True,
        f"positive UInt32 fixtures validated: {p_a}, {p_b}, {p_max} (max UInt32)",
    )

    # Provision ephemeral test users bound to migration roles
    for sql in [
        "DROP USER IF EXISTS bind_chat_test, bind_dash_test, bind_load_test, bind_backfill_test, bind_admin_test",
        "CREATE USER bind_chat_test IDENTIFIED WITH no_password DEFAULT ROLE bind_chat_role",
        "CREATE USER bind_dash_test IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role",
        "CREATE USER bind_load_test IDENTIFIED WITH no_password DEFAULT ROLE bind_load_role",
        "CREATE USER bind_backfill_test IDENTIFIED WITH no_password DEFAULT ROLE bind_backfill_role",
        "CREATE USER bind_admin_test IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role",
        "TRUNCATE TABLE bind.logs SYNC",
        "TRUNCATE TABLE bind.template_counts_1m SYNC",
        "TRUNCATE TABLE bind.events SYNC",
        "TRUNCATE TABLE bind.event_counts_1m SYNC",
    ]:
        ch.execute(sql)

    # Seed 3 projects into logs (which also feeds template_counts_1m via MV), events, and event_counts_1m
    ch.execute(
        f"""
        INSERT INTO bind.logs
            (project_id, env, service, release, ts, ingest_ts, severity, template_id, event_id,
             parser_version, body, args, src, attrs, callsite_id, trace_id, span_id, rec_seq, retention_days)
        VALUES
            ({p_a}, 'prod', 'api', 'v1', now() - INTERVAL 10 MINUTE, now(), 9, 1001, 5001, 1, 'order paid id=ord_a1 amount=42.50', '["ord_a1",42.5]', 1, {{'region':'us-east'}}, 11, 'tr_a1', 'sp_a1', 100001, 30),
            ({p_a}, 'prod', 'api', 'v1', now() - INTERVAL 9 MINUTE,  now(), 9, 1001, 5001, 1, 'order paid id=ord_a2 amount=17.50', '["ord_a2",17.5]', 1, {{'region':'us-east'}}, 11, 'tr_a2', 'sp_a2', 100002, 30),
            ({p_b}, 'prod', 'api', 'v1', now() - INTERVAL 8 MINUTE,  now(), 9, 2001, 6001, 1, 'order paid id=ord_b1 amount=999.00', '["ord_b1",999.0]', 1, {{'region':'us-west'}}, 22, 'tr_b1', 'sp_b1', 200001, 30),
            ({p_max}, 'prod', 'api', 'v1', now() - INTERVAL 7 MINUTE, now(), 9, 3001, 7001, 1, 'order paid id=ord_m1 amount=7.00', '["ord_m1",7.0]', 1, {{'region':'us-east'}}, 33, 'tr_m1', 'sp_m1', 300001, 30)
        """,
        user="bind_load_test",
    )

    ch.execute(
        f"""
        INSERT INTO bind.events
            (project_id, event_id, template_id, parser_version, ts, ingest_ts, env, service, release,
             severity, actor, account, s01, f01, rec_seq, gen, edge, retention_days)
        VALUES
            ({p_a}, 5001, 1001, 1, now() - INTERVAL 10 MINUTE, now(), 'prod', 'api', 'v1', 9, 'usr_a1', 'acct_a', 'ord_a1', 42.50, 100001, 0, 0, 396),
            ({p_a}, 5001, 1001, 1, now() - INTERVAL 9 MINUTE,  now(), 'prod', 'api', 'v1', 9, 'usr_a2', 'acct_a', 'ord_a2', 17.50, 100002, 0, 0, 396),
            ({p_b}, 6001, 2001, 1, now() - INTERVAL 8 MINUTE,  now(), 'prod', 'api', 'v1', 9, 'usr_b1', 'acct_b', 'ord_b1', 999.00, 200001, 0, 0, 396),
            ({p_max}, 7001, 3001, 1, now() - INTERVAL 7 MINUTE, now(), 'prod', 'api', 'v1', 9, 'usr_m1', 'acct_m', 'ord_m1', 7.00, 300001, 0, 0, 396)
        """,
        user="bind_load_test",
    )

    ch.execute(
        """
        INSERT INTO bind.event_counts_1m (project_id, event_id, env, minute, event_count, actors_hll)
        SELECT project_id, event_id, env, toStartOfMinute(ts) AS minute,
               count() AS event_count, uniqHLL12State(actor) AS actors_hll
        FROM bind.events
        GROUP BY project_id, event_id, env, minute
        """,
        user="bind_admin_test",
    )

    # 1. Per-tenant isolation across all 4 tables for bind_chat_test and bind_dash_test
    expected_counts = {p_a: 2, p_b: 1, p_max: 1}
    for user in ("bind_chat_test", "bind_dash_test"):
        for pid, exp_cnt in expected_counts.items():
            params = {"SQL_bind_project": str(pid), "readonly": "1", "quota_key": str(pid)}
            for tbl, expr in [
                ("bind.logs", "count(), uniqExact(project_id), min(project_id), max(project_id)"),
                ("bind.events", "count(), uniqExact(project_id), min(project_id), max(project_id)"),
                ("bind.template_counts_1m", "sum(record_count), uniqExact(project_id), min(project_id), max(project_id)"),
                ("bind.event_counts_1m", "sum(event_count), uniqExact(project_id), min(project_id), max(project_id)"),
            ]:
                out = ch.execute(f"SELECT {expr} FROM {tbl}", params=params, user=user)
                parts = [int(x) for x in out.split("\t")]
                assert parts == [exp_cnt, 1, pid, pid], f"{user} {tbl} pid={pid} got {parts}"
    record(
        "tenant_scoping_all_4_tables",
        True,
        "bind_chat & bind_dash see only their own project across logs, events, template_counts_1m, event_counts_1m (including UInt32 max=4294967295)",
    )

    # 1a. Admin role sees all projects; unmatched bootstrap user fails closed under throw_on_unmatched_row_policies
    admin_cnt = int(ch.execute("SELECT count() FROM bind.events", user="bind_admin_test"))
    assert admin_cnt == 4, f"Expected bind_admin_test to see 4 rows, got {admin_cnt}"
    code, err = ch.expect_error(
        "SELECT count() FROM bind.events",
        contains=("row polic", "ACCESS_DENIED"),
    )
    record(
        "system_role_scoping_and_fail_closed_unmatched_user",
        True,
        f"bind_admin_role sees all {admin_cnt} rows; unmatched bootstrap user ({ch.user}) denied with HTTP {code}: {err.splitlines()[0]}",
    )

    p_a_params = {"SQL_bind_project": str(p_a), "readonly": "1", "quota_key": str(p_a)}

    # 1b. Missing quota_key fails closed
    code, err = ch.expect_error(
        "SELECT count() FROM bind.events",
        contains="QUOTA_REQUIRES_CLIENT_KEY",
        params={"SQL_bind_project": str(p_a), "readonly": "1"},
        user="bind_chat_test",
    )
    record("reject_missing_quota_key", True, f"HTTP {code}: {err.splitlines()[0]}")

    # 2. Primary-key index usage under accurateCast row policy
    exp_idx = ch.execute(
        "EXPLAIN indexes = 1 SELECT count() FROM bind.events",
        params=p_a_params,
        user="bind_chat_test",
    )
    assert "PrimaryKey" in exp_idx and ("project_id" in exp_idx), exp_idx
    pk_summary = " | ".join(
        line.strip() for line in exp_idx.splitlines() if "PrimaryKey" in line or "Condition:" in line or "Granules:" in line
    )
    record("row_policy_uses_primary_key", True, pk_summary)

    # 3. SETTINGS override of SQL_bind_project refused in readonly=1 mode
    code, err = ch.expect_error(
        f"SELECT project_id FROM bind.events SETTINGS SQL_bind_project = '{p_b}'",
        contains="setting in readonly mode",
        params=p_a_params,
        user="bind_chat_test",
    )
    record("reject_settings_tenant_override", True, f"HTTP {code}: {err.splitlines()[0]}")

    # 4. SETTINGS override of CONST profile limits refused
    code, err = ch.expect_error(
        "SELECT project_id FROM bind.events SETTINGS max_result_rows = 999999",
        contains=("setting in readonly mode", "cannot modify"),
        params=p_a_params,
        user="bind_chat_test",
    )
    record("reject_settings_limit_override", True, f"HTTP {code}: {err.splitlines()[0]}")

    # 5. Missing SQL_bind_project fails closed
    code, err = ch.expect_error(
        "SELECT count() FROM bind.events",
        contains="Unknown setting 'SQL_bind_project'",
        params={"readonly": "1", "quota_key": str(p_a)},
        user="bind_chat_test",
    )
    record("reject_missing_tenant_setting", True, f"HTTP {code}: {err.splitlines()[0]}")

    # 6. Out-of-range bigint / negative / non-numeric / zero SQL_bind_project rejected (no UInt32 wrap-around!)
    for bad_val in ("4294967297", "4294967296", "-1", "abc"):
        ch.expect_error(
            "SELECT project_id FROM bind.events",
            contains="Cannot parse",
            params={"SQL_bind_project": bad_val, "readonly": "1", "quota_key": str(p_a)},
            user="bind_chat_test",
        )
    zero_cnt = int(
        ch.execute(
            "SELECT count() FROM bind.events",
            params={"SQL_bind_project": "0", "readonly": "1", "quota_key": "0"},
            user="bind_chat_test",
        )
    )
    assert zero_cnt == 0
    record(
        "reject_uint32_overflow_and_invalid_ids",
        True,
        "4294967297 (2^32+1), 4294967296, -1, 'abc' rejected with CANNOT_PARSE_TEXT; 0 yields 0 rows",
    )

    # 7. Least-privilege boundaries: writes, BACKUP, system tables, table functions, SET ROLE
    ch.expect_error(
        "INSERT INTO bind.events (project_id, event_id, ts) VALUES (101, 1, now())",
        contains=("readonly", "not enough privileges"),
        params=p_a_params,
        user="bind_chat_test",
    )
    ch.expect_error(
        "BACKUP TABLE bind.logs TO Null",
        contains="not enough privileges",
        params=p_a_params,
        user="bind_chat_test",
    )
    for sys_tbl in ("system.parts", "system.users", "system.query_log", "system.processes"):
        ch.expect_error(
            f"SELECT count() FROM {sys_tbl}",
            contains="not enough privileges",
            params=p_a_params,
            user="bind_chat_test",
        )
    for tf_sql, expected_err in (
        ("SELECT * FROM file('nonexistent.txt', 'LineAsString') LIMIT 1", ("not enough privileges", "ACCESS_DENIED")),
        ("SELECT * FROM file('/etc/passwd', 'LineAsString') LIMIT 1", ("ACCESS_DENIED", "not enough privileges")),
        ("SELECT * FROM url('http://127.0.0.1:8123/', 'RawBLOB') LIMIT 1", ("not enough privileges", "ACCESS_DENIED")),
        ("SELECT * FROM remote('127.0.0.1', 'bind', 'events') LIMIT 1", ("not enough privileges", "ACCESS_DENIED")),
    ):
        ch.expect_error(
            tf_sql,
            contains=expected_err,
            params=p_a_params,
            user="bind_chat_test",
        )
    ch.expect_error(
        "SET ROLE NONE",
        contains=("readonly", "Cannot execute SET ROLE"),
        params=p_a_params,
        user="bind_chat_test",
    )
    sys_tables_seen = ch.execute(
        "SELECT concat(database, '.', name) FROM system.tables WHERE database = 'bind' ORDER BY name",
        params=p_a_params,
        user="bind_chat_test",
    ).splitlines()
    assert sys_tables_seen == ["bind.event_counts_1m", "bind.events", "bind.logs", "bind.template_counts_1m"], sys_tables_seen
    numbers_status, _, _ = ch.raw("SELECT count() FROM numbers(10)", params=p_a_params, user="bind_chat_test")
    record(
        "privilege_boundaries_enforced",
        True,
        f"INSERT/BACKUP/system.parts/users/query_log/processes/file()/url()/remote()/SET ROLE all denied; "
        f"system.tables lists only granted schema names (0 tenant rows) & numbers(10) HTTP {numbers_status} — both remain blocked by Layer 2 EXPLAIN AST",
    )

    # 8. SQL composition isolation (UNION ALL, subquery, CTE, JOIN)
    comp_queries = {
        "union_all": "SELECT project_id FROM bind.events UNION ALL SELECT project_id FROM bind.logs",
        "subquery": "SELECT project_id FROM (SELECT project_id, f01 FROM bind.events WHERE project_id IN (101, 202, 4294967295))",
        "cte_with": "WITH x AS (SELECT project_id, s01 FROM bind.events) SELECT project_id FROM x",
        "join_logs_events": "SELECT e.project_id FROM bind.events e INNER JOIN bind.logs l ON e.rec_seq = l.rec_seq",
    }
    for name, sql in comp_queries.items():
        rows = [int(x) for x in ch.execute(sql, params=p_a_params, user="bind_chat_test").splitlines() if x]
        assert rows and all(r == p_a for r in rows), f"{name} leaked rows: {rows}"
    record(
        "sql_composition_isolation",
        True,
        "UNION ALL, nested subquery, CTE WITH, and logs-JOIN-events all returned exclusively project 101",
    )

    # 9. throw_on_unmatched_row_policies = true enforcement
    ch.execute("DROP TABLE IF EXISTS bind._test_unmatched_rp SYNC")
    ch.execute("CREATE TABLE bind._test_unmatched_rp (project_id UInt32, x String) ENGINE = MergeTree ORDER BY project_id")
    ch.execute("INSERT INTO bind._test_unmatched_rp VALUES (101, 'a'), (202, 'b')")
    ch.execute("GRANT SELECT ON bind._test_unmatched_rp TO bind_chat_role, bind_dash_role")
    ch.execute(
        "CREATE ROW POLICY _test_dash_only ON bind._test_unmatched_rp USING project_id = accurateCast(getSetting('SQL_bind_project'), 'UInt32') TO bind_dash_role"
    )
    code, err = ch.expect_error(
        "SELECT * FROM bind._test_unmatched_rp",
        contains=("row polic", "ACCESS_DENIED", "not enough privileges"),
        params=p_a_params,
        user="bind_chat_test",
    )
    ch.execute("DROP ROW POLICY IF EXISTS _test_dash_only ON bind._test_unmatched_rp")
    ch.execute("REVOKE SELECT ON bind._test_unmatched_rp FROM bind_chat_role, bind_dash_role")
    ch.execute("DROP TABLE IF EXISTS bind._test_unmatched_rp SYNC")
    record("throw_on_unmatched_row_policies", True, f"HTTP {code}: {err.splitlines()[0]}")

    # 10. Quota keyed by client_key verification
    quota_rows = ch.execute(
        "SELECT quota_name, quota_key, queries FROM system.quotas_usage WHERE quota_name = 'bind_project_quota' ORDER BY quota_key"
    )
    assert "bind_project_quota" in quota_rows and str(p_a) in quota_rows, quota_rows
    record(
        "quota_keyed_by_client_key",
        True,
        f"system.quotas_usage tracks per-project client_key buckets: {quota_rows.splitlines()}",
    )

    # 11. EXPLAIN AST golden nodes on pinned ClickHouse 26.3.72.6 (§9 Layer 2)
    ast_samples = {
        "select_with_prelude": """
            WITH order_paid AS (SELECT ts, f01 AS amount_usd FROM bind.events WHERE project_id = 101)
            SELECT toStartOfDay(ts) AS day, sum(amount_usd) AS revenue FROM order_paid GROUP BY day
        """,
        "table_function": "SELECT * FROM numbers(10)",
        "settings_clause": "SELECT 1 SETTINGS max_execution_time = 999",
        "format_clause": "SELECT 1 FORMAT JSONEachRow",
        "into_outfile": "SELECT 1 INTO OUTFILE '/tmp/x'",
    }
    ast_nodes: dict[str, list[str]] = {}
    for label, sql in ast_samples.items():
        ast_text = ch.execute(f"EXPLAIN AST {sql}")
        lines = [line.strip() for line in ast_text.splitlines() if line.strip()]
        ast_nodes[label] = lines
    assert ast_nodes["select_with_prelude"][0] == "SelectWithUnionQuery (children 1)"
    assert any("TableIdentifier bind.events" == l for l in ast_nodes["select_with_prelude"])
    assert any("TableIdentifier order_paid" == l for l in ast_nodes["select_with_prelude"])
    assert any(l.startswith("Function numbers") for l in ast_nodes["table_function"])
    assert any(l == "Set" for l in ast_nodes["settings_clause"])
    assert ast_nodes["format_clause"][0] == "SelectWithUnionQuery (children 2)"
    assert any(l == "Identifier JSONEachRow" for l in ast_nodes["format_clause"])
    assert ast_nodes["into_outfile"][0] == "SelectWithUnionQuery (children 2)"
    assert any("/tmp/x" in l for l in ast_nodes["into_outfile"])
    results["explain_ast_golden_nodes"] = {
        "root_select": ast_nodes["select_with_prelude"][0],
        "table_refs": [l for l in ast_nodes["select_with_prelude"] if l.startswith("TableIdentifier")],
        "table_function": next(l for l in ast_nodes["table_function"] if l.startswith("Function numbers")),
        "settings_node": "Set",
        "format_root_and_node": [ast_nodes["format_clause"][0], "Identifier JSONEachRow"],
        "outfile_root_and_node": [ast_nodes["into_outfile"][0], next(l for l in ast_nodes["into_outfile"] if "/tmp/x" in l)],
    }
    record(
        "explain_ast_golden_nodes",
        True,
        json.dumps(results["explain_ast_golden_nodes"]),
    )

    # Cleanup ephemeral test users and fixture rows
    for sql in [
        "DROP USER IF EXISTS bind_chat_test, bind_dash_test, bind_load_test, bind_backfill_test, bind_admin_test",
        "TRUNCATE TABLE bind.logs SYNC",
        "TRUNCATE TABLE bind.template_counts_1m SYNC",
        "TRUNCATE TABLE bind.events SYNC",
        "TRUNCATE TABLE bind.event_counts_1m SYNC",
    ]:
        ch.execute(sql)

    print("WITNESS_01_JSON=" + json.dumps(results))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
