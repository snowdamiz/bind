#!/usr/bin/env python3
"""Check the native breakdown compiler and execute it with the dashboard reader role."""

from datetime import datetime, timezone
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import uuid


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
STORAGE = ROOT / "evals/storage"
sys.path.insert(0, str(STORAGE))
from ch_http import CHClient

IMAGE = "26.3.72.6"
SERVICE = "api\\raw\t'-- ☃"
EVENT = 9007199254740995
TEMPLATE = 9223372036854775807


def call(binary, mode, base, endpoint="", project=1):
    return subprocess.run(
        [binary],
        env={
            **os.environ,
            "FIXTURE_MODE": mode,
            "FIXTURE_BASE_MS": str(base),
            "FIXTURE_CLICKHOUSE": endpoint,
            "FIXTURE_PROJECT": str(project),
            "FIXTURE_SERVICE": SERVICE,
        },
        text=True, capture_output=True, timeout=30,
    )


def checked(result):
    assert result.returncode == 0, (result.stdout, result.stderr)
    return result.stdout


def check_compiler(binary):
    for mode in ("two", "logs"):
        actual = checked(call(binary, mode, 1760000000000))
        expected = (HERE / f"{mode}.golden").read_text()
        assert actual == expected, actual

    rejected = {
        "unknown-field": "outside the resolved relation fields",
        "wrong-type": "does not match the resolved column type",
        "invalid-measure": "does not support the resolved column type",
        "invalid-reference": "outside the available measures",
        "invalid-formula": "formula operator requires two operands",
        "invalid-top": "top must be between 1 and 500",
        "invalid-float": "float parameter must be finite",
    }
    for mode, reason in rejected.items():
        result = call(binary, mode, 1760000000000)
        assert result.returncode != 0 and reason in result.stderr, (mode, result.stdout, result.stderr)

    print("Golden SQL and HTTP parameter bindings matched for two-dimension events and one-dimension logs.")
    print(f"{len(rejected)} invalid requests rejected before execution.", flush=True)


def timestamp(base, offset_ns):
    stamp = base * 1_000_000 + offset_ns
    seconds, nanos = divmod(stamp, 1_000_000_000)
    return f"{datetime.fromtimestamp(seconds, timezone.utc):%Y-%m-%d %H:%M:%S}.{nanos:09d}"


def insert(ch, table, rows):
    ch.execute(f"INSERT INTO bind.{table} FORMAT JSONEachRow\n" + "\n".join(map(json.dumps, rows)))


def seed(ch, base):
    def event(rec, env, segment, amount, customer, severity=19, *, version=1, gen=0,
              project=1, event=EVENT, template=TEMPLATE, service=SERVICE, offset=1000):
        ts = timestamp(base, offset * 1_000_000)[:-6]
        row = dict(project_id=project, event_id=str(event), template_id=str(template), parser_version=version,
                   rec_seq=str(rec), env=env, service=service, severity=severity, gen=gen, ts=ts,
                   ingest_ts=ts, retention_days=396)
        if version == 1:
            row.update(s01=segment, i01=amount, s02=customer, f01=1.5, b01=True, t01=ts)
        else:
            row["extra"] = dict(fld_segment=segment, fld_amount=str(amount), fld_customer=customer,
                                fld_ratio="2.5", fld_flag="true", fld_stamp=str(base + offset))
        return row

    insert(ch, "events", [
        event(1, "a", "alpha", 5, "lead", version=2, gen=7),
        event(2, "a", "alpha", 3, "lead", 13, offset=5000),
        event(3, "b", "beta", 10, "shared"),
        event(4, "b", "beta", 30, "second", version=2),
        event(5, "b", "gamma", 100, "shared", 10, version=2),
        event(6, "b", "absent-physical", 999, "absent-physical", 60, template=77),
        event(7, "other", "literal", 2, "shared", 10),
        event(14, "b", "gamma", 200, "shared", 17),
        event(1, "a", "alpha", 900, "superseded"),
        event(8, "a", "alpha", 900, "pending", version=2, gen=8),
        event(9, "b", "beta", 900, "removed"),
        event(10, "a", "alpha", 900, "not-a-member", version=2, gen=7),
        event(11, "a", "alpha", 900, "before", offset=0),
        event(12, "a", "alpha", 900, "until", offset=5001),
        event(13, "a", "alpha", 900, "different-event", event=EVENT + 1),
        event(15, "a", "alpha", 900, "filtered", service="a different service"),
        event(2, "a", "alpha", 1000, "foreign", project=2),
        event(16, "tenant-two", "only", 2000, "foreign", project=2),
        event(1, "a", "alpha", 4000, "other-tenant-published-copy", project=2, version=2, gen=7),
    ])

    def log(rec, service, offset, project=1, template=TEMPLATE):
        ts = timestamp(base, offset)
        return dict(project_id=project, template_id=str(template), service=service, rec_seq=str(rec),
                    ts=ts, ingest_ts=ts[:-6], retention_days=396)

    insert(ch, "logs", [
        log(2, "in-window", 1),
        log(3, "in-window", 5_000_000_000),
        log(9, "removed", 100),
        log(4, "before", 0),
        log(5, "until", 5_000_000_001),
        log(6, "wrong-template", 100, template=2),
        log(2, "tenant-two", 1, project=2),
    ])


def check_rows(actual, expected):
    assert len(actual) == len(expected), actual
    for row, (other, dimensions, measures) in zip(actual, expected):
        assert row.pop("is_other") is other, row
        assert [row.pop(f"d{i}") for i in range(len(dimensions))] == dimensions, row
        for i, value in enumerate(measures):
            seen = row.pop(f"m{i}")
            if isinstance(value, float):
                assert math.isclose(float(seen), value, rel_tol=1e-12, abs_tol=1e-12), (seen, value)
            elif isinstance(value, int):
                assert seen in (value, str(value)), (seen, value)
            else:
                assert seen is value, (seen, value)
        assert not row, row


def check_database(binary, ch):
    version = ch.execute("SELECT version()")
    assert version == IMAGE, version
    assert ch.execute("SELECT engine FROM system.tables WHERE database = 'bind' AND name = 'events'") == "ReplicatedMergeTree"
    ch.execute("CREATE USER fixture_breakdown IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
    ch.execute("CREATE USER fixture_breakdown_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    base = int(time.time() - 60) * 1000
    seed(CHClient(ch.url, user="fixture_breakdown_seed", password=""), base)

    def read(mode, project=1):
        return [json.loads(line) for line in checked(call(binary, mode, base, ch.url, project)).strip().splitlines()]

    rows = read("two")
    check_rows(rows, [
        (False, ["a", "alpha"], [2, 1, 8, 4, 5, 3, 5, 5, 5, 5, 1, 0.2, 0.5, 2, None]),
        (False, ["b", "beta"], [2, 2, 40, 20, 30, 10, 30, 30, 30, 30, 2, 0.4, 1, 21, None]),
        (True, [None, None], [4, 1, 302, 302 / 3, 100, 2, 200, 200, 200, 200, 2, 0.4, 0.5, (302 / 3 + 2) / 2 - 1, None]),
    ])
    print(f"ClickHouse {version} dashboard role returned two ordered groups and one recomputed other bucket.")

    check_rows(read("one"), [(False, ["other"], [1, -1]), (False, ["a"], [2, -2])])
    check_rows(read("null"), [(False, [None], [1, None]), (True, [None], [0, 50.0])])
    check_rows(read("typed"), [(False, ["beta"], [2])])
    check_rows(read("constant"), [(False, ["a"], [2, 2]), (False, ["b"], [2, 2]), (True, [None], [2, 2])])
    all_rows = read("all")
    assert [(row["is_other"], row["d0"], row["d1"]) for row in all_rows] == [
        (False, "a", "alpha"), (False, "b", "beta"), (False, "b", "gamma"), (False, "b", None),
        (False, "other", "literal"),
    ], all_rows
    assert read("deleted") == []
    print("One/two dimensions, formula ranking, nullable keys, typed filters, empty scope, and all-groups mode matched.")

    tenant = read("two", 2)
    assert [(row["is_other"], row["d0"], row["d1"], int(row["m0"]), int(row["m2"])) for row in tenant] == [
        (False, "a", "alpha", 1, 1000),
        (False, "tenant-two", "only", 1, 2000),
    ], tenant
    check_rows(read("logs"), [(False, ["in-window"], [2])])
    check_rows(read("logs", 2), [(False, ["tenant-two"], [1])])
    print("Both tenant scopes matched; pending, superseded, unpublished and journal-removed rows were excluded.", flush=True)


def main():
    meshc = os.environ.get("MESHC") or str(ROOT / ".build/toolchain/bin/meshc")
    compose = ["docker", "compose", "-p", f"bind-breakdown-{uuid.uuid4().hex[:10]}",
               "-f", str(STORAGE / "docker-compose.yml")]
    with tempfile.TemporaryDirectory(prefix="bind-breakdown-") as temp:
        binary = Path(temp) / "fixture"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)
        check_compiler(binary)
        try:
            subprocess.run([*compose, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "70"],
                           check=True, timeout=90)
            endpoint = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
            ch = CHClient(f"http://{endpoint}")
            for migration in sorted((ROOT / "db/migrations/clickhouse").glob("*.sql")):
                ch.execute(migration.read_text(), params={"database": "bind"})
            check_database(binary, ch)
        finally:
            subprocess.run([*compose, "down", "--volumes"], check=True, timeout=30)


if __name__ == "__main__":
    main()
