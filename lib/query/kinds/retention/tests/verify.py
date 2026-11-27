#!/usr/bin/env python3
"""Compile the retention SQL and execute it on disposable production tables."""

import calendar
from datetime import datetime
import difflib
import json
import os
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

ANCHOR = 9007199254740995
RETURN = 18446744073709551615
OTHER = 9007199254740996
OPTIONS_ANCHOR = 101
OPTIONS_RETURN = 102
OPTIONS_OTHER = 103
OPTIONS_OUTSIDE = 104
FEB = "2024-02-29"
MAR = "2024-03-01"
END = "2024-03-04 00:00:00"


def ns(timestamp):
    return calendar.timegm(datetime.fromisoformat(timestamp).timetuple()) * 1_000_000_000


def run(binary, *, error=None, **overrides):
    env = {
        **os.environ,
        "RET_FROM_NS": str(ns(f"{FEB} 12:00:00") + 1),
        "RET_COHORT_UNTIL_NS": str(ns(f"{MAR} 12:00:00") + 1),
        "RET_UNTIL_NS": str(ns(END) + 1),
        **{f"RET_{key.upper()}": str(value) for key, value in overrides.items()},
    }
    result = subprocess.run([binary], env=env, capture_output=True, text=True, timeout=15)
    if error:
        assert result.returncode != 0 and error in result.stderr, result
    else:
        assert result.returncode == 0, result.stderr
    return result.stdout


def seed(ch):
    rows = []
    first_seq = 100

    def row(actor, account, event, ts, *, seq=None, project=1, generation=0, ttl=3650, **fields):
        rows.append(dict(
            project_id=project, event_id=str(event), template_id="998",
            ts=ts, ingest_ts=ts, actor=actor, account=account,
            rec_seq=str(seq if seq is not None else first_seq + len(rows)),
            gen=generation, parser_version=2 if generation else 1, retention_days=ttl, **fields,
        ))

    for timestamp in [f"{FEB} 12:00:00.001", f"{MAR} 08:00:00.000"]:
        row("alice", "team", ANCHOR, timestamp)
    for timestamp in [
        f"{FEB} 12:00:00.001", f"{FEB} 12:00:00.002", f"{FEB} 12:00:00.003",
        f"{MAR} 00:00:00.000", f"{MAR} 00:00:00.001", "2024-03-03 23:59:59.999",
        f"{END}.000",
    ]:
        row("alice", "team", RETURN, timestamp)
    row("bob", "team", ANCHOR, f"{FEB} 22:00:00.000")
    row("bob", "team", RETURN, f"{FEB} 21:00:00.000")
    row("bob", "team", RETURN, f"{FEB} 22:00:00.000")
    row("bob", "team", RETURN, f"{END}.001")
    row("carol", "solo", ANCHOR, f"{MAR} 12:00:00.000")
    row("carol", "solo", RETURN, f"{MAR} 00:00:00.000")
    row("carol", "solo", RETURN, f"{MAR} 12:00:00.000")
    row("carol", "solo", RETURN, "2024-03-03 01:00:00.000")
    for actor, timestamp in [
        ("before-range", f"{FEB} 12:00:00.000"),
        ("after-cohort-cutoff", f"{MAR} 12:00:00.001"),
        ("", f"{FEB} 21:00:00.000"),
    ]:
        row(actor, actor, ANCHOR, timestamp)
        row(actor, actor, RETURN, "2024-03-02 01:00:00.000")
    row("removed-anchor", "removed-anchor", ANCHOR, f"{FEB} 21:00:00.000", seq=42)
    row("removed-anchor", "removed-anchor", RETURN, "2024-03-02 01:00:00.000")
    row("bob", "team", RETURN, "2024-03-02 01:00:00.000", seq=43)
    row("bob", "team", RETURN, "2024-03-02 02:00:00.000", seq=47)
    row("bob", "team", RETURN, f"{MAR} 10:00:00.000", seq=47, generation=7)
    row("superseded-anchor", "superseded-anchor", ANCHOR, f"{FEB} 21:00:00.000", seq=48)
    row("superseded-anchor", "superseded-anchor", OTHER, f"{FEB} 21:00:00.000", seq=48, generation=7)
    row("superseded-anchor", "superseded-anchor", RETURN, "2024-03-02 02:00:00.000")
    row("pending-anchor", "pending-anchor", ANCHOR, f"{FEB} 21:00:00.000", seq=50, generation=9)
    row("pending-anchor", "pending-anchor", RETURN, "2024-03-02 01:00:00.000")
    row("bob", "team", RETURN, "2024-03-02 01:00:00.000", seq=51, generation=9)
    row("alice", "team", ANCHOR, f"{MAR} 01:00:00.000", project=2)
    row("alice", "team", RETURN, f"{MAR} 02:00:00.000", project=2)
    row("alice", "team", RETURN, "2024-03-02 01:00:00.000", project=2)
    row("too-early", "historic", ANCHOR, "1969-12-31 23:59:59.998", ttl=30000)
    row("historic", "historic", ANCHOR, "1969-12-31 23:59:59.999", ttl=30000)
    row("historic", "historic", RETURN, "1970-01-01 00:00:00.000", ttl=30000)
    row("too-late", "historic", ANCHOR, "1970-01-01 00:00:00.000", ttl=30000)

    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" +
               "\n".join(json.dumps(event) for event in rows), user="bind_retention_seed")
    assert ch.execute("SELECT arraySort(groupUniqArray(project_id)) FROM bind.events",
                      user="bind_retention_seed") == "[1,2]"

    rows.clear()
    first_seq = 200

    def option(actor, event, ts, *, account=None, env="production", service="core", **fields):
        row(actor, account or actor, event, ts, env=env, service=service, **fields)

    option("alice", OPTIONS_ANCHOR, f"{FEB} 12:05:00.000", account="team", i01=3)
    option("alice", OPTIONS_RETURN, f"{FEB} 12:06:00.000", account="team")
    option("alice", OPTIONS_ANCHOR, f"{FEB} 12:15:00.001", account="team", i01=10)
    option("alice", OPTIONS_RETURN, f"{FEB} 12:15:00.001", account="team")
    option("alice", OPTIONS_RETURN, f"{FEB} 13:00:00.000", account="team", service="misc")
    option("alice", OPTIONS_RETURN, f"{MAR} 00:00:00.000", account="team",
           extra={"fld_ReturnMetadata": '{"ok":true}'})
    option("alice", OPTIONS_OTHER, "2024-03-02 00:00:00.000", account="team")
    option("alice", OPTIONS_RETURN, "2024-03-02 00:00:00.000", account="team",
           extra={"fld_ReturnMetadata": '{"ok":false}'})
    option("alice", OPTIONS_ANCHOR, "2024-03-03 00:00:00.000", account="team", i01=10)
    option("alice", OPTIONS_OUTSIDE, f"{END}.000", account="team")

    option("bob", OPTIONS_ANCHOR, f"{FEB} 20:00:00.000", account="team", seq=58, i01=15)
    option("bob", OPTIONS_ANCHOR, f"{MAR} 00:02:00.000", account="team", seq=58, generation=7, i02=15)
    option("bob", OPTIONS_RETURN, "2024-03-02 01:00:00.000", account="team", seq=59)
    option("bob", OPTIONS_RETURN, "2024-03-02 01:00:00.000", account="team", seq=59, generation=7, service="misc")
    option("bob", OPTIONS_RETURN, "2024-03-02 02:00:00.000", account="team", seq=61, generation=9)
    option("bob", OPTIONS_RETURN, f"{MAR} 08:00:00.000", account="team", seq=62)
    option("bob", OPTIONS_RETURN, f"{MAR} 09:00:00.000", account="team", env="staging")
    option("bob", OPTIONS_OTHER, f"{MAR} 10:00:00.000", account="team", project=2)
    option("bob", OPTIONS_OTHER, "2024-03-03 01:00:00.000", account="team")
    for actor, fields in [
        ("pending", {"seq": 60, "generation": 9, "i02": 10}),
        ("deleted", {"seq": 63, "i01": 10}),
        ("staging", {"env": "staging", "i01": 10}),
        ("foreign", {"project": 2, "i01": 10}),
        ("unqualified", {}),
    ]:
        option(actor, OPTIONS_ANCHOR, f"{FEB} 20:00:00.000", **fields)
        option(actor, OPTIONS_RETURN, "2024-03-02 03:00:00.000", project=fields.get("project", 1))

    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" +
               "\n".join(json.dumps(event) for event in rows), user="bind_retention_seed")


def assert_golden(binary, filename, **overrides):
    golden = (HERE / filename).read_text()
    sql, marker, parameters = run(binary, emit_sql=1, **overrides).partition("-- parameters\n")
    assert marker and sql == golden, "".join(difflib.unified_diff(
        golden.splitlines(keepends=True), sql.splitlines(keepends=True),
        fromfile="golden", tofile="compiled SQL",
    ))
    return parameters.splitlines()


def verify_golden(binary):
    bounds = [
        f"param_read_from={ns(f'{FEB} 12:00:00') // 1_000_000 + 1}",
        f"param_read_until={ns(END) // 1_000_000 + 1}",
    ]
    periods = [
        f"param_ret_cohort_until={ns(f'{MAR} 12:00:00') // 1_000_000 + 1}",
        "param_ret_periods=7",
    ]
    assert assert_golden(binary, "retention.golden.sql") == [
        *bounds,
        f"param_ret_anchor_event={ANCHOR}",
        f"param_ret_return_event={RETURN}",
        *periods,
    ]
    assert assert_golden(binary, "retention-options.golden.sql", options="selected") == [
        *bounds,
        f"param_ret_anchor_event={OPTIONS_ANCHOR}",
        f"param_ret_return_event_0={OPTIONS_RETURN}",
        f"param_ret_return_event_1={OPTIONS_OTHER}",
        *periods,
        f"param_ret_filter_0_0={'production'.encode().hex()}",
        "param_ret_cohort_filter_0=10",
        f"param_ret_return_filter_0={'core'.encode().hex()}",
    ]
    for overrides, error in [
        (dict(periods=0), "retention requires 1 to 10000 periods"),
        (dict(cohort_until_ns=ns(END) + 2), "retention cohort cutoff"),
        (dict(cohort_until_ns=ns(f"{FEB} 12:00:00") + 1), "retention cohort cutoff"),
        (dict(visibility_project=2), "event relation requires 1 to 64 event IDs"),
        (dict(journal_project=2), "query and deletion journal require the same authorized project"),
        (dict(options="selected", periods=53), "retention query requires 1 to 52 periods"),
        (dict(options="cohort-outside"), "retention cohort event is outside the authorized source"),
        (dict(options="return-outside"), "distinct return event IDs from the authorized source"),
        (dict(options="duplicate-return"), "distinct return event IDs from the authorized source"),
        (dict(options="empty-return"), "distinct return event IDs from the authorized source"),
        (dict(options="wrong-cohort-field"), "retention filter field is outside its event selector"),
        (dict(options="wrong-return-field"), "retention filter field is outside its event selector"),
        (dict(options="wrong-filter-type"), "breakdown parameter does not match the resolved column type"),
    ]:
        run(binary, emit_sql=1, error=error, **overrides)
    print("PASS: golden SQL, exact bound parameters, scope and input rejections", flush=True)


def verify_results(binary, endpoint):
    def check(name, cohorts, **overrides):
        expected = [
            f"{cohort}\t{offset}\t{size}\t{count}"
            for cohort, size, counts in cohorts
            for offset, count in enumerate(counts)
        ]
        actual = run(binary, endpoint=endpoint, **overrides).splitlines()
        assert actual == expected, f"{name}\nexpected {expected}\nactual   {actual}"
        print(f"PASS: {name}", flush=True)

    carol = (MAR, 1, [0, 0, 1, 0])
    check("daily actor matrix with a non-UTC session", [(FEB, 2, [1, 2, 0, 1, 1]), carol])
    check("same rows after pending generation publishes", [(FEB, 3, [1, 2, 2, 1, 1]), carol],
          visibility="published")
    check("journal removal of an anchor and a return", [(FEB, 3, [1, 2, 2, 1, 1]), carol],
          deletion="none")
    check("project deletion hides the whole matrix", [], deletion="project")
    check("second tenant with the same actor and event IDs", [(MAR, 1, [1, 1, 0, 0])],
          project=2, visibility="other", deletion="none")
    check("daily account matrix shared by alice and bob", [(FEB, 1, [1, 1, 0, 1, 1]), carol],
          entity="account")
    check("weeks start at Monday midnight UTC", [("2024-02-26", 3, [3, 1])], period="week")
    check("month buckets split at leap-day midnight UTC", [("2024-02-01", 2, [1, 2]), (MAR, 1, [1])],
          period="month")
    check("exclusive read cutoff exactly at midnight", [(FEB, 2, [1, 2, 0, 1]), (MAR, 1, [0, 0, 1])],
          until_ns=ns(END))
    check("period count cap", [(FEB, 2, [1]), (MAR, 1, [0])], periods=1)
    check("repeat of the anchor event as a return", [(FEB, 2, [0, 1, 0, 0, 0]), (MAR, 1, [0, 0, 0, 0])],
          return_event=ANCHOR)
    check("millisecond ticks straddle the Unix epoch", [("1969-12-31", 1, [0, 1])],
          from_ns=-1_999_999, cohort_until_ns=-999_999, until_ns=1)
    check("hour buckets straddle the Unix epoch", [("1969-12-31 23:00:00.000", 1, [0, 1])],
          period="hour", from_ns=-1_999_999, cohort_until_ns=-999_999, until_ns=1)

    bob = (MAR, 1, [0, 0, 1, 0])
    check("query, cohort and return filters with two selected return events",
          [(FEB, 1, [0, 1, 1, 0, 0]), bob], options="selected")
    check("any source event returns, including later anchors",
          [(FEB, 1, [0, 1, 1, 1, 0]), bob], options="any")
    check("a return filter without event selection uses the source and resolves overflow JSON",
          [(FEB, 1, [0, 1, 0, 0, 0]), (MAR, 1, [0, 0, 0, 0])], options="where-only")
    check("a single selected return event", [(FEB, 1, [0, 1, 1, 0, 0]), (MAR, 1, [0, 0, 0, 0])],
          options="single")
    check("a registered entity resolves to the account column", [(FEB, 1, [0, 1, 1, 1, 0])],
          options="registered")
    check("filtered cohort includes pending rows once they publish",
          [(FEB, 2, [0, 1, 2, 0, 0]), (MAR, 1, [0, 1, 1, 0])], options="selected", visibility="published")
    check("filtered cohort excludes the journal's anchor and return",
          [(FEB, 2, [0, 1, 2, 0, 0]), (MAR, 1, [1, 0, 1, 0])], options="selected", deletion="none")
    check("filtered cohort stays empty after project deletion", [], options="selected", deletion="project")
    check("filtered cohort reads the foreign rows under their own project scope",
          [(FEB, 1, [0, 0, 1, 0, 0])], options="selected", project=2, visibility="other", deletion="none")


def main():
    meshc = os.environ.get("MESHC", str(ROOT / ".build/toolchain/bin/meshc"))
    migrations = runpy.run_path(str(ROOT / "scripts/migrate"))
    files = migrations["read_migrations"]("clickhouse", migrations["CLICKHOUSE_FILENAME"])
    compose = ["docker", "compose", "-p", f"bind-retention-{uuid.uuid4().hex[:10]}",
               "-f", str(STORAGE / "docker-compose.yml")]
    with tempfile.TemporaryDirectory(prefix="bind-retention-") as tmp:
        binary = Path(tmp) / "fixture"
        subprocess.run([meshc, "build", HERE, "-o", binary], check=True, timeout=120)
        verify_golden(binary)
        try:
            subprocess.run([*compose, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "70"],
                           check=True, timeout=90)
            port = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
            endpoint = f"http://{port}"
            migrations["migrate_clickhouse"](migrations["ClickHouse"](endpoint, "bind", "default", ""), files)
            ch = CHClient(endpoint, user="default", password="")
            assert ch.execute("SELECT version()") == "26.3.72.6"
            assert ch.execute("SELECT engine FROM system.tables WHERE database = 'bind' AND name = 'events'") \
                == "ReplicatedMergeTree"
            ch.execute("CREATE USER bind_retention_fixture IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role "
                       "SETTINGS session_timezone = 'America/Los_Angeles'")
            ch.execute("CREATE USER bind_retention_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
            print("PASS: ClickHouse 26.3.72.6 bind.events ReplicatedMergeTree", flush=True)
            seed(ch)
            verify_results(binary, endpoint)
        finally:
            subprocess.run([*compose, "down", "--volumes"], check=True, timeout=30)


if __name__ == "__main__":
    main()
