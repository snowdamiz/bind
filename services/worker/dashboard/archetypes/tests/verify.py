#!/usr/bin/env python3
"""Build the T6.3 fixture and check generated candidates without starting services."""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]


def build(scratch):
    source = scratch / "mesh"
    shutil.copytree(HERE / "mesh", source)
    shutil.copy2(ROOT / "services/api/logs_input.mpl", source)
    dependencies = {
        "bind-dashboard-archetypes": HERE.parent,
        "bind-query": ROOT / "lib/query",
        "bind-record": ROOT / "lib/record",
    }
    manifest = ['[package]', 'name = "bind-archetype-fixture"', 'version = "0.1.0"', '[dependencies]']
    manifest.extend(f'{name} = {{ path = {json.dumps(str(path))} }}' for name, path in dependencies.items())
    (source / "mesh.toml").write_text("\n".join(manifest) + "\n")
    binary = scratch / "fixture"
    meshc = os.environ.get("MESHC", str(ROOT / ".build/toolchain/bin/meshc"))
    subprocess.run([meshc, "build", source, "-o", binary], cwd=scratch, check=True, timeout=120)
    return binary


def read_case(binary, name):
    output = subprocess.run([binary], check=True, text=True, stdout=subprocess.PIPE, timeout=30,
                            env={**os.environ, "BIND_ARCHETYPE_SCENARIO": name})
    rows = [json.loads(line) for line in output.stdout.splitlines()]
    keys = [row["key"] for row in rows]
    assert keys == sorted(set(keys)), name
    grouped = {}
    for row in rows:
        assert row["ids"] == sorted(set(row["ids"]))
        material = ":".join([row["archetype"], *row["ids"]]).encode()
        assert row["key"] == hashlib.sha256(material).hexdigest()
        assert row["title"] and row["reason"] and row["page"], row
        grouped.setdefault(row["archetype"], []).append(row)
    return grouped


def one(groups, archetype):
    row, = groups[archetype]
    return row


def assert_query_semantics(positive):
    def ir(archetype):
        return one(positive, archetype)["query"]

    assert ir("revenue_total")["time"]["compare"] == "previous_period"
    assert ir("revenue_over_time")["measures"] == [{"name": "revenue", "agg": "sum", "field": "fld_Amount"}]
    assert one(positive, "revenue_total")["views"][0]["config"]["format"] == "currency_eur"
    assert ir("order_value")["measures"] == [
        {"name": "aov", "formula": "revenue / orders"},
        {"name": "revenue", "agg": "sum", "field": "fld_Amount"},
        {"name": "orders", "agg": "count"},
    ]
    assert ir("order_value_distribution")["field"] == "fld_Amount"
    assert ir("order_value_distribution")["percentiles"] == ["p50", "p95"]
    assert ir("revenue_by_dimension")["group_by"] == ["fld_Plan"]
    assert ir("retention")["cohort"] == {"event": "evt_Join"}
    assert ir("retention")["period"] == "week"
    assert ir("account_activity")["sort"]["by"] == "event_count"
    assert ir("top_accounts")["sort"]["by"] == "revenue"
    for name, role in [("signups", "actor"), ("active_users", "actor"), ("feature_usage", "actor"),
                       ("active_accounts", "account")]:
        for row in positive[name]:
            assert row["requires"] == "series_entity_role"
            measure, = row["query"]["measures"]
            assert measure["agg"] == "count_distinct" and measure["field"] == role
    assert {view["primitive"] for view in one(positive, "signups")["views"]} == {"timeseries", "metric_tile"}
    assert "fld_Flag" in one(positive, "feature_breakdown")["ids"]
    assert all("fld_Unknown" not in row["ids"] for rows in positive.values() for row in rows)
    assert not any("evt_Join" in row["ids"] or "evt_Faults" in row["ids"] for row in positive["feature_usage"])
    error_rate = one(positive, "error_rate")
    severity = {"field": "severity", "op": "gte", "value": 17}
    assert error_rate["query"]["measures"] == [
        {"name": "error_rate", "formula": "errors / total"},
        {"name": "errors", "agg": "count", "where": [severity]},
        {"name": "total", "agg": "count"},
    ]
    assert {view["primitive"]: view["requires"] for view in error_rate["views"]} == {
        "metric_tile": None, "timeseries": "series_measure_projection",
    }
    assert ir("recent_errors")["filters"] == [severity]
    assert {tuple(row["query"]["group_by"]) for row in positive["top_errors"]} == {("fld_Error",), ("fld_Message",)}
    for row in positive["top_errors"]:
        assert row["query"]["filters"] == [{"field": row["query"]["group_by"][0], "op": "exists"}]
        assert row["views"][0]["config"]["row_link"] == {"to": "logs", "filters_from": ["time", "group"]}
        assert row["views"][0]["requires"] == "registry_group_logs"
    assert [m["agg"] for m in ir("latency_percentiles")["measures"]] == ["p50", "p95", "p99"]
    assert ir("latency_by_route")["measures"] == [{"name": "p95", "agg": "p95", "field": "fld_Latency"}]
    assert ir("throughput")["measures"] == [{"name": "rps", "agg": "rate"}]
    assert ir("throughput")["source"] == {"event": "evt_Request"}
    assert ir("status_breakdown")["group_by"] == ["fld_Status"]
    assert one(positive, "status_breakdown")["views"][0]["config"]["stack"] is True
    assert one(positive, "release_comparison")["requires"] == "breakdown_forward_formula"
    assert ir("release_comparison")["measures"] == error_rate["query"]["measures"]
    assert ir("release_comparison")["group_by"] == ["release"]
    assert ir("ingestion_health")["time"]["interval"] == "1m"
    assert ir("ingestion_health")["group_by"] == ["service"]
    for name in ("error_rate", "recent_errors", "ingestion_health", "release_comparison"):
        assert ir(name)["source"] == {"scope": "project"}
    unparsed = one(positive, "unparsed_share")
    assert unparsed["query"] is None and unparsed["requires"] == "active_parser_coverage"
    assert [ir(name)["measures"][0]["agg"] for name in ("generic_count", "generic_bytes", "generic_ratio")] == [
        "sum", "sum", "avg",
    ]
    assert ir("generic_geo_country")["group_by"] == ["fld_Country"]
    assert ir("generic_version")["group_by"] == ["fld_Version"]


def verify_compilers(binary, cases):
    for name, groups in cases.items():
        for rows in groups.values():
            for row in rows:
                query = row["query"]
                if query is None:
                    continue
                request = {
                    "query": query,
                    "requires": row["requires"],
                    "scalar_tile": query["kind"] == "series"
                    and any(view["primitive"] == "metric_tile" for view in row["views"]),
                }
                result = subprocess.run([binary], input=json.dumps(request) + "\n", capture_output=True,
                                        text=True, timeout=30, env={
                                            **os.environ, "BIND_ARCHETYPE_SCENARIO": name,
                                            "BIND_ARCHETYPE_ACTION": "compile",
                                        })
                assert result.returncode == 0, (name, row["archetype"], result.stderr)
                if row["requires"] is not None:
                    assert result.stdout.strip() == row["requires"]
                else:
                    assert "project_id = 19" in result.stdout, (name, row["archetype"])


def verify_schema(cases, scratch):
    schema = ROOT / "lib/query/schema"
    if not (schema / "node_modules/ajv").is_dir():
        cached = scratch / "schema"
        cached.mkdir()
        for name in ("package.json", "package-lock.json"):
            shutil.copy2(schema / name, cached)
        for name in ("scripts", "schemas"):
            shutil.copytree(schema / name, cached / name)
        subprocess.run(["npm", "ci", "--offline", "--ignore-scripts", "--no-audit", "--no-fund", "--logs-max=0"],
                       cwd=cached, check=True, capture_output=True, text=True, timeout=30)
        schema = cached
    queries, items = [], []
    for name, groups in cases.items():
        for rows in groups.values():
            for row in rows:
                stem = f'{name}-{row["key"]}'
                if row["query"] is not None:
                    path = scratch / f"{stem}-query.json"
                    path.write_text(json.dumps(row["query"]))
                    queries.append(path)
                for view in row["views"]:
                    if view["item"] is not None:
                        path = scratch / f'{stem}-{view["primitive"]}.json'
                        path.write_text(json.dumps(view["item"]))
                        items.append(path)
    for target, paths in (("query-ir", queries), ("item-spec", items)):
        result = subprocess.run(["node", schema / "scripts/validate.mjs", "--schema", target, *paths],
                                text=True, capture_output=True, timeout=30)
        if result.returncode:
            raise AssertionError(result.stderr or result.stdout)
    return len(queries), len(items)


def main(binary, scratch):
    cases = {name: read_case(binary, name) for name in (
        "positive", "renamed", "empty", "negative", "money-null-boundary", "money-stats-missing",
        "money-distribution-boundary", "outflow", "outflow-event", "route-boundary", "funnel-shared",
        "signup-small", "signup-no-majority", "signup-at-50", "signup-tie",
        "retention-days", "retention-actors", "feature-cardinality", "zero-volume", "throughput-fallback",
    )}
    positive = cases["positive"]
    always = {"ingestion_health", "unparsed_share"}
    assert set(positive) == always | {
        "revenue_total", "revenue_over_time", "order_value", "order_value_distribution", "revenue_by_dimension",
        "signups", "activation_funnel", "retention", "active_users", "feature_usage", "feature_breakdown",
        "account_activity", "active_accounts", "top_accounts", "error_rate", "top_errors", "recent_errors",
        "latency_percentiles", "latency_by_route", "throughput", "status_breakdown", "release_comparison",
        "generic_count", "generic_bytes", "generic_ratio", "generic_geo_country", "generic_version",
    }
    assert cases["empty"] == {name: positive[name] for name in always}
    assert set(cases["negative"]) == always | {"throughput"}
    assert all(row["requires"] == "project_event_filter" for row in cases["negative"]["throughput"])
    for name in ("money-null-boundary", "money-stats-missing"):
        assert set(cases[name]) == always | {"throughput", "revenue_by_dimension", "account_activity",
                                             "active_accounts", "top_accounts"}
    assert "order_value_distribution" not in cases["money-distribution-boundary"]
    assert "revenue_by_dimension" not in cases["money-distribution-boundary"]
    for name in ("outflow", "outflow-event"):
        for archetype in ("revenue_total", "revenue_over_time", "order_value", "order_value_distribution",
                          "revenue_by_dimension", "top_accounts"):
            row = one(cases[name], archetype)
            assert row["relevance"] == 40 and "revenue" not in row["title"].lower()
            assert '"revenue"' not in json.dumps(row["query"])
            assert row["key"] == one(positive, archetype)["key"]
    assert "latency_by_route" not in cases["route-boundary"]
    assert "activation_funnel" not in cases["funnel-shared"]
    assert "signups" not in cases["signup-no-majority"]
    assert "evt_Name" in one(cases["signup-small"], "signups")["ids"]
    assert "evt_Obsrv" in one(cases["signup-at-50"], "signups")["ids"]
    assert "evt_Name" in one(cases["signup-tie"], "signups")["ids"]
    assert all("retention" not in cases[name] for name in ("retention-days", "retention-actors"))
    dimension = one(cases["feature-cardinality"], "feature_breakdown")
    assert dimension["query"]["group_by"] == ["fld_Plan"]
    assert set(cases["zero-volume"]) == always | {"feature_usage"}
    assert {tuple(row["ids"]) for row in cases["throughput-fallback"]["throughput"]} == {
        ("evt_High",), ("evt_AAAA",), ("evt_BBBB",),
    }
    for row in cases["throughput-fallback"]["throughput"]:
        assert row["query"] is None and row["requires"] == "project_event_filter"
    funnels = {tuple(step["event"] for step in row["query"]["steps"]) for row in positive["activation_funnel"]}
    assert funnels == {
        ("evt_Join", "evt_Export", "evt_Deploy"),
        ("evt_Join", "evt_Visit", "evt_Export", "evt_Deploy"),
        ("evt_Join", "evt_Visit", "evt_Export", "evt_Invite", "evt_Deploy"),
    }
    assert_query_semantics(positive)
    for archetype, rows in positive.items():
        renamed = cases["renamed"][archetype]
        assert [row["key"] for row in rows] == [row["key"] for row in renamed], archetype
    assert one(positive, "feature_breakdown")["title"] != one(cases["renamed"], "feature_breakdown")["title"]
    assert read_case(binary, "positive") == positive
    assert_query_semantics(cases["renamed"])
    queries, items = verify_schema(cases, scratch)
    verify_compilers(binary, cases)
    print(f"PASS {len(positive)} archetypes across {len(cases)} scenarios, including trigger boundaries, rename identity and deterministic replay")
    print(f"PASS {queries} Query IR and {items} ItemSpecs validated against the closed JSON Schemas")
    print("PASS current SQL compilers accepted executable candidates and reproduced the entity-role series and breakdown formula rejections")


if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-t63-") as directory:
        scratch = Path(directory)
        main(build(scratch), scratch)
