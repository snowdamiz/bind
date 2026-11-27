#!/usr/bin/env python3
"""Build and run the native scalar reader against disposable ClickHouse."""

from datetime import datetime, timezone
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

EVENT = 9007199254741027
TEMPLATE = 9223372036854775807
REPLACED = 18446744073709551615
MARKER = "deploy'\\\t\n雪"


def timestamp(ns, precision):
    seconds, fraction = divmod(ns, 1_000_000_000)
    date = datetime.fromtimestamp(seconds, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    return f"{date}.{fraction:09d}"[:20 + precision]


def insert(ch, table, rows):
    payload = "\n".join(json.dumps(row) for row in rows)
    ch.execute(f"INSERT INTO bind.{table} FORMAT JSONEachRow\n{payload}")


def seed(ch, base_ns):
    def event(offset, seq, amount=None, version=1, **columns):
        ns = base_ns + offset * 1_000_000
        row = dict(ts=timestamp(ns, 3), ingest_ts=timestamp(ns, 3), retention_days=7,
                   env="production", service="payments", release="", severity=9,
                   project_id=1, event_id=str(EVENT), template_id=str(TEMPLATE),
                   rec_seq=str(seq), parser_version=version, gen=0)
        if amount is not None:
            row.update(dict(i01=amount) if version == 1 else dict(extra={"fld_amount": str(amount)}))
        return row | columns

    insert(ch, "events", [
        event(-2000, 1, 800),  # A millisecond tick before the previous window.
        event(-1999, 2, 8),
        event(0, 3, 12),  # One nanosecond before the split.
        event(1, 4, 10, severity=17, release=MARKER),
        event(2, 5, 30, version=2),
        event(3, REPLACED, 700, severity=17),  # Superseded fixed-slot value.
        event(3, REPLACED, 20, version=2, gen=3, severity=17),
        event(4, 6, 700, template_id="2", severity=2, release="no-field"),
        event(5, 7, 700, version=2, gen=7, severity=17),  # Pending.
        event(6, 8, 700, version=2, gen=9, severity=17),  # Unpublished.
        event(7, 74, 700, severity=17),  # Journal exclusion.
        event(8, 9, 700, severity=17, event_id="2"),
        event(9, 10, 700, severity=17, env="staging"),
        event(4, 4, 99, severity=20, project_id=2),
        event(2001, 11, 800),  # First millisecond tick beyond the upper bound.
    ])

    insert(ch, "events", [
        event(10, 60, 2**63 - 1, event_id=str(EVENT + 1)),
        event(11, 61, 2**63 - 1, event_id=str(EVENT + 1)),
        event(12, 62, version=2, event_id=str(EVENT + 1), extra={
            "fld_float": "1.5", "fld_bool": "true", "fld_timestamp": "1",
            "fld_text": MARKER, "fld_json": '{"active":true}',
        }),
        event(13, 63, version=2, event_id=str(EVENT + 1), extra={
            "fld_float": "NaN", "fld_bool": "false", "fld_timestamp": "2",
            "fld_text": "other", "fld_json": '{"active":false}',
        }),
    ])

    def log(offset, seq, **columns):
        ns = base_ns + offset
        return dict(ts=timestamp(ns, 9), ingest_ts=timestamp(ns, 3), retention_days=7,
                    env=MARKER, project_id=1, rec_seq=str(seq), event_id=str(EVENT),
                    template_id=str(TEMPLATE), parser_version=1, severity=9, body="fixture") | columns

    insert(ch, "logs", [
        log(-2_000_000_000, 40),
        log(0, 41, severity=17),
        log(1, 42, severity=17),
        log(2_000_000_000, 43),
        log(2_000_000_001, 44, severity=17),
        log(2, 74, severity=17),
        log(2, 45, env="other"),
        log(2, 42, project_id=2, severity=17),
    ])


def verify(binary, endpoint):
    ch = CHClient(endpoint, user="default", password="")
    version = ch.execute("SELECT version()")
    assert version == "26.3.72.6", version
    assert ch.execute("SELECT engine FROM system.tables WHERE database = 'bind' AND name = 'events'") == "ReplicatedMergeTree"
    print(f"ClickHouse {version}, bind.events ReplicatedMergeTree", flush=True)
    ch.execute("CREATE USER fixture_dash IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
    ch.execute("CREATE USER fixture_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    base_ns = int(ch.execute("SELECT toUnixTimestamp(now() - INTERVAL 10 SECOND)")) * 1_000_000_000
    seed(CHClient(endpoint, user="fixture_seed", password=""), base_ns)

    result = subprocess.run([binary], env={**os.environ, "SCALAR_CLICKHOUSE": endpoint,
                                           "SCALAR_SPLIT_NS": str(base_ns + 1)},
                            capture_output=True, text=True, timeout=35)
    assert result.returncode == 0, (result.returncode, result.stdout, result.stderr)
    empty = "null|0|0|null|null|0|0|null|null|null|null|null|null|null|0|null|0|0|0|null"
    assert result.stdout.splitlines() == [
        "events 1|4|2|0.5|60|3|3|20|10|30|10|10|10|10|2|null|0|1|-2|1.75"
        " / 0|2|0|0|20|2|2|10|8|12|null|null|null|null|1|null|0|0|-2|1.25",
        "tenant2 2|1|1|1|99|1|1|99|99|99|null|null|null|null|0.5|null|0|0|0|2.25"
        f" / {empty}",
        f"deleted {empty} / {empty}",
        "logs 2|1|0.5 / 1|1|1",
        "typed 18446744073709551614|9223372036854776000|1.5|1|null / -",
        "constant-empty 7 / -",
    ], result.stdout
    print(result.stdout, end="", flush=True)


def main():
    meshc = os.environ.get("MESHC") or str(ROOT / ".build/toolchain/bin/meshc")
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    migrations = runner["read_migrations"]("clickhouse", runner["CLICKHOUSE_FILENAME"])
    project = f"bind-scalar-{uuid.uuid4().hex[:10]}"
    compose = ["docker", "compose", "-p", project, "-f", STORAGE / "docker-compose.yml"]
    with tempfile.TemporaryDirectory(prefix="bind-scalar-") as tmp:
        binary = Path(tmp) / "fixture"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)
        try:
            subprocess.run([*compose, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "70"],
                           check=True, timeout=90)
            address = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
            endpoint = f"http://{address}"
            runner["migrate_clickhouse"](runner["ClickHouse"](endpoint, "bind", "default", ""), migrations)
            verify(binary, endpoint)
        finally:
            subprocess.run([*compose, "down", "--volumes"], check=True, timeout=40)


if __name__ == "__main__":
    main()
