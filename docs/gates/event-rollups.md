# T2.5.3 event rollup worker

[Plan §6](../plan/06-ingest-storage.md#rollups) · [PostgreSQL visibility and revisions](event-visibility.md) · [Event reader fixture](../../lib/query/fixtures/event_visibility/README.md)

The Mesh package in `services/worker/rollups` stages keys for initial fill and drains dirty buckets for one authorized project. `read_settled_watermark` uses the loader's shard watermark reader. The worker's PostgreSQL role has read access to the shard ID and watermark columns. The caller supplies the shard for the project's ClickHouse placement. A UTC minute becomes eligible when its exclusive end is at least three minutes behind that watermark.

Call `stage_event_rollup_minute` for each eligible minute in the initial-fill window. It uses the visibility snapshot and current deletion decision to discover bucket keys, stages them together in PostgreSQL, and preserves any existing dirty revision. The caller can advance its discovery cursor after staging commits. Replaying a minute may stage keys that have already been refreshed. Readers need to fall back to `events` for minutes that are awaiting initial fill and for dirty buckets.

`refresh_dirty_event_rollups` resolves an explicit deletion-journal decision after reading the query visibility snapshot. It applies the existing event predicate before computing `count()` and `uniqHLL12State(actor)`. For each bucket, it reserves a write attempt durably, then claims the snapshot's exact revision in a fresh PostgreSQL transaction. A stale claim sends no ClickHouse writes. A successful claim holds the lock through the synchronous bucket delete and insert. An empty result removes the previous bucket without adding a row. The transaction clears the marker and releases the reservation together after both write acknowledgments. [ClickHouse ALTER DELETE](https://clickhouse.com/docs/reference/statements/alter/delete) · [ClickHouse HTTP confirmation](https://clickhouse.com/docs/concepts/features/connect-to-clickhouse/protocols/http#http-response-codes-caveats)

## Deployment dependencies

- The worker entry points need a scheduler and a project-placement source. The caller owns the initial-fill cursor and must keep the base-table fallback active until the initial window is filled.
- The journal resolver must use the current authoritative deletion journal and resolve person and field decisions to stable record identities across generations. A successful journal commit must invalidate every affected bucket under the same revision lock. Base-table repairs and late-write producers need to keep affected buckets ineligible for refresh until their writes settle, or commit new revisions at settlement with the appropriate read-side fallback in the interim. The fixture injects a journal decision and dirty marker and proves filtering and replacement. Production journal publication, physical erasure, and the settlement protocol of those producers remain to be qualified.
- A lost or invalid write response rolls back the dirty-row claim and leaves a durable reservation. A later worker defers that bucket. Recovery needs terminal evidence for both the old ingress and every write it admitted, including any queued delete mutation. The reservation records the endpoint and UUID used in the `bind-event-rollup-<uuid>-delete` and `bind-event-rollup-<uuid>-insert` query IDs. Recovery must retain the dirty marker for recomputation. The fixture proves the reservation stops another attempt after a lost acknowledgment. Automatic settlement, server replacement, and two-replica confirmation during failover remain unverified. Use a direct route with the insert quorum set to the number of replicas serving the rollup. [ClickHouse session settings](https://clickhouse.com/docs/reference/settings/session-settings#insert_quorum)
- The existing reader caps each visibility source and the journal at 1,024 entries. The worker also caps a staged minute at 1,024 keys, the environment at 1,024 bytes, and aggregate SQL at 192 KiB. Staging backs off before it exceeds the current dirty-snapshot capacity. A correction or future deletion producer can create a larger backlog. Draining it requires a bounded, complete visibility and dirty-bucket read path.

## Local evidence

Run the fixture against the pinned Mesh compiler and the disposable PostgreSQL 18.7 and ClickHouse 26.3.72.6 images.

```sh
MESHC=.build/toolchain/bin/meshc python3 -B services/worker/rollups/fixtures/verify.py
```

The fixture uses the committed migration chains, a single ClickHouse replica with Keeper, the PostgreSQL worker role, and the ClickHouse backfill role. It verifies the exact watermark boundary, initial fill and staging backpressure, counts and merged HLL equality after a generation cutover, journal exclusion, tenant isolation, stale CAS rejection before any ClickHouse write, lock retention through the insert acknowledgment, and restart fencing after a lost response.
