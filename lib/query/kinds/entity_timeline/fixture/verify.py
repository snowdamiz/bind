#!/usr/bin/env python3
"""Run the native entity timeline compiler and execute its output on ClickHouse."""

import difflib
import json
import os
from datetime import datetime, timezone
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import uuid


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
STORAGE = ROOT / "evals/storage"
sys.path.insert(0, str(STORAGE))
from ch_http import CHClient


ACTOR = "user'\\\t\n雪--"
TEMPLATE = 9223372036854775807
EVENT_A = 9007199254740993
EVENT_B = 9007199254740995
SEQ_BASE = 18446744073709551600


def run(binary, **fixture_env):
    env = {**os.environ, "FIXTURE_MODE": "", **fixture_env}
    return subprocess.check_output([binary], env=env, text=True, timeout=60)


def check_golden(binary):
    sql, params = run(binary, FIXTURE_MODE="golden").split("---\n", 1)
    expected = (HERE / "golden.sql").read_text()
    assert sql == expected, "".join(difflib.unified_diff(
        expected.splitlines(keepends=True), sql.splitlines(keepends=True),
        fromfile="golden.sql", tofile="compiled SQL",
    ))
    expected_params = {
        "param_read_from": "1001",
        "param_read_until": "1003",
        "param_timeline_entity": ACTOR.encode().hex(),
        "param_timeline_limit": "2",
        "param_timeline_filter_0": "6170695c",
        "param_timeline_filter_1_0": "9",
        "param_timeline_filter_1_1": "17",
        "param_timeline_filter_2": "-19",
        "param_timeline_after_ms": "1001",
        "param_timeline_after_seq": str(SEQ_BASE + 10),
        "param_timeline_before_ms": "1002",
        "param_timeline_before_seq": str(SEQ_BASE + 3),
    }
    lines = params.splitlines()
    assert len(lines) == len(expected_params), lines
    assert dict(line.split("=", 1) for line in lines) == expected_params, lines
    print("PASS golden SQL and exact parameter bindings", flush=True)
    assert run(binary, FIXTURE_MODE="reject") == "PASS compiler rejection cases\n"
    print("PASS compiler rejection cases", flush=True)


def utc(milliseconds):
    return datetime.fromtimestamp(milliseconds / 1000, timezone.utc).isoformat(
        sep=" ", timespec="milliseconds"
    ).removesuffix("+00:00")


def seed_events(ch, start):
    def row(label, seq, offset=1, **overrides):
        ts = utc(start + offset)
        return {
            "project_id": 1, "event_id": str(EVENT_A), "template_id": str(TEMPLATE),
            "ts": ts, "ingest_ts": ts, "actor": ACTOR, "account": "another account",
            "env": "production", "service": "api\\worker", "release": label, "severity": 17,
            "parser_version": 1, "gen": 0, "edge": 0,
            "rec_seq": str(SEQ_BASE + seq), "retention_days": 396,
            **overrides,
        }

    rows = [
        row("edge", 3, offset=2, event_id=str(EVENT_B), edge=1),
        row("", 12, event_id=str(EVENT_B), service="jobs"),
        row("prior", 11, i01=88),
        row("before_window", 0, offset=0),
        row("published", 11, parser_version=2, gen=7, extra={"fld_amount": "-19"}),
        row("pending", 4, gen=8),
        row("unpublished", 5, gen=9),
        row("journal_removed", 6),
        row("account_match", 7, actor="another user", account=ACTOR, event_id=str(EVENT_B)),
        row("other_event", 8, event_id="9007199254740997"),
        row("tenant_2", 9, project_id=2, i01=22),
        row("fixed", 10, i01=9, f01=2.5, b01=True, t01=utc(start + 1),
            extra={"fld_payload": '{"ok":true}'}),
        row("until_window", 13, offset=3),
    ]
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)))


def check_clickhouse(binary, endpoint):
    admin = CHClient(endpoint, user="default", password="")
    assert admin.execute("SELECT version()") == "26.3.72.6"
    assert admin.execute(
        "SELECT engine FROM system.tables WHERE database = 'bind' AND name = 'events'"
    ) == "ReplicatedMergeTree"
    admin.execute("CREATE USER fixture_timeline IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
    admin.execute("CREATE USER fixture_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    seed = CHClient(endpoint, user="fixture_seed", password="")
    start = int(admin.execute("SELECT toUnixTimestamp(now()) - 60")) * 1000
    seed_events(seed, start)

    groups = {}
    for line in run(binary, FIXTURE_CLICKHOUSE=endpoint, FIXTURE_START_MS=str(start)).splitlines():
        if line.startswith("{"):
            groups[label].append(json.loads(line))
        else:
            label = line
            assert label not in groups, label
            groups[label] = []
    expected = {
        "all": [(10, "fixed", 9), (11, "published", -19), (12, "", None), (3, "edge", None)],
        "first": [(10, "fixed", 9)],
        "next": [(11, "published", -19), (12, "", None)],
        "last": [(3, "edge", None)],
        "second_tenant": [(9, "tenant_2", 22)],
        "deleted_project": [],
        "account": [(7, "account_match", None)],
        "filters": [(10, "fixed", 9), (11, "published", -19)],
        "empty_text": [(12, "", None)],
        "typed_filters": [(10, "fixed", 9)],
    }
    actual = {
        label: [(int(row["rec_seq"]) - SEQ_BASE, row["release"],
                 int(row["f0"]) if row["f0"] is not None else None) for row in rows]
        for label, rows in groups.items()
    }
    assert actual == expected, actual
    assert all(row["actor"] == ACTOR for label, rows in groups.items()
               if label != "account" for row in rows)
    assert groups["account"][0]["account"] == ACTOR
    assert [int(row["event_id"]) for row in groups["all"]] == [EVENT_A, EVENT_A, EVENT_B, EVENT_B]
    assert [row["ts"] for row in groups["all"]] == [utc(start + 1)] * 3 + [utc(start + 2)]
    assert groups["first"] + groups["next"] + groups["last"] == groups["all"]
    print("PASS ClickHouse 26.3.72.6 read-only timeline, keysets, typed filters, two tenants, and visibility")


def main():
    meshc = os.environ.get("MESHC") or str(ROOT / ".build/toolchain/bin/meshc")
    migration = runpy.run_path(str(ROOT / "scripts/migrate"))
    files = migration["read_migrations"]("clickhouse", migration["CLICKHOUSE_FILENAME"])
    project = f"bind-entity-timeline-{uuid.uuid4().hex[:10]}"
    compose = ["docker", "compose", "-p", project, "-f", str(STORAGE / "docker-compose.yml")]
    with tempfile.TemporaryDirectory(prefix="bind-entity-timeline-") as tmp:
        binary = Path(tmp) / "fixture"
        subprocess.run([meshc, "build", HERE, "-o", binary], check=True, timeout=120)
        check_golden(binary)
        try:
            subprocess.run([*compose, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "70"],
                           check=True, timeout=90)
            address = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
            endpoint = "http://" + address
            migration["migrate_clickhouse"](migration["ClickHouse"](endpoint, "bind", "default", ""), files)
            check_clickhouse(binary, endpoint)
        finally:
            subprocess.run([*compose, "down", "--volumes"], check=True, timeout=30)


if __name__ == "__main__":
    main()
