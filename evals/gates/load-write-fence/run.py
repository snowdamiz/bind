#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = ["psycopg[binary]==3.3.2"]
# ///
"""Replay the loader write-fence schedules on disposable databases."""

import sys
import time
from contextlib import ExitStack
from datetime import timedelta
from uuid import uuid4

import psycopg
from authority import DAY, Authority, DrainPending, MembershipError
from fixture import TABLES, ClickHouseError, Fixture, docker, eventually, published_port

FAULT_LEASE_MS = 8_000


def returns_error(error_class, operation):
    try:
        operation()
    except error_class as error:
        return error
    raise AssertionError(f"Expected {error_class.__name__} from {operation}")


def check(condition, label):
    if not condition:
        raise AssertionError(label)
    print(f"PASS {label}", flush=True)


def late_insert(a, writer):
    f = a.f
    f.peer.sql("SYSTEM STOP FETCHES default.logs")
    unit, old_epoch = a.new_unit(1, "old", days=20, ttl=FAULT_LEASE_MS)
    assert a.lease(unit.shard, "successor") is None, "old lease expired before the contention check"
    old = a.attempt(unit, old_epoch, "logs")
    assert old.missing == (unit.first_seq, unit.first_seq + 1)
    assert a.dispatch(unit, old_epoch, old.query_id) is None
    rows = ", ".join(f"('{unit.ts(seq)}', {seq})" for seq in old.missing)
    # Hold the SELECT pipeline before it yields data to the insert. The observed
    # process, empty part, and late terminal event are the synchronization checks.
    query = f"""
        INSERT INTO default.logs
        SETTINGS insert_deduplication_token = '{old.token}', function_sleep_max_microseconds_per_block = 25000000
        SELECT ts, rec_seq, 0 FROM values('ts Date, rec_seq UInt64', {rows}) WHERE sleep(20) = 0
    """
    with writer.request(query, query_id=old.query_id):
        eventually("ClickHouse observed the delayed insert running", lambda: f.writer.sql(
            f"SELECT count() FROM system.processes WHERE query_id = '{old.query_id}'",
        ) == "1", timeout=10)
        epoch = a.takeover(unit, old_epoch)
        check(returns_error(psycopg.Error, lambda: a.reserve(unit, old_epoch, "logs")).sqlstate == "55000",
              "real PostgreSQL lease turnover rejects stale admission")
        pending, = a.pending(unit)
        assert pending == old.query_id
        check(a.settle(unit, epoch, pending) is None and not a.membership(f.writer, unit, "logs"),
              "running query and empty membership leave admission unresolved")
        returns_error(DrainPending, lambda: a.reserve(unit, epoch, "events"))
        # Keep the connection alive until ClickHouse reports terminal. No caller reads its response.
        check(eventually("late committed query", lambda: a.settle(unit, epoch, pending)) == ("QueryFinish",),
              "admitted old-epoch insert commits after takeover with its reply unread")
    check(a.membership(f.writer, unit, "logs") == {DAY: list(old.missing)}
          and not a.membership(f.peer, unit, "logs"),
          "authoritative write replica sees the commit while the peer is stale")
    f.peer.sql("SYSTEM START FETCHES default.logs")
    f.peer.sql("SYSTEM SYNC REPLICA default.logs STRICT")

    # Materialize a hole underneath a live token. Recovery must send the precise
    # missing subset with its own token instead of replaying the full part.
    f.writer.sql(f"ALTER TABLE default.logs DELETE WHERE rec_seq = {old.missing[1]} SETTINGS mutations_sync = 2")
    repair = a.attempt(unit, epoch, "logs")
    check(repair.partition == DAY and repair.missing == (old.missing[1],) and repair.token != old.token,
          "one surviving row leaves a partition hole and a different repair token")
    writer.sql(*repair.insert(unit), query_id=repair.query_id)
    assert eventually("repair terminal event", lambda: a.settle(unit, epoch, repair.query_id)) == ("QueryFinish",)
    a.finish_table(unit, epoch, "logs", writer)
    check(not a.membership(f.writer, unit, "events") and len(a.membership(f.writer, unit, "logs")) == 20,
          "logs can be fully marked while events is wholly absent")
    a.finish_table(unit, epoch, "events", writer)
    for table in TABLES:
        parts = a.membership(f.writer, unit, table)
        check([seq for ids in parts.values() for seq in ids] == list(range(unit.first_seq, unit.first_seq + 40)),
              f"{table} holds each of the 40 rec_seq identities exactly once")
        f.peer.sql(f"SYSTEM SYNC REPLICA default.{table} STRICT")
        assert a.membership(f.peer, unit, table) == parts
    with f.pg() as conn:
        check(conn.execute("SELECT table_name, epoch FROM fence_mark ORDER BY table_name").fetchall()
              == [("events", epoch), ("logs", epoch)], "only the successor marks both tables")


def missing_query(a, writer):
    f = a.f
    unit, old_epoch = a.new_unit(2, "old", days=1, ttl=FAULT_LEASE_MS)
    held = a.attempt(unit, old_epoch, "logs")
    epoch = a.takeover(unit, old_epoch)
    query_id, = a.pending(unit)
    assert f.writer.sql(f"KILL QUERY WHERE query_id = '{query_id}' SYNC") == ""
    assert a.settle(unit, epoch, query_id) is None
    returns_error(DrainPending, lambda: a.finish_table(unit, epoch, "logs", writer))
    check(not a.membership(f.writer, unit, "logs"), "empty KILL SYNC and query log leave pre-wire dispatch pending")
    writer.sql(*held.insert(unit), query_id=held.query_id)
    assert eventually("terminal event for late arrival", lambda: a.settle(unit, epoch, query_id)) == ("QueryFinish",)
    a.finish_table(unit, epoch, "logs", writer)

    failed = a.attempt(unit, epoch, "events")
    query, _ = failed.insert(unit)
    returns_error(ClickHouseError, lambda: writer.sql(query, b"invalid row", query_id=failed.query_id))
    check(eventually("terminal failing query", lambda: a.settle(unit, epoch, failed.query_id))
          == ("ExceptionWhileProcessing",) and not a.membership(f.writer, unit, "events"),
          "a logged synchronous exception drains the attempt and recovery probes again")
    a.finish_table(unit, epoch, "events", writer)


def expired_token(a, writer):
    f = a.f
    unit, old_epoch = a.new_unit(3, "old", days=1, ttl=FAULT_LEASE_MS)
    stale = a.reserve(unit, old_epoch, "logs")
    with f.pg() as conn:
        stale_token, = conn.execute("SELECT token FROM fence_attempt WHERE query_id = %s", (stale,)).fetchone()
    epoch = a.takeover(unit, old_epoch)
    check(a.cancel_reserved(unit, epoch) == 1 and a.dispatch(unit, epoch, stale) is None,
          "takeover revokes a reserved record that never acquired send authority")
    accepted = a.attempt(unit, epoch, "logs")
    assert accepted.token == stale_token
    query, body = accepted.insert(unit)

    def block_ids():
        return {row["name"] for row in f.writer.rows(
            "SELECT name FROM system.zookeeper WHERE path = '/bind/logs/blocks'",
        )}

    before = block_ids()
    writer.sql(query, body, query_id=accepted.query_id)
    accepted_blocks = block_ids() - before
    assert len(accepted_blocks) == 1, accepted_blocks
    assert eventually("token control insert terminal", lambda: a.settle(unit, epoch, accepted.query_id))
    writer.sql(query, body, query_id=str(uuid4()))
    check(a.membership(f.writer, unit, "logs") == {DAY: list(accepted.missing)},
          "same token suppresses a duplicate while its Keeper block ID exists")

    # Keeper time expiry is measured relative to the newest block. Leave the
    # 100-block count limit intact and advance time with exactly one newer insert.
    for server in (f.writer, f.peer):
        server.sql("ALTER TABLE default.logs MODIFY SETTING replicated_deduplication_window_seconds = 1")
    time.sleep(2.1)
    writer.sql("INSERT INTO default.logs SETTINGS insert_deduplication_token='advance-keeper-clock' FORMAT Values",
               f"('{DAY}', 1, 0)".encode())
    eventually("the original block ID ages out of Keeper", lambda: not (accepted_blocks & block_ids()))
    returns_error(psycopg.Error, lambda: a.dispatch(unit, old_epoch, stale))
    check(a.reserve(unit, epoch, "logs") is None, "exact membership suppresses replay after actual token age-out")
    a.finish_table(unit, epoch, "logs", writer)

    # Negative control for a PG-check-only sender with raw ClickHouse access.
    # It had a valid epoch and the same deterministic token before the pause.
    writer.sql(query, body, query_id=accepted.query_id)
    check(a.membership(f.writer, unit, "logs") == {DAY: sorted(accepted.missing * 2)},
          "bypassing admission lets an old sender duplicate rows after token expiry even with the same query ID")
    returns_error(MembershipError, lambda: a.reserve(unit, epoch, "logs"))
    f.writer.sql(f"INSERT INTO default.events VALUES ('{DAY + timedelta(days=7)}', {unit.first_seq}, 0)")
    returns_error(MembershipError, lambda: a.reserve(unit, epoch, "events"))
    check(True, "membership verification rejects duplicates and a rec_seq in the wrong partition")


def target_fence(a, writer):
    f = a.f
    unit, old_epoch = a.new_unit(4, "old", days=1, ttl=FAULT_LEASE_MS)
    held = a.attempt(unit, old_epoch, "logs")
    committed, committed_epoch = a.new_unit(5, "old", days=1)
    lost = a.attempt(committed, committed_epoch, "events")
    with writer.request(*lost.insert(committed), query_id=lost.query_id) as sent:
        sent.send(lost.insert(committed)[1])
        assert eventually("committed write whose reply is lost", lambda: a.terminal_event(lost)) == "QueryFinish"
    epoch = a.takeover(unit, old_epoch)
    assert a.settle(unit, epoch, held.query_id) is None
    generation = a.freeze()
    assert generation == held.generation == lost.generation
    returns_error(DrainPending, lambda: a.reserve(committed, committed_epoch, "logs"))
    f.writer.sql(f"DROP USER {writer.user}")
    before = docker("inspect", "--format", "{{.State.StartedAt}}", f.writer_name)
    docker("kill", f.writer_name)
    assert docker("inspect", "--format", "{{.State.Running}}", f.writer_name) == "false"
    docker("start", f.writer_name)
    f.writer.port = writer.port = published_port(f.writer_name, 8123)
    f.writer.ready()
    after = docker("inspect", "--format", "{{.State.StartedAt}}", f.writer_name)
    assert before != after
    for table in TABLES:
        f.writer.sql(f"SYSTEM SYNC REPLICA default.{table} STRICT")

    error = returns_error(ClickHouseError, lambda: writer.sql(*held.insert(unit), query_id=held.query_id))
    assert "AUTHENTICATION_FAILED" in str(error), error
    check(not a.membership(f.writer, unit, "logs")
          and a.membership(f.writer, committed, "events") == {DAY: list(lost.missing)},
          "revoked old ingress rejects a paused sender after restart and recovered committed rows remain visible")
    new_writer = f.insert_user(generation + 1)
    evidence = f"Revoked the old writer and restarted the fixture replica. Start times {before} and {after}."
    assert a.record_target_fence(generation, evidence) == 2
    assert not a.pending(unit) and not a.pending(committed)
    a.finish_table(unit, epoch, "logs", new_writer)
    a.finish_table(committed, committed_epoch, "events", new_writer)
    check(a.membership(f.writer, unit, "logs") == {DAY: list(held.missing)}
          and a.membership(f.writer, committed, "events") == {DAY: list(lost.missing)},
          "fenced target recovery writes the missing part and preserves the previously committed part")


def main():
    if not __debug__:
        raise RuntimeError("Run with Python assertions enabled")
    with ExitStack() as stack:
        try:
            fixture = Fixture(stack)
            fixture.start()
            with fixture.pg() as conn:
                print(conn.execute("SHOW server_version").fetchone()[0], flush=True)
            print(f"ClickHouse {fixture.writer.sql('SELECT version()')}", flush=True)
            authority = Authority(fixture)
            writer = fixture.insert_user(1)
            late_insert(authority, writer)
            missing_query(authority, writer)
            expired_token(authority, writer)
            target_fence(authority, writer)
        except Exception as error:
            print(f"FAIL load-write-fence: {error}", file=sys.stderr, flush=True)
            raise


if __name__ == "__main__":
    main()
