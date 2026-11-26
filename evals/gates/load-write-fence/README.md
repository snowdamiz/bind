# Loader write admission and drain

Run this test-only gate from the repository root with a local Docker engine,
Python 3.10 or newer, and `uv`.

```sh
PYTHONDONTWRITEBYTECODE=1 uv run --script evals/gates/load-write-fence/run.py
```

The gate uses PostgreSQL 18.7, two ClickHouse 26.3.72.6 replicas, and one
Keeper. It starts fresh containers with loopback ports and removes only
its containers, volumes, and network. It applies the repository's loader
lease migration and its own admission schema. An unavailable engine,
failed assertion, or missing evidence fails the run.

## Admission contract

Only the dispatcher holds ClickHouse INSERT credentials. A loader supplies
its shard, lease epoch, and prepared unit to the dispatcher. The production
interface also needs to bind the requesting loader's identity to the
recorded lease holder. The fixture presents the database and HTTP sides of
that boundary in one process.

1. `reserve(unit, epoch, table)` takes the same PostgreSQL shard row lock as
   lease turnover. Under that lock, it checks for unresolved attempts,
   probes the authoritative write replica, and commits a record for one
   missing partition subset. The record binds a generated query ID to
   the lease epoch, target and ingress generation, part, identities, and
   token. The token includes the target's data incarnation and the exact
   subset. The fixture serializes the shard's writes.
2. `dispatch(unit, epoch, query_id)` checks the lease and changes the record
   from `reserved` to `dispatched` in PostgreSQL. The dispatcher sends one
   synchronous HTTP request only after this transition commits and it
   observes the commit. It uses the stored query ID and token with
   automatic request retries disabled. A pause after this commit can
   still produce a late write. A second dispatch cannot acquire send
   authority, even if the first dispatch's PostgreSQL reply was lost.
3. On takeover, `cancel_reserved` can revoke a predecessor's unsent
   reservations under the lease lock. For a dispatched record,
   `pending` and `settle` recover the ID and target from PostgreSQL. They
   wait for a matching terminal event from that target's query log. An
   exception can follow partial effects, so recovery probes membership
   after every terminal outcome. An absent log entry, disconnected HTTP
   client, empty query list, or empty `KILL QUERY … SYNC` leaves the record
   unresolved. Query IDs identify physical attempts. ClickHouse accepts
   reuse after a query exits.
4. `finish_table` checks partition membership for the frozen chunk and
   generation on the same replica. It repairs only missing identities
   and treats extra, misplaced, or repeated identities as errors. The
   successor sets the completion mark under the current epoch after
   exact membership is visible. Retention, deletion, and other writers
   must preserve the membership being examined throughout recovery.

The terminal-event path assumes direct synchronous inserts into the
recorded replica. Pin the target for both settlement and recovery reads,
and retain its unsampled query records until PostgreSQL records the result.
A peer can lag even after the writer reports `QueryFinish`.
[ClickHouse query log](https://clickhouse.com/docs/reference/system-tables/query_log)
[ClickHouse HTTP interface](https://clickhouse.com/docs/concepts/features/connect-to-clickhouse/protocols/http)

## Recovery when terminal evidence is missing

When the target cannot supply positive terminal evidence, keep the shard
blocked. The fixture exercises an operator procedure on the same intact
replica. Freeze admission for the entire target in PostgreSQL, revoke the
old generation's only writer credential, confirm the old ClickHouse
process has stopped, then restart the same replica with its existing
data. Verify that the old credential is rejected and wait for replication
to catch up on the recorded replica. Only then does the fixture record
the barrier in PostgreSQL, advance the ingress generation, and reopen
admission under a fresh credential. Recovery probes actual membership
before it sends another insert. Treat failed or incomplete barrier steps
as a frozen target.
[ClickHouse replica synchronization](https://clickhouse.com/docs/reference/statements/system#system-sync-replica)

The restart case covers a paused sender and a committed insert whose reply
was lost. Multi-node Keeper failures, crash during Keeper commit, loss of
the target or its disk, replica promotion, restore, and asynchronous or
distributed inserts require separate qualification. Keep the target
frozen if the available replica cannot establish the complete pre-fence
membership. A production rollout also needs to fence alternate writers
and preserve admission records through PostgreSQL failover.

## Observations checked by the gate

- A successor obtains a higher epoch after the real PostgreSQL lease
  expires. A running insert from the old epoch completes after takeover
  without the caller reading the reply. Recovery sees it on the writer
  while the peer is behind.
- A request absent during `KILL QUERY … SYNC` can still reach the server
  and commit. A terminal synchronous error allows the next membership
  check to continue.
- A surviving row leaves a hole in a daily partition. Recovery fills
  only the hole and finishes 20 daily log partitions and the weekly
  event partitions with exactly 40 identities per table.
- The time limit removes the original block ID from Keeper. Recovery
  still skips the exact part. The negative control bypasses the
  dispatcher and writes duplicate rows with the expired token and the
  same query ID. The membership check rejects those duplicates and a
  separate row in the wrong partition.
- The restart allows recovery of the missing part and preserves the
  part that committed before the restart.
