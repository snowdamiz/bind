#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = ["psycopg[binary]==3.3.2"]
# ///
"""Exercise the compiled Mesh dispatcher and planner SQL on disposable databases."""

import argparse
from contextlib import ExitStack, contextmanager
from datetime import datetime, timezone
from hashlib import sha256
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import time
from uuid import uuid4

import psycopg
from psycopg.types.json import Jsonb

ROOT = Path(__file__).resolve().parents[3]

sys.path.insert(0, str(ROOT / "evals/gates/load-write-fence"))
from fixture import CH_IMAGE, PG_IMAGE, ClickHouse, ClickHouseError, Fixture, docker, eventually, published_port

MIGRATIONS = ROOT / "db/migrations/postgres"
AUTHORITY = "20261126202201_load_write_authority"
DDL = ("20261126000001_create_logs.sql", "20261126000003_create_events.sql")
TABLES = ("logs", "events")
DAY_NS = 86_400_000_000_000
HOLDER = "fixture-owner"
TARGET = str(uuid4())


class WriteFixture(Fixture):
    def container(self, alias, image, port, *options):
        if image == CH_IMAGE:
            config = self.scratch / f"{alias}-layout.xml"
            config.write_text(f"""
<clickhouse>
    <macros><shard>01</shard><replica>{alias}</replica></macros>
    <default_replica_path>/bind-production/{{table}}</default_replica_path>
    <default_replica_name>{{replica}}</default_replica_name>
    <storage_configuration>
        <disks><fixture_cold><type>local</type><path>/var/lib/clickhouse/fixture-cold/</path></fixture_cold></disks>
        <policies><hot_cold><volumes>
            <hot><disk>default</disk></hot><cold><disk>fixture_cold</disk></cold>
        </volumes></hot_cold></policies>
    </storage_configuration>
</clickhouse>
""".strip())
            options += ("--mount", f"type=bind,source={config},target=/etc/clickhouse-server/config.d/layout.xml,readonly")
        if alias == "ch-a":
            # Pin the writer's endpoint for the stop/start recovery case.
            with socket.socket() as listener:
                listener.bind(("127.0.0.1", 0))
                host_port = listener.getsockname()[1]
            return super().container(alias, image, port, *options, host_port=host_port)
        return super().container(alias, image, port, *options)

    def connection(self, user="postgres"):
        return psycopg.connect(host="127.0.0.1", port=self.pg_port, dbname="postgres",
                               user=user, password=self.password, sslmode="disable",
                               connect_timeout=5, options="-c statement_timeout=30000")

    def select(self, query, args=None, user="postgres"):
        with self.connection(user) as conn:
            return conn.execute(query, args).fetchall()

    def execute(self, query, args=None, user="postgres"):
        with self.connection(user) as conn:
            conn.execute(query, args)

    def start(self, ddl_root):
        _, self.pg_port = self.container("pg", PG_IMAGE, 5432, "--env", f"POSTGRES_PASSWORD={self.password}")

        def pg_ready():
            try:
                return self.select("SELECT 1") == [(1,)]
            except psycopg.OperationalError:
                return False

        eventually("PostgreSQL SQL startup", pg_ready, timeout=60)
        for user in ("bind_loader", "bind_load_dispatcher", "bind_api", "bind_worker"):
            self.execute(f"CREATE ROLE {user} LOGIN PASSWORD '{self.password}'")
        for prefix in ("20261126193942", "20261126193943", "20261126200502", "20261126202000"):
            migration, = MIGRATIONS.glob(f"{prefix}*.up.sql")
            self.execute(migration.read_text())
        up = (MIGRATIONS / f"{AUTHORITY}.up.sql").read_text()
        self.execute(up)
        self.execute((MIGRATIONS / f"{AUTHORITY}.down.sql").read_text())
        self.execute(up)
        self.execute("""
            INSERT INTO organizations (slug, name) VALUES ('fixture', 'Fixture');
            INSERT INTO projects (org_id, slug, name) SELECT id, 'fixture', 'Fixture' FROM organizations;
            SELECT setval('loader_segment_ordinal', 549755813909, false);
        """)
        self.peer_name, self.peer = self.replica("ch-b")
        self.writer_name, self.writer = self.replica("ch-a")
        for server in (self.peer, self.writer):
            for filename in DDL:
                server.sql((ddl_root / filename).read_text())
        for table in TABLES:
            self.writer.sql(f"SYSTEM SYNC REPLICA default.{table} STRICT")
        self.ingress = self.insert_user(1)
        reader_password = secrets.token_hex(24)
        self.writer.sql(f"CREATE USER bind_reader IDENTIFIED WITH sha256_password BY '{reader_password}'")
        self.writer.sql("GRANT SELECT ON system.replicas TO bind_reader")
        self.writer.sql("GRANT SELECT ON system.query_log TO bind_reader")
        self.writer.sql("GRANT SYSTEM FLUSH LOGS ON *.* TO bind_reader")
        self.writer.sql("GRANT SELECT ON default.logs, SELECT ON default.events TO bind_reader")
        self.reader_password = reader_password
        self.execute("""
            INSERT INTO loader_write_targets
                (incarnation, endpoint, server_uuid, database_name, replica_name, logs_path, events_path,
                 reader_user, writer_user)
            VALUES (%s,%s,%s,'default','ch-a','/bind-production/logs','/bind-production/events','bind_reader',%s)
        """, (TARGET, f"http://127.0.0.1:{self.writer.port}", self.writer.sql("SELECT serverUUID()"),
              self.ingress.user))

    def open_target(self):
        self.execute("UPDATE loader_write_targets SET frozen=false, qualification='disposable fixture' WHERE incarnation=%s", (TARGET,))

    def install_deletion_admission(self):
        for name in ("20261126202202_load_finish", "20261126204539_registry",
                     "20261126214212_install_progress", "20261126215254_load_policy",
                     "20261126220343_load_install_sample", "20261126233727_event_visibility"):
            self.execute((MIGRATIONS / f"{name}.up.sql").read_text())
        self.execute("INSERT INTO loader_raw_project_states VALUES (1, false)")
        for name in ("20261127020900_deletion_journal", "20261127022000_loader_deletion_admission"):
            self.execute((MIGRATIONS / f"{name}.up.sql").read_text())

    def prepare(self, shard, days=1, ttl=120000):
        epoch, = self.select("SELECT loader_acquire_lease(%s,%s,%s)", (shard, HOLDER, ttl), "bind_loader")[0]
        floor, = self.select("SELECT loader_register_stream(%s,'fixture','boot')", (shard,))[0]
        original = days * 2
        segments = [dict(gateway_id="fixture", boot_id="boot", segment_no=1, wire_sha256="a" * 64,
                         original_rows=original, flush_ns=floor, closed=False)]
        policy = {"1": 90}
        first, = self.select("SELECT loader_pin_unit(%s,%s,1,%s,%s)",
                             (shard, epoch, Jsonb(policy), Jsonb(segments)), "bind_loader")[0]
        assert self.select("SELECT loader_select_unit_batches(%s,%s,%s,%s)",
                           (shard, epoch, first, Jsonb([[first, 0, 1, f"batch:{shard}", original]])),
                           "bind_loader") == [([True],)]
        rows = []
        for i in range(original):
            ts = (floor // DAY_NS - days + 1 + i // 2) * DAY_NS + 123456789
            rows.append([first, i, 0, ts, json.dumps({"body": f"fixture {i}", "event_id": 7}),
                         json.dumps({"event_id": 7, "actor": f"fixture {i}"})])
        self.execute("SELECT loader_prepare_unit(%s,%s,%s,%s,%s,%s)",
                     (shard, epoch, first, TARGET, Jsonb(rows), Jsonb([0, 0, 0, 0, 0])), "bind_loader")
        self.execute("INSERT INTO loader_write_shards VALUES (%s,%s)", (shard, TARGET))
        return first, epoch, rows

    def request(self, shard, epoch, holder=HOLDER):
        ready, = self.select("SELECT loader_request_write(%s,%s,%s)", (shard, epoch, holder), "bind_loader")[0]
        return ready

    def reserve(self, shard, epoch, first, rows, wanted):
        day = rows[0][3] // DAY_NS
        token = sha256(f'"{TARGET}"/{shard}/{first}/0/logs/{day}/'.encode()
                       + ",".join(wanted).encode()).hexdigest()
        base = (TARGET, 1, shard, epoch, HOLDER, first)
        query_id, = self.select("SELECT loader_write_reserve(%s,%s,%s,%s,%s,%s,0,'logs',%s,%s,%s)",
                                (*base, day, Jsonb(wanted), token), "bind_load_dispatcher")[0]
        return base, query_id, token

    def attempts(self, shard):
        return self.select("SELECT table_name, missing, state, evidence FROM loader_write_attempts WHERE shard_id=%s", (shard,))

    def write_log(self, ingress, first, row, token="fixture", query_id=None, day_shift=0):
        seq = (first << 24) + row[1]
        ns = row[3] + day_shift * DAY_NS
        instant = datetime.fromtimestamp(ns // 1_000_000_000, timezone.utc)
        body = json.dumps({"project_id": 1, "rec_seq": seq, "ts": f"{instant:%Y-%m-%d %H:%M:%S}.{ns % 1_000_000_000:09}",
                           "retention_days": 90, **json.loads(row[4])})
        ingress.sql(f"INSERT INTO default.logs SETTINGS insert_deduplication_token='{token}' FORMAT JSONEachRow",
                    body.encode(), str(query_id) if query_id else None)

    def ids(self, server, table, first, row_count):
        return [int(row["rec_seq"]) for row in server.rows(
            f"SELECT rec_seq FROM default.{table} WHERE rec_seq BETWEEN {first << 24} "
            f"AND {(first << 24) + row_count - 1} ORDER BY rec_seq")]

    @contextmanager
    def dispatcher(self, binary, generation=1, writer_password=None):
        env = {key: value for key, value in os.environ.items() if key.lower() not in {"http_proxy", "https_proxy", "all_proxy"}}
        env.update(BIND_WRITE_DATABASE_URL=f"postgres://bind_load_dispatcher:{self.password}@127.0.0.1:{self.pg_port}/postgres",
                   BIND_WRITE_TARGET_INCARNATION=TARGET, BIND_WRITE_INGRESS_GENERATION=str(generation),
                   BIND_WRITE_READER_PASSWORD=self.reader_password,
                   BIND_WRITE_WRITER_PASSWORD=writer_password or self.ingress.password)
        with tempfile.TemporaryFile(mode="w+") as output:
            process = subprocess.Popen([binary], env=env, stdout=output, stderr=output)
            try:
                yield process
                assert process.poll() is None, f"dispatcher exit {process.returncode}"
            except BaseException:
                output.seek(0)
                print(output.read(), file=sys.stderr)
                raise
            finally:
                if process.poll() is None:
                    process.terminate()
                try:
                    process.wait(timeout=12)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


def rejected(function, error):
    try:
        function()
    except error:
        return
    raise AssertionError(f"expected {error.__name__}")


def late_write(f, binary):
    first, old_epoch, rows = f.prepare(1, 20, ttl=6000)
    rejected(lambda: f.request(1, old_epoch), psycopg.errors.ObjectNotInPrerequisiteState)
    f.open_target()
    rejected(lambda: f.request(1, old_epoch, "forged"), psycopg.errors.ObjectNotInPrerequisiteState)
    rejected(lambda: f.execute("SELECT loader_mark_unit_chunk(1,%s,%s,%s,0,'logs','{}')",
                               (old_epoch, first, TARGET), "bind_loader"), psycopg.errors.InsufficientPrivilege)
    assert not f.request(1, old_epoch)
    f.peer.sql("SYSTEM STOP FETCHES default.logs")
    low = first << 24
    f.write_log(f.writer, first, rows[1])
    base, query_id, token = f.reserve(1, old_epoch, first, rows, [str(low)])
    rejected(lambda: f.select("SELECT loader_write_dispatch(%s,%s,%s,%s,%s,%s,%s)",
                              (*base, query_id), "bind_loader"), psycopg.errors.InsufficientPrivilege)
    admit = "SELECT loader_write_dispatch(%s,%s,%s,%s,%s,%s,%s)"
    assert f.select(admit, (*base, query_id), "bind_load_dispatcher") == [(True,)]
    assert f.select(admit, (*base, query_id), "bind_load_dispatcher") == [(False,)]

    def take_over():
        return f.select("SELECT loader_acquire_lease(1,'successor',120000)", user="bind_loader")[0][0]

    epoch = eventually("PostgreSQL lease expiration", take_over)
    assert epoch == old_epoch + 1
    rejected(lambda: f.select(admit, (*base, query_id), "bind_load_dispatcher"),
             psycopg.errors.ObjectNotInPrerequisiteState)
    assert not f.request(1, epoch, "successor")
    with f.dispatcher(binary):
        time.sleep(1.5)
        assert f.attempts(1) == [("logs", [str(low)], "dispatched", None)]
        assert f.ids(f.writer, "logs", first, len(rows)) == [low + 1]
        assert f.ids(f.peer, "logs", first, len(rows)) == []
        f.write_log(f.ingress, first, rows[0], token, query_id)
        eventually("Mesh ordered completion after a late admitted write",
                   lambda: f.request(1, epoch, "successor"), timeout=75)
    for table in TABLES:
        assert f.ids(f.writer, table, first, len(rows)) == list(range(low, low + len(rows)))
    assert f.writer.sql(f"SELECT uniqExact(toDate(ts)) FROM logs WHERE rec_seq BETWEEN {low} AND {low+39}") == "20"
    assert f.writer.sql(f"SELECT toUnixTimestamp64Nano(ts) FROM logs WHERE rec_seq = {low}") == str(rows[0][3])
    attempts = f.attempts(1)
    assert all(state == "terminal" and evidence.startswith("QueryFinish:") for _, _, state, evidence in attempts)
    assert sum(len(missing) for table, missing, _, _ in attempts if table == "logs") == 39
    assert sum(len(missing) for table, missing, _, _ in attempts if table == "events") == 40
    assert f.ids(f.peer, "logs", first, len(rows)) == []
    f.peer.sql("SYSTEM START FETCHES default.logs")
    print("PASS late admitted write, stale epoch and peer, exact 40 UInt64 identities across 20 daily log partitions and events", flush=True)


def membership_error(f, binary):
    first, epoch, rows = f.prepare(2)
    f.write_log(f.writer, first, rows[0], day_shift=1)
    f.write_log(f.writer, first, rows[1], token="first-copy")
    f.write_log(f.writer, first, rows[1], token="second-copy")
    assert not f.request(2, epoch)
    with f.dispatcher(binary):
        time.sleep(2)
        assert f.attempts(2) == []
        assert f.select("SELECT chunk FROM loader_unit_marks WHERE shard_id=2") == []
    print("PASS duplicate and misplaced identities block the shard", flush=True)


def operator_restart(f, binary):
    first, epoch, rows = f.prepare(3)
    assert not f.request(3, epoch)
    low = first << 24
    f.write_log(f.writer, first, rows[1])
    base, query_id, token = f.reserve(3, epoch, first, rows, [str(low)])
    admit = "SELECT loader_write_dispatch(%s,%s,%s,%s,%s,%s,%s)"
    assert f.select(admit, (*base, query_id), "bind_load_dispatcher") == [(True,)]
    f.execute("UPDATE loader_write_targets SET frozen=true WHERE incarnation=%s", (TARGET,))
    f.writer.sql(f"DROP USER {f.ingress.user}")
    docker("kill", f.writer_name)
    assert docker("inspect", "--format", "{{.State.Running}}", f.writer_name) == "false"
    docker("start", f.writer_name)
    assert published_port(f.writer_name, 8123) == f.writer.port
    f.writer.ready()
    for table in TABLES:
        f.writer.sql(f"SYSTEM SYNC REPLICA default.{table} STRICT")
    old_ingress = f.ingress
    rejected(lambda: f.write_log(old_ingress, first, rows[0], token, query_id), ClickHouseError)
    f.ingress = f.insert_user(2)
    f.execute("SELECT loader_write_record_restart(%s,1,%s,%s)",
              (TARGET, f.ingress.user, "fixture stopped and synchronized the original replica"))
    assert f.attempts(3) == [("logs", [str(low)], "terminal", "target restart: fixture stopped and synchronized the original replica")]
    rejected(lambda: f.request(3, epoch), psycopg.errors.ObjectNotInPrerequisiteState)
    f.open_target()
    with f.dispatcher(binary, generation=1, writer_password=old_ingress.password):
        time.sleep(1)
        assert len(f.attempts(3)) == 1
    with f.dispatcher(binary, generation=2):
        eventually("Mesh recovery on the new ingress generation", lambda: f.request(3, epoch), timeout=30)
    for table in TABLES:
        assert f.ids(f.writer, table, first, len(rows)) == [low, low + 1]
    assert f.select("SELECT missing FROM loader_write_attempts WHERE shard_id=3 AND table_name='logs' AND ingress_generation=2") == [([str(low)],)]
    rejected(lambda: f.execute((MIGRATIONS / f"{AUTHORITY}.down.sql").read_text()),
             psycopg.errors.RaiseException)
    print("PASS fenced same-replica restart, revoked ingress, exact missing-subset repair and rollback protection", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("dispatcher", type=lambda path: Path(path).resolve())
    parser.add_argument("--ddl-root", type=Path, default=ROOT / "db/migrations/clickhouse")
    args = parser.parse_args()
    if not all((args.ddl_root / filename).is_file() for filename in DDL):
        parser.error("--ddl-root must contain the T1.1.3 logs and events migrations")
    with ExitStack() as stack:
        fixture = WriteFixture(stack)
        fixture.start(args.ddl_root)
        fixture.install_deletion_admission()
        late_write(fixture, args.dispatcher)
        membership_error(fixture, args.dispatcher)
        operator_restart(fixture, args.dispatcher)


if __name__ == "__main__":
    main()
