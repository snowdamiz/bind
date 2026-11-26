#!/usr/bin/env python3
"""Verify staged ClickHouse 26.3.72.6 deployment roles, migrations, profiles, row policies, and quotas.

Runs against disposable pinned clickhouse/clickhouse-server:26.3.72.6 and postgres:18 containers
WITHOUT XML access_management=1 on the migration user. Proves:
  1. Rendered staged Ansible ClickHouse configs (20-storage-policy, 30-keeper macros, 40-metrics,
     50-access-profiles, init-roles.sql) boot and replay cleanly on ClickHouse 26.3.72.6.
  2. Explicit separation of duties:
     - `bind_migrator` (DEFAULT ROLE bind_migrator_role) cleanly applies all ClickHouse migrations
       via `scripts/migrate` and no-ops on a second run, while being denied user management,
       ROLE ADMIN, CREATE DATABASE, system.users, and tenant table reads.
     - `bind_admin` (DEFAULT ROLE bind_admin_role) is denied role/profile/grant/quota DDL while
       retaining database-scoped DR access across tenants.
  3. Distinct short-range and long-range read users (`bind_chat`, `bind_chat_long`, `bind_dash`,
     `bind_dash_long`) enforce exact CONST resource caps, readonly=1, reject profile/role switching,
     enforce identical restrictive tenant row policies across all 4 tables, and share
     `bind_project_quota` by `quota_key`.
  4. `bind_load`, `bind_backfill`, and `ops_agent` enforce least-privilege boundaries.
"""

from __future__ import annotations

import base64
from contextlib import ExitStack, contextmanager
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request, urlopen
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
CH_TEMPLATES = ROOT / "infra/config/roles/clickhouse/templates"
PG_TEMPLATES = ROOT / "infra/config/roles/postgres/templates"
CH_MIGRATIONS = ROOT / "db/migrations/clickhouse"

CLICKHOUSE_IMAGE = "clickhouse/clickhouse-server:26.3.72.6"
POSTGRES_IMAGE = "postgres:18"

BOOTSTRAP_USER = "ch_bootstrap"
BOOTSTRAP_PASS = "ChBootstrapSecret123!"
MIGRATOR_PASS = "BindMigratorSecret123!"
ADMIN_PASS = "BindAdminSecret123!"
RUNTIME_PASS = "BindRuntimeSecret123!"
PG_SUPER_PASS = "PgBootstrapSecret123!"
PG_PASS = "PgMigratorSecret123!"


def run(args: list[str], **kwargs) -> subprocess.CompletedProcess[str]:
    return subprocess.run(args, text=True, capture_output=True, **kwargs)


def ok(result: subprocess.CompletedProcess[str]) -> str:
    assert result.returncode == 0, f"Command failed ({result.returncode}):\nSTDOUT:\n{result.stdout}\nSTDERR:\n{result.stderr}"
    return result.stdout.strip()


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def render_storage_policy() -> str:
    raw = (CH_TEMPLATES / "20-storage-policy.xml.j2").read_text()
    # Evaluate the cold-volume conditionals for clickhouse_cold_volume_enabled=false
    rendered = re.sub(
        r"\{%-?\s*if clickhouse_cold_volume_enabled\s*\|\s*bool\s*-?%\}.*?\{%-?\s*else\s*-?%\}(.*?)\{%-?\s*endif\s*-?%\}",
        r"\1",
        raw,
        flags=re.DOTALL,
    )
    rendered = rendered.replace("{{ clickhouse_data_dir }}", "/var/lib/clickhouse")
    assert "{{" not in rendered and "{%" not in rendered, f"Unrendered Jinja in 20-storage-policy.xml.j2:\n{rendered}"
    ET.fromstring(rendered)
    return rendered


def render_keeper_local_from_template() -> str:
    raw = (CH_TEMPLATES / "30-keeper.xml.j2").read_text()
    # Extract authoritative default_replica_path and default_replica_name from staged 30-keeper.xml.j2
    path_match = re.search(r"<default_replica_path>(.*?)</default_replica_path>", raw)
    name_match = re.search(r"<default_replica_name>(.*?)</default_replica_name>", raw)
    assert path_match and name_match, "30-keeper.xml.j2 must define default_replica_path and default_replica_name"
    default_replica_path = path_match.group(1)
    default_replica_name = name_match.group(1)

    # Single-node loopback embedded Keeper for the disposable test container (no TLS certs needed)
    xml_text = f"""<?xml version="1.0"?>
<clickhouse>
    <macros>
        <shard>01</shard>
        <replica>test-replica-01</replica>
    </macros>
    <default_replica_path>{default_replica_path}</default_replica_path>
    <default_replica_name>{default_replica_name}</default_replica_name>
    <keeper_server>
        <tcp_port>9181</tcp_port>
        <server_id>1</server_id>
        <log_storage_path>/var/lib/clickhouse/coordination/log</log_storage_path>
        <snapshot_storage_path>/var/lib/clickhouse/coordination/snapshots</snapshot_storage_path>
        <coordination_settings>
            <operation_timeout_ms>10000</operation_timeout_ms>
            <session_timeout_ms>30000</session_timeout_ms>
            <raft_logs_level>warning</raft_logs_level>
        </coordination_settings>
        <raft_configuration>
            <server>
                <id>1</id>
                <hostname>127.0.0.1</hostname>
                <port>9234</port>
            </server>
        </raft_configuration>
    </keeper_server>
    <zookeeper>
        <node>
            <host>127.0.0.1</host>
            <port>9181</port>
        </node>
    </zookeeper>
</clickhouse>
"""
    ET.fromstring(xml_text)
    return xml_text


def render_metrics() -> str:
    raw = (CH_TEMPLATES / "40-metrics.xml.j2").read_text()
    rendered = raw.replace("{{ bind_clickhouse_metrics_port }}", "9363")
    assert "{{" not in rendered and "{%" not in rendered, f"Unrendered Jinja in 40-metrics.xml.j2:\n{rendered}"
    ET.fromstring(rendered)
    return rendered


def render_access_profiles() -> str:
    rendered = (CH_TEMPLATES / "50-access-profiles.xml.j2").read_text()
    assert "{{" not in rendered and "{%" not in rendered, f"Unrendered Jinja in 50-access-profiles.xml.j2:\n{rendered}"
    ET.fromstring(rendered)
    return rendered


def render_init_roles_sql() -> list[str]:
    raw = (CH_TEMPLATES / "init-roles.sql.j2").read_text()
    rendered = raw.replace("{{ clickhouse_database_name }}", "bind")
    assert "{{" not in rendered and "{%" not in rendered, f"Unrendered Jinja in init-roles.sql.j2:\n{rendered}"
    statements = []
    for line in rendered.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("--"):
            continue
        statements.append(stripped)
    assert statements, "init-roles.sql.j2 rendered zero statements"
    return statements


def render_postgres_init_roles_sql() -> str:
    raw = (PG_TEMPLATES / "init-roles.sql.j2").read_text()
    rendered = raw.replace("{{ postgres_database_name }}", "bind")
    assert "{{" not in rendered and "{%" not in rendered, f"Unrendered Jinja in postgres init-roles.sql.j2:\n{rendered}"
    return rendered


class ClickHouseClient:
    def __init__(self, base_url: str):
        self.base_url = base_url.rstrip("/")

    def query(
        self,
        sql: str,
        *,
        user: str,
        password: str,
        database: str = "bind",
        params: dict[str, str] | None = None,
    ) -> tuple[int, str]:
        query_params = {"database": database}
        if params:
            query_params.update(params)
        url = f"{self.base_url}/?{urlencode(query_params)}"
        auth = base64.b64encode(f"{user}:{password}".encode()).decode()
        req = Request(url, data=sql.encode(), headers={"Authorization": f"Basic {auth}"}, method="POST")
        try:
            with urlopen(req, timeout=20) as resp:
                return resp.status, resp.read().decode().strip()
        except HTTPError as err:
            return err.code, err.read().decode(errors="replace").strip()

    def must_succeed(self, sql: str, **kwargs) -> str:
        status, body = self.query(sql, **kwargs)
        assert status == 200, f"Expected HTTP 200 for {sql!r} as {kwargs.get('user')}, got {status}: {body}"
        return body

    def must_fail(self, sql: str, *expected_substrings: str, **kwargs) -> str:
        status, body = self.query(sql, **kwargs)
        assert status != 200, f"Expected failure for {sql!r} as {kwargs.get('user')}, but got 200: {body}"
        if expected_substrings:
            assert any(sub in body for sub in expected_substrings), (
                f"Expected one of {expected_substrings!r} in error for {sql!r} as {kwargs.get('user')}, got {status}: {body}"
            )
        return body


@contextmanager
def postgres_container():
    container = ok(
        run(
            [
                "docker",
                "run",
                "--detach",
                "--rm",
                "--publish",
                "127.0.0.1::5432",
                "-e",
                "POSTGRES_DB=postgres",
                "-e",
                "POSTGRES_USER=postgres",
                "-e",
                f"POSTGRES_PASSWORD={PG_SUPER_PASS}",
                POSTGRES_IMAGE,
            ]
        )
    )
    try:
        addr = ok(run(["docker", "port", container, "5432/tcp"]))
        host, port = addr.rsplit(":", 1)
        super_url = f"postgresql://postgres:{PG_SUPER_PASS}@{host}:{port}/postgres"
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if run(["psql", super_url, "-c", "SELECT 1"]).returncode == 0:
                break
            time.sleep(0.2)
        else:
            raise AssertionError("Timed out waiting for PostgreSQL container")

        # Bootstrap Postgres roles and bind database via staged postgres/templates/init-roles.sql.j2
        pg_init_sql = render_postgres_init_roles_sql()
        ok(run(["psql", super_url, "-v", "ON_ERROR_STOP=1"], input=pg_init_sql))
        ok(
            run(
                [
                    "psql",
                    super_url,
                    "-v",
                    "ON_ERROR_STOP=1",
                    "-c",
                    f"ALTER ROLE bind_migrator PASSWORD '{PG_PASS}';",
                ]
            )
        )
        yield f"postgresql://bind_migrator:{PG_PASS}@{host}:{port}/bind"
    finally:
        run(["docker", "rm", "--force", container])


@contextmanager
def staged_clickhouse_container(config_dir: Path, users_dir: Path):
    container = ok(
        run(
            [
                "docker",
                "run",
                "--detach",
                "--rm",
                "--publish",
                "127.0.0.1::8123",
                "-e",
                f"CLICKHOUSE_USER={BOOTSTRAP_USER}",
                "-e",
                f"CLICKHOUSE_PASSWORD={BOOTSTRAP_PASS}",
                "-e",
                "CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1",
                "-v",
                f"{config_dir / '20-storage-policy.xml'}:/etc/clickhouse-server/config.d/20-storage-policy.xml:ro",
                "-v",
                f"{config_dir / '30-keeper-local.xml'}:/etc/clickhouse-server/config.d/30-keeper-local.xml:ro",
                "-v",
                f"{config_dir / '40-metrics.xml'}:/etc/clickhouse-server/config.d/40-metrics.xml:ro",
                "-v",
                f"{users_dir / '50-access-profiles.xml'}:/etc/clickhouse-server/users.d/50-access-profiles.xml:ro",
                CLICKHOUSE_IMAGE,
            ]
        )
    )
    try:
        addr = ok(run(["docker", "port", container, "8123/tcp"]))
        base_url = f"http://{addr}"
        client = ClickHouseClient(base_url)

        # Wait for the real PID 1 clickhouse-server (after /entrypoint.sh finishes bootstrap init)
        deadline = time.monotonic() + 45
        while time.monotonic() < deadline:
            inspect = run(["docker", "inspect", "-f", "{{.State.Running}}", container])
            if inspect.returncode != 0 or inspect.stdout.strip() != "true":
                logs = run(["docker", "logs", container])
                raise AssertionError(f"ClickHouse container exited early:\n{logs.stdout}\n{logs.stderr}")
            proc1 = run(["docker", "exec", container, "sh", "-c", "tr '\\0' ' ' </proc/1/cmdline"])
            if proc1.returncode == 0 and "clickhouse-server" in proc1.stdout:
                try:
                    status, body = client.query(
                        "SELECT version()",
                        user=BOOTSTRAP_USER,
                        password=BOOTSTRAP_PASS,
                        database="default",
                    )
                    if status == 200 and body.startswith("26.3."):
                        break
                except (URLError, OSError):
                    pass
            time.sleep(0.3)
        else:
            logs = run(["docker", "logs", container])
            raise AssertionError(f"Timed out waiting for ClickHouse 26.3:\n{logs.stdout}\n{logs.stderr}")

        yield base_url, client
    finally:
        run(["docker", "rm", "--force", container])


def main() -> int:
    with ExitStack() as stack:
        tmp = Path(stack.enter_context(TemporaryDirectory(prefix="bind-ch-deploy-verify-")))
        config_dir = tmp / "config.d"
        users_dir = tmp / "users.d"
        config_dir.mkdir()
        users_dir.mkdir()

        # 1. Render actual staged ClickHouse templates from infra/config/roles/clickhouse/templates/
        (config_dir / "20-storage-policy.xml").write_text(render_storage_policy())
        (config_dir / "30-keeper-local.xml").write_text(render_keeper_local_from_template())
        (config_dir / "40-metrics.xml").write_text(render_metrics())
        (users_dir / "50-access-profiles.xml").write_text(render_access_profiles())
        init_roles_statements = render_init_roles_sql()

        pg_url = stack.enter_context(postgres_container())
        ch_url, ch = stack.enter_context(staged_clickhouse_container(config_dir, users_dir))

        version = ch.must_succeed("SELECT version()", user=BOOTSTRAP_USER, password=BOOTSTRAP_PASS, database="default")
        assert version == "26.3.72.6", f"Expected pinned 26.3.72.6, got {version}"

        # Verify hot_cold storage policy booted cleanly from staged 20-storage-policy.xml.j2
        volumes = ch.must_succeed(
            "SELECT volume_name FROM system.storage_policies WHERE policy_name = 'hot_cold' ORDER BY volume_priority",
            user=BOOTSTRAP_USER,
            password=BOOTSTRAP_PASS,
            database="default",
        ).splitlines()
        assert volumes == ["hot", "cold"], f"Unexpected hot_cold volumes: {volumes}"

        # 2. Execute staged init-roles.sql.j2 twice (verify replay safety + legacy quota cleanup)
        ch.must_succeed(
            "CREATE QUOTA IF NOT EXISTS bind_project_read_quota KEYED BY client_key FOR INTERVAL 1 MINUTE MAX queries = 600 TO NONE",
            user=BOOTSTRAP_USER,
            password=BOOTSTRAP_PASS,
            database="default",
        )
        for attempt in (1, 2):
            for stmt in init_roles_statements:
                ch.must_succeed(stmt, user=BOOTSTRAP_USER, password=BOOTSTRAP_PASS, database="default")
            leftover = ch.must_succeed(
                "SELECT count() FROM system.quotas WHERE name = 'bind_project_read_quota'",
                user=BOOTSTRAP_USER,
                password=BOOTSTRAP_PASS,
                database="default",
            )
            assert leftover == "0", f"Attempt {attempt}: legacy bind_project_read_quota must be dropped"

        # Provision deployment identities (SQL-managed users in local_directory, NO XML access_management=1)
        ch.must_succeed(
            f"CREATE USER IF NOT EXISTS bind_migrator IDENTIFIED WITH sha256_password BY '{MIGRATOR_PASS}' DEFAULT ROLE bind_migrator_role",
            user=BOOTSTRAP_USER,
            password=BOOTSTRAP_PASS,
            database="default",
        )
        ch.must_succeed(
            "GRANT bind_migrator_role TO bind_migrator",
            user=BOOTSTRAP_USER,
            password=BOOTSTRAP_PASS,
            database="default",
        )
        migrator_storage = ch.must_succeed(
            "SELECT storage FROM system.users WHERE name = 'bind_migrator'",
            user=BOOTSTRAP_USER,
            password=BOOTSTRAP_PASS,
            database="default",
        )
        assert migrator_storage == "local_directory", f"bind_migrator must be SQL-managed, got {migrator_storage}"

        ch.must_succeed(
            f"CREATE USER IF NOT EXISTS bind_admin IDENTIFIED WITH sha256_password BY '{ADMIN_PASS}' DEFAULT ROLE bind_admin_role",
            user=BOOTSTRAP_USER,
            password=BOOTSTRAP_PASS,
            database="default",
        )
        ch.must_succeed(
            "GRANT bind_admin_role TO bind_admin",
            user=BOOTSTRAP_USER,
            password=BOOTSTRAP_PASS,
            database="default",
        )

        # Confirm bind_admin CANNOT run role/profile/grant/quota DDL (reproduces T1.1.3 review separation)
        ch.must_fail("CREATE ROLE probe_admin_role", "ACCESS_DENIED", user="bind_admin", password=ADMIN_PASS)
        ch.must_fail(
            "CREATE SETTINGS PROFILE probe_admin_profile SETTINGS max_execution_time = 5",
            "ACCESS_DENIED",
            user="bind_admin",
            password=ADMIN_PASS,
        )
        ch.must_fail(
            "CREATE QUOTA probe_admin_quota FOR INTERVAL 1 MINUTE MAX queries = 10 TO NONE",
            "ACCESS_DENIED",
            user="bind_admin",
            password=ADMIN_PASS,
        )

        # Confirm bind_migrator CANNOT create/drop users, assign roles to users, create databases, or read system.users
        ch.must_fail(
            "CREATE USER rogue_user IDENTIFIED WITH no_password",
            "ACCESS_DENIED",
            user="bind_migrator",
            password=MIGRATOR_PASS,
        )
        ch.must_fail(
            "DROP USER bind_admin",
            "ACCESS_DENIED",
            user="bind_migrator",
            password=MIGRATOR_PASS,
        )
        ch.must_fail(
            "GRANT bind_migrator_role TO bind_admin",
            "ACCESS_DENIED",
            user="bind_migrator",
            password=MIGRATOR_PASS,
        )
        ch.must_fail(
            "CREATE DATABASE rogue_db",
            "ACCESS_DENIED",
            user="bind_migrator",
            password=MIGRATOR_PASS,
        )
        ch.must_fail(
            "SELECT count() FROM system.users",
            "ACCESS_DENIED",
            user="bind_migrator",
            password=MIGRATOR_PASS,
        )

        # 3. Run real ./scripts/migrate as documented CLICKHOUSE_USER=bind_migrator (clean apply + second no-op)
        migrate_env = os.environ.copy()
        migrate_env.update(
            {
                "DATABASE_URL": pg_url,
                "CLICKHOUSE_URL": f"{ch_url}/",
                "CLICKHOUSE_DATABASE": "bind",
                "CLICKHOUSE_USER": "bind_migrator",
                "CLICKHOUSE_PASSWORD": MIGRATOR_PASS,
            }
        )
        expected_files = sorted(p.name for p in CH_MIGRATIONS.glob("*.sql"))
        assert len(expected_files) >= 39, f"Expected >= 39 ClickHouse migrations, found {len(expected_files)}"

        first_run = ok(run([str(ROOT / "scripts/migrate")], cwd=ROOT, env=migrate_env))
        assert f"Applying ClickHouse migration {expected_files[0]}" in first_run
        assert f"Applying ClickHouse migration {expected_files[-1]}" in first_run

        applied_rows = ch.must_succeed(
            "SELECT filename, sha256, phase FROM bind_schema_migrations WHERE phase = 'applied' ORDER BY filename",
            user=BOOTSTRAP_USER,
            password=BOOTSTRAP_PASS,
        ).splitlines()
        assert len(applied_rows) == len(expected_files), (
            f"Expected {len(expected_files)} applied ClickHouse migrations, got {len(applied_rows)}"
        )
        for row, filename in zip(applied_rows, expected_files):
            ver, csum, status = row.split("\t")
            assert ver == filename
            assert csum == digest(CH_MIGRATIONS / filename)
            assert status == "applied"

        total_history_rows = ch.must_succeed(
            "SELECT count() FROM bind_schema_migrations",
            user=BOOTSTRAP_USER,
            password=BOOTSTRAP_PASS,
        )
        assert total_history_rows == str(2 * len(expected_files))

        lock_exists = ch.must_succeed(
            "EXISTS TABLE bind_schema_migration_lock",
            user=BOOTSTRAP_USER,
            password=BOOTSTRAP_PASS,
        )
        assert lock_exists == "0", "Migration lock table was left behind after clean apply"

        # Second run as bind_migrator must be a strict no-op
        second_run = ok(run([str(ROOT / "scripts/migrate")], cwd=ROOT, env=migrate_env))
        assert "Applying" not in second_run, f"Second migrate run was not a no-op:\n{second_run}"
        applied_after = ch.must_succeed(
            "SELECT filename, sha256, phase FROM bind_schema_migrations WHERE phase = 'applied' ORDER BY filename",
            user=BOOTSTRAP_USER,
            password=BOOTSTRAP_PASS,
        ).splitlines()
        assert applied_after == applied_rows
        assert (
            ch.must_succeed("SELECT count() FROM bind_schema_migrations", user=BOOTSTRAP_USER, password=BOOTSTRAP_PASS)
            == total_history_rows
        )

        # Confirm bind_migrator is still denied reading customer tenant data (throw_on_unmatched_row_policies=true)
        ch.must_fail(
            "SELECT count() FROM logs",
            "ROW_POLICY",
            "unmatched row policies",
            "ACCESS_DENIED",
            user="bind_migrator",
            password=MIGRATOR_PASS,
        )

        # Confirm bind_admin still cannot grant on bind.* (no WITH GRANT OPTION)
        ch.must_fail(
            "GRANT SELECT ON logs TO bind_chat_role",
            "ACCESS_DENIED",
            user="bind_admin",
            password=ADMIN_PASS,
        )

        # 4. Provision least-privilege runtime users (each strictly bound to a single DEFAULT ROLE)
        runtime_users = [
            ("bind_chat", "bind_chat_role"),
            ("bind_chat_long", "bind_chat_long_range_role"),
            ("bind_dash", "bind_dash_role"),
            ("bind_dash_long", "bind_dash_long_range_role"),
            ("bind_load", "bind_load_role"),
            ("bind_backfill", "bind_backfill_role"),
            ("ops_agent", "ops_agent_role"),
        ]
        for username, rolename in runtime_users:
            ch.must_succeed(
                f"CREATE USER IF NOT EXISTS {username} IDENTIFIED WITH sha256_password BY '{RUNTIME_PASS}' DEFAULT ROLE {rolename}",
                user=BOOTSTRAP_USER,
                password=BOOTSTRAP_PASS,
                database="default",
            )
            ch.must_succeed(
                f"GRANT {rolename} TO {username}",
                user=BOOTSTRAP_USER,
                password=BOOTSTRAP_PASS,
                database="default",
            )

        # 5. Seed multi-tenant rows across logs, events, template_counts_1m (via MV), and event_counts_1m
        ch.must_succeed(
            """
            INSERT INTO logs (
                project_id, env, service, release, ts, ingest_ts, severity, template_id, event_id,
                parser_version, body, args, src, attrs, callsite_id, trace_id, span_id, rec_seq, retention_days
            ) VALUES
                (101, 'prod', 'api', 'v1', now64(9), now64(3), 17, 1001, 0, 1, 'p101 err', '', 0, {}, 0, '', '', 1, 30),
                (202, 'prod', 'api', 'v1', now64(9), now64(3), 17, 2002, 0, 1, 'p202 err', '', 0, {}, 0, '', '', 1, 30),
                (4294967295, 'prod', 'edge', 'v1', now64(9), now64(3), 9, 3003, 0, 1, 'pmax ok', '', 0, {}, 0, '', '', 1, 30)
            """,
            user="bind_load",
            password=RUNTIME_PASS,
        )
        ch.must_succeed(
            """
            INSERT INTO events (
                project_id, event_id, template_id, parser_version, ts, ingest_ts, env, service, release,
                severity, actor, account, rec_seq, gen, edge, retention_days
            ) VALUES
                (101, 501, 1001, 1, now64(3), now64(3), 'prod', 'api', 'v1', 17, 'u101', 'a101', 1, 1, 0, 90),
                (202, 502, 2002, 1, now64(3), now64(3), 'prod', 'api', 'v1', 17, 'u202', 'a202', 1, 1, 0, 90),
                (4294967295, 503, 3003, 1, now64(3), now64(3), 'prod', 'edge', 'v1', 9, 'umax', 'amax', 1, 1, 0, 90)
            """,
            user="bind_load",
            password=RUNTIME_PASS,
        )
        ch.must_succeed(
            """
            INSERT INTO event_counts_1m (project_id, event_id, env, minute, event_count, actors_hll)
            SELECT project_id, event_id, env, toStartOfMinute(ts), count(), uniqHLL12State(actor)
            FROM events
            GROUP BY project_id, event_id, env, toStartOfMinute(ts)
            """,
            user="bind_admin",
            password=ADMIN_PASS,
        )

        # Verify bind_admin sees all 3 tenants across all 4 tables (DR permissive policy)
        for tbl in ("logs", "events", "template_counts_1m", "event_counts_1m"):
            cnt = ch.must_succeed(f"SELECT count() FROM {tbl}", user="bind_admin", password=ADMIN_PASS)
            assert cnt == "3", f"bind_admin expected 3 rows in {tbl}, got {cnt}"

        # Verify bind_load is denied DDL / access control
        ch.must_fail("CREATE ROLE rogue_load_role", "ACCESS_DENIED", user="bind_load", password=RUNTIME_PASS)
        ch.must_fail("DROP TABLE logs", "ACCESS_DENIED", user="bind_load", password=RUNTIME_PASS)

        # 6. Verify all 4 short-range and long-range read users
        read_expectations = {
            "bind_chat": ("10", "1000000000", "5000", "bind_chat_long_range_profile"),
            "bind_chat_long": ("15", "1000000000", "5000", "bind_chat_profile"),
            "bind_dash": ("5", "500000000", "10000", "bind_dash_long_range_profile"),
            "bind_dash_long": ("15", "500000000", "10000", "bind_dash_profile"),
        }
        for username, (exp_time, exp_rows, exp_result, other_profile) in read_expectations.items():
            base_params = {"readonly": "1", "SQL_bind_project": "101", "quota_key": "p101"}

            # Exact CONST settings verification
            settings_out = ch.must_succeed(
                """
                SELECT
                    getSetting('max_execution_time'),
                    getSetting('max_rows_to_read'),
                    getSetting('max_result_rows'),
                    getSetting('max_memory_usage'),
                    getSetting('serialize_query_plan'),
                    getSetting('timeout_overflow_mode'),
                    getSetting('read_overflow_mode'),
                    getSetting('result_overflow_mode')
                """,
                user=username,
                password=RUNTIME_PASS,
                params=base_params,
            )
            assert settings_out == f"{exp_time}\t{exp_rows}\t{exp_result}\t2147483648\tfalse\tthrow\tthrow\tthrow", (
                f"{username} settings mismatch: {settings_out}"
            )

            # Inline SETTINGS override rejected
            ch.must_fail(
                "SELECT count() FROM logs SETTINGS max_execution_time = 60",
                "READONLY",
                "SETTING_CONSTRAINT_VIOLATION",
                user=username,
                password=RUNTIME_PASS,
                params=base_params,
            )
            ch.must_fail(
                "SELECT count() FROM logs SETTINGS serialize_query_plan = 1",
                "READONLY",
                "SETTING_CONSTRAINT_VIOLATION",
                user=username,
                password=RUNTIME_PASS,
                params=base_params,
            )

            # Runtime profile switch rejected (CONST / READONLY)
            ch.must_fail(
                "SELECT 1",
                "SETTING_CONSTRAINT_VIOLATION",
                "READONLY",
                user=username,
                password=RUNTIME_PASS,
                params={**base_params, "profile": "bind_admin"},
            )
            ch.must_fail(
                "SELECT 1",
                "SETTING_CONSTRAINT_VIOLATION",
                "READONLY",
                user=username,
                password=RUNTIME_PASS,
                params={**base_params, "profile": other_profile},
            )

            # SET ROLE rejected under readonly=1 + readonly_restricts_set_role=true
            ch.must_fail(
                "SET ROLE bind_admin_role",
                "READONLY",
                "ACCESS_DENIED",
                user=username,
                password=RUNTIME_PASS,
                params=base_params,
            )

            # Writes, DDL, access-management, and system/information_schema tables rejected
            ch.must_fail(
                "INSERT INTO logs (project_id, env, service, release, ts, ingest_ts, severity, template_id, event_id, parser_version, body, args, src, attrs, callsite_id, trace_id, span_id, rec_seq, retention_days) VALUES (101, 'prod', 'api', 'v1', now64(9), now64(3), 9, 1, 0, 1, 'x', '', 0, {}, 0, '', '', 9, 30)",
                "READONLY",
                "ACCESS_DENIED",
                user=username,
                password=RUNTIME_PASS,
                params=base_params,
            )
            ch.must_fail(
                "CREATE ROLE rogue_role",
                "READONLY",
                "ACCESS_DENIED",
                user=username,
                password=RUNTIME_PASS,
                params=base_params,
            )
            ch.must_fail(
                "SELECT count() FROM system.users",
                "ACCESS_DENIED",
                user=username,
                password=RUNTIME_PASS,
                params=base_params,
            )
            ch.must_fail(
                "SELECT count() FROM system.parts",
                "ACCESS_DENIED",
                user=username,
                password=RUNTIME_PASS,
                params=base_params,
            )
            ch.must_fail(
                "SELECT count() FROM information_schema.tables",
                "ACCESS_DENIED",
                user=username,
                password=RUNTIME_PASS,
                params=base_params,
            )

            # Missing quota_key rejected (KEYED BY client_key)
            ch.must_fail(
                "SELECT count() FROM logs",
                "QUOTA_REQUIRES_CLIENT_KEY",
                user=username,
                password=RUNTIME_PASS,
                params={"readonly": "1", "SQL_bind_project": "101"},
            )

            # Missing SQL_bind_project rejected
            ch.must_fail(
                "SELECT count() FROM logs",
                "UNKNOWN_SETTING",
                user=username,
                password=RUNTIME_PASS,
                params={"readonly": "1", "quota_key": "p101"},
            )

            # Invalid / UInt32-overflow SQL_bind_project rejected (no wrap-around to project 101 or 0)
            for bad_project in ("-1", "4294967296", "4294967397", "not_a_number"):
                ch.must_fail(
                    "SELECT count() FROM logs",
                    "CANNOT_PARSE",
                    "CANNOT_CONVERT_TYPE",
                    "BAD_ARGUMENTS",
                    user=username,
                    password=RUNTIME_PASS,
                    params={"readonly": "1", "SQL_bind_project": bad_project, "quota_key": "p101"},
                )

            # project_id = 0 returns 0 rows (project_id > 0 guard)
            zero_cnt = ch.must_succeed(
                "SELECT count() FROM logs",
                user=username,
                password=RUNTIME_PASS,
                params={"readonly": "1", "SQL_bind_project": "0", "quota_key": "p0"},
            )
            assert zero_cnt == "0", f"{username} with SQL_bind_project=0 expected 0 rows, got {zero_cnt}"

            # Real tenant isolation across ALL 4 tables + UNION ALL / CTE + UInt32 max
            for tbl in ("logs", "events", "template_counts_1m", "event_counts_1m"):
                seen_101 = ch.must_succeed(
                    f"SELECT groupUniqArray(project_id) FROM {tbl}",
                    user=username,
                    password=RUNTIME_PASS,
                    params=base_params,
                )
                assert seen_101 == "[101]", f"{username} on {tbl} for p101 expected [101], got {seen_101}"

                cross_tenant = ch.must_succeed(
                    f"SELECT count() FROM {tbl} WHERE project_id = 202",
                    user=username,
                    password=RUNTIME_PASS,
                    params=base_params,
                )
                assert cross_tenant == "0", f"{username} cross-tenant leak on {tbl}: {cross_tenant}"

                seen_max = ch.must_succeed(
                    f"SELECT groupUniqArray(project_id) FROM {tbl}",
                    user=username,
                    password=RUNTIME_PASS,
                    params={"readonly": "1", "SQL_bind_project": "4294967295", "quota_key": "pmax"},
                )
                assert seen_max == "[4294967295]", f"{username} on {tbl} for UInt32 max expected [4294967295], got {seen_max}"

            union_seen = ch.must_succeed(
                """
                WITH c AS (SELECT project_id FROM logs UNION ALL SELECT project_id FROM events)
                SELECT groupUniqArray(project_id) FROM c
                """,
                user=username,
                password=RUNTIME_PASS,
                params=base_params,
            )
            assert union_seen == "[101]", f"{username} CTE/UNION ALL leak: {union_seen}"

        # Verify shared bind_project_quota increments across ALL 4 read users on a fresh quota_key
        for idx, username in enumerate(("bind_chat", "bind_chat_long", "bind_dash", "bind_dash_long"), start=1):
            cnt = ch.must_succeed(
                "SELECT count() FROM logs",
                user=username,
                password=RUNTIME_PASS,
                params={"readonly": "1", "SQL_bind_project": "101", "quota_key": "shared-probe"},
            )
            assert cnt == "1"
            quota_usage = ch.must_succeed(
                """
                SELECT quota_name, quota_key, duration, queries, max_queries, max_execution_time, max_read_rows
                FROM system.quotas_usage
                WHERE quota_name = 'bind_project_quota' AND quota_key = 'shared-probe'
                """,
                user=BOOTSTRAP_USER,
                password=BOOTSTRAP_PASS,
                database="default",
            )
            q_name, q_key, q_dur, q_count, q_max_q, q_max_t, q_max_read = quota_usage.split("\t")
            assert q_name == "bind_project_quota" and q_key == "shared-probe"
            assert q_dur == "3600", f"Expected 1h (3600s) quota duration, got {q_dur}"
            assert int(q_count) == idx, f"Expected shared quota counter={idx} after {username}, got {q_count}"
            assert q_max_q == "2000", f"Expected max_queries=2000, got {q_max_q}"
            assert q_max_t == "1800", f"Expected max_execution_time=1800, got {q_max_t}"
            assert q_max_read == "100000000000", f"Expected max_read_rows=100000000000, got {q_max_read}"

        # Verify each of the 4 read roles is bound to bind_project_quota in system.quotas
        quota_roles = ch.must_succeed(
            "SELECT arraySort(apply_to_list) FROM system.quotas WHERE name = 'bind_project_quota'",
            user=BOOTSTRAP_USER,
            password=BOOTSTRAP_PASS,
            database="default",
        )
        assert quota_roles == "['bind_chat_long_range_role','bind_chat_role','bind_dash_long_range_role','bind_dash_role']", (
            f"Unexpected bind_project_quota apply_to_list: {quota_roles}"
        )

        # 7. Verify bind_backfill and ops_agent boundaries
        bf_settings = ch.must_succeed(
            "SELECT getSetting('serialize_query_plan')",
            user="bind_backfill",
            password=RUNTIME_PASS,
            params={"SQL_bind_project": "101"},
        )
        assert bf_settings == "false", f"bind_backfill settings mismatch: {bf_settings}"
        ch.must_fail(
            "SELECT count() FROM logs SETTINGS serialize_query_plan = 1",
            "SETTING_CONSTRAINT_VIOLATION",
            user="bind_backfill",
            password=RUNTIME_PASS,
            params={"SQL_bind_project": "101"},
        )
        bf_seen = ch.must_succeed(
            "SELECT groupUniqArray(project_id) FROM logs",
            user="bind_backfill",
            password=RUNTIME_PASS,
            params={"SQL_bind_project": "101"},
        )
        assert bf_seen == "[101]", f"bind_backfill tenant isolation mismatch: {bf_seen}"
        ch.must_fail("SELECT count() FROM logs", "UNKNOWN_SETTING", user="bind_backfill", password=RUNTIME_PASS)
        ch.must_fail("CREATE ROLE rogue_bf_role", "ACCESS_DENIED", user="bind_backfill", password=RUNTIME_PASS)

        ops_parts = ch.must_succeed("SELECT count() >= 0 FROM system.parts", user="ops_agent", password=RUNTIME_PASS)
        assert ops_parts == "1"
        ops_settings = ch.must_succeed(
            "SELECT getSetting('readonly'), getSetting('max_execution_time')",
            user="ops_agent",
            password=RUNTIME_PASS,
        )
        assert ops_settings == "1\t10", f"ops_agent settings mismatch: {ops_settings}"
        ch.must_fail("SELECT count() FROM logs", "ACCESS_DENIED", user="ops_agent", password=RUNTIME_PASS)
        ch.must_fail(
            "SELECT count() FROM system.parts SETTINGS max_execution_time = 60",
            "READONLY",
            "SETTING_CONSTRAINT_VIOLATION",
            user="ops_agent",
            password=RUNTIME_PASS,
        )

        print(
            f"OK: verified staged ClickHouse {version} deployment "
            f"({len(expected_files)} migrations applied + no-op replay as bind_migrator, "
            "short+long chat/dash CONST profiles, tenant row policies, shared bind_project_quota, "
            "and least-privilege role isolation)."
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
