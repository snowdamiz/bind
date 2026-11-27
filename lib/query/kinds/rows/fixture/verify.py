#!/usr/bin/env python3
"""Build the Mesh rows fixture, compare SQL goldens, and run it against ClickHouse."""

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


MAX_U64 = 2**64 - 1
EVENT = MAX_U64 - 1
OTHER_EVENT = 2**53 + 1


def seed(ch):
    version = ch.execute("SELECT version()")
    engine = ch.execute("SELECT engine FROM system.tables WHERE database = 'bind' AND name = 'events'")
    assert (version, engine) == ("26.3.72.6", "ReplicatedMergeTree"), (version, engine)
    print(f"PASS: ClickHouse {version}, bind.events {engine}", flush=True)
    ch.execute("CREATE USER fixture_rows IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role")
    ch.execute("CREATE USER fixture_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    base = int(ch.execute("SELECT toUnixTimestamp(now()) - 60"))
    utc = datetime.fromtimestamp(base, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")

    def row(label, offset, seq, **overrides):
        time = f"{utc}.{offset:03}"
        return dict(
            dict(project_id=101, ts=time, ingest_ts=time, env=label, rec_seq=str(seq),
                 event_id=str(EVENT), template_id=str(MAX_U64), parser_version=1, retention_days=30,
                 s02="unrequested slot", service="unrequested dimension"),
            **overrides,
        )

    rows = [
        row("lower boundary", 0, 1),
        row("exclusive upper boundary", 5, 2),
        row("unselected event", 4, 30, event_id="33"),
        row("superseded", 4, 11, i01="22"),
        row("published", 4, 11, gen=7, parser_version=2, extra={"fld_amount": str(-(2**63))}),
        row("pending", 4, 24, gen=8, parser_version=3),
        row("orphan", 4, 25, gen=9, parser_version=3),
        row("removed", 4, 99),
        row("fixed", 3, MAX_U64, severity=255, s01="quotes ' and \\ and café",
            i01=str(2**63 - 1), f01=1.25, b01=False, t01="1969-12-31 23:59:59.999",
            extra={"fld_meta": '{"number":18446744073709551615}', "fld_hidden": "unrequested extra"}),
        row("other event", 3, MAX_U64 - 1, event_id=str(OTHER_EVENT), template_id=str(MAX_U64 - 1), i01="57"),
        row("unbound era", 2, 19, parser_version=4, i01="58"),
        row("edge", 1, 9, edge=1),
        row("tenant-202", 4, 71, project_id=202, i01="59"),
    ]
    rows.extend(row("limit", 6, seq) for seq in range(1000, 1201))
    ch.execute("INSERT INTO bind.events FORMAT JSONEachRow\n"
               + "\n".join(json.dumps(data, ensure_ascii=False) for data in rows),
               user="fixture_seed")
    return base * 1_000_000_000


def main():
    meshc = os.environ.get("MESHC") or str(ROOT / ".build/toolchain/bin/meshc")
    migration = runpy.run_path(str(ROOT / "scripts/migrate"))
    compose = ["docker", "compose", "-p", f"bind-rows-{uuid.uuid4().hex[:10]}",
               "-f", str(STORAGE / "docker-compose.yml")]
    with tempfile.TemporaryDirectory(prefix="bind-rows-") as tmp:
        binary = Path(tmp) / "rows_fixture"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)
        golden_env = {**os.environ, "FIXTURE_CLICKHOUSE": "", "FIXTURE_GOLDEN_PATH": str(HERE)}
        subprocess.run([binary], env=golden_env, check=True, timeout=20)
        try:
            subprocess.run([*compose, "up", "-d", "--wait", "--wait-timeout", "70"],
                           check=True, timeout=90)
            address = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
            endpoint = f"http://{address}"
            migrations = migration["read_migrations"]("clickhouse", migration["CLICKHOUSE_FILENAME"])
            migration["migrate_clickhouse"](migration["ClickHouse"](endpoint, "bind", "default", ""), migrations)
            base = seed(CHClient(endpoint, user="default", password=""))
            live_env = {**os.environ, "FIXTURE_CLICKHOUSE": endpoint, "FIXTURE_BASE_NS": str(base)}
            subprocess.run([binary], env=live_env, check=True, timeout=60)
        finally:
            subprocess.run([*compose, "down", "--volumes"], check=True, timeout=30)


if __name__ == "__main__":
    main()
