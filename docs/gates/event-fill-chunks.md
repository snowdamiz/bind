# Event fill day chunks and exact cutover

This is the storage foundation for T2.5.4. It builds on the committed
PostgreSQL event visibility schema. It takes an exclusive `rec_seq` frontier
from the caller and uses the existing publication transaction to invalidate
rollup buckets. [§6 fill and recovery](../plan/06-ingest-storage.md#backfill-and-re-parsing) · [Event visibility](event-visibility.md)

## Pin the generation and sources

The fill controller waits for all load units below the frontier to settle.
It captures retained, eligible hosted inputs from a stable view or under a
retention hold. Skip edge rows and `src=2`. Pin the exact `UInt64` identities,
scrubbed parser inputs and projection context needed for replay. Verify any
generation-zero predecessor on the authoritative ClickHouse target. Keep the
sealed artifacts available through the backup chain so a retry or restore still
has its inputs after the corresponding `logs` rows expire.

In one scoped PostgreSQL transaction, call
`event_open_fill(project, template, parser_version, snapshot_version, request_id,
frontier, chunks, members)`. The registry spec must be a published first or
corrected spec. Members use the existing event visibility manifest shape.
Each chunk provides `day` in UTC, an immutable `source_ref` including its object
version or content address, and the lowercase hex `source_sha256`. The day
must match the source event timestamp and its expected output minute. PostgreSQL
requires one chunk per member day and rejects member IDs at or above the
frontier. A repeated request UUID must match the original spec, snapshot,
frontier, membership, source references, and digests. Verify each digest and
validate source identities against the manifest before dispatch.

## Write, drain, and complete

Use the authorized project and organization settings and `READ COMMITTED` for
each metadata change. The functions serialize short changes using the existing
project lock. Commit admission before doing ClickHouse work.

1. Call `event_begin_fill_chunk(project, generation, day, attempt_id,
   write_target)` with a fresh UUID and the authoritative write target
   incarnation. Only a committed `true` result admits an attempt. While the
   generation is pending, a replayed ID or completed day returns `false`.
   An unresolved attempt blocks a successor.
2. Use an exclusive writer that binds all physical query IDs to the attempt
   and target. Require synchronous inserts, settle all requests before
   completion, and seal the attempt against further admissions before
   scanning. Use the same authoritative replica for draining, mutation
   verification, and observation.
3. For a failed or uncertain attempt, fence the old writer and obtain terminal
   evidence for every dispatched request, including deletes. Call
   `event_drain_fill_chunk(project, generation, day, attempt_id, evidence)`
   to record the barrier. Killing a client, losing its response, or finding no
   active query leaves the attempt uncertain. A qualified ingress revocation
   and target restart can supply a barrier if terminal logs are unavailable.
4. Begin a fresh attempt. Delete rows for exactly the project, hidden
   generation, and half-open UTC day. Wait for the delete to apply and verify
   the scope is empty. Rewrite that day from its sealed source using fresh
   physical query IDs. A terminal insert can leave partial rows, so run this
   reset even when the earlier request returned an error.
5. Scan every row in the project, generation, and day without filtering by
   template, version, edge, or member IDs. Call
   `event_complete_fill_chunk(project, generation, day, attempt_id, observed)`
   with all rows, including duplicates. PostgreSQL checks the exact multiset of
   project, event, template, version, generation, hosted flag, `rec_seq`,
   environment, and UTC minute. It marks only the open attempt. Completed days
   suppress further admissions.

The PostgreSQL record ties the attempt to its target and persists the reported
drain evidence. The trusted caller supplies terminal evidence and authoritative
scans. A production dispatcher still needs exclusive write credentials, durable
per-query admission, and qualification of its terminal and replica-visibility
barriers. The loader dispatcher documents the analogous recovery requirements.
[Loader write dispatcher](../../lib/loadwrite/README.md)

## Publish and restore

Once every day is marked, freeze generation writes and scan the whole
project and generation on the authoritative target. Include out-of-day rows in
the scan. Ensure serving replicas can read those writes before exposing cutover.
`event_publish_generation` compares the full observation against the pinned
membership and checks the replacement sources. The added trigger gates the
visibility flip on the day marks. The existing transaction publishes
replacement membership and invalidates old and new rollup buckets together.
A published replay keeps the existing revisions.

Restore pauses reads and fences the old target before reconciling storage.
After draining open attempts, `event_reset_fill_chunks` clears marks on a
pending generation whose materialization was discarded. The pinned source
and historical attempt IDs remain available. A published generation uses its
manifest and retained source for rebuild, with verification before reads reopen.

## Disposable gate

Run from the repository root with Docker, `psql`, the pinned PostgreSQL and
ClickHouse images, and the repository's Mesh toolchain.

```sh
MESHC=/path/to/meshc python3 -B db/tests/migrations/event_fill_chunks/verify.py
```

The gate passed on PostgreSQL 18.7 and ClickHouse 26.3.72.6 with the
`ReplicatedMergeTree` tables and the Mesh event reader. The fixture preserves
inputs in content-addressed files and removes one day's original log rows.
The gate kills the insert client while its second request is active and its
first row is physically present. The retry stays blocked until the orphaned
insert commits and yields `QueryFinish`. The hidden-day delete preserves the
completed neighbor, generation-zero rows, and a second tenant.

Completion rejects same-count duplicates. Publication rejects an unexpected
day, then switches three hosted identities and dirties four buckets. The late
loader row at the frontier stays visible. The gate also applies the paired
down migration and reapplies it through the normal runner.

The fixture projects a string slot from sealed bytes. The worker still needs
to run `ParserSql.compile_parser_sql` over sealed inputs in ClickHouse and use
`Parser.run` for specs with a `json` hole. The two paths share the pinned
projection. Worker scheduling, stable capture and backup retention, and the
§6 template-count and field-null-rate checks are integration work.

Deletion-journal reconciliation is still needed. A physical deletion of a
pinned member makes exact verification fail closed. The committed Mesh
membership reader also needs a scalable path beyond 1,024 rows. The joined
T2.5.4 gate still needs the settled loader frontier, serving-replica
qualification, and the `event_counts_1m` rebuild under steady traffic.
