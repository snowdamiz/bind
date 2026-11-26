# Backup Gate Report (T0.3.9)

- **Verdict:** LOCAL PASS (disposable MinIO) / LIVE GATE PENDING (Cloudflare R2 `us` jurisdiction endpoint not provisioned yet; T0.4.1 required)
- **Plan references:** `docs/plan/15-reliability-operations.md` (§15 Backups, restore drills and recovery objectives) and `docs/plan/21-task-breakdown.md` (§21 T0.3.9 Backup gate)
- **Run ID:** `20261126T195814Z-1dbe39`
- **Timestamp (UTC):** 2026-11-26T19:58:14.108Z
- **Command:** `node evals/gates/backup/run.mjs --target minio --scale standard --write-report docs/gates/backup.md`

## Target Matrix

| Target | Purpose | Status |
| --- | --- | --- |
| Disposable local MinIO (`--target minio`) | Offline reproducible harness verification | **PASS** |
| Cloudflare R2 `us` jurisdiction (`--target r2`) | Primary production backup store (§15) | **NOT RUN (missing live R2 credentials / bucket — founder step T0.4.1)** |
| OVHcloud US Object Storage (`--target ovh`) | Fallback backup store at $8.11/TB-month if R2 fails (§15, T0.3.9) | **NOT RUN (fallback only if R2 fails; missing live OVHcloud US Object Storage credentials)** |

## Machine & Pinned Versions

| Field | Value |
| --- | --- |
| Host OS / Arch | darwin 27.0.0 (arm64) |
| CPU / Memory | 15 x Apple M5 Pro, 48 GiB RAM |
| Docker Engine | 29.8.2 |
| Node.js | v26.13.1 |
| ClickHouse pinned line | `26.3` LTS (`clickhouse/clickhouse-server:26.3.72.6`) |
| ClickHouse source / target version | `26.3.72.6` / `26.3.72.6` |
| S3 target | Local disposable MinIO (S3-compatible) (`http://bind-backup-minio-20261126t195814z-1dbe39:9000/backups/backup-gate/20261126T195814Z-1dbe39`, region `us-east-1`) |
| MinIO pinned image | `cgr.dev/chainguard/minio@sha256:35c1d3c16b7c042cf841993813a59533ac5b05638bb0dde72ebef5af8c8104b0` |
| S3 backup settings | `allow_s3_native_copy=false`, `s3_strict_upload_part_size=5242880`, `s3_max_single_part_upload_size=5242880`, `s3_disable_checksum=0`, `s3_check_objects_after_upload=1` |

## Workload & Backup/Restore Telemetry

| Step | Status | Duration | Files / S3 Objects | Stored / Read Bytes | Max S3 Object / Multipart |
| --- | --- | ---: | ---: | ---: | ---: |
| Phase 1 seed (`logs=100,000`, `events=100,000`, `payload=256B`) | OK | 3911 ms | — | — | — |
| Full backup (`BACKUP DATABASE ... TO S3(bind_backup_full)`) | `BACKUP_CREATED` | 2882 ms | 475 / 198 | 43.26 MiB (45,359,360 B) | 21.30 MiB (MPU=2, parts=3) |
| Phase 2 delta (`logs=+25,000`, `events=+25,000`, lightweight `DELETE` removed 1,086 rows) | OK | 1749 ms | — | — | — |
| Incremental backup (`base_backup = S3(bind_backup_full)`) | `BACKUP_CREATED` | 2348 ms | 878 / 112 | 11.00 MiB (11,534,789 B) | 3.60 MiB (MPU=0, parts=0) |
| Standalone full restore into empty target node (`<db>_full`) | `RESTORED` | 2277 ms | 470 read | 43.29 MiB (45,388,963 B) | — |
| Incremental chain restore into empty target node (`<db>`) | `RESTORED` | 2352 ms | 868 read | 54.17 MiB (56,797,762 B) | — |

## Exact Row-Count & Content Verification

### 1. Standalone Full Backup Restore (Phase 1 Baseline)

| Table / Metric | Source (Phase 1) | Restored (`_full` on empty node) | Match |
| --- | ---: | ---: | --- |
| `logs` rows | 100,000 | 100,000 | EXACT |
| `logs` XOR content hash (`cityHash64`) | `5984293853092415519` | `5984293853092415519` | EXACT |
| `logs` `text` index hits (Alpha / Beta) | 10000 / 0 | 10000 / 0 | EXACT |
| `events` rows | 100,000 | 100,000 | EXACT |
| `events` XOR content hash (`cityHash64`) | `13107882672782637528` | `13107882672782637528` | EXACT |
| `template_counts_1m` MV sum (`record_count`) | 100,000 | 100,000 | EXACT |
| `event_counts_1m` merged count / `uniqMerge(actor)` | 100,000 / 500 | 100,000 / 500 | EXACT |

### 2. Incremental Backup Chain Restore (Phase 1 + Phase 2 Delta + Lightweight Delete)

| Table / Metric | Source (Phase 2) | Restored (empty target node) | Match |
| --- | ---: | ---: | --- |
| `logs` rows | 125,000 | 125,000 | EXACT |
| `logs` `rec_seq` range | 1..125000 | 1..125000 | EXACT |
| `logs` XOR content hash (`cityHash64`) | `7508565314670153991` | `7508565314670153991` | EXACT |
| `logs` `text` index hits (Alpha / Beta) | 10000 / 2500 | 10000 / 2500 | EXACT |
| `events` rows (after 1,086 lightweight-deleted rows) | 123,914 | 123,914 | EXACT |
| `events` slot sums (`sum(i01)` / `sum(f01)` / `b01=true`) | 309844572 / 6189565.8 / 61956 | 309844572 / 6189565.8 / 61956 | EXACT |
| `events` XOR content hash (`cityHash64`) | `5700826268421816345` | `5700826268421816345` | EXACT |
| `template_counts_1m` MV sum (`record_count` / `body_bytes`) | 125,000 / 37,172,500 | 125,000 / 37,172,500 | EXACT |
| `event_counts_1m` merged count / `uniqMerge(actor)` | 125,000 / 500 | 125,000 / 500 | EXACT |

### 3. Additional Assertions

- Empty target node verified before restore (`system.tables` count = 0): **PASS**
- ClickHouse `26.3` LTS version pin verified on both source and target nodes: **PASS**
- Equal-size multipart upload path exercised (`S3CreateMultipartUpload > 0`): **YES**
- Lightweight `DELETE` mask preserved across incremental backup + restore: **PASS** (1,086 rows remained deleted)
- Materialized View (`template_counts_1m_mv`) did not double-count on `RESTORE`: **PASS** (125,000 == 125,000)
- HyperLogLog aggregate states (`AggregateFunction(uniq, String)` in `event_counts_1m`) survived backup + restore: **PASS**

## Limitations & Missing Live Endpoint Disclosure

- **Live Cloudflare R2 (`us` jurisdiction) endpoint not tested yet:** No Cloudflare R2 account, `us`-jurisdiction `backups` bucket, or API credentials exist in this environment (founder step **T0.4.1**). Local MinIO validates ClickHouse `26.3.72.6` `BACKUP ... TO S3` / `base_backup` / `RESTORE ... FROM S3`, named collections, strict multipart upload sizing, lightweight-delete masks, `text` index preservation, MV non-duplication, and HLL rollup restoration, **but MinIO cannot certify Cloudflare R2 S3 API quirks** (no tagging/versioning/object lock, composite checksum behavior, 1 write/s per key limit, strict equal-size multipart enforcement).
- **Live OVHcloud US Object Storage fallback not tested yet:** No OVHcloud US S3 endpoint/credentials exist in this environment. Per §15 and T0.3.9, if the live R2 multi-GB run fails, repeat the exact harness with `--target ovh` and record the outcome here.
- **Multi-GB scale pending live run:** This local disposable run used the `standard` scale preset to complete deterministically on a developer workstation. Before closing T0.3.9 and entering Private Beta (§15), run `--scale multi-gb` against the live R2 `us` bucket (and OVHcloud fallback if R2 fails).
- **Single-node `MergeTree` vs production `ReplicatedMergeTree`:** Local disposable verification uses single-node `MergeTree` / `SummingMergeTree` / `AggregatingMergeTree` per §6 ("A single-node ClickHouse container runs the same DDL (A5)"). Production multi-replica Keeper/replication behavior is covered during staging setup (E0.4) and quarterly restore drills (§15).

## How to Run Against Live R2 or OVHcloud Fallback

See `evals/gates/backup/README.md` and `evals/gates/backup/.env.example` for all configuration variables.

```bash
# 1. Local disposable MinIO verification (no credentials, fully offline):
node evals/gates/backup/run.mjs --target minio --scale standard --write-report docs/gates/backup.md

# 2. Live Cloudflare R2 (us jurisdiction, multi-GB scale per §15):
#    Export R2_ACCOUNT_ID, R2_BUCKET, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY first.
node evals/gates/backup/run.mjs --target r2 --scale multi-gb --allow-remote-write --write-report docs/gates/backup.md
#    If R2 rejects default AWS SDK checksums, retry with R2_DISABLE_CHECKSUM=1.

# 3. Fallback: Live OVHcloud US Object Storage ($8.11/TB-month per §15, T0.3.9):
#    Export OVH_S3_ENDPOINT, OVH_S3_REGION, OVH_S3_BUCKET, OVH_S3_ACCESS_KEY_ID, OVH_S3_SECRET_ACCESS_KEY first.
node evals/gates/backup/run.mjs --target ovh --scale multi-gb --allow-remote-write --write-report docs/gates/backup.md
```
