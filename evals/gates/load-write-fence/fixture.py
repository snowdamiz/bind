"""Disposable databases and the gate's one-shot HTTP transport."""

import http.client
import json
import os
import secrets
import subprocess
import tempfile
import time
from contextlib import ExitStack, closing
from pathlib import Path
from urllib.parse import urlencode

import psycopg

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
PG_IMAGE = "postgres:18.7"
CH_IMAGE = "clickhouse/clickhouse-server:26.3.72.6"
TABLES = {"logs": "toDate(ts)", "events": "toMonday(ts)"}
KEEPER = """
<keeper_server>
    <tcp_port>9181</tcp_port>
    <server_id>1</server_id>
    <log_storage_path>/var/lib/clickhouse/keeper/log</log_storage_path>
    <snapshot_storage_path>/var/lib/clickhouse/keeper/snapshots</snapshot_storage_path>
    <raft_configuration>
        <server><id>1</id><hostname>127.0.0.1</hostname><port>9234</port></server>
    </raft_configuration>
</keeper_server>
"""


def docker(*args, timeout=40):
    return subprocess.check_output(["docker", *args], text=True, timeout=timeout).strip()


def published_port(container, port):
    host, host_port = docker("port", container, f"{port}/tcp").split(":")
    assert host == "127.0.0.1", host
    return int(host_port)


def eventually(description, poll, timeout=25):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        result = poll()
        if result:
            return result
        time.sleep(0.2)
    raise TimeoutError(description)


class ClickHouseError(RuntimeError):
    pass


class ClickHouse:
    def __init__(self, port, user, password):
        self.port = port
        self.user = user
        self.password = password

    def request(self, query, body=b"", query_id=None):
        path = "/?" + urlencode({
            "query": query,
            "wait_end_of_query": 1,
            "async_insert": 0,
            "log_queries": 1,
            "log_queries_probability": 1,
            **({"query_id": query_id} if query_id else {}),
        })
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=40)
        try:
            conn.putrequest("POST", path)
            conn.putheader("X-ClickHouse-User", self.user)
            conn.putheader("X-ClickHouse-Key", self.password)
            conn.putheader("Content-Length", str(len(body)))
            conn.endheaders()
        except BaseException:
            conn.close()
            raise
        return closing(conn)

    @staticmethod
    def response(conn):
        reply = conn.getresponse()
        body = reply.read().decode()
        if reply.status != 200 or reply.getheader("X-ClickHouse-Exception-Code"):
            raise ClickHouseError(body.strip())
        return body.strip()

    def sql(self, query, body=b"", query_id=None):
        with self.request(query, body, query_id) as conn:
            if body:
                conn.send(body)
            return self.response(conn)

    def rows(self, query):
        return [json.loads(line) for line in self.sql(query + " FORMAT JSONEachRow").splitlines()]

    def ready(self):
        def responds():
            try:
                return self.sql("SELECT 1") == "1"
            except (OSError, http.client.HTTPException, ClickHouseError):
                return False

        eventually("ClickHouse SQL startup", responds, timeout=60)


class Fixture:
    def __init__(self, stack: ExitStack):
        context_host = docker("context", "inspect", "--format", "{{.Endpoints.docker.Host}}")
        docker_host = context_host if os.environ.get("DOCKER_CONTEXT") else os.environ.get("DOCKER_HOST", context_host)
        if not docker_host.startswith(("unix://", "npipe://")):
            raise RuntimeError("The gate requires a local Docker socket")
        self.stack = stack
        self.scratch = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="bind-write-fence-")))
        self.prefix = f"bind-write-fence-{secrets.token_hex(5)}"
        self.password = secrets.token_hex(24)
        docker("info", "--format", "{{.ServerVersion}}")
        docker("network", "create", "--label", "bind.gate=load-write-fence", self.prefix)
        stack.callback(docker, "network", "rm", self.prefix)

    def container(self, alias, image, port, *options, host_port=None):
        name = f"{self.prefix}-{alias}"
        binding = f"127.0.0.1:{host_port or ''}:{port}"
        docker("create", "--name", name, "--hostname", alias, "--network", self.prefix,
               "--network-alias", alias, "--publish", binding,
               "--label", "bind.gate=load-write-fence", *options, image, timeout=180)
        self.stack.callback(docker, "rm", "--force", "--volumes", name, timeout=90)
        docker("start", name)
        return name, published_port(name, port)

    def start(self):
        pg, self.pg_port = self.container(
            "pg", PG_IMAGE, 5432, "--env", f"POSTGRES_PASSWORD={self.password}",
        )

        def pg_ready():
            try:
                with self.pg() as conn:
                    return conn.execute("SELECT 1").fetchone() == (1,)
            except psycopg.OperationalError:
                return False

        try:
            eventually("PostgreSQL SQL startup", pg_ready, timeout=60)
        except TimeoutError:
            print(docker("logs", "--tail", "30", pg), flush=True)
            raise
        with self.pg() as conn:
            assert conn.execute("SHOW fsync").fetchone() == ("on",)
            assert conn.execute("SHOW synchronous_commit").fetchone() == ("on",)
            migration = ROOT / "db/migrations/postgres/20261126200502_loader_metadata.up.sql"
            conn.execute(migration.read_text())
            conn.execute((HERE / "admission.sql").read_text())

        self.peer_name, self.peer = self.replica("ch-b")
        self.writer_name, self.writer = self.replica("ch-a")
        for alias, server in (("ch-a", self.writer), ("ch-b", self.peer)):
            for table, partition in TABLES.items():
                server.sql(f"""
                    CREATE TABLE default.{table} (ts Date, rec_seq UInt64, gen UInt32)
                    ENGINE = ReplicatedMergeTree('/bind/{table}', '{alias}')
                    PARTITION BY {partition}
                    ORDER BY (rec_seq, gen)
                    SETTINGS replicated_deduplication_window = 100,
                             replicated_deduplication_window_seconds = 691200,
                             cleanup_delay_period = 1, max_cleanup_delay_period = 1,
                             cleanup_delay_period_random_add = 0
                """)

    def pg(self):
        return psycopg.connect(host="127.0.0.1", port=self.pg_port, dbname="postgres",
                               user="postgres", password=self.password, sslmode="disable",
                               connect_timeout=10, options="-c statement_timeout=30000")

    def replica(self, alias):
        config = self.scratch / f"{alias}.xml"
        config.write_text(f"""
            <clickhouse>
                <interserver_http_host>{alias}</interserver_http_host>
                <zookeeper><node><host>ch-b</host><port>9181</port></node></zookeeper>
                {KEEPER if alias == "ch-b" else ""}
            </clickhouse>
        """.lstrip())
        name, port = self.container(
            alias, CH_IMAGE, 8123,
            "--env", "CLICKHOUSE_USER=bind_gate", "--env", f"CLICKHOUSE_PASSWORD={self.password}",
            "--env", "CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1",
            "--mount", f"type=bind,source={config},target=/etc/clickhouse-server/config.d/bind.xml,readonly",
        )
        server = ClickHouse(port, "bind_gate", self.password)
        try:
            server.ready()
        except TimeoutError:
            print(docker("logs", "--tail", "30", name), flush=True)
            raise
        return name, server

    def insert_user(self, generation):
        user = f"bind_writer_{generation}"
        password = secrets.token_hex(24)
        self.writer.sql(f"CREATE USER {user} IDENTIFIED WITH sha256_password BY '{password}'")
        for table in TABLES:
            self.writer.sql(f"GRANT INSERT ON default.{table} TO {user}")
        return ClickHouse(self.writer.port, user, password)
