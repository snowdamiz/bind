# ClickHouse Backup & Restore Gate Harness (T0.3.9)

Implements the reproducible ClickHouse backup and restore verification gate specified in:

- `docs/plan/15-reliability-operations.md` (§15 *ClickHouse operations* and *Backups, restore drills and recovery objectives*)
- `docs/plan/21-task-breakdown.md` (§21 **T0.3.9** *Backup gate*)
- `docs/plan/06-ingest-storage.md` (§6 ClickHouse schema: `logs`, `events`, `template_counts_1m` + MV, `event_counts_1m`)

## What It Verifies

1. **Pinned ClickHouse `26.3` LTS line**: Defaults to `clickhouse/clickhouse-server:26.3.72.6` and rejects images/servers outside `26.3.x`.
2. **Disposable isolated containers**: Spins up an isolated Docker network with a source ClickHouse node, an empty target ClickHouse node, and (in `--target minio` mode) a disposable MinIO container pinned by multi-arch digest. All containers, networks, and temporary credential XML files are automatically cleaned up on exit or signal.
3. **Full backup (`BACKUP DATABASE ... TO S3(bind_backup_full)`)**: Seeds deterministic multi-tenant data into `logs` (with GA `text` index on `body`, `set` index on `template_id`, column-based `TTL`), `events` (with all typed slot columns `s01..s24`, `i01..i12`, `f01..f12`, `b01..b04`, `t01..t04`, `extra`), `template_counts_1m` (fed by `template_counts_1m_mv`), and `event_counts_1m` (`AggregatingMergeTree` with HyperLogLog `uniqState`).
4. **Incremental backup (`base_backup = S3(bind_backup_full)`)**: Adds a Phase 2 delta spanning a new partition and executes a synchronous lightweight `DELETE` on `events` (exercising `_row_exists` masks used by Bind deletion requests in §6 / §14), then runs an incremental backup referencing the full backup.
5. **Restore into an empty node & exact verification**:
   - Verifies the target node starts with `0` tables in the database.
   - Restores the standalone full backup into `<db>_full` and asserts exact Phase 1 row counts, `rec_seq` bounds, `groupBitXor(cityHash64(...))` row-content digests, per-project counts, rollup sums, `uniqMerge(distinct_actors)`, and `text` index search counts.
   - Restores the incremental chain into `<db>` and asserts exact Phase 2 row counts (proving lightweight deletes stay deleted), row-content digests, slot-column aggregates, MV non-duplication (`sum(record_count) == count(logs)`), HLL rollup states, and `text` index hits for both phases.
6. **Zero credentials in SQL or reports**: Credentials are passed to ClickHouse only through ephemeral named-collection XML files inside a `chmod 700` temporary directory (`bind_backup_full` / `bind_backup_incr`), never inline in `BACKUP`/`RESTORE` SQL or reports.

## Usage

### 1. Run unit & preflight tests (no Docker needed)

```bash
node --test evals/gates/backup/test.mjs
```

### 2. Local disposable MinIO verification (offline, zero secrets)

```bash
# Default standard scale (125k logs + 125k events across full + incremental, exercises multipart upload)
node evals/gates/backup/run.mjs --target minio --scale standard --write-report docs/gates/backup.md

# Fast smoke preset
node evals/gates/backup/run.mjs --target minio --scale smoke
```

### 3. Eventual live Cloudflare R2 (`us` jurisdiction) gate

Requires founder step **T0.4.1** (Cloudflare account + `us` jurisdiction `backups` bucket + API token). Remote writes are blocked unless `--allow-remote-write` is explicitly supplied.

```bash
# Inspect redacted config and SQL without writing remotely
node evals/gates/backup/run.mjs --target r2 --scale multi-gb --dry-run

# Execute the live multi-GB gate (per §15)
export R2_ACCOUNT_ID=...
export R2_BUCKET=backups
export R2_ACCESS_KEY_ID=...
export R2_SECRET_ACCESS_KEY=...
node evals/gates/backup/run.mjs --target r2 --scale multi-gb --allow-remote-write --write-report docs/gates/backup.md
```

**R2 compatibility controls** (from `.audit/research/us-hosting.md`):
- Region is pinned to `auto`.
- Endpoint defaults to `https://<R2_ACCOUNT_ID>.us.r2.cloudflarestorage.com` and enforces the `us` jurisdiction host.
- `s3_strict_upload_part_size` defaults to `16777216` (16 MiB) for R2's equal-size multipart requirement (`R2_STRICT_UPLOAD_PART_SIZE`).
- `allow_s3_native_copy` defaults to `false`.
- If R2 rejects default checksums, re-run with `R2_DISABLE_CHECKSUM=1` and record the finding in `docs/gates/backup.md`.

### 4. Fallback: Live OVHcloud US Object Storage ($8.11/TB-month per §15, T0.3.9)

If Cloudflare R2 fails the live gate, repeat with `--target ovh` and record the outcome in `docs/gates/backup.md`:

```bash
export OVH_S3_ENDPOINT=https://s3.us-east-va.io.cloud.ovh.us
export OVH_S3_REGION=us-east-va
export OVH_S3_BUCKET=bind-backups
export OVH_S3_ACCESS_KEY_ID=...
export OVH_S3_SECRET_ACCESS_KEY=...
node evals/gates/backup/run.mjs --target ovh --scale multi-gb --allow-remote-write --write-report docs/gates/backup.md
```
