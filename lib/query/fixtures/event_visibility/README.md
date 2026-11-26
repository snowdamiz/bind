# T2.5.3 event read fixture

Run from the repository root with the pinned Mesh toolchain, Docker Compose, the
local PostgreSQL 18.7 and ClickHouse 26.3.72.6 fixture images, and `psql`.

```sh
MESHC=.build/toolchain/bin/meshc python3 -B lib/query/fixtures/event_visibility/verify.py
```

The fixture starts disposable databases and applies the committed migration
chains. It opens and publishes corrections with the PostgreSQL worker functions
and uses ClickHouse scans as publication evidence. The Mesh reader runs with the
PostgreSQL API and worker roles and the corresponding ClickHouse tenant roles.
[Captured fixture output](evidence.txt)

## Caller contract

Pass the authorized organization and project to `read_event_visibility`. It
rejects an organization and project mismatch, including when the views would
otherwise return empty lists. Use its dirty revisions with the corresponding
visibility snapshot. The refresh worker still applies the §6 watermark and
claims the revision before writing a replacement bucket.

`count_visible_events` requires an explicit deletion-journal decision for the
same project. Callers resolve person and field deletions to stable record
identities across generations. Supply an empty exclusion list only after
checking the current journal. The worker can use `compile_event_predicate` for
its other aggregates and must use the returned project for the ClickHouse tenant
setting and quota key. Apply the predicate before aggregating `bind.events`.

The positive and superseded sets come from the current and prior identities
in `event_published_members`. Supersession affects only the exact hosted tuple
under the scoped project. Generation zero edge rows stay eligible until the
journal excludes them.

## Transport limits

The reader accepts up to 1,024 rows per PostgreSQL source (pending generations,
published members, dirty buckets), and up to 1,024 journal record identities.
Dirty bucket and query environments are limited to 1,024 UTF-8 bytes. Membership
travels as exact decimal integers in one bounded ClickHouse POST body. The
count path caps that body at 192 KiB and its response at 4 KiB.

Exceeding a limit rejects the read. Projects that outgrow this path need a
bounded, complete way to supply published and superseded membership and the
journal to ClickHouse. If reads are batched by a provably complete event or
record partition, preserve the same PostgreSQL snapshot and journal decision
across batches. A storage-side membership set would need to be pinned to that
same snapshot. Dirty buckets can be bounded by the query window or the worker's
bucket range when those callers are wired.
