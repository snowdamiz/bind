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
    print("Golden SQL and ordered parameter bindings passed", flush=True)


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


def verify_funnel(binary, ch):
    version = ch.execute("SELECT version()")
    assert version == "26.3.72.6", version
    print(f"ClickHouse {version}", flush=True)
    verify_engine_modes(ch)
    ch.execute("CREATE USER fixture_funnel_reader IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
    ch.execute("CREATE USER fixture_funnel_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    start_ms = int(ch.execute("SELECT toUnixTimestamp(now()) - 240")) * 1000
    seed_events(CHClient(ch.url, user="fixture_funnel_seed", password=""), start_ms)
    for label, expected, options in [
        ("Project 1 actor funnel", [12, 10, 4], {}),
        ("Project 2 actor funnel", [1, 1, 1], dict(PROJECT=2)),
        ("Project 1 account funnel", [1, 1, 1], dict(ENTITY="account")),
        ("Deleted project", [0, 0, 0], dict(DELETED="yes")),
    ]:
        actual = mesh(binary, CLICKHOUSE=ch.url, FROM_MS=start_ms, **options).splitlines()
        assert actual == [f"{step}\t{count}" for step, count in enumerate(expected, start=1)], (label, actual)
        print(f"{label}: {expected}", flush=True)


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
