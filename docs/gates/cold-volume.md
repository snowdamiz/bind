# Cold Volume Gate Report (T0.3.12)

> **Scope and Decision Boundary**
>
- **Live provider gate (`T0.3.12` launch decision):** **NOT RUN / PENDING** (no live Cloudflare R2, OVHcloud US, or Backblaze B2 operations were executed).
- **Local MinIO witness (ClickHouse 26.3 mechanics check):** **PASS** (separately labeled local harness verification only).
- **Launch object-store selection:** **UNDECIDED (PENDING LIVE GATE)** — this local MinIO check **cannot** select a launch provider.
- **Section 16 pricing / cost-model impact:** **NO CHANGE (PENDING LIVE GATE + T0.3.8)** — this local MinIO check **cannot** change the $0.50 candidate price list or confirm the planning vs fallback storage case.

## 1. Live Provider Gate Status vs Local Witness

Plan §6 and §21 require running T0.3.12 against live object storage in priority order (**Cloudflare R2 `us` jurisdiction → OVHcloud US Object Storage → Backblaze B2 US**) before choosing a launch object store or revising §16 pricing.

| Target | Configuration Status | Gate Verdict | Decision Authority |
| --- | --- | --- | --- |
| 1. Cloudflare R2 (`us` jurisdiction) | Reusable config rendered & validated (`r2`) | **NOT RUN** (no live ops) | Primary candidate (§6, §21); requires founder T0.4.1 `us` buckets & systemd credential files |
| 2. OVHcloud US Object Storage | Reusable config rendered & validated (`ovh`) | **NOT RUN** (no live ops) | First fallback if R2 fails T0.3.12 (§6, §21) |
| 3. Backblaze B2 (US S3) | Reusable config rendered & validated (`b2`) | **NOT RUN** (no live ops) | Second fallback if R2 and OVHcloud fail T0.3.12 (§6, §21) |
| Local MinIO witness (`local-minio`) | Isolated Docker Compose stack | **LOCAL WITNESS PASS** | Separately labeled mechanics witness ONLY — cannot select launch provider or change §16 pricing |

**Explicit governance guardrail:** Because no live provider operations were run here, the local MinIO witness below verifies only the ClickHouse 26.3 storage policy, part relocation, cold-disk merges, local read-cache behavior, mixed-project lightweight delete + `APPLY DELETED MASK`, credential-free `BACKUP`/`RESTORE`, and request-counting harness. It **cannot** certify R2/OVH/B2 compatibility, **cannot** select the shipping object store, and **cannot** change the §16 cost model or pricing list.

## 2. Reusable Provider Configurations (R2 / OVHcloud US / Backblaze B2)

All three live provider configurations are implemented and tested in [evals/gates/cold-volume/lib/providers.mjs](../../evals/gates/cold-volume/lib/providers.mjs) and [evals/gates/cold-volume/lib/config-render.mjs](../../evals/gates/cold-volume/lib/config-render.mjs) with zero embedded credentials and zero live network calls in template mode:

- **Cloudflare R2 (`r2`):** enforces `https://<account_id>.us.r2.cloudflarestorage.com/<bucket>/<prefix>/` (`us` jurisdiction), `region=auto`, `send_metadata=false`, uniform 16 MiB multipart settings, `allow_remote_fs_zero_copy_replication=0`, `s3_cold_cache` read cache, portable `s3_backup` (`s3_plain`) backup disk, and `bind_cold_backup` named collection.
- **OVHcloud US (`ovh`):** enforces `https://s3.<us-east-va|us-west-or>.io.cloud.ovh.us/<bucket>/<prefix>/`, matching `hot_cold` storage policy, cache disk, `s3_backup` (`s3_plain`) disk, and `bind_cold_backup` named collection.
- **Backblaze B2 (`b2`):** enforces `https://s3.us-<east|west>-NNN.backblazeb2.com/<bucket>/<prefix>/`, matching `hot_cold` storage policy, cache disk, `s3_backup` (`s3_plain`) disk, and `bind_cold_backup` named collection.
- **Credential delivery:** rendered templates bind secrets solely through ClickHouse `<include_from>` (`/run/credentials/clickhouse-server.service/cold-volume-secrets.xml`, per §14 / T0.4.4) or explicit `from_env` references. Credentials are never accepted via CLI flags, never written into SQL statements, never logged, and never committed.

Example config validation commands (zero live provider operations):

```bash
node evals/gates/cold-volume/run.mjs --mode render-config --provider r2 --account-id exampleacct0123456789abcdef
node evals/gates/cold-volume/run.mjs --mode render-config --provider ovh --region us-east-va
node evals/gates/cold-volume/run.mjs --mode render-config --provider b2 --region us-east-005
node --test evals/gates/cold-volume/test/config.test.mjs
```

Live execution (only after founder T0.4.1 provisions buckets and 0600 secret files):

```bash
node evals/gates/cold-volume/run.mjs --mode live --provider r2 --execute-live \
  --account-id <ACCOUNT_ID> \
  --cold-bucket <COLD_BUCKET> --backup-bucket <BACKUP_BUCKET> \
  --access-key-file /run/credentials/cold-volume/access_key_id \
  --secret-key-file /run/credentials/cold-volume/secret_access_key \
  --clickhouse-url http://127.0.0.1:8123 \
  --restore-clickhouse-url http://127.0.0.1:8124
```

---

## 3. Local MinIO Witness Run (Separately Labeled Non-Provider Verification)

### Run Metadata

| Field | Value |
| --- | --- |
| Classification | **LOCAL WITNESS ONLY** (`local-minio`; non-binding for provider selection or §16 pricing) |
| Command | `node evals/gates/cold-volume/run.mjs --mode local-witness --write-report docs/gates/cold-volume.md` |
| Timestamp (UTC) | `2026-11-26T21:09:39.021Z` |
| Machine | `darwin arm64`, 15 CPUs (`Apple M5 Pro`), 48.0 GiB RAM |
| ClickHouse image & version | `clickhouse/clickhouse-server:26.3.72.6` → server `26.3.72.6` |
| MinIO image | `cgr.dev/chainguard/minio@sha256:35c1d3c16b7c042cf841993813a59533ac5b05638bb0dde72ebef5af8c8104b0` |
| Isolated Docker Compose project | `bind-cold-volume-witness-c82e2390` (ephemeral loopback ports + anonymous volumes torn down on exit) |
| Cold cache disk budget (witness) | `64Mi` (`s3_cold_cache` wrapping `s3_cold`, `cache_on_write_operations=0`) |
| Witness verdict | **LOCAL_WITNESS_PASS** |

### Witness Dataset Shape

- **Schema:** Exact §6 `events` DDL ([evals/gates/cold-volume/sql/events.sql](../../evals/gates/cold-volume/sql/events.sql)), 73 columns (24 string slots, 12 Int64 nullable, 12 Float64 nullable, 4 Bool nullable, 4 DateTime64 nullable, `extra` map, `rec_seq`, `gen`, `edge`, `retention_days`), `PARTITION BY toMonday(ts)`, `ORDER BY (project_id, event_id, ts)`, `TTL toDateTime(ts) + INTERVAL 60 DAY TO VOLUME 'cold', toDateTime(ts) + toIntervalDay(retention_days) DELETE`, `SETTINGS storage_policy = 'hot_cold'`.
- **Span & multi-tenancy:** **56 weekly partitions** covering **392 days (~13 months)**, mixing **24 projects** (`project_id` 1..24) in every weekly partition, with **268,800 initial rows** (7 hot weeks ≤ 60 days, 48 cold weeks > 67 days).
- **Part format:** Forced `Wide` parts (`min_bytes_for_wide_part=0`) so every cold part writes per-column `.bin`/`.mrk` objects to S3 (modeling production wide-part request amplification from §16 Table T3e). Measured **289 S3 objects per active cold wide part** (vs §16's 230-object planning assumption).

### Phase-by-Phase Witness Results

| Phase | Result | Wall Time | Verified Evidence |
| --- | --- | --- | --- |
| 1. Multi-project 13-month populate (hot NVMe) | **PASS** | 2248.8 ms | 268,800 rows across 56 weekly partitions (24 projects/week), 66 Wide parts initially on `default` |
| 2. Cold disk relocation (60d TTL) | **PASS** | 30871.4 ms | 58 parts (48 weeks) moved to `s3_cold_cache`; 8 parts (8 weeks) stayed on `default`; 16,762 S3 objects |
| 3. Cold disk in-place merges | **PASS** | 11444.5 ms | Merged 10 cold weekly partitions on `s3_cold_cache` (58 → 48 active cold parts, rows preserved) |
| 4. Cache read + 13m field & 60d dashboard compare | **PASS** | 833.2 ms | 13m field query 692.1 ms cold (1286 S3 GETs) → 33.9 ms warm (0 S3 GETs, 624 cache hits); 6-item 60d compare page 10.7 ms (0 S3 GETs) |
| 5. Mixed-project DELETE + APPLY DELETED MASK | **PASS** | 41217.4 ms | Masked 56 parts (48 cold), then physically removed 11,648 rows (physical `system.parts.rows` 268,800 → 257,152, 0 masks remaining) |
| 6. Full + incremental BACKUP & fresh-node RESTORE | **PASS** | 6056.7 ms | Full (257,152 rows) + incremental (+480) backed up via `Disk('s3_backup', ...)` and restored into fresh 26.3 node (257,632 rows, exact checksum match, 0 pre-backup deleted rows) |

### Query Latencies & Read-Cache Proof (Local MinIO Witness)

> **Note:** Latencies below are measured on local loopback MinIO + Docker Desktop on this developer workstation. They validate query/cache mechanics and hot-vs-cold volume routing; production latency and cache-sizing numbers (e.g., §16's 12.6% NVMe cache threshold) must be measured on OVHcloud US Rise-5 hardware against a live provider.

#### 13-Month Field Query (Spans Hot + Cold Volumes, Typed Slot Columns)

| Pass | Cache State | Latency | Rows Returned | S3 `GetObject` | Cache Hits / Misses | Cache Hit Bytes / S3 Source Bytes |
| --- | --- | --- | --- | --- | --- | --- |
| Pass 1 (after `SYSTEM DROP FILESYSTEM CACHE`) | Cold cache miss | **692.1 ms** | 14 | 1,286 | 0 / 1,286 | 0.00 MiB / 2.29 MiB |
| Pass 2 (warm local cache) | Warm cache hit | **33.9 ms** | 14 | 0 | 624 / 0 | 2.25 MiB / 0.00 MiB |

- **Consistency check:** Cold-cache and warm-cache passes returned identical aggregate values (`matches=true`), and warm pass served from `s3_cold_cache` with **0 S3 GetObject requests** (speedup **20.44x**).

#### Dashboard Page Comparing 30-Day Default Window vs Previous 30-Day Period (60-Day Hot Window)

- **Concurrent 6-item page wall latency:** **10.7 ms** (all 6 items executed concurrently for a single tenant comparing days `0..30` against days `30..60`).
- **Cold-volume S3 `GetObject` calls during 60-day compare page:** **0** (confirms §6's 60-day hot window keeps default 30d + previous-period comparisons on local NVMe without touching cold object storage).

| Dashboard Item | Primitive | Latency | Rows Returned | S3 `GetObject` |
| --- | --- | --- | --- | --- |
| `revenue_kpi_compare` | metric_tile (scalar compare) | 10.6 ms | 1 | 0 |
| `daily_orders_series_compare` | timeseries (series compare) | 10.0 ms | 41 | 0 |
| `plan_breakdown_compare` | bar (breakdown compare) | 9.1 ms | 1 | 0 |
| `latency_distribution_compare` | distribution (quantiles compare) | 8.1 ms | 2 | 0 |
| `top_actors_compare` | entity_list (entities compare) | 8.8 ms | 20 | 0 |
| `error_rate_compare` | metric_tile (error rate compare) | 10.3 ms | 1 | 0 |

### Mixed-Project Lightweight Delete + `APPLY DELETED MASK` Proof

- **Targets deleted across all 56 mixed-project partitions:**
  1. Whole project deletion (§14): `project_id = 7` (11,200 rows).
  2. Single-person deletion (§14): `project_id = 3 AND actor = 'actor_0002'` (448 rows).
- **After lightweight `DELETE`:**
  - Deleted rows immediately hidden (`visibleDeletedRows = 0`).
  - Surviving rows intact: **257,152** (expected **257,152**).
  - Active parts carrying delete mask (`has_lightweight_delete = 1`): **56** (48 on `s3_cold_cache`, 8 on `default`).
  - Physical rows stored in `system.parts` before mask apply: **268,800** (still includes masked rows).
- **After `ALTER TABLE events APPLY DELETED MASK`:**
  - Active parts still carrying delete mask (`has_lightweight_delete = 1`): **0** (all cleared).
  - Physical rows stored in `system.parts` after mask apply: **257,152** (exact match to surviving **257,152** — physically removed from both hot and cold parts!).
  - Cold parts rewritten remained on `s3_cold_cache`: **48** active cold parts.
  - Surviving data checksum match (`count`, `sum(i01)`, `round(sum(f01), 2)`): **true**.

### Full + Incremental `BACKUP` and Fresh-Node `RESTORE` Proof

- **Mechanism:** `BACKUP TABLE default.events TO Disk('s3_backup', ...)` and `RESTORE TABLE default.events FROM Disk('s3_backup', ...)` — **zero credentials in SQL text or `system.query_log`**.
- **Full backup:** backed up **257,152 rows** across hot + cold volumes into `events-backups/run-1795727372848-1b3172c0/full` (status: `BACKUP_CREATED`).
- **Incremental backup:** inserted **480 new rows**, then ran `BACKUP ... SETTINGS base_backup = Disk('s3_backup', ...)` into `events-backups/run-1795727372848-1b3172c0/inc1` (status: `BACKUP_CREATED`).
- **Fresh empty ClickHouse 26.3 node restore:** restored `events-backups/run-1795727372848-1b3172c0/inc1` into isolated `clickhouse-restore` container (empty local disk + separate `events-cold-restored/` cold prefix, status: `RESTORED`):
  - Primary row count: **257,632** vs Restored row count: **257,632** (**EXACT MATCH**).
  - Aggregate checksum (`sum(i01)`, `round(sum(f01), 2)`, `min(ts)`, `max(ts)`): **EXACT MATCH**.
  - Deleted project & deleted actor rows in restored table: **0** (proves `APPLY DELETED MASK` before full backup keeps deleted rows out of backups per §14).

### Per-Step S3 Request Counts (Inputs for §16 Table T3e Calibration)

Measured via ClickHouse `system.events` (`S3*` client verb counters, deduplicated from `DiskS3*` subset). On Cloudflare R2, Class A covers writes + server-side copies + listings ($4.50/M), Class B covers `GetObject` + `HeadObject` ($0.36/M), and `DeleteObjects` are $0.

| Witness Step | §16 Table T3e Mapping | Class A | Class B | Delete Reqs | Put / UploadPart / Copy / List | Get / Head | S3 Written / Read |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Move 58 cold parts (60d TTL) | Move to the cold volume | 16,762 | 34,162 | 0 | 16,762 / 0 / 0 / 0 | 638 / 33,524 | 5.95 MiB / 0.76 MiB |
| Merge 10 cold partitions in-place | Merge or TTL rewrite on the cold volume | 5,780 | 16,440 | 0 | 5,780 / 0 / 0 / 0 | 4,880 / 11,560 | 3.48 MiB / 2.37 MiB |
| 13-month field query (cold cache miss) | Queries that miss the read cache | 0 | 1,286 | 0 | 0 / 0 / 0 / 0 | 1,286 / 0 | 0.00 MiB / 2.29 MiB |
| 13-month field query (warm cache hit) | Cached cold read (0 S3 misses) | 0 | 0 | 0 | 0 / 0 / 0 / 0 | 0 / 0 | 0.00 MiB / 0.00 MiB |
| Lightweight DELETE (1 project + 1 actor) | Immediate row hiding (pre-mask) | 768 | 1,680 | 0 | 768 / 0 / 0 / 0 | 144 / 1,536 | 1.27 MiB / 0.01 MiB |
| APPLY DELETED MASK (56 parts) | Monthly delete pass on the cold volume | 13,872 | 33,264 | 0 | 13,872 / 0 / 0 / 0 | 5,520 / 27,744 | 5.95 MiB / 3.21 MiB |
| Full BACKUP TO Disk(s3_backup) | Full backup, one replica | 1,037 | 2,092 | 1 | 111 / 0 / 926 / 0 | 4 / 2,088 | 4.06 MiB / 0.00 MiB |
| Incremental BACKUP TO Disk(s3_backup) | Daily incremental backups, one replica | 80 | 182 | 1 | 80 / 0 / 0 / 0 | 5 / 177 | 2.90 MiB / 3.51 MiB |
| RESTORE FROM Disk(s3_backup) into fresh 26.3 node | Disaster recovery restore drill (§15) | 2 | 32,842 | 0 | 0 / 0 / 0 / 2 | 16,419 / 16,423 | 0.00 MiB / 13.27 MiB |
| **Witness total** | — | **38,301** | **121,948** | **2** | — | — | **23.62 MiB / 25.43 MiB** |

- **MinIO bucket object-store verification (via in-process SigV4 `ListObjectsV2`):**
  - Cold bucket after relocation: **16,762 objects** (5.95 MiB).
  - Cold bucket after cold merge: **19,652 objects** (7.69 MiB).
  - Cold bucket after `APPLY DELETED MASK`: **34,292 objects** (14.92 MiB).
  - Backup bucket after full + incremental backup: **1,115 objects** (10.74 MiB).

### Credential Hygiene Audit

| Check | Result |
| --- | --- |
| Ephemeral per-run CSPRNG credentials used for local MinIO (no hardcoded defaults) | **PASS** |
| Secrets delivered via read-only files inside `0700` runtime temp dir (never CLI args or env values) | **PASS** |
| Zero credential leaks in ClickHouse `system.query_log` (primary + restore nodes) | **PASS** |
| Zero credential leaks in runner logs and generated report | **PASS** |
| Runtime temp dir + isolated Docker Compose containers/volumes cleaned up on exit | **PASS** |

## 4. Next Step to Close T0.3.12 for Launch

1. Complete founder task **T0.4.1** (create Cloudflare R2 `us` jurisdiction cold & backup buckets, and provision 0600 systemd credential files on staging).
2. Run `evals/gates/cold-volume/run.mjs --mode live --provider r2 --execute-live ...` against staging ClickHouse 26.3.72.6 and update this report with live R2 latency, cache-budget sweep, and request counts.
3. If R2 fails any step, repeat in order with `--provider ovh` and then `--provider b2`. If none passes, flag the founder fallback decision in §6 and §16.
