#!/usr/bin/env python3
"""Check the compiled Mesh log kind on a disposable ClickHouse server."""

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

TEMPLATE = str(2**64 - 1)
EVENT = str(2**64 - 2)
LITERAL = "' OR 1=1 -- \\N\t\n&SQL_bind_project=202# café\x00"


def insert(seed, table, rows):
    payload = "\n".join(json.dumps(row, ensure_ascii=False) for row in rows)
    seed.execute(f"INSERT INTO bind.{table} FORMAT JSONEachRow\n{payload}")


def seed_storage(ch):
    version = ch.execute("SELECT version()")
    assert version == "26.3.72.6", version
    engine = ch.execute(
        "SELECT engine FROM system.tables WHERE database = 'bind' AND name = 'logs'"
    )
    assert engine == "ReplicatedMergeTree", engine
    print(f"ClickHouse {version}, bind.logs {engine}", flush=True)

    ch.execute("CREATE USER fixture_seed IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role")
    ch.execute(
        "CREATE USER fixture_dash IDENTIFIED WITH no_password "
        "DEFAULT ROLE bind_dash_role SETTINGS log_query_settings = 1"
    )
    ch.execute(
        "CREATE USER fixture_index IDENTIFIED WITH no_password DEFAULT ROLE bind_dash_role "
        "SETTINGS force_data_skipping_indices = 'idx_body_text', log_query_settings = 1"
    )
    seed = CHClient(ch.url, user="fixture_seed", password="")
    base = int(ch.execute("SELECT toUnixTimestamp(now()) - 60"))
    utc = datetime.fromtimestamp(base, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")

    def log(offset, seq, body, *, project=101, env="prod", service="api", release="v2",
            severity=17, template=TEMPLATE):
        return {
            "project_id": project, "ts": f"{utc}.{offset:09d}", "rec_seq": str(seq),
            "body": body, "env": env, "service": service, "release": release,
            "severity": severity, "template_id": template, "event_id": EVENT, "retention_days": 30,
        }

    insert(seed, "logs", [
        log(0, 1, "before RESTART timeout"),
        log(1, 9, "inclusive start", template="0"),
        log(2, TEMPLATE, "pending parse TIMEOUT RESTART"),
        log(2, EVENT, "superseded parse restart timeout", service="worker", severity=18),
        log(3, 19, "literal restart timeout", env=LITERAL, release="", severity=255),
        log(4, 55, "physically removed RESTART timeout"),
        log(5, 21, "exclusive end RESTART timeout"),
        log(2, EVENT, "other tenant RESTART timeout", project=202),
        *(log(6, seq, f"bulk {seq}") for seq in range(1000, 1201)),
    ])
    assert seed.execute("SELECT count() FROM bind.logs WHERE project_id = 101 AND rec_seq = 55") == "1"
    seed.execute(
        "DELETE FROM bind.logs WHERE project_id = 101 AND rec_seq = 55 "
        "SETTINGS lightweight_deletes_sync = 2"
    )
    assert seed.execute("SELECT count() FROM bind.logs WHERE project_id = 101 AND rec_seq = 55") == "0"
    assert seed.execute(
        f"SELECT count() FROM bind.logs WHERE project_id = 101 AND rec_seq = {EVENT}"
    ) == "1"

    insert(seed, "events", [
        {
            "project_id": 101, "event_id": EVENT, "template_id": TEMPLATE,
            "parser_version": parser_version, "gen": generation, "rec_seq": seq,
            "env": label, "ts": utc, "retention_days": 396,
        }
        for label, seq, generation, parser_version in [
            ("superseded", EVENT, 0, 1),
            ("published", EVENT, 10, 2),
            ("pending", TEMPLATE, 20, 2),
        ]
    ])
    print("Seeded two tenants, pending and superseded event rows, and a lightweight log deletion",
          flush=True)
    return base * 1_000_000_000


def verify_transport(ch):
    ch.execute("SYSTEM FLUSH LOGS")
    settings = ch.execute(
        "SELECT DISTINCT initial_user, Settings['readonly'] FROM system.query_log "
        "WHERE type = 'QueryFinish' AND initial_user IN ('fixture_dash', 'fixture_index') "
        "AND position(query, ') AS scoped_logs') > 0 ORDER BY initial_user"
    )
    assert settings == "fixture_dash\t1\nfixture_index\t1", settings
    quotas = ch.execute(
        "SELECT DISTINCT quota_key FROM system.quotas_usage "
        "WHERE quota_name = 'bind_project_quota' AND queries > 0 ORDER BY quota_key"
    )
    assert quotas == "101\n202", quotas
    print("PASS scoped Mesh HTTP requests used readonly=1 and separate project quota keys", flush=True)


def main():
    meshc = os.environ.get("MESHC") or str(ROOT / ".build/toolchain/bin/meshc")
    runner = runpy.run_path(str(ROOT / "scripts/migrate"))
    migrations = runner["read_migrations"]("clickhouse", runner["CLICKHOUSE_FILENAME"])
    compose = [
        "docker", "compose", "-p", f"bind-scoped-logs-{uuid.uuid4().hex[:10]}",
        "-f", str(STORAGE / "docker-compose.yml"),
    ]
    with tempfile.TemporaryDirectory(prefix="bind-scoped-logs-") as temp:
        binary = Path(temp) / "fixture"
        subprocess.run([meshc, "build", HERE / "mesh", "-o", binary], check=True, timeout=120)
        env = dict(os.environ, FIXTURE_CLICKHOUSE="", FIXTURE_GOLDEN=str(HERE / "golden"))
        subprocess.run([binary], env=env, check=True, timeout=15)
        try:
            subprocess.run(
                [*compose, "up", "-d", "--wait", "--wait-timeout", "70"], check=True, timeout=90
            )
            address = subprocess.check_output([*compose, "port", "clickhouse", "8123"], text=True).strip()
            endpoint = f"http://{address}"
            runner["migrate_clickhouse"](
                runner["ClickHouse"](endpoint, "bind", "default", ""), migrations
            )
            ch = CHClient(endpoint, user="default", password="")
            env.update(FIXTURE_CLICKHOUSE=endpoint, FIXTURE_BASE_NS=str(seed_storage(ch)))
            subprocess.run([binary], env=env, check=True, timeout=60)
            verify_transport(ch)
        finally:
            subprocess.run([*compose, "down", "--volumes"], check=True, timeout=30)


if __name__ == "__main__":
    main()
