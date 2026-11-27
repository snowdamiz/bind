# PostgreSQL event visibility and rollup revisions

This migration implements the PostgreSQL portion of T2.5.3. Loader frontiers,
ClickHouse writes, query integration, and the rollup worker are separate work.
[Plan §6](../plan/06-ingest-storage.md#backfill-and-re-parsing)

## Tenant scope and roles

Trusted consumers set `bind.org_id` and `bind.project_id` locally in each
transaction from their authorized tenant context. PostgreSQL checks the pair
against `projects`. `bind_api` and `bind_worker` can read the visibility views
and `rollup_dirty`. `bind_worker` can read pinned manifests and call the write
functions. Use `READ COMMITTED` for writes.

## Correction writer

`event_open_generation(project_id, template_id, parser_version, snapshot_version,
request_id, members)` returns a positive ClickHouse `UInt32` generation. It
takes a registry template ID such as `tpl_A` and a published first or corrected
parser spec. The caller selects and preserves eligible hosted records after the
snapshot frontier has settled. Each JSON array member supplies:

| Fields | Meaning |
| --- | --- |
| `rec_seq` | Exact unsigned 64-bit decimal string. |
| `new_env`, `new_minute` | Destination event rollup bucket. Minutes are UTC-aligned timestamps. |
| `old_generation`, `old_parser_version`, `old_env`, `old_minute` | Exact prior hosted event and bucket. Omit all four for a first parse with no prior event. Generation zero denotes an original loader row, which the caller must verify against ClickHouse. |

There is one pending generation per project and template. Reuse the request UUID
with the same manifest to retry an open. Member order is immaterial. Keep the
pinned manifest and source data for recovery. Edge rows are outside the
correction input.

`event_publish_generation(project_id, generation, observed)` takes a JSON array
from an authoritative scan after the hidden writes have settled. Each row
supplies `project_id`, numeric ClickHouse `event_id` and `template_id`,
`parser_version`, `gen`, `edge`, decimal-string `rec_seq`, `env`, and `minute`.
Pass every observed row, including duplicates. PostgreSQL checks exact coverage,
the destination identity and bucket, and each previously published source.
Publication makes the generation visible and invalidates every old and new
bucket in one commit. The first success returns `true`. A verified replay
returns `false` and keeps the existing dirty revisions.

The caller applies the deletion journal. If a deletion removes a pinned event
before verification, exact coverage fails and the generation stays pending.
The fill job needs a journal-aware publication path for that case.

## Event reader

Read `event_pending_generations`, `event_published_members`, and any needed
`rollup_dirty` rows from one PostgreSQL snapshot. Apply the project and deletion
journal predicates to the ClickHouse read. For event visibility, use the numeric
ClickHouse template ID from `event_published_members`.

- Generation zero is eligible by default. A positive generation is eligible
  for hosted rows only when the view contains its exact
  `(project_id, template_id, parser_version, generation, rec_seq)`.
- Hide a hosted row when the view contains its exact
  `(project_id, template_id, old_parser_version, old_generation, rec_seq)`.
  Edge rows bypass supersession.

## Rollup refresher

`rollup_dirty` has one row per affected `(project_id, event_id, env, minute)`.
Queries fall back to the base table for dirty minutes or wait for refresh. The
worker reads the dirty revision and event visibility from one snapshot and
recomputes the bucket when it is eligible under the §6 watermark rule.

In a fresh transaction, call `event_claim_rollup_refresh(project_id, event_id,
env, minute, revision)` for one bucket. A `false` result requires a fresh read
before any write. On `true`, the transaction holds the bucket lock. Replace the
ClickHouse bucket under that lock, then commit after ClickHouse confirms the
write. Rollback leaves the dirty marker in place. The ClickHouse writer must
fence requests whose outcome is unknown before another refresh can write the
same bucket. PostgreSQL cannot fence a request that outlives its transaction.
[Plan §6 rollups](../plan/06-ingest-storage.md#rollups)

## Local gate

Run `python3 -B db/tests/migrations/event_visibility/verify.py` from the
repository root with Docker, the pinned `postgres:18.7` image, and `psql`.
The gate passed on PostgreSQL 18.7 ARM64. It applies migrations through event
visibility and checks the paired down migration and reapply. It verifies
concurrent open and publish retries, rollback, role and tenant isolation,
exact UInt64 membership, and stale refresh rejection under both lock orders.
It exercises the visibility predicates with fixture event rows in PostgreSQL.
