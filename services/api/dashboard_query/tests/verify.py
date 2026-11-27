#!/usr/bin/env python3
"""Exercise the real dashboard HTTP, membership, registry and read roles without a browser."""

from copy import deepcopy
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(HERE.parents[1] / "tests"))
from verify_logs import (CLIENT_HEADER, FOREIGN, ORIGIN, PROJECT, RESTRICTED, ROOT, TEMPLATE, USER_ID, VISIBLE_ORG,
                         api_process, append_deletion, call, clickhouse, cors, database, login, mock_email, open_port,
                         provision, provision_logs_authority, seed, status)
from native_clickhouse import native_clickhouse

EVENT = "evt_01JD8Q2KZZ"
PRICE = "fld_01JD8Q2M9B"
PLAN = "fld_01JD8Q2M9F"


def prepare_registry(sql, current):
    provision_logs_authority(sql)
    sql("-c", f"""
      INSERT INTO registry_event_types (project_id, id, name) VALUES
        ({PROJECT}, '{EVENT}', 'order.paid'), ({FOREIGN}, 'evt_Foreign', 'Foreign');
      INSERT INTO registry_entities (project_id, id, name) VALUES ({PROJECT}, 'ent_Timeline', 'Customer account');
      INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot, entity_id)
        VALUES ({PROJECT}, 'fld_TimelineAccount', '{EVENT}', 'account_id', 'string', 'account', 'ent_Timeline');
      INSERT INTO registry_fields (project_id, id, event_type_id, name, field_type, slot, retired_at) VALUES
        ({PROJECT}, '{PRICE}', '{EVENT}', 'price', 'int', 'i01', NULL),
        ({PROJECT}, '{PLAN}', '{EVENT}', 'plan', 'string', 's01', NULL),
        ({PROJECT}, 'fld_Retired', '{EVENT}', 'old_price', 'int', 'i03', now()),
        ({FOREIGN}, 'fld_Foreign', 'evt_Foreign', 'private', 'int', 'i02', NULL);
      INSERT INTO registry_templates (project_id, id, event_type_id, status, source, match_pattern)
        VALUES ({PROJECT}, 'tpl_Orders', '{EVENT}', 'active', '{{"kind":"mined"}}', '{{"kind":"text"}}');
      INSERT INTO registry_parser_specs (project_id, template_id, event_type_id, version, spec)
        SELECT {PROJECT}, 'tpl_Orders', '{EVENT}', version,
          jsonb_build_object('template', 'tpl_Orders', 'version', version,
            'origin', 'user', 'status', 'active', 'match', '{{"kind":"text"}}'::jsonb,
            'fields', '[{{"id":"{PRICE}","type":"int"}},{{"id":"fld_TimelineAccount","type":"string"}}]'::jsonb ||
              CASE WHEN version = 2 THEN '[{{"id":"{PLAN}","type":"string"}}]'::jsonb ELSE '[]'::jsonb END,
            'tests', '[]'::jsonb)
        FROM generate_series(1, 2) AS version;
      INSERT INTO registry_project_snapshots (project_id, bundle)
      SELECT {PROJECT}, jsonb_build_object('specs', jsonb_agg(p.spec::text ORDER BY p.version), 'storage',
        jsonb_build_object('version', 1, 'parsers', jsonb_agg(jsonb_build_object(
          'template_id', t.id, 'parser_version', p.version, 'event_type_id', e.id,
          'template_storage_id', t.storage_id::text, 'event_type_storage_id', e.storage_id::text,
          'fields', jsonb_build_array(jsonb_build_object('field_id', '{PRICE}', 'type', 'int', 'pii', 'none',
            'slot', CASE WHEN p.version = 1 THEN 'i01' ELSE 'i02' END),
            jsonb_build_object('field_id', 'fld_TimelineAccount', 'type', 'string', 'pii', 'none', 'slot', 'account')) ||
              CASE WHEN p.version = 2 THEN
                '[{{"field_id":"{PLAN}","type":"string","pii":"none","slot":"s01"}}]'::jsonb
              ELSE '[]'::jsonb END) ORDER BY p.version)))
      FROM registry_parser_specs p JOIN registry_templates t ON (t.project_id, t.id) = (p.project_id, p.template_id)
        JOIN registry_event_types e ON (e.project_id, e.id) = (p.project_id, p.event_type_id)
      WHERE p.project_id = {PROJECT};
      INSERT INTO registry_live_versions (project_id, template_id, parser_version, published_snapshot_version)
        SELECT p.project_id, p.template_id, p.version, s.snapshot_version
        FROM registry_parser_specs p JOIN registry_project_snapshots s USING (project_id);
      INSERT INTO event_generations (project_id, request_id, template_id, parser_version, snapshot_version, published)
        SELECT project_id, gen_random_uuid(), 'tpl_Orders', 2, snapshot_version, published
        FROM registry_project_snapshots CROSS JOIN (VALUES (true), (false)) AS states(published)
        ORDER BY published DESC;
      INSERT INTO event_generation_members
        SELECT {PROJECT}, generation, 1, 0, 1, 'production', '{current}'::timestamptz, 'production', '{current}'::timestamptz
        FROM event_generations WHERE published;
    """)
    assert append_deletion(sql, 1, "record_ids", [3]) == "1"
    event = sql("-c", f"SELECT storage_id FROM registry_event_types WHERE project_id = {PROJECT}")
    template = sql("-c", f"SELECT storage_id FROM registry_templates WHERE project_id = {PROJECT}")
    published = sql("-c", "SELECT generation FROM event_generations WHERE published")
    pending = sql("-c", "SELECT generation FROM event_generations WHERE NOT published")
    return int(event), int(template), int(published), int(pending)


def seed_events(ch, ids, current, previous):
    event, template, published, pending = ids

    def row(seq, price, at=current, **changes):
        timestamp = at.strftime("%Y-%m-%d %H:%M:%S")
        return dict(ts=timestamp, ingest_ts=timestamp, retention_days=396, project_id=int(PROJECT),
                    event_id=event, template_id=template, parser_version=1, rec_seq=seq,
                    severity=17, env="production", service="checkout", i01=price) | changes

    rows = [row(1, 999), row(1, 999, parser_version=2, gen=published, i02=42, s01="growth"), row(2, 15),
            row(3, 999), row(4, 999, parser_version=2, gen=pending, i02=999),
            row(5, 9007199254740995, env="staging"),
            row(6, 999, project_id=int(FOREIGN)), row(7, 10, at=previous, severity=9),
            row(8, 77, at=current - timedelta(days=66))]
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)), user="logs_seed")


def dashboard_selects(ch):
    ch.execute("SYSTEM FLUSH LOGS")
    return int(ch.execute("SELECT count() FROM system.query_log WHERE type = 'QueryFinish' "
                          "AND query_kind = 'Select' AND initial_user IN ('bind_dash', 'bind_dash_long')"))


def order_query(start, end):
    return {"kind": "series", "source": {"event": EVENT},
            "time": {"from": start.isoformat(), "until": end.isoformat(), "interval": "1h"},
            "measures": [{"name": "orders", "agg": "count"}]}


def verify_breakdown(post, sql, ch, current, logs_base):
    start = current - timedelta(days=15)
    end = current + timedelta(hours=1)
    window = {"from": start.isoformat(), "until": end.isoformat()}
    query = {
        "kind": "breakdown", "source": {"event": EVENT}, "group_by": ["env"], "time": window,
        "measures": [{"name": "revenue", "agg": "sum", "field": PRICE},
                     {"name": "orders", "agg": "count"},
                     {"name": "aov", "formula": "revenue / orders"}],
    }
    baseline = dashboard_selects(ch)
    for bad in (
        query | {"limit": 201},
        query | {"limit": 1.1},
        query | {"other_bucket": "true"},
        query | {"group_by": []},
        query | {"group_by": ["env", "env"]},
        query | {"group_by": ["env", "service", "release"]},
        query | {"sort": {"by": "severity", "direction": "asc"}},
        query | {"sort": {"by": "orders", "direction": "random"}},
        query | {"sort": {"by": "orders", "direction": "desc", "project_id": FOREIGN}},
        query | {"group_by": ["fld_Foreign"]},
        query | {"time": window | {"interval": "1d"}},
    ):
        status(post(bad), 400, "invalid_dashboard_query")
    assert dashboard_selects(ch) == baseline

    _, sorted_dimensions = status(post(query | {"sort": {"by": "env", "direction": "asc"}}), 200)
    assert sorted_dimensions["group_by"] == ["env"] and sorted_dimensions["interval_seconds"] is None
    assert [(row["d0"], int(row["m0"])) for row in sorted_dimensions["rows"]] == [
        ("production", 57), ("staging", 9007199254740995),
    ], sorted_dimensions
    assert sorted_dimensions["sample"] == sorted_dimensions["rows"]
    _, sorted_measure = status(post(query | {"limit": 1.0, "sort": {"by": "aov", "direction": "asc"}}), 200)
    assert [(row["d0"], row["m2"]) for row in sorted_measure["rows"]] == [("production", 28.5)]

    compare = query | {"group_by": ["env", "severity"], "limit": 1,
                       "other_bucket": True, "time": window | {"compare": "previous_period"}}
    reads = dashboard_selects(ch)
    _, compared = status(post(compare), 200)
    assert dashboard_selects(ch) == reads + 1
    assert compared["group_by"] == ["env", "severity"] and compared["row_count"] == 3
    assert [(row["period"], row["is_other"], row["d0"], row["d1"], int(row["m0"]), int(row["m1"]))
            for row in compared["rows"]] == [
        (0, False, "staging", 17, 9007199254740995, 1),
        (0, True, None, None, 57, 2),
        (1, False, "production", 9, 10, 1),
    ], compared
    assert compared["rows"][1]["m2"] == 28.5
    _, without_other = status(post(compare | {"other_bucket": False}), 200)
    assert [row["period"] for row in without_other["rows"]] == [0, 1] and without_other["row_count"] == 2

    _, null_group = status(post(query | {"group_by": [PLAN], "limit": 1, "other_bucket": True}), 200)
    assert [(row["d0"], row["is_other"]) for row in null_group["rows"]] == [(None, False), (None, True)], null_group
    _, omitted = status(post(query | {"filters": [{"field": PLAN, "op": "exists", "value": False}]}), 200)
    assert sum(int(row["m0"]) for row in omitted["rows"]) == 9007199254741010, omitted
    _, wide_in = status(post(query | {"filters": [{"field": PRICE, "op": "in", "value": list(range(10, 64))}]}), 200)
    assert [(row["d0"], int(row["m0"])) for row in wide_in["rows"]] == [("production", 57)], wide_in

    project = {"kind": "breakdown", "source": {"scope": "project"}, "group_by": ["severity"],
               "measures": [{"name": "logs", "agg": "count"}],
               "time": {"from_ns": str(logs_base + 1), "until_ns": str(logs_base + 3)}}
    _, raw_logs = status(post(project), 200)
    assert sum(int(row["m0"]) for row in raw_logs["rows"]) == 3, raw_logs

    long_compare = compare | {"time": {"from": (current - timedelta(days=40)).isoformat(),
                                      "until": end.isoformat(), "compare": "previous_period"}}
    _, cold = status(post(long_compare), 200)
    assert [int(row["m0"]) for row in cold["rows"] if row["period"] == 1] == [77], cold
    ch.execute("SYSTEM FLUSH LOGS")
    assert ch.execute("SELECT initial_user FROM system.query_log WHERE type = 'QueryFinish' "
                      "AND query_kind = 'Select' AND initial_user IN ('bind_dash', 'bind_dash_long') "
                      "ORDER BY event_time_microseconds DESC LIMIT 1") == "bind_dash_long"

    _, initial = status(post(query), 200)
    sql("-c", f"UPDATE registry_event_types SET name = 'Orders' WHERE project_id = {PROJECT} AND id = '{EVENT}'")
    _, updated = status(post(query), 200)
    assert not updated["cache_hit"] and updated["rows"] == initial["rows"], updated
    print("PASS live breakdown sort, exact values, Other, nulls, previous periods, catalogue epochs and long-range reads")


def verify_absolute_bucket_rollover(post, sql, query):
    sql("-c", """
      ALTER FUNCTION public.dashboard_save_basis(bigint) RENAME TO fixture_original_save_basis;
      CREATE FUNCTION public.dashboard_save_basis(p_project bigint)
      RETURNS TABLE(registry_epoch bigint, deletion_epoch bigint, decision text)
      LANGUAGE plpgsql STABLE AS $$
      BEGIN
        PERFORM pg_sleep(1.05);
        RETURN QUERY SELECT * FROM public.fixture_original_save_basis(p_project);
      END;
      $$;
    """)
    try:
        _, data = status(post(query), 200)
        assert [int(row["m0"]) for row in data["rows"]] == [3]
        assert not data["cache_hit"] and data["expires_at_ms"] is None
    finally:
        sql("-c", """
          DROP FUNCTION public.dashboard_save_basis(bigint);
          ALTER FUNCTION public.fixture_original_save_basis(bigint) RENAME TO dashboard_save_basis;
        """)
    print("PASS an absolute one-second Series request crossing a cache bucket still returns the scoped rows")


def verify(port, cookie, csrf, sql, ch, logs_base, current, cold_query):
    path = f"/v1/projects/{PROJECT}/dashboard/query"
    fixture = ROOT / "lib/query/schema/fixtures/valid/query-section7-series.json"
    query = json.loads(fixture.read_text())
    scalar = json.loads(fixture.with_name("query-01-scalar.json").read_text())
    scalar["measures"] += [{"name": "errors", "agg": "count", "where": [{"field": "severity", "op": "gte", "value": 17}]}]

    def post(body=query, route=path, **options):
        return call(port, "POST", route, body, **({"cookie": cookie, "csrf": csrf} | options))

    def select_count():
        return dashboard_selects(ch)

    baseline = select_count()
    status(post(cookie=None), 401, "unauthenticated")
    status(post(csrf="incorrect"), 403, "csrf_mismatch")
    status(post(origin="https://other.bind.example"), 403, "origin_mismatch")
    for project in [FOREIGN, RESTRICTED]:
        status(post(route=f"/v1/projects/{project}/dashboard/query"), 404, "project_not_found")
    for bad in (
        query | {"kind": "logs"}, query | {"project_id": FOREIGN}, query | {"filters": None},
        query | {"source": {"event": EVENT, "project_id": FOREIGN}},
        query | {"source": {"event": "evt_Foreign"}},
        query | {"source": {"events": [EVENT, EVENT]}},
        query | {"time": {"range": "1d", "from_ns": "0", "until_ns": "1"}},
        query | {"time": query["time"] | {"deletion_epoch": 0}},
        query | {"filters": [{"field": PRICE, "op": "gte", "value": "42"}]},
        query | {"filters": [{"field": "severity", "op": "gte", "value": 17.5}]},
        query | {"measures": [{"name": "total", "agg": "count", "field": PRICE}]},
        query | {"measures": [{"name": "revenue", "agg": "sum", "field": "fld_Retired"}]},
        query | {"measures": [{"name": "revenue", "agg": "sum", "field": "fld_Foreign"}]},
        query | {"measures": [{"name": "bad", "formula": "(orders / 2"}]},
        scalar | {"group_by": []},
        scalar | {"time": scalar["time"] | {"interval": "auto"}},
        scalar | {"measures": [{"name": "old", "agg": "sum", "field": "fld_Retired"}]},
    ):
        try:
            status(post(bad), 400, "invalid_dashboard_query")
        except (OSError, AssertionError) as error:
            raise AssertionError(f"unexpected response for {bad}") from error
    assert select_count() == baseline
    print("PASS session, origin, CSRF, membership, foreign/retired and malformed IR rejected before ClickHouse")

    headers, first = status(post(route=path + f"?SQL_bind_project={FOREIGN}&readonly=0"), 200)
    cors(headers)
    assert first["measures"] == ["revenue", "orders", "aov"], first
    assert first["interval_seconds"] == 86400 and first["row_count"] == 2, first
    assert [(row["period"], int(row["m0"]), int(row["m1"]), row["m2"]) for row in first["rows"]] == [
        (0, 57, 2, 28.5), (1, 10, 1, 10.0)
    ], first
    assert not first["cache_hit"] and first["sample"] == first["rows"], first
    time.sleep(0.04)
    _, cached = status(post(), 200)
    assert cached["cache_hit"] and cached["age_ms"] > first["age_ms"], cached
    assert cached["sample"] == first["sample"] and cached["queried_at_ms"] == first["queried_at_ms"], cached
    assert cached["expires_at_ms"] > cached["queried_at_ms"] and select_count() == baseline + 1
    print("PASS section 7 count, sum, formula, previous-period compare, both visibility predicates and cached sample/freshness")

    _, cold = status(post(cold_query), 200)
    assert [int(row["m0"]) for row in cold["rows"] if row["m0"]] == [1], cold
    assert select_count() == baseline + 2
    assert ch.execute("SELECT initial_user FROM system.query_log WHERE type = 'QueryFinish' "
                      "AND query_kind = 'Select' AND initial_user IN ('bind_dash', 'bind_dash_long') "
                      "ORDER BY event_time_microseconds DESC LIMIT 1") == "bind_dash_long"
    print("PASS a cold-only event is returned by the long-range reader")

    typed = deepcopy(query)
    typed["time"] = {"from": (current - timedelta(minutes=1)).isoformat(),
                     "until": (current + timedelta(minutes=1)).isoformat(), "interval": "1m"}
    typed["group_by"] = ["service", PRICE]
    typed["filters"] += [{"field": PRICE, "op": "in", "value": [42, 999]}]
    typed["measures"] += [{"name": "errors", "agg": "count", "where": [{"field": "severity", "op": "gte", "value": 17}]},
                          {"name": "precedence", "formula": "-(2) + orders"}]
    status(post(typed), 400, "invalid_dashboard_query")
    typed["measures"][-1]["formula"] = "(revenue - 2 * errors) / -orders"
    _, filtered = status(post(typed), 200)
    assert filtered["row_count"] == 1, filtered
    row, = filtered["rows"]
    assert row["g0"] == "checkout" and int(row["g1"]) == 42 and int(row["m3"]) == 1 and row["m4"] == -40, row
    print("PASS typed measure filters, numeric IN, field-era slot moves, group aliases and formula precedence")

    project_query = {
        "kind": "series", "source": {"scope": "project"}, "measures": [{"name": "total", "agg": "count"}],
        "time": {"from_ns": str(logs_base + 1), "until_ns": str(logs_base + 3), "interval": "1s"},
    }
    _, project_series = status(post(project_query), 200)
    assert [int(row["m0"]) for row in project_series["rows"]] == [3], project_series
    print("PASS bounded raw Logs source for project-wide series")

    _, first_scalar = status(post(scalar), 200)
    assert first_scalar["current"] == {"revenue": "57", "orders": "2", "aov": "28.5", "errors": "2"}, first_scalar
    assert first_scalar["previous"] == {"revenue": "10", "orders": "1", "aov": "10", "errors": "0"}, first_scalar
    remaining_ms = first_scalar["expires_at_ms"] - time.time_ns() // 1_000_000
    if remaining_ms < 1000:
        time.sleep(max(0, remaining_ms) / 1000 + 0.05)
        _, first_scalar = status(post(scalar), 200)
    reads_before_hit = select_count()
    _, cached_scalar = status(post(scalar), 200)
    assert cached_scalar["cache_hit"] and cached_scalar["current"] == first_scalar["current"], cached_scalar
    assert cached_scalar["queried_at_ms"] == first_scalar["queried_at_ms"] and select_count() == reads_before_hit

    wide = deepcopy(scalar)
    wide.pop("time")
    wide["filters"] = [{"field": PRICE, "op": "eq", "value": 9007199254740995}]
    wide["measures"] = [scalar["measures"][0]]
    _, exact = status(post(wide), 200)
    assert exact["current"] == {"revenue": "9007199254740995"} and exact["previous"] is None, exact

    project_scalar = project_query | {
        "kind": "scalar", "time": {"from_ns": str(logs_base + 1), "until_ns": str(logs_base + 3)},
        "measures": project_query["measures"] + [{"name": "templates", "agg": "count_distinct", "field": "template"}],
    }
    _, project_values = status(post(project_scalar), 200)
    assert project_values["current"] == {"total": "3", "templates": "2"}, project_values
    print("PASS scalar periods, measure-local filters, cached results, project Log counts and exact large integers")

    logs_query = {"kind": "logs", "from_ns": str(logs_base + 1), "until_ns": str(logs_base + 3), "limit": 1}
    logs_route = f"/v1/projects/{PROJECT}/logs/query"
    _, logs = status(post(logs_query, route=logs_route), 200)
    assert set(logs) == {"rows", "next_cursor"} and len(logs["rows"]) == 1 and logs["next_cursor"], logs
    verify_breakdown(post, sql, ch, current, logs_base)
    verify_absolute_bucket_rollover(post, sql, project_query)

    # Neither registry epoch refresh nor deletion invalidation relies on a process restart.
    sql("-c", f"INSERT INTO registry_project_snapshots (project_id, bundle) VALUES ({PROJECT}, '{{}}')")
    _, refreshed = status(post(), 200)
    assert not refreshed["cache_hit"] and refreshed["sample"] == first["sample"], refreshed
    assert append_deletion(sql, 2, "record_ids", [2]) == "2"
    _, after = status(post(), 200)
    assert not after["cache_hit"] and int(after["rows"][0]["m1"]) == 1, after
    _, scalar_after = status(post(scalar), 200)
    assert not scalar_after["cache_hit"] and scalar_after["current"]["revenue"] == "42", scalar_after
    reads_before_pending = select_count()
    assert append_deletion(sql, 3, "actor", value_digest="a" * 64) == "3"
    status(post(), 503, "dashboard_query_unavailable")
    status(post(scalar), 503, "dashboard_query_unavailable")
    assert select_count() == reads_before_pending
    assert append_deletion(sql, 4, "project") == "4"
    _, deleted = status(post(), 200)
    assert not deleted["cache_hit"] and deleted["rows"] == [] and deleted["sample"] == [], deleted
    _, scalar_deleted = status(post(scalar), 200)
    assert scalar_deleted["current"] == {"revenue": None, "orders": "0", "aov": None, "errors": "0"}, scalar_deleted
    ch.execute("SYSTEM FLUSH LOGS")
    roles = ch.execute("SELECT DISTINCT initial_user, Settings['readonly'] FROM system.query_log "
                       "WHERE type = 'QueryFinish' AND query_kind = 'Select' "
                       "AND initial_user IN ('bind_dash', 'bind_dash_long') ORDER BY initial_user")
    assert roles == "bind_dash\t1\nbind_dash_long\t1", roles
    quota_keys = ch.execute("SELECT DISTINCT quota_key FROM system.quotas_usage "
                            "WHERE quota_name = 'bind_project_quota' AND queries > 0")
    assert quota_keys == PROJECT, quota_keys
    print("PASS scoped read-only roles, durable registry and deletion invalidation, pending journal fails closed")

    assert status(post(logs_query, route=logs_route), 200)[1] == {"rows": [], "next_cursor": None}
    sql("-c", f"DELETE FROM memberships WHERE org_id = '{VISIBLE_ORG}' AND user_id = '{USER_ID}'")
    status(post(), 404, "project_not_found")
    print("PASS existing Logs response envelope and current membership revocation")


def main():
    meshc = os.environ.get("MESHC", "meshc")
    with TemporaryDirectory(prefix="bind-dashboard-query-") as temp:
        work = Path(temp)
        api = work / "api"
        subprocess.run([meshc, "build", ROOT / "services/api", "-o", api], check=True, timeout=150)
        engine = native_clickhouse(work) if os.environ.get("CLICKHOUSE_BIN") else clickhouse()
        with database(work) as (url, sql), mock_email() as mail, engine as ch:
            print(f"PostgreSQL {sql('-c', 'SHOW server_version')} / ClickHouse {ch.execute('SELECT version()')}")
            provision(sql)
            today = datetime.now(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0)
            current, previous = today - timedelta(days=2), today - timedelta(days=32)
            ids = prepare_registry(sql, current)
            migration, = (ROOT / "db/migrations/postgres").glob("*_dashboard_save_authority.up.sql")
            sql("-1", "-f", migration)
            hot, cold = secrets.token_hex(24), secrets.token_hex(24)
            logs_base = seed(ch, hot)
            ch.execute(f"CREATE USER bind_dash_long IDENTIFIED WITH sha256_password BY '{cold}' "
                       "DEFAULT ROLE bind_dash_long_range_role SETTINGS log_query_settings = 1")
            seed_events(ch, ids, current, previous)
            (work / "email_api_key").write_text("fixture-server-token\n")
            mail.release.set()
            env = {key: value for key, value in os.environ.items() if not key.startswith("BIND_")}
            env.update({
                "CREDENTIALS_DIRECTORY": str(work), "BIND_AUTH_DATABASE_URL": url.replace("//postgres@", "//bind_api@"),
                "BIND_AUTH_EMAIL_TEMPLATE": str(TEMPLATE), "BIND_AUTH_EMAIL_SENDER": "login@bind.example",
                "BIND_AUTH_SUPPORT_EMAIL": "support@bind.example", "BIND_AUTH_CLIENT_IP_HEADER": CLIENT_HEADER,
                "BIND_AUTH_POSTMARK_ENDPOINT": f"http://127.0.0.1:{mail.server_port}/email", "BIND_APP_ORIGIN": ORIGIN,
                "BIND_PUBLIC_DAILY_BYTE_CAP": "1048576", "BIND_CLICKHOUSE_URL": ch.url,
            })
            port = open_port()
            recent = order_query(current - timedelta(hours=1), current + timedelta(hours=1))
            historical = order_query(current - timedelta(days=67), current - timedelta(days=65))
            route = f"/v1/projects/{PROJECT}/dashboard/query"
            with api_process(api, env, port):
                cookie, csrf = login(port, mail)
                status(call(port, "POST", route, recent, cookie=cookie, csrf=csrf), 503, "dashboard_query_unavailable")
                assert dashboard_selects(ch) == 0
            (work / "clickhouse_password").write_text(hot + "\n")
            with api_process(api, env, port):
                status(call(port, "POST", route, historical, cookie=cookie, csrf=csrf), 503, "dashboard_query_unavailable")
                assert dashboard_selects(ch) == 0
                _, hot_result = status(call(port, "POST", route, recent, cookie=cookie, csrf=csrf), 200)
                assert sum(int(row["m0"]) for row in hot_result["rows"]) == 3, hot_result
            print("PASS absent reader credentials fail closed and a short-range credential serves recent data")
            (work / "clickhouse_dash_long_password").write_text(cold + "\n")
            with api_process(api, env, port):
                verify(port, cookie, csrf, sql, ch, logs_base, current, historical)


if __name__ == "__main__":
    main()
