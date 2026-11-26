"""Test-only database-side admission and reconciliation contract."""

import json
from collections import defaultdict
from dataclasses import dataclass
from datetime import date, timedelta
from hashlib import sha256
from uuid import uuid4

from fixture import TABLES, eventually

DAY = date(2026, 11, 2)
LEASE_MS = 300_000
CHUNK = 0
CHUNK_SIZE = 50_000
TERMINAL_TYPES = ("QueryFinish", "ExceptionBeforeStart", "ExceptionWhileProcessing")


class DrainPending(RuntimeError):
    pass


class MembershipError(RuntimeError):
    pass


@dataclass(frozen=True)
class Unit:
    shard: int
    ordinal: int

    @property
    def first_seq(self):
        return self.ordinal << 24

    def ts(self, rec_seq):
        return DAY + timedelta(days=(rec_seq - self.first_seq) // 2)


@dataclass(frozen=True)
class Attempt:
    query_id: str
    generation: int
    user: str
    table: str
    partition: date
    missing: tuple
    token: str

    @classmethod
    def from_row(cls, query_id, row):
        generation, table, partition, missing, token = row
        return cls(query_id, generation, f"bind_writer_{generation}", table, partition, tuple(missing), token)

    def insert(self, unit):
        query = (f"INSERT INTO default.{self.table} SETTINGS "
                 f"insert_deduplication_token='{self.token}' FORMAT Values")
        body = ",".join(f"('{unit.ts(seq)}',{seq},0)" for seq in self.missing).encode()
        return query, body


class Authority:
    def __init__(self, fixture):
        self.f = fixture

    def lease(self, shard, owner, ttl=LEASE_MS):
        with self.f.pg() as conn:
            return conn.execute("SELECT loader_acquire_lease(%s,%s,%s)",
                                (shard, owner, ttl)).fetchone()[0]

    def new_unit(self, shard, owner, days, ttl=LEASE_MS):
        epoch = self.lease(shard, owner, ttl)
        with self.f.pg() as conn:
            conn.execute("SELECT loader_register_stream(%s,'gateway','boot')", (shard,))
            ordinal, = conn.execute(
                "SELECT loader_claim_segment(%s,%s,'gateway','boot',1)", (shard, epoch),
            ).fetchone()
            unit = Unit(shard, ordinal)
            for table in TABLES:
                parts = defaultdict(list)
                for offset in range(days * 2):
                    seq = unit.first_seq + offset
                    ts = unit.ts(seq)
                    partition = ts if table == "logs" else ts - timedelta(days=ts.weekday())
                    parts[partition].append(seq)
                for partition, expected in parts.items():
                    conn.execute("INSERT INTO fence_manifest VALUES (%s,%s,%s,%s,%s,%s)",
                                 (shard, ordinal, CHUNK, table, partition, expected))
        return unit, epoch

    def takeover(self, unit, previous_epoch):
        epoch = eventually("Wait for actual PostgreSQL lease expiration",
                           lambda: self.lease(unit.shard, "successor"), timeout=35)
        assert epoch == previous_epoch + 1
        return epoch

    def membership(self, server, unit, table):
        partition = TABLES[table]
        rows = server.rows(f"""
            SELECT {partition} AS partition_day, rec_seq
            FROM default.{table}
            WHERE gen = 0 AND rec_seq >= {unit.first_seq}
                AND rec_seq < {unit.first_seq + CHUNK_SIZE}
            ORDER BY partition_day, rec_seq
        """)
        parts = defaultdict(list)
        for row in rows:
            parts[date.fromisoformat(row["partition_day"])].append(int(row["rec_seq"]))
        return dict(parts)

    def lock(self, conn, shard, epoch):
        # Lock target first in every transition. Concurrent parts and shards
        # may share this lock, but a target-wide freeze takes it exclusively.
        incarnation, generation, frozen = conn.execute(
            "SELECT data_incarnation, ingress_generation, frozen FROM fence_target "
            "WHERE target = 'ch-a' FOR SHARE",
        ).fetchone()
        if frozen:
            raise DrainPending("target frozen")
        conn.execute("SELECT loader_lock_lease(%s,%s)", (shard, epoch))
        return incarnation, generation

    def missing(self, conn, unit, table):
        if conn.execute(
            "SELECT 1 FROM fence_attempt WHERE shard = %s AND state <> 'terminal'", (unit.shard,),
        ).fetchone():
            raise DrainPending("shard has unresolved work")
        expected = dict(conn.execute(
            "SELECT partition_day, expected FROM fence_manifest "
            "WHERE (shard, unit_ordinal, chunk, table_name) = (%s,%s,%s,%s) ORDER BY partition_day",
            (unit.shard, unit.ordinal, CHUNK, table),
        ).fetchall())
        assert expected, "no prepared manifest"
        actual = self.membership(self.f.writer, unit, table)
        for partition, ids in actual.items():
            if len(ids) != len(set(ids)) or not set(ids).issubset(expected.get(partition, ())):
                raise MembershipError(f"{table} {partition}: extra or duplicate membership {ids}")
        return {partition: tuple(sorted(set(ids).difference(actual.get(partition, ()))))
                for partition, ids in expected.items()}

    def reserve(self, unit, epoch, table):
        with self.f.pg() as conn:
            incarnation, generation = self.lock(conn, unit.shard, epoch)
            missing = self.missing(conn, unit, table)
            part = next(((partition, ids) for partition, ids in missing.items() if ids), None)
            if part is None:
                return None
            partition, ids = part
            query_id = uuid4()
            token_fields = [str(incarnation), unit.shard, unit.ordinal, CHUNK, table, str(partition), ids]
            token = sha256(json.dumps(token_fields, separators=(",", ":")).encode()).hexdigest()
            conn.execute("SELECT loader_lock_lease(%s,%s)", (unit.shard, epoch))
            conn.execute(
                "INSERT INTO fence_attempt (query_id, target, ingress_generation, shard, epoch, "
                "unit_ordinal, chunk, table_name, partition_day, missing, token) "
                "VALUES (%s,'ch-a',%s,%s,%s,%s,%s,%s,%s,%s,%s)",
                (query_id, generation, unit.shard, epoch, unit.ordinal, CHUNK, table, partition, list(ids), token),
            )
        return str(query_id)

    def dispatch(self, unit, epoch, query_id):
        with self.f.pg() as conn:
            _, generation = self.lock(conn, unit.shard, epoch)
            row = conn.execute(
                "UPDATE fence_attempt SET state = 'dispatched' WHERE query_id = %s AND shard = %s "
                "AND epoch = %s AND ingress_generation = %s AND state = 'reserved' "
                "RETURNING ingress_generation, table_name, partition_day, missing, token",
                (query_id, unit.shard, epoch, generation),
            ).fetchone()
        return Attempt.from_row(query_id, row) if row else None

    def pending(self, unit):
        with self.f.pg() as conn:
            return [str(query_id) for query_id, in conn.execute(
                "SELECT query_id FROM fence_attempt WHERE shard = %s AND state <> 'terminal'",
                (unit.shard,),
            )]

    def cancel_reserved(self, unit, epoch):
        with self.f.pg() as conn:
            self.lock(conn, unit.shard, epoch)
            return conn.execute(
                "UPDATE fence_attempt SET state = 'terminal', evidence = 'unsent' "
                "WHERE shard = %s AND epoch < %s AND state = 'reserved'", (unit.shard, epoch),
            ).rowcount

    def terminal_event(self, attempt):
        self.f.writer.sql("SYSTEM FLUSH LOGS query_log")
        events = self.f.writer.rows(f"""
            SELECT toString(type) AS event FROM system.query_log
            WHERE query_id = '{attempt.query_id}' AND is_initial_query = 1
                AND user = '{attempt.user}' AND has(tables, 'default.{attempt.table}')
            ORDER BY event_time_microseconds
        """)
        terminal = [row["event"] for row in events if row["event"] in TERMINAL_TYPES]
        assert len(terminal) <= 1, f"more than one terminal event for {attempt.query_id}"
        return terminal[0] if terminal else None

    def settle(self, unit, epoch, query_id):
        with self.f.pg() as conn:
            row = conn.execute(
                "SELECT ingress_generation, table_name, partition_day, missing, token "
                "FROM fence_attempt WHERE shard = %s AND query_id = %s AND state = 'dispatched' AND target = 'ch-a'",
                (unit.shard, query_id),
            ).fetchone()
        if row is None:
            return None
        attempt = Attempt.from_row(query_id, row)
        event = self.terminal_event(attempt)
        if event is None:
            return None
        with self.f.pg() as conn:
            _, generation = self.lock(conn, unit.shard, epoch)
            return conn.execute(
                "UPDATE fence_attempt SET state = 'terminal', evidence = %s "
                "WHERE shard = %s AND query_id = %s AND ingress_generation = %s AND state = 'dispatched' "
                "RETURNING evidence",
                (event, unit.shard, query_id, generation),
            ).fetchone()

    def freeze(self):
        with self.f.pg() as conn:
            generation, = conn.execute(
                "UPDATE fence_target SET frozen = true WHERE target = 'ch-a' AND NOT frozen "
                "RETURNING ingress_generation",
            ).fetchone()
        return generation

    def record_target_fence(self, generation, evidence):
        with self.f.pg() as conn:
            updated = conn.execute(
                "UPDATE fence_target SET ingress_generation = ingress_generation + 1, frozen = false "
                "WHERE target = 'ch-a' AND frozen AND ingress_generation = %s",
                (generation,),
            ).rowcount
            assert updated == 1
            return conn.execute(
                "UPDATE fence_attempt SET state = 'terminal', evidence = %s "
                "WHERE target = 'ch-a' AND ingress_generation = %s AND state <> 'terminal'",
                (evidence, generation),
            ).rowcount

    def attempt(self, unit, epoch, table):
        query_id = self.reserve(unit, epoch, table)
        return self.dispatch(unit, epoch, query_id) if query_id else None

    def finish_table(self, unit, epoch, table, writer):
        while attempt := self.attempt(unit, epoch, table):
            writer.sql(*attempt.insert(unit), query_id=attempt.query_id)
            assert eventually("terminal insert event", lambda: self.settle(unit, epoch, attempt.query_id)) == (
                "QueryFinish",
            )
        with self.f.pg() as conn:
            self.lock(conn, unit.shard, epoch)
            assert not any(self.missing(conn, unit, table).values())
            conn.execute(
                "INSERT INTO fence_mark VALUES (%s,%s,%s,%s,%s) ON CONFLICT DO NOTHING",
                (unit.shard, unit.ordinal, CHUNK, table, epoch),
            )
