#!/usr/bin/env python3
"""Run the compiled Mesh funnel against disposable ClickHouse tables and roles."""

from datetime import datetime, timedelta, timezone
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

START, MIDDLE, FINISH = "9007199254740993", "102", "103"
UNRELATED = "999"
REMOVED = "18446744073709551615"
FILTERED_REMOVED = "18446744073709551614"
FILTERED_OFFSET_MS = 10_000
SAME_EVENT_OFFSET_MS = 20_000
GROUPED_OFFSET_MS = 30_000
GROUPED_REMOVED = "18446744073709551613"


def mesh(binary, **settings):
    defaults = dict(MODE="run", PROJECT="1", FROM_MS="1700000000000", DELETED="no", ENTITY="actor")
    env = os.environ | {f"FIXTURE_{key}": str(value) for key, value in (defaults | settings).items()}
    run = subprocess.run([binary], env=env, capture_output=True, text=True, timeout=20)
    assert run.returncode == 0, run.stderr or run.stdout
    return run.stdout


def verify_golden(binary):
    sql, bindings = mesh(binary, MODE="golden").split("BINDINGS\n", 1)
    assert sql == (HERE / "funnel.sql").read_text(), sql
    assert bindings.splitlines() == [
        "param_read_from=1700000000000",
        "param_read_until=1700000000050",
        "param_funnel_window_ms=10",
        f"param_funnel_event_1={START}",
        f"param_funnel_event_2={MIDDLE}",
        f"param_funnel_event_3={FINISH}",
    ], bindings
    option_bindings = [
        "param_read_from=1700000000000",
        "param_read_until=1700000002500",
        "param_funnel_window_ms=1000",
        f"param_funnel_event_1={START}",
        f"param_funnel_event_2={MIDDLE}",
        f"param_funnel_event_3={FINISH}",
        "param_funnel_filter_0=70726f64756374696f6e",
        "param_funnel_filter_1_0=617069",
        "param_funnel_filter_1_1=617069275c26",
        "param_funnel_filter_2=17",
        "param_funnel_step_1_0=1",
        "param_funnel_step_2_0=22656e61626c6564223a74727565",
        "param_funnel_step_3_0=true",
    ]
    for group, golden in [("", "funnel-options.sql"), ("plan", "funnel-grouped.sql")]:
        sql, bindings = mesh(binary, MODE="golden", VARIANT="filtered", SPAN_MS=2500,
                             GROUP=group).split("BINDINGS\n", 1)
        assert sql == (HERE / golden).read_text(), sql
        assert bindings.splitlines() == option_bindings, bindings
    print("Standalone, ungrouped options, and grouped SQL goldens and ordered bindings passed", flush=True)


def verify_engine_modes(ch):
    result = ch.execute("""
SELECT scenario,
       windowFunnel(10)(ts, a, b, c),
       windowFunnel(10, 'strict_increase')(ts, a, b, c),
       windowFunnel(10, 'strict_once')(ts, a, b, c),
       windowFunnel(10, 'strict_increase', 'strict_once')(ts, a, b, c)
FROM values('scenario String, ts UInt64, a UInt8, b UInt8, c UInt8',
  ('tied', 100, 1, 0, 0), ('tied', 100, 0, 1, 0), ('tied', 101, 0, 0, 1),
  ('tied-restart', 100, 1, 0, 0), ('tied-restart', 101, 1, 0, 0),
  ('tied-restart', 101, 0, 1, 0), ('tied-restart', 102, 0, 0, 1),
  ('reused', 100, 1, 1, 0), ('reused', 101, 0, 0, 1),
  ('restart', 100, 1, 0, 0), ('restart', 120, 1, 0, 0),
  ('restart', 121, 0, 1, 0), ('restart', 130, 0, 0, 1))
GROUP BY scenario ORDER BY scenario FORMAT TabSeparatedRaw
""")
    assert result.splitlines() == [
        "restart\t3\t3\t3\t3",
        "reused\t3\t1\t1\t1",
        "tied\t3\t1\t3\t1",
        "tied-restart\t3\t1\t3\t3",
    ], result
    print("windowFunnel levels in plain, strict_increase, strict_once, and combined modes", flush=True)
    print(result, flush=True)


def seed_events(ch, start_ms):
    start_time = datetime.fromtimestamp(start_ms // 1000, timezone.utc)
    rows = []

    def event(actor, event_id, offset_ms, **overrides):
        ts = (start_time + timedelta(milliseconds=offset_ms)).isoformat(sep=" ", timespec="milliseconds")[:-6]
        rows.append(dict(project_id=1, actor=actor, event_id=event_id, template_id="15",
                         parser_version=1, gen=0, rec_seq=str(1000 + len(rows)), ts=ts,
                         ingest_ts=ts, retention_days=396) | overrides)

    def sequence(actor, events, **overrides):
        for event_id, offset_ms in events:
            event(actor, event_id, offset_ms, **overrides)

    def first_two(actor):
        sequence(actor, [(START, 0), (MIDDLE, 1)])

    sequence("full", [(START, 0), (MIDDLE, 5), (UNRELATED, 6), (FINISH, 10)])
    sequence("tied", [(START, 0), (MIDDLE, 0), (FINISH, 1)])
    sequence("tied-restart", [(START, 0), (START, 1), (MIDDLE, 1), (FINISH, 2)])
    sequence("restart", [(START, 0), (START, 20), (MIDDLE, 21), (FINISH, 30)])
    sequence("expired", [(START, 0), (MIDDLE, 1), (FINISH, 11)])
    sequence("reverse", [(MIDDLE, 0), (START, 1), (FINISH, 2)])
    sequence("no-start", [(MIDDLE, 0), (FINISH, 1)])
    sequence("before", [(START, -1), (MIDDLE, 0), (FINISH, 1)])
    sequence("until", [(START, 45), (MIDDLE, 46), (FINISH, 50)])
    sequence("", [(START, 0), (MIDDLE, 1), (FINISH, 2)], account="workspace")

    first_two("shared")
    event("shared", FINISH, 2, project_id=2)
    sequence("tenant-two", [(START, 0), (MIDDLE, 1), (FINISH, 2)], project_id=2)

    first_two("pending")
    event("pending", FINISH, 2, gen=7, parser_version=2)
    first_two("superseded")
    event("superseded", FINISH, 2, rec_seq="200")
    event("superseded", UNRELATED, 2, rec_seq="200", gen=8, parser_version=2)
    first_two("published")
    event("published", FINISH, 2, rec_seq="210", gen=8, parser_version=2)
    first_two("removed")
    event("removed", FINISH, 2, rec_seq=REMOVED)

    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)))


def seed_options_events(ch, start_ms):
    start_time = datetime.fromtimestamp(start_ms // 1000, timezone.utc)
    rows = []
    slot_defaults = {
        START: {"i01": 1},
        MIDDLE: {"extra": {"fld_Context": '{"enabled":true}'}},
        FINISH: {"b01": True},
        UNRELATED: {"s01": "outside"},
    }

    def event(actor, event_id, offset, *, base=FILTERED_OFFSET_MS, **overrides):
        ts = (start_time + timedelta(milliseconds=base + offset)).isoformat(sep=" ", timespec="milliseconds")[:-6]
        rows.append(dict(project_id=1, actor=actor, event_id=event_id, template_id="15", parser_version=1,
                         gen=0, rec_seq=str(2000 + len(rows)), ts=ts, ingest_ts=ts, retention_days=396,
                         env="production", service="api", severity=17) | slot_defaults[event_id] | overrides)

    def first_two(actor, *, middle=500, **overrides):
        event(actor, START, 0, **overrides)
        event(actor, MIDDLE, middle, **overrides)

    first_two("exact", service="api'\\&")
    event("exact", FINISH, 1000)
    first_two("one-ms-over")
    event("one-ms-over", FINISH, 1001)
    first_two("tie", middle=0)
    event("tie", FINISH, 1)
    first_two("tied-restart", middle=200)
    event("tied-restart", START, 200)
    event("tied-restart", FINISH, 201)
    event("restart", START, 0)
    event("restart", START, 1200, parser_version=2, i01=0, i02=1)
    event("restart", MIDDLE, 1500)
    event("restart", FINISH, 2100)
    event("staging-middle", START, 0)
    event("staging-middle", MIDDLE, 500, env="staging")
    event("staging-middle", FINISH, 1000)
    event("low-severity", START, 0, severity=16)
    event("low-severity", MIDDLE, 500)
    event("low-severity", FINISH, 1000)
    first_two("false-finish")
    event("false-finish", FINISH, 1000, b01=False)
    event("missing-middle", START, 0)
    event("missing-middle", MIDDLE, 500, extra={})
    event("missing-middle", FINISH, 1000)
    event("missing-start", START, 0, i01=None)
    event("missing-start", MIDDLE, 500)
    event("missing-start", FINISH, 1000)
    event("unscoped", UNRELATED, 0)

    first_two("shared")
    event("shared", FINISH, 1000, project_id=2)
    first_two("tenant-two", project_id=2)
    event("tenant-two", FINISH, 1000, project_id=2)
    first_two("pending")
    event("pending", FINISH, 1000, gen=7, parser_version=2, b02=True)
    first_two("superseded")
    event("superseded", FINISH, 1000, rec_seq="300")
    event("superseded", UNRELATED, 1000, rec_seq="300", gen=8, parser_version=2)
    first_two("published")
    event("published", FINISH, 1000, rec_seq="310", gen=8, parser_version=2, b01=False, b02=True)
    first_two("removed")
    event("removed", FINISH, 1000, rec_seq=FILTERED_REMOVED)
    event("until", START, 2250)
    event("until", MIDDLE, 2400)
    event("until", FINISH, 2500)

    for actor, matches in [
        ("single-row", [(0, 2)]),
        ("same-millisecond", [(10, 2), (10, 2)]),
        ("strictly-later", [(10, 2), (11, 2)]),
        ("below-both-minima", [(0, 0), (1000, 2)]),
        ("first-condition-only", [(0, 1), (1, 1)]),
    ]:
        for offset, amount in matches:
            event(actor, START, offset, base=SAME_EVENT_OFFSET_MS, i01=amount)

    seed_grouped_events(event)
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)))


def seed_grouped_events(event):
    def hit(actor, event_id, offset, **overrides):
        event(actor, event_id, offset, base=GROUPED_OFFSET_MS, **({"release": "later"} | overrides))

    def start(actor, offset, plan, *, score=None, **overrides):
        extra = {} if plan is None else {"fld_Plan": plan}
        if score is not None:
            extra["fld_Score"] = score
        hit(actor, START, offset, extra=extra, release="start", **overrides)

    def tail(actor, middle, finish, **overrides):
        hit(actor, MIDDLE, middle, **overrides)
        hit(actor, FINISH, finish, **overrides)

    start("restart", 0, "basic", score="nan")
    start("restart", 1200, "pro", score="0", parser_version=2, i01=0, i02=1, s02="pro")
    tail("restart", 1500, 2200)
    start("multi-start", 5, "pro", score="-0")
    start("multi-start", 20, "pro", score="0")
    tail("multi-start", 900, 1020)
    for actor, middle in [("tie-only", 100), ("tie-later", 101)]:
        start(actor, 100, "tie-right")
        start(actor, 100, "tie-left")
        start(actor, 100, "tie-left")
        tail(actor, middle, 102)

    start("null", 0, None)
    tail("null", 1, 2)
    start("empty", 0, "")
    hit("empty", MIDDLE, 1)
    hit("empty", FINISH, 2, b01=False)

    start("member-a", 0, "account-split", account="team")
    start("member-b", 1, "account-split", account="team")
    hit("member-b", MIDDLE, 2, account="team")
    hit("member-c", FINISH, 3, account="team")

    start("tenant", 0, "tenant")
    hit("tenant", MIDDLE, 1)
    start("tenant", 0, "other-tenant", project_id=2)
    tail("tenant", 1, 2, project_id=2)

    start("guarded", 0, "pending", gen=7)
    start("guarded", 1, "deleted", rec_seq=GROUPED_REMOVED)
    start("guarded", 2, "superseded", rec_seq="400")
    start("guarded", 2, "replacement", rec_seq="400", gen=8, parser_version=2, i02=1, s02="replacement")
    hit("guarded", MIDDLE, 10)
    hit("guarded", FINISH, 20, rec_seq="410", gen=8, parser_version=2, b01=False, b02=True)

    start("qualification", 0, "staging", env="staging")
    start("qualification", 1, "below-minimum", i01=0)
    start("qualification", 10, "qualified")
    tail("qualification", 11, 12)
    start("range", -1, "before")
    tail("range", 0, 1)
    start("range", 2500, "until")


def verify_counts(binary, ch, start_ms, cases):
    for label, expected, options in cases:
        actual = mesh(binary, CLICKHOUSE=ch.url, FROM_MS=start_ms, **options).splitlines()
        assert actual == [f"{step}\t{count}" for step, count in enumerate(expected, start=1)], (label, actual)
        print(f"{label}: {expected}", flush=True)


def verify_grouped(binary, ch, start_ms):
    def verify(label, expected, group="plan", offset=GROUPED_OFFSET_MS, **options):
        settings = dict(VARIANT="filtered", SPAN_MS=2500) | options
        output = mesh(binary, CLICKHOUSE=ch.url, FROM_MS=start_ms + offset, GROUP=group, **settings)
        actual = [(key, int(step), int(entities)) for key, step, entities in map(json.loads, output.strip().splitlines())]
        rows = [(key, step, count) for key, counts in expected.items() for step, count in enumerate(counts, 1)]
        assert actual == rows, (label, actual, rows)
        print(f"{label}: {expected}", flush=True)

    verify("Project 1 actor breakdown", {
        "": [1, 1, 0],
        "account-split": [2, 1, 0],
        "basic": [1, 0, 0],
        "pro": [2, 2, 2],
        "qualified": [1, 1, 1],
        "replacement": [1, 1, 1],
        "tenant": [1, 1, 0],
        "tie-left": [2, 1, 1],
        "tie-right": [2, 1, 1],
        None: [1, 1, 1],
    })
    verify("Project 1 account breakdown", {"account-split": [1, 1, 1]}, ENTITY="account")
    verify("Project 2 actor breakdown", {"other-tenant": [1, 1, 1]}, PROJECT=2)
    verify("Mismatched breakdown scope", {}, SCOPE_PROJECT=2)
    verify("Deleted project breakdown", {}, DELETED="yes")
    for group, key in [("event", int(START)), ("template", 15), ("env", "production"),
                       ("service", "api"), ("release", "start"), ("severity", 17), ("other", None)]:
        verify(f"Breakdown by {group}", {key: [11, 9, 6]}, group=group)
    verify("Breakdown by score", {0: [2, 2, 2], None: [10, 7, 4]}, group="score")
    verify("Same-event steps in one breakdown group", {"": [5, 1]},
           group="release", offset=SAME_EVENT_OFFSET_MS, VARIANT="same-event")


def verify_funnel(binary, ch):
    version = ch.execute("SELECT version()")
    assert version == "26.3.72.6", version
    print(f"ClickHouse {version}", flush=True)
    verify_engine_modes(ch)
    ch.execute("CREATE USER fixture_funnel_reader IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
    ch.execute("CREATE USER fixture_funnel_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    start_ms = int(ch.execute("SELECT toUnixTimestamp(now()) - 240")) * 1000
    seeder = CHClient(ch.url, user="fixture_funnel_seed", password="")
    seed_events(seeder, start_ms)
    verify_counts(binary, ch, start_ms, [
        ("Project 1 actor funnel", [12, 10, 4], {}),
        ("Project 2 actor funnel", [1, 1, 1], dict(PROJECT=2)),
        ("Project 1 account funnel", [1, 1, 1], dict(ENTITY="account")),
        ("Deleted project", [0, 0, 0], dict(DELETED="yes")),
    ])
    seed_options_events(seeder, start_ms)
    short = dict(VARIANT="filtered", SPAN_MS=2500)
    verify_counts(binary, ch, start_ms + FILTERED_OFFSET_MS, [
        ("Filtered funnel, 1s window", [14, 11, 4], short),
        ("Filtered funnel, 2s window", [14, 11, 5], short | dict(STEP_WINDOW="2s")),
        ("Project 2 filtered funnel", [1, 1, 1], short | dict(PROJECT=2)),
        ("Mismatched project setting", [0, 0, 0], short | dict(SCOPE_PROJECT=2)),
        ("Deleted filtered project", [0, 0, 0], short | dict(DELETED="yes")),
        ("Field from authorized non-step event present", [0, 0, 0], short | dict(VARIANT="other-present")),
        ("Field from authorized non-step event missing", [14, 11, 4], short | dict(VARIANT="other-missing")),
    ])
    verify_counts(binary, ch, start_ms + SAME_EVENT_OFFSET_MS, [
        ("Both steps use the same event", [5, 1], short | dict(VARIANT="same-event")),
    ])
    verify_grouped(binary, ch, start_ms)


def main():
    meshc = os.environ.get("MESHC") or str(ROOT / ".build/toolchain/bin/meshc")
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    migrations = runner["read_migrations"]("clickhouse", runner["CLICKHOUSE_FILENAME"])
    compose_id = f"bind-funnel-{uuid.uuid4().hex[:10]}"
    compose = ["docker", "compose", "-p", compose_id, "-f", str(STORAGE / "docker-compose.yml")]
    with tempfile.TemporaryDirectory(prefix="bind-funnel-") as tmp:
        binary = Path(tmp) / "fixture"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)
        verify_golden(binary)
        print(mesh(binary, MODE="validate").strip(), flush=True)
        try:
            subprocess.run([*compose, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "70"],
                           check=True, timeout=90)
            address = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
            endpoint = f"http://{address}"
            runner["migrate_clickhouse"](runner["ClickHouse"](endpoint, "bind", "default", ""), migrations)
            verify_funnel(binary, CHClient(endpoint, user="default", password=""))
        finally:
            subprocess.run([*compose, "down", "--volumes"], check=True, timeout=30)


if __name__ == "__main__":
    main()
