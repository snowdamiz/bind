#!/usr/bin/env python3
"""Verify SQL and native Mesh execution against the migrated ClickHouse fixture."""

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

SECOND = 1_000_000_000
HOUR = 3600 * SECOND
DAY = 24 * HOUR
EVENT = 9007199254740995
TEMPLATE = 9223372036854775807
RELEASE = "x'\\\t\n雪"
NULL = r"\N"


def timestamp(ns, scale=9):
    seconds, remainder = divmod(ns, SECOND)
    prefix = datetime.fromtimestamp(seconds, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    return f"{prefix}.{remainder:09d}"[:20 + scale]


def insert(ch, table, rows):
    payload = "\n".join(json.dumps(row, ensure_ascii=False) for row in rows)
    ch.execute(f"INSERT INTO bind.{table} FORMAT JSONEachRow\n{payload}")


def seed(ch, anchor):
    def event(offset, rec_seq, amount, *, tier="free", project=1, version=1, gen=0,
              edge=0, env="production", service="api", severity=9, event_id=EVENT):
        instant = timestamp(anchor + offset, 3)
        slots = ({"i01": amount, "s01": tier} if version == 1 else
                 {"extra": {"fld_01JD8Q2M9B": str(amount), "fld_tier": tier}})
        return dict(ts=instant, ingest_ts=instant, retention_days=396, project_id=project,
                    template_id=str(TEMPLATE), event_id=str(event_id), env=env, service=service,
                    severity=severity, parser_version=version, gen=gen, edge=edge, rec_seq=rec_seq,
                    **slots)

    def log(offset, rec_seq, *, project=1, release=RELEASE, service="api-gateway", severity=17):
        instant = timestamp(anchor + offset)
        return dict(ts=instant, ingest_ts=instant, retention_days=396, project_id=project,
                    env="production", service=service, release=release, severity=severity,
                    rec_seq=rec_seq)

    insert(ch, "events", [
        event(0, 1, 10, edge=1),
        event(HOUR, 2, 999, severity=22),
        event(HOUR, 2, 30, version=2, gen=2, severity=18),
        event(HOUR, 3, 900, version=2, gen=3, severity=22),
        event(HOUR, 4, 900, severity=22),
        event(HOUR, 5, 800, version=2, gen=4, severity=22),
        event(HOUR, 6, 700, version=3, severity=42),
        event(HOUR, 7, 400, env="staging", severity=23),
        event(HOUR, 8, 500, event_id=EVENT + 1),
        event(6 * HOUR, 9, -4, tier="plus", service="worker", severity=20),
        event(DAY, 10, 600),
        event(-6 * DAY - 1_000_000, 11, 600, env="staging"),
        event(-30 * DAY + HOUR, 12, 16),
        event(-59 * DAY, 13, 12),
        event(-59 * DAY - 1_000_000, 14, 600),
        event(-29 * DAY, 15, 3),
        event(HOUR, 16, 700, project=2),
        event(HOUR, 2, 990, project=2, version=2, gen=2, severity=18),
    ])
    insert(ch, "logs", [
        log(-SECOND - 1, 1),
        log(-SECOND, 2),
        log(SECOND // 2 - 1, 3),
        log(SECOND // 2, 4),
        log(SECOND + 600_000_000, 5),
        log(750_000_000, 6),
        log(SECOND + 700_000_000, 7, severity=9),
        log(2 * SECOND, 8),
        log(SECOND, 9, service="worker"),
        log(SECOND, 10, release="different"),
        log(SECOND, 11, severity=18),
        log(SECOND, 12, project=2),
    ])


def run_case(binary, case, *, endpoint="", anchor=None):
    env = {**os.environ, "SERIES_CASE": case, "SERIES_CLICKHOUSE": endpoint}
    env.pop("SERIES_ANCHOR_NS", None)
    if anchor is not None:
        env["SERIES_ANCHOR_NS"] = str(anchor)
    result = subprocess.run([binary], env=env, capture_output=True, text=True, timeout=20)
    assert result.returncode == 0, f"{case}\n{result.stdout}\n{result.stderr}"
    return result.stdout


def verify_golden(binary):
    for case in ("seven", "example", "logs"):
        actual = run_case(binary, case)
        expected = (HERE / "golden" / f"{case}.sql").read_text()
        assert actual == expected, f"{case} golden changed\n{actual}"
        print(f"Golden SQL and HTTP bindings: {case}", flush=True)
    assert run_case(binary, "invalid").strip() == "invalid queries rejected"
    print("Invalid intervals, windows, fields, filters and formulas rejected", flush=True)


def verify_queries(binary, ch, anchor):
    version = ch.execute("SELECT version()")
    assert version == "26.3.72.6", version
    ch.execute("CREATE USER series_dash IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
    ch.execute("CREATE USER series_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    seed(CHClient(ch.url, user="series_seed", password=""), anchor)
    print(f"ClickHouse {version}, committed migrations and dashboard role", flush=True)

    def expect(case, expected):
        output = run_case(binary, case, endpoint=ch.url, anchor=anchor)
        actual = [line.split("\t") for line in output.splitlines() if line]
        rows = [[str(value) for value in row] for row in expected]
        assert actual == rows, f"{case}\nactual: {actual!r}\nexpected: {rows!r}"
        print(f"{case}: {len(rows)} expected rows", flush=True)

    expect("seven", [
        (0, timestamp(anchor), "api", "free", 2, 1, 2, 2, 40, 20, 10, 30, 30, 30, 30, 30, 30),
        (0, timestamp(anchor), "api", NULL, 1, 1, 0, 0, *([NULL] * 9)),
        (0, timestamp(anchor + 6 * HOUR), "worker", "plus", 1, 1, 1, 1, *([-4] * 9)),
    ])
    expect("example", [
        (0, timestamp(anchor - 29 * DAY), 3, 1, 3),
        (0, timestamp(anchor), 36, 4, 9),
        (1, timestamp(anchor - 29 * DAY), 12, 1, 12),
        (1, timestamp(anchor), 16, 1, 16),
    ])
    expect("tenant2", [
        (0, timestamp(anchor), "api", "free", 1, 0, 1, 1, *([700] * 8), NULL),
    ])
    expect("deleted", [])
    expect("logs", [
        (0, timestamp(anchor), 17, 2, 4, 2, NULL, 4, 2),
        (0, timestamp(anchor + SECOND), 9, 1, 0, 0, NULL, 1, 0),
        (1, timestamp(anchor), 17, 1, 2, 1, NULL, 1, 0),
        (1, timestamp(anchor + SECOND), 17, 1, 1, 1, NULL, 1, 0),
    ])


def main():
    meshc = os.environ.get("MESHC") or str(ROOT / ".build/toolchain/bin/meshc")
    migration_runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    migrations = migration_runner["read_migrations"]("clickhouse", migration_runner["CLICKHOUSE_FILENAME"])
    compose_id = f"bind-series-{uuid.uuid4().hex[:10]}"
    compose = ["docker", "compose", "-p", compose_id, "-f", STORAGE / "docker-compose.yml"]
    day = datetime.now(timezone.utc).date() - timedelta(days=1)
    anchor = int(datetime.combine(day, datetime.min.time(), timezone.utc).timestamp()) * SECOND
    with tempfile.TemporaryDirectory(prefix="bind-series-") as tmp:
        binary = Path(tmp) / "fixture"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)
        verify_golden(binary)
        try:
            subprocess.run([*compose, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "70"],
                           check=True, timeout=90)
            port = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
            endpoint = f"http://{port}"
            migration_runner["migrate_clickhouse"](
                migration_runner["ClickHouse"](endpoint, "bind", "default", ""), migrations
            )
            verify_queries(binary, CHClient(endpoint, user="default", password=""), anchor)
        finally:
            subprocess.run([*compose, "down", "--volumes"], check=True, timeout=30)


if __name__ == "__main__":
    main()
