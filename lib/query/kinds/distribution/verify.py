#!/usr/bin/env python3
"""Verify the distribution compiler with the pinned Mesh and ClickHouse fixture."""

from datetime import datetime, timezone
from difflib import unified_diff
import json
import math
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import uuid


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
STORAGE = ROOT / "evals/storage"
sys.path.insert(0, str(STORAGE))
from ch_http import CHClient


def mesh(binary, *, error=None, **settings):
    env = {name: value for name, value in os.environ.items() if not name.startswith("FIXTURE_")}
    env.update({f"FIXTURE_{key}": str(value) for key, value in settings.items()})
    run = subprocess.run([binary], env=env, text=True, capture_output=True, timeout=20)
    if error is not None:
        assert run.returncode != 0 and error in run.stderr and not run.stdout, run
    else:
        assert run.returncode == 0, run.stderr
    return run.stdout


def verify_golden(binary):
    expected = (HERE / "fixtures/distribution.golden.sql").read_text()
    actual = mesh(binary)
    assert actual == expected, "".join(unified_diff(
        expected.splitlines(keepends=True), actual.splitlines(keepends=True),
        fromfile="distribution.golden.sql", tofile="compiled",
    ))
    print("Golden SQL matched", flush=True)
    for error, settings in [
        ("integer or float registry field", {"FIELD": "text"}),
        ("1 to 128 histogram buckets", {"BUCKETS": 0}),
        ("1 to 128 histogram buckets", {"BUCKETS": 129}),
        ("0 to 10000 basis points", {"QUANTILES": "-1"}),
        ("0 to 10000 basis points", {"QUANTILES": "10001"}),
        ("quantiles must be distinct", {"QUANTILES": "5000,5000"}),
        ("up to 16 quantiles", {"QUANTILES": ",".join(map(str, range(17)))}),
        ("log relations cannot select registry fields", {"SOURCE": "logs"}),
        ("same authorized project", {"JOURNAL_PROJECT": 2}),
        ("nonempty half-open time window", {"UNTIL_MS": 0}),
    ]:
        mesh(binary, error=error, **settings)
    print("10 invalid requests rejected during compilation", flush=True)


def seed(ch, start):
    def row(seq, offset=1000, **values):
        ts = datetime.fromtimestamp((start + offset) / 1000, tz=timezone.utc)
        stamp = ts.isoformat(sep=" ", timespec="milliseconds").removesuffix("+00:00")
        return {
            "project_id": 1, "event_id": 101, "template_id": 501, "rec_seq": seq,
            "parser_version": 1, "ts": stamp, "ingest_ts": stamp, "retention_days": 90,
        } | values

    def extra(integer, floating):
        return {"fld_value": str(integer), "fld_float": str(floating)}

    rows = [
        row(11, i01=-10, f01=-2.5),
        row(12, offset=0, i01=0, f01=0.0),
        row(13, parser_version=2, extra=extra(10, 1.5)),
        row(14, i01=9000, f01=9000.5),  # Superseded member.
        row(14, parser_version=2, gen=7, extra=extra(20, 6.5)),
        row(15, parser_version=2, gen=8, extra=extra(9100, 9100.5)),  # Pending generation.
        row(16, i01=9200, f01=9200.5),  # Journal removal.
        row(17, gen=9, i01=9300, f01=9300.5),  # Unpublished generation.
        row(18, parser_version=2),
        row(19, parser_version=2, extra=extra("invalid", "nan")),
        row(20, offset=2000, parser_version=3, i01=9400, f01=9400.5),
        row(21, parser_version=2, extra={"fld_float": "inf"}),
        row(22, f01="-inf"),
        row(23, event_id=102, i01=9500, f01=9500.5),
        row(24, event_id=103, i01=9600, f01=9600.5),
        row(25, offset=-1, i01=9700, f01=9700.5),
        row(26, offset=60000, i01=9800, f01=9800.5),
        row(14, project_id=2, i01=1000, f01=1000.5),
    ]
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n" + "\n".join(
        json.dumps(record, allow_nan=False) for record in rows
    ), user="fixture_seed")


def verify_results(binary, ch):
    version = ch.execute("SELECT version()")
    assert version == "26.3.72.6", version
    engine = ch.execute("SELECT engine FROM system.tables WHERE database = 'bind' AND name = 'events'")
    assert engine == "ReplicatedMergeTree", engine
    print(f"ClickHouse {version}, bind.events {engine}", flush=True)
    ch.execute("CREATE USER fixture_dash IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
    ch.execute("CREATE USER fixture_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    start = int(ch.execute("SELECT toUnixTimestamp(toStartOfMinute(now())) - 240")) * 1000
    seed(ch, start)

    def query(**overrides):
        settings = {"CLICKHOUSE": ch.url, "FROM_MS": start, "UNTIL_MS": start + 60000}
        return json.loads(mesh(binary, **(settings | overrides)))

    def expect(result, rows, samples, bounds, quantiles, *, buckets=4):
        assert set(result) == {"row_count", "sample_count", "missing_count", "histogram", "quantiles"}, result
        counts = tuple(int(result[key]) for key in ("row_count", "sample_count", "missing_count"))
        assert counts == (rows, samples, rows - samples), counts
        assert len(result["quantiles"]) == len(quantiles) and all(
            math.isclose(actual, wanted, abs_tol=1e-12)
            for actual, wanted in zip(result["quantiles"], quantiles)
        ), result
        histogram = result["histogram"]
        if samples == 0:
            assert histogram == [], result
            return
        assert 1 <= len(histogram) <= buckets, result
        assert (histogram[0][0], histogram[-1][1]) == bounds, result
        assert all(lower <= upper and weight > 0 for lower, upper, weight in histogram), result
        assert all(left[1] == right[0] for left, right in zip(histogram, histogram[1:])), result
        assert math.isclose(math.fsum(weight for _, _, weight in histogram), samples), result

    expect(query(), 10, 4, (-10, 20), [12.5, -2.5, 5, -10, 20])
    expect(query(FIELD="float", FIELD_ID="fld_float"), 10, 4, (-2.5, 6.5), [2.75, -0.625, 0.75, -2.5, 6.5])
    expect(query(PROJECT=2), 1, 1, (1000, 1000), [1000] * 5)
    expect(query(BUCKETS=1, QUANTILES=""), 10, 4, (-10, 20), [], buckets=1)
    expect(query(FROM_MS=start + 2000, UNTIL_MS=start + 3000), 1, 0, None, [])
    expect(query(FROM_MS=start + 3000, UNTIL_MS=start + 4000), 0, 0, None, [])
    expect(query(DELETE_PROJECT="yes"), 0, 0, None, [])

    levels = list(range(333, 10000, 625))
    assert len(levels) == 16
    expected = [-10 + 30 * level / 10000 for level in levels]
    expect(query(BUCKETS=128, QUANTILES=",".join(map(str, levels))),
           10, 4, (-10, 20), expected, buckets=128)
    print("8 Mesh reads passed counts, histogram bounds and weights, and ordered quantiles", flush=True)


def main():
    meshc = os.environ.get("MESHC", str(ROOT / ".build/toolchain/bin/meshc"))
    project = f"bind-distribution-{uuid.uuid4().hex[:10]}"
    compose = ["docker", "compose", "-p", project, "-f", STORAGE / "docker-compose.yml"]
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    migrations = runner["read_migrations"]("clickhouse", runner["CLICKHOUSE_FILENAME"])
    with tempfile.TemporaryDirectory(prefix="bind-distribution-") as tmp:
        binary = Path(tmp) / "fixture"
        subprocess.run([meshc, "build", HERE / "fixtures/mesh", "-o", binary], check=True, timeout=120)
        verify_golden(binary)
        try:
            subprocess.run([*compose, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "70"],
                           check=True, timeout=90)
            host = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
            endpoint = f"http://{host}"
            runner["migrate_clickhouse"](runner["ClickHouse"](endpoint, "bind", "default", ""), migrations)
            verify_results(binary, CHClient(endpoint, user="default", password=""))
        finally:
            subprocess.run([*compose, "down", "--volumes"], check=True, timeout=30)


if __name__ == "__main__":
    main()
