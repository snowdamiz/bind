# T2.5.3 event rollup worker

[Plan §6](../plan/06-ingest-storage.md#rollups) · [PostgreSQL visibility and revisions](event-visibility.md) · [Event reader fixture](../../lib/query/fixtures/event_visibility/README.md)

The Mesh package in `services/worker/rollups` stages keys for initial fill and drains dirty buckets for one authorized project. `read_settled_watermark` uses the loader's shard watermark reader. The worker's PostgreSQL role has read access to the shard ID and watermark columns. The caller supplies the shard for the project's ClickHouse placement. A UTC minute becomes eligible when its exclusive end is at least three minutes behind that watermark.

Call `stage_event_rollup_minute` for each eligible minute in the initial-fill window and when revisiting a minute after deletion. It discovers keys from visible events and from existing rollups, including buckets emptied by deletion. The staging transaction checks the live deletion epoch and preserves any existing dirty revision. The caller can advance its discovery cursor after staging commits. Replaying a minute may stage keys that have already been refreshed.

`refresh_dirty_event_rollups` reads the current PostgreSQL deletion decision after the visibility snapshot and applies both before computing `count()` and `uniqHLL12State(actor)`. Each attempt reserves the bucket durably, then locks the journal epoch and claims the exact dirty revision in one transaction. If either has changed, the worker releases its reservation without sending ClickHouse writes. The transaction holds both locks through the synchronous delete and insert, so a journal append can wait for those acknowledgments. An empty result removes the previous bucket. On success, the transaction clears the dirty marker, releases the reservation, and records the rebuilt epoch atomically. [ClickHouse ALTER DELETE](https://clickhouse.com/docs/reference/statements/alter/delete) · [ClickHouse HTTP confirmation](https://clickhouse.com/docs/concepts/features/connect-to-clickhouse/protocols/http#http-response-codes-caveats)

`event_rollup_verified_epoch` returns a bucket's epoch only when it is current, clean, and unreserved under the requested project and organization. A pending decision or project tombstone makes every bucket ineligible. A future rollup reader must check coverage and eligibility before and after the ClickHouse read and fall back to deletion-scoped base rows when it cannot verify the result. Dashboard queries currently read base rows.

## Deployment dependencies

- The worker entry points need a scheduler and a project-placement source. The scheduler owns initial fill and revisits the required minutes after a deletion epoch changes.
- Person and field selectors still need resolution to stable record identities across generations. Base-table repairs and late-write producers need to keep affected buckets ineligible for refresh until their writes settle, or commit new revisions at settlement with the appropriate read-side fallback in the interim. Physical erasure and the settlement protocol for those producers remain to be qualified.
- A lost or invalid write response rolls back the dirty-row claim and leaves a durable reservation. A later worker defers that bucket. Recovery needs terminal evidence for both the old ingress and every write it admitted, including any queued delete mutation. The reservation records the endpoint and UUID used in the `bind-event-rollup-<uuid>-delete` and `bind-event-rollup-<uuid>-insert` query IDs. Recovery must retain the dirty marker for recomputation. The fixture proves the reservation stops another attempt after a lost acknowledgment. Automatic settlement, server replacement, and two-replica confirmation during failover remain unverified. Use a direct route with the insert quorum set to the number of replicas serving the rollup. [ClickHouse session settings](https://clickhouse.com/docs/reference/settings/session-settings#insert_quorum)
- The existing reader caps each visibility source and the journal at 1,024 entries. The worker also caps a staged minute at 1,024 keys, the environment at 1,024 bytes, and aggregate SQL at 192 KiB. Staging backs off before it exceeds the current dirty-snapshot capacity. A correction or future deletion producer can create a larger backlog. Draining it requires a bounded, complete visibility and dirty-bucket read path.

## Local evidence

Run the fixture against the pinned Mesh compiler and the disposable PostgreSQL 18.7 and ClickHouse 26.3.72.6 images.

```sh
MESHC=.build/toolchain/bin/meshc python3 -B services/worker/rollups/fixtures/verify.py
```

The fixture uses the committed migration chains, a single ClickHouse replica with Keeper, the PostgreSQL worker role, and the ClickHouse backfill role. It verifies the exact watermark boundary, staging backpressure, counts and merged HLL equality after a generation cutover, and tenant isolation. It commits a real journal entry to invalidate existing rollups, stages and rebuilds the affected minute, and checks a bucket emptied by deletion and a whole-project tombstone. The races cover stale revisions, stale deletion epochs, lock retention through the insert acknowledgment, and restart fencing after a lost response. This fixture also passed with native PostgreSQL 17.11 and ClickHouse 26.3.72.6 on macOS arm64. Rolling down and reapplying the epoch migration preserved the unresolved write reservation.
