# Gate Report: T0.3.8 — Storage Spike (ClickHouse DDL, Isolation, TTL, TEXT Index & Compression)

- **Gate ID**: `T0.3.8` ([docs/plan/21-task-breakdown.md](../plan/21-task-breakdown.md), referencing §6, §9, §15, §16)
- **Historical Measurement Date**: 2026-11-26
- **Recovery**: 2026-12-01 — recovered from integrated commit `6459afa`; new harness changes verified offline only.
- **Pinned ClickHouse Image**: `clickhouse/clickhouse-server:26.3.72.6` (26.3 LTS, multi-arch `amd64` + `arm64`)
- **Verified Image Digest**: `sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7`
- **Historical Gate Verdict**: **PASS (DDL, Tenant Isolation, TTL/Tiering, GA `text` Index, Slot-vs-Map Equivalence, Load-Unit Ingest) / PARTIAL (Scale — Executed `1.52 GB` Scaled Local Calibration; Full `100 GB` Run Deferred to Staging Rise-5 Host)**

> **Honest Scale Notice**: The local benchmark run documented below loaded **`1.52 GB` raw (`5,200,000` rows)** — plus a **`1.00 GB` (`3,300,000` rows)** high-entropy stress calibration — and is explicitly labeled `SCALED_LOCAL_RUN`. It is **not** presented as the full `100 GB` run. The built-in host disk guard refused `--raw-gb 100` on this shared workstation (`65.07 GiB` free vs `42.00 GiB` projected peak + `25.00 GiB` minimum free reserve, alongside a `7.75 GiB` shared Docker Desktop VM RAM cap). The full `100 GB` execution and live R2 validation are **pending**. No new ClickHouse measurement was performed during the recovery.

---

## 1. Machine, Environment & Commands

### Host & Docker Runtime

- **Host**: `Darwin arm64` (Apple Silicon), 15 logical CPUs, 48 GiB host RAM
- **Docker VM**: Docker Desktop (`NCPU=15`, `MemTotal=7.75 GiB` shared across concurrent containers)
- **Host Free Disk at Run Time**: `54.59–65.07 GiB` on `/System/Volumes/Data`
- **Isolation**: Dedicated Compose project name (`bind-storage-spike-$$`) and ephemeral localhost ports (`127.0.0.1::8123`, `127.0.0.1::9000`), automatically torn down (`down -v`) on exit.

### Reproducible Commands (recovered harness; explicit execution required)

```bash
# 1. Offline plan, including the ordered canonical migration inventory:
./evals/storage/run_spike.sh --dry-run --raw-gb 100 --map-max-gb 1.0 --anchor-utc 2026-11-26
# No Docker, queries, generated corpus or output files. Scale and R2 remain pending.

# 2. Verify host disk headroom offline (the historical run refused this check):
(cd evals/storage/bench && go run . --dry-run --check-disk --raw-gb 100 --min-free-gb 25)
# Historical refusal: avail=65.07 GiB, projected_peak=42.00 GiB, min_free=25.00 GiB (exit status 3).

# 3. Functional witness-only execution on a disposable local Compose instance:
./evals/storage/run_spike.sh --execute --skip-bench --out-dir /tmp/bind-storage-witnesses

# 4. Scaled local verification (fresh ClickHouse, two DDL passes, all five witnesses,
#    synthetic load + OPTIMIZE FINAL + text search + capped slot/map comparison):
./evals/storage/run_spike.sh --execute --raw-gb 1.5 --map-max-gb 1.0 --out-dir /tmp/bind-storage-final

# 5. Full 100 GB-target T0.3.8 run on a staging Rise-5 host (>= 80 GiB free NVMe, >= 32 GiB RAM):
./evals/storage/run_spike.sh --execute --raw-gb 100 --map-max-gb 1.0 --out-dir /var/tmp/bind-storage-100gb

```

---

## 2. Final ClickHouse DDL & Required Server Config

The historical report described five logical DDL groups and two clean application passes on `26.3.72.6`. The integrated repository's authoritative layout is **28 base migrations + 24 additive migrations (52 immutable timestamped SQL files)**, recovered byte-for-byte for the local historical inventory from `6459afa`. This storage-spike task publishes its 28 base migrations; the 24 additive query-role migrations will be recovered unchanged in their later task PRs. Do not replace them with the historical report's five-file grouping or with the alternative draft. The runner lists and applies the canonical files present in the checked-out task in timestamp order, twice, on a fresh instance. The hosted bounded witness lane uses `--canonical-migrate` against a disposable PostgreSQL database and the isolated ClickHouse server, verifying the unchanged ClickHouse migration history after two real `make migrate` invocations. The recovery has not re-executed those passes or verified the later additive migrations on a live server.

| Canonical base files | Purpose | Key Historical Properties |
| --- | --- | --- |
| [`20261126000001_create_logs.sql`](../../db/migrations/clickhouse/20261126000001_create_logs.sql) | `bind.logs` (`ReplicatedMergeTree`) | `project_id UInt32`, daily `PARTITION BY toDate(ts)`, `ORDER BY (project_id, env, service, ts)`, `INDEX idx_body_text lower(body) TYPE text(tokenizer = 'splitByNonAlpha')`, `INDEX idx_template_id template_id TYPE set(1024) GRANULARITY 4`, column-based `TTL toDateTime(ts) + toIntervalDay(retention_days)`, `ttl_only_drop_parts = 0`, lightweight `UPDATE` block columns enabled. |
| [`20261126000002_create_template_counts_1m.sql`](../../db/migrations/clickhouse/20261126000002_create_template_counts_1m.sql) + [`20261126000005_create_template_counts_1m_mv.sql`](../../db/migrations/clickhouse/20261126000005_create_template_counts_1m_mv.sql) | `bind.template_counts_1m` + MV | `ReplicatedSummingMergeTree((record_count, raw_bytes))`, monthly partitions, 396-day TTL (`ttl_only_drop_parts = 1`). |
| [`20261126000003_create_events.sql`](../../db/migrations/clickhouse/20261126000003_create_events.sql) | `bind.events` (`ReplicatedMergeTree`) | `project_id UInt32`, 24 `String` + 12 `Nullable(Int64)` + 12 `Nullable(Float64)` + 4 `Nullable(Bool)` + 4 `Nullable(DateTime64(3, 'UTC'))` typed slots + `extra` overflow, weekly `PARTITION BY toMonday(ts)`, `ORDER BY (project_id, event_id, ts)`, `storage_policy = 'hot_cold'`, `TTL ... + INTERVAL 60 DAY TO VOLUME 'cold'` + `toIntervalDay(retention_days) DELETE`, `ttl_only_drop_parts = 0`, lightweight `UPDATE` block columns enabled. |
| [`20261126000004_create_event_counts_1m.sql`](../../db/migrations/clickhouse/20261126000004_create_event_counts_1m.sql) | `bind.event_counts_1m` (`ReplicatedAggregatingMergeTree`) | Matches §6 4-column key `(project_id, event_id, env, minute)`, `event_count SimpleAggregateFunction(sum, UInt64)` + `actors_hll AggregateFunction(uniqHLL12, String)`, 396-day TTL (`ttl_only_drop_parts = 1`). Populated by worker job (not MV). |
| [`20261126000006`–`20261126000028`](../../db/migrations/clickhouse/README.md) | Profiles, roles, least-privilege grants, row policies, `client_key` quota | `CONST` limits on canonical profiles; restrictive tenant row policies using `accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0`, permissive system policies only for `bind_admin_role` and `bind_load_role`; `bind_project_quota KEYED BY client_key`. |

The additive files `20261126223001`–`20261126223011`, `20261127015601`–`20261127015607`, and `20261127075201`–`20261127075206` preserve the long-range role/profile bindings, field-stats role/policy convergence and alert-evaluation grants/policies respectively. The original five-group description included `default` in a permissive-policy list; **the recovered canonical SQL does not**. The actual tenant witness provisions the real roles and also checks that an unmatched bootstrap user is denied. The recovery has introduced no substitute tenant policy or shadow schema.

### `project_id` Type Compatibility (`UInt32` vs PostgreSQL `bigint`)

Per §6 and the Schema lane contract, PostgreSQL stores positive `UInt32`-compatible project IDs (`1..4294967295`) in `bigint`, while ClickHouse keeps `project_id UInt32`. All spike fixtures assert `1 <= project_id <= 4294967295` (including boundary testing at `4294967295` and overflow rejection at `4294967296` / `4294967297`).

### Required Server Configuration ([`evals/storage/config.d/bind.xml`](../../evals/storage/config.d/bind.xml))

1. `<custom_settings_prefixes>SQL_</custom_settings_prefixes>`
2. `<access_control_improvements>` with `<throw_on_unmatched_row_policies>true</throw_on_unmatched_row_policies>`, `<select_from_system_db_requires_grant>true</select_from_system_db_requires_grant>`, `<select_from_information_schema_requires_grant>true</select_from_information_schema_requires_grant>`, and `<readonly_restricts_set_role>true</readonly_restricts_set_role>`.
3. Keeper ensemble (embedded single-node Keeper in local dev; 3-node Keeper in staging/prod) + `default_replica_path` / `default_replica_name` macros.
4. `hot_cold` storage policy (`hot` NVMe volume + `cold` volume; local cold disk in this spike, R2 object-storage disk verified separately in `T0.3.12`).

---

## 3. Critical Empirical Findings on ClickHouse `26.3.72.6`

1. **Security Bug Prevented — `toUInt32` Silent 32-Bit Wrap-Around**: On ClickHouse `26.3.72.6`, `toUInt32('4294967297')` silently wraps around to `1`. Because PostgreSQL represents project IDs as `bigint`, a bug passing `2^32 + 1` in `SQL_bind_project` would silently alias Tenant `1`. Switching the row-policy predicate to `project_id = accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0` rejects `4294967296`, `4294967297`, `-1`, and `'abc'` with `Code: 6 (CANNOT_PARSE_TEXT)`, excludes `0`, and still folds cleanly into the primary key (`and((project_id in [1, +Inf)), (project_id in [101, 101]))`).
2. **`throw_on_unmatched_row_policies` Is a Server Config Option, Not a Profile Setting**: Attempting to set `throw_on_unmatched_row_policies` inside `CREATE SETTINGS PROFILE` fails with `Code: 115 (UNKNOWN_SETTING)`. It must live in `config.xml` under `<access_control_improvements>`. With it enabled, any table that has a row policy denies access (`Code: 497 ACCESS_DENIED`) to roles that lack a matching policy, so admin/loader roles require explicit `USING 1 AS PERMISSIVE` policies on all 4 multi-tenant tables.
3. **Layer 2 (`EXPLAIN AST`) Remains Mandatory Alongside Layer 3**: Under `select_from_system_db_requires_grant=true`, `system.parts`, `system.users`, `system.query_log`, `system.processes`, `file()`, `url()`, `remote()`, `BACKUP`, `INSERT`, and `SET ROLE` are all rejected by Layer 3. However, `system.tables` is a built-in ClickHouse exception (listing only granted table metadata, zero tenant rows) and `numbers(10)` returns HTTP `200` to `bind_chat`. Both are blocked by §9 Layer 2 `EXPLAIN AST` validation. Verified `26.3.72.6` golden AST nodes for the `query` module:
   - Root select: `SelectWithUnionQuery (children 1)`
   - Table references: `TableIdentifier bind.events`, `TableIdentifier order_paid`
   - Table functions: `Function numbers (children 1)`
   - `SETTINGS` clause: `Set` (note: **not** `SetQuery`)
   - `FORMAT` / `INTO OUTFILE`: raises root to `SelectWithUnionQuery (children 2)` with `Identifier JSONEachRow` / `Literal '/tmp/x'`
4. **`ttl_only_drop_parts` MUST Be `0` on `bind.logs` and `bind.events`**: Witness 02 empirically proved on a control table that `ttl_only_drop_parts = 1` keeps expired 7-day Free rows alive indefinitely when they share a daily/weekly part with 30-day or 396-day Paid rows. Setting `ttl_only_drop_parts = 0` expires mixed-tenant rows on TTL merges while still dropping wholly expired partitions. Rollup tables use a uniform 396-day TTL and safely keep `ttl_only_drop_parts = 1`.
5. **GA `text` Index Requires Case-Folded Expression Parity**: Defining `INDEX idx_body_text lower(body) TYPE text(tokenizer = 'splitByNonAlpha')` guarantees exact semantic parity between indexed and full-scan (`use_skip_indexes = 0`) queries using `hasToken(lower(body), ...)`, `hasAllTokens`, and `hasAnyTokens`. Because `splitByNonAlpha` splits on `_`, multi-word / underscore strings passed to `hasAllTokens(lower(body), '...')` auto-tokenize identically to the index.
6. **Load Units Beat `async_insert=1, wait_for_async_insert=1` for Sequential Single-Shard Loaders**: In Witness 05, a single-shard sequential loader inserting 40 small segments (250 rows each) with `async_insert=1, wait_for_async_insert=1, async_insert_deduplicate=1` never coalesces across sequential requests (waiting for ack before sending the next segment), creating **40 parts** at **682.1 ms** median vs **5 parts** at **218.1 ms** median for §6 load units. Both achieve exact replay deduplication. **Decision**: Keep §6 load units.
7. **ClickHouse Docker Entrypoint Readiness Race**: On fresh volumes, ClickHouse's `entrypoint.sh` starts a temporary init server (listening on both HTTP and TCP) and restarts it before `exec`-ing the main server. Healthchecks must confirm `clickhouse-server` is PID 1 (`tr '\0' ' ' </proc/1/cmdline | grep -q clickhouse-server`) in addition to `:8123/ping` and `clickhouse-client --query 'SELECT 1'`.

---

## 4. Witness Suite Verification Results

Historical results as recorded on 2026-11-26: all 5 witness scripts ran against a clean ClickHouse `26.3.72.6` instance inside `./evals/storage/run_spike.sh` and passed **100% (30/30 checks)**. These counts, timings and sizes are preserved historical evidence, not results of the modified recovery harness or a claim that all later role/profile changes were exercised:

### Witness 01 — Tenant Isolation, Quotas & Layer 3 Hardening ([`witness_01_tenant_isolation.py`](../../evals/storage/witness_01_tenant_isolation.py)) — **13/13 PASS**

| Check | Result | Observed Evidence on `26.3.72.6` |
| --- | --- | --- |
| `fixture_project_ids_uint32_range` | PASS | Asserted positive `UInt32` fixtures `101`, `202`, `4294967295` (`2^32 - 1`). |
| `tenant_scoping_all_4_tables` | PASS | `bind_chat` & `bind_dash` see only their own project across `logs`, `events`, `template_counts_1m`, `event_counts_1m` (including `4294967295`). |
| `reject_missing_quota_key` | PASS | Rejected with `Code: 496 (QUOTA_REQUIRES_CLIENT_KEY)`. |
| `row_policy_uses_primary_key` | PASS | `EXPLAIN indexes = 1` confirms `PrimaryKey` folds predicate to `and((project_id in [1, +Inf)), (project_id in [101, 101]))`. |
| `reject_settings_tenant_override` | PASS | `SETTINGS SQL_bind_project = '202'` with `readonly=1` rejected: `Code: 164 (READONLY)`. |
| `reject_settings_limit_override` | PASS | `SETTINGS max_result_rows = 999999` rejected: `Code: 164 (READONLY)`. |
| `reject_missing_tenant_setting` | PASS | Omitting `SQL_bind_project` rejected: `Code: 115 (UNKNOWN_SETTING)`. |
| `reject_uint32_overflow_and_invalid_ids` | PASS | `4294967297` (`2^32 + 1`), `4294967296`, `-1`, `'abc'` rejected (`CANNOT_PARSE_TEXT`); `0` returns 0 rows. |
| `privilege_boundaries_enforced` | PASS | `INSERT`, `BACKUP`, `system.parts/users/query_log/processes`, `file()`, `url()`, `remote()`, `SET ROLE` all denied (`system.tables` & `numbers(10)` documented for Layer 2 AST block). |
| `sql_composition_isolation` | PASS | `UNION ALL`, nested subquery, CTE `WITH`, and `logs JOIN events` return exclusively project `101`. |
| `throw_on_unmatched_row_policies` | PASS | Unmatched role query throws `Code: 497 (ACCESS_DENIED)`. |
| `quota_keyed_by_client_key` | PASS | `system.quotas_usage` tracks separate buckets per `client_key` (`101`, `202`, `4294967295`, `0`). |
| `explain_ast_golden_nodes` | PASS | Verified exact `26.3.72.6` AST node names (`Set`, `TableIdentifier`, `Function`, `SelectWithUnionQuery (children 2)`). |

### Witness 02 — Column-Based TTL, Lightweight `UPDATE` & Hot/Cold Tiering ([`witness_02_ttl_and_tiering.py`](../../evals/storage/witness_02_ttl_and_tiering.py)) — **4/4 PASS**

| Check | Result | Observed Evidence on `26.3.72.6` |
| --- | --- | --- |
| `lightweight_update_retention_days` | PASS | In-place lightweight `UPDATE bind.logs SET retention_days = ...` upgraded project `303` (`7 -> 30`) and shortened project `404` (`15 -> 7`). |
| `logs_column_ttl_mixed_tenants_and_lightweight_update` | PASS | Mixed daily partition expired 10d Free row & shortened 10d->7d row on `MATERIALIZE TTL`, dropped 40d partition, and preserved 10d Paid, 6d upgraded-to-30d, and 1d fresh rows. |
| `ttl_only_drop_parts_1_hazard_verified` | PASS | Control table with `ttl_only_drop_parts = 1` retained expired 7d rows inside mixed 30d parts, proving `ttl_only_drop_parts = 0` is mandatory. |
| `events_ttl_delete_and_60d_cold_volume_move` | PASS | 75d Free row deleted, 420d row deleted, 75d Paid weekly part (`2026-09-07`) moved to `cold_disk` and remained queryable (`f01=250.0`), while 10d part (`2026-11-16`) stayed on `default` (hot). |

### Witness 03 — GA `text` Index & `set` Index ([`witness_03_text_index.py`](../../evals/storage/witness_03_text_index.py)) — **6/6 PASS**

| Check | Result | Granule Pruning (`EXPLAIN indexes = 1`) | Exact Match vs `use_skip_indexes = 0` |
| --- | --- | --- | --- |
| `indices_registered_and_materialized` | PASS | `idx_body_text` (`text`, `1.40 MB`) & `idx_template_id` (`set`, `298 B`) materialized | — |
| `hasToken_case_folded` | PASS | `1 / 20` granules | `3 == 3` |
| `hasAllTokens_array` | PASS | `1 / 20` granules | `3 == 3` |
| `hasAllTokens_string_auto_tokenized` | PASS | `1 / 20` granules | `3 == 3` |
| `hasAnyTokens_disjunction` | PASS | `1 / 20` granules | `3 == 3` |
| `set_index_template_id` | PASS | `4 / 20` granules | `3 == 3` |

### Witness 04 — Slot Columns vs `Map` Column Equivalence ([`witness_04_slot_vs_map_equiv.py`](../../evals/storage/witness_04_slot_vs_map_equiv.py), 1,000,000 rows, 5 typed fields) — **6/6 PASS**

- **Storage Size**: Typed slots `7,810,681 B` (**`7.81 B/row`**) vs `Map(LowCardinality(String), String)` `15,295,082 B` (**`15.30 B/row`**) — **`Map` is `1.96x` larger**.

| Query | Exact Match | Slot Median (ms) | Map Median (ms) | Speedup | Slot Bytes Read | Map Bytes Read | Read Reduction |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `q1_sum_avg_amount_by_day` | PASS (7 rows) | 41.32 | 209.05 | **5.06x** | 7,364,608 | 42,809,513 | **5.81x** |
| `q2_p95_latency_by_plan` | PASS (1 row) | 103.00 | 184.63 | **1.79x** | 6,860,656 | 40,777,897 | **5.94x** |
| `q3_compound_filter_revenue` | PASS (1 row) | 109.65 | 242.94 | **2.22x** | 11,947,600 | 40,777,897 | **3.41x** |
| `q4_single_numeric_field_scan` | PASS (1 row) | 112.33 | 187.93 | **1.67x** | 7,618,560 | 40,777,897 | **5.35x** |
| `q5_distinct_actors_filtered` | PASS (3 rows) | 57.29 | 183.45 | **3.20x** | 11,624,277 | 43,767,811 | **3.77x** |

### Witness 05 — Load Units vs Deduplicating `async_insert` ([`witness_05_ingest_strategy.py`](../../evals/storage/witness_05_ingest_strategy.py)) — **1/1 PASS**

| Strategy (40 segments × 250 rows = 10,000 rows) | Insert Requests | Parts Created | Median Latency | Replay Dedup Exact | Recommendation |
| --- | ---: | ---: | ---: | :---: | --- |
| **§6 Load Units** (5 chunks × 2,000 rows, `insert_deduplication_token`) | 5 | **5** | **218.1 ms** | PASS | **SHIP** |
| `async_insert=1, wait_for_async_insert=1, async_insert_deduplicate=1` | 40 | 40 | 682.1 ms | PASS | Reject for sequential single-shard loader |

---

## 5. Synthetic Load, Compression & §16 Cost-Model Input Comparison

### Dataset Summary (`SCALED_LOCAL_RUN`)

- **Primary Clean Run**: **`1.516 GB` raw (`5,200,000` rows, `291.45 B/line` average raw JSON)** across 20 positive `UInt32` projects (`1001..1020`), 30 days, 20 event types, 200 templates, 50% SDK `args` (`2,600,000` rows), 25% OTel `trace_id`/`span_id` (4 logs per trace), realistic per-event-type typed slots (6–8 populated slots/event). Load time: `404.04 s` (`12,870 rows/s`, `3.8 MB/s` on shared Docker Desktop VM); `event_counts_1m` worker rollup: `4.61 s`.
- **Additional High-Entropy Stress Calibration**: **`1.00 GB` raw (`3,300,000` rows, `302.96 B/line`)** with 100% unique random `trace_id`/`span_id` per row and 14 populated slots on every event row (recorded separately below to bound worst-case entropy sensitivity).

### Settled `system.parts` Storage Footprint (`1.516 GB` Raw Run After `OPTIMIZE TABLE ... FINAL`)

| Table | Rows | Parts | Uncompressed | Data Compressed | Secondary Indices | Total On Disk | On-Disk Ratio (vs 1.516 GB Raw) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `bind.logs` | 5,200,000 | 29 | 1,957.15 MB | 297.28 MB | 147.16 MB | **444.64 MB** | **3.41x** (`85.51 B/row`) |
| `bind.events` | 5,200,000 | 5 | 2,337.45 MB | 136.80 MB | 0 MB | **137.05 MB** | **11.06x** (`26.36 B/row`) |
| `bind.template_counts_1m` | 2,220,592 | 2 | 95.50 MB | 13.69 MB | 0 MB | **13.70 MB** | `2.63 B/raw line` |
| `bind.event_counts_1m` | 80,272 | 2 | 118.74 MB | 18.21 MB | 0 MB | **18.21 MB** | `3.50 B/raw line` |

### Skipping Indices & Loaded-Dataset Queries (`1.516 GB` Run)

- **`idx_body_text` (`text`, `lower(body)`)**: `147.05 MB` compressed (`157.38 MB` uncompressed, `4.35 KB` marks) = **`28.28 B/row`**.
- **`idx_template_id` (`set(1024)`)**: `110.77 KB` compressed (`276.58 KB` uncompressed).
- **Full-dataset rare needle search** (`hasAllTokens(lower(body), 'stripewebhooktimeout inv_spike_994210')`): Found all **`5 / 5`** planted needles in **`195.28 ms`**, pruning `29/29` parts down to **`1/29` parts** and `677/677` granules down to **`3/677` granules**.
- **Slot vs Map on loaded Project 1001 (`1,819,335` rows, exact same rowset & exact result match)**:
  - Storage: `events` slots `26.36 B/row` vs `_spike_events_map` `30.89 B/row`
  - Query (`GROUP BY plan`, `sum(amount_usd)`, `quantileExact(0.95)(latency_ms)`): slots **`40.75 ms`** (`3.75 MB` read) vs map **`74.72 ms`** (`17.55 MB` read) — **`1.83x` faster** and **`4.68x` fewer bytes read**.

### Top Per-Column Compressed Sizes (`system.parts_columns`, `1.516 GB` / `5.2M` Rows)

| `bind.logs` Column | Type | Compressed | B/row | `bind.events` Column | Type | Compressed | B/row |
| --- | --- | ---: | ---: | --- | --- | ---: | ---: |
| `body` | `String` (`ZSTD(3)`) | 149.31 MB | 28.71 | `actor` | `String` | 14.98 MB | 2.88 |
| `args` (50% populated) | `String` (`ZSTD(3)`) | 53.08 MB | 10.21 | `account` | `String` | 13.95 MB | 2.68 |
| `trace_id` (25% traced) | `String` | 15.16 MB | 2.91 | `s01` (`order_id`/`method`) | `String` | 12.57 MB | 2.42 |
| `attrs` | `Map(LowCard, String)` | 12.40 MB | 2.38 | `rec_seq` | `UInt64` (`Delta,ZSTD`) | 12.11 MB | 2.33 |
| `rec_seq` | `UInt64` (`Delta,ZSTD`) | 12.07 MB | 2.32 | `i01` (`latency_ms`) | `Nullable(Int64)` | 8.72 MB | 1.68 |
| `ts` | `DateTime64(9)` | 12.03 MB | 2.31 | `f01` (`amount_usd`) | `Nullable(Float64)` | 8.63 MB | 1.66 |
| `span_id` (25% traced) | `String` | 11.43 MB | 2.20 | `s04` (`region`) | `String` | 7.89 MB | 1.52 |
| `ingest_ts` | `DateTime64(3)` | 7.00 MB | 1.35 | `ts` + `ingest_ts` | `DateTime64(3)` | 14.77 MB | 2.84 |

### Comparison Against Plan §16 (`cost-model.mjs` Inputs — Read-Only, Not Modified)

| §16 Input Parameter | §16 Planning Value | 1.52 GB Mixed Run (5.2M rows, 25% traced, 6–8 slots) | 1.00 GB Stress Calibration (3.3M rows, 100% traced, 14 slots) | Witness 04 (1M rows, 5 slots) | Notes for §16 / Staging 100 GB Run |
| --- | ---: | ---: | ---: | ---: | --- |
| `RAW_BYTES_PER_LINE` | `250 B` | `291.45 B` | `302.96 B` | — | Envelope + verbose JSON/KV bodies |
| `LOGS_RATIO` (content excl. `rec_seq`, `args`, index) | `10.0x` (`25.0 B/row`) | **`6.53x`** (`44.62 B/row`) | `4.76x` (`63.65 B/row`) | — | Driven by `body` (`28.71 B`) + `trace_id`/`span_id` (`5.11 B` at 25% vs `24.54 B` at 100%) + unique `order_id` tokens |
| `LOGS_ID_BYTES` (`rec_seq`) | `1.0 B/row` | **`2.32 B/row`** | `2.16 B/row` | — | Higher due to concurrent 4-worker batch interleaving across days; single-shard sequential loader compresses tighter |
| `ARGS_BYTES_PER_RECORD` (at 50% SDK share) | `11.4 B/SDK rec` | **`20.42 B/SDK rec`** (`10.21 B/all`) | `19.09 B/SDK rec` | — | Includes unique `order_id` + `actor` + `account` repeated inside JSON `args` |
| `TEXT_INDEX_OVERHEAD` (`idx_body_text` / `logs` content) | `0.30` (30%) | **`0.633`** (`28.28 B/row`) | `0.547` (`34.86 B/row`) | — | **Key finding**: unique per-row tokens (`ord_...`, `usr_...`) bloat inverted postings to ~98% of compressed `body` size |
| `EVENTS_CONTENT_RATIO` (content excl. `rec_seq`, `ingest_ts`, `gen`) | `22.0x` (`11.4 B/row`; 45x stretch) | **`12.92x`** (`22.56 B/row`) | `9.43x` (`32.12 B/row`) | **`~32.0x`** (`7.81 B/row` total) | Strongly governed by unique IDs (`order_id`, 50k `actor`, 2.5k `account`) and `Float64` mantissa entropy |
| `EVENTS_ID_BYTES` (`rec_seq` + `ingest_ts`) | `2.0 B/row` | **`3.75 B/row`** | `3.73 B/row` | — | Drops when sorted strictly per single-shard stream |
| `EVENTS_GEN_BYTES` (`gen`) | `0.10 B/row` | **`0.001 B/row`** | `0.001 B/row` | — | Negligible (constant `0` compresses to ~0) |
| `ROLLUP_TOTAL_BYTES_PER_LINE` | `1.55 B/line` | **`6.14 B/line`** (`2.63` + `3.50`) | `6.34 B/line` | — | **Scale effect**: at 1.52 GB over 30 days, each 1m bucket has ~2.3 logs (`actors_hll` = `223.7 B/bucket`); density at 100 GB (~65x rows/bucket) will reduce per-line rollup bytes sharply |

> **Flag for Cost Model Owner (not edited here)**:
> 1. **`idx_body_text` size (`~28 B/row`, 63% of `logs` content)** is roughly double §16's 30% assumption when logs carry high-cardinality IDs inside `body`. On the 100 GB staging run, measure whether `idx_body_text` stabilizes or needs posting-list tuning / `bloom_filter` fallback for ID-heavy traffic.
> 2. **High-entropy `trace_id`/`span_id`** adds `24.5 B/row` if 100% unique per line (`5.1 B/row` at 25% traced). Keep `trace_id`/`span_id` empty when untraced.
> 3. **`events` compression**: Typical 5-field structured events hit `7.81 B/row` (`~32x`, beating §16's `22x` planning floor), whereas high-cardinality 6–8-slot events with per-row `order_id` + `actor` + `account` + `Float64` hit `22.56 B/row` (`12.9x`). Whether production `events` approaches §16's `22x` or `45x` target will depend on real customer field cardinality and should be re-checked on the 100 GB staging run (and real pilot logs).
> 4. **`event_counts_1m` schema alignment**: `20261126000004_create_event_counts_1m.sql` implements §6's 4-column key `(project_id, event_id, env, minute)`. Note that §16 prose still mentions an older `0.3 B` surcharge for `template_id`/`parser_version`/`gen` in `event_counts_1m`.

---

## 6. Remaining Gaps & Follow-Up

1. **Full `100 GB` Staging Run**: Execute `./evals/storage/run_spike.sh --execute --raw-gb 100 --map-max-gb 1.0 --out-dir /var/tmp/bind-storage-100gb` on a staging OVHcloud Rise-5 node (NVMe + 64 GiB RAM) once `T0.4.2`/`T0.4.3` provision staging, to confirm settled `100 GB` compression ratios, rollup density scaling, and peak merge RAM/IO.
2. **R2 Cold Volume Validation (`T0.3.12`)**: This spike verified `hot_cold` move TTL and cold reads against a local cold disk. Object-storage disk behavior on Cloudflare R2 (`us` jurisdiction), read-cache sizing, `APPLY DELETED MASK`, and Class A/B request counts remain owned by `T0.3.12`.
3. **Cost Model Update**: After the `100 GB` staging run and `T0.3.12` report, reconcile `docs/plan/cost-model.mjs` and `docs/plan/16-cost-model-pricing.md` (untouched by this spike).


---

## 7. Recovery Harness Changes & Offline Evidence (2026-12-01)

The historical generator, five functional witnesses, Keeper configuration, canonical table/rollup names and real migration role/profile path remain in use. The alternatives under `.audit/storage-alternative/` were not used as schema or tenant-policy authority.

- **Safe default:** both `run_spike.sh` and the Go benchmark default to a plan. They never start Docker, contact ClickHouse, generate payloads or write benchmark results in that mode; the shell runner invokes the local stdlib-only Go module with toolchain/dependency downloads disabled. It also enumerates the actual canonical SQL files. Execution needs explicit `--execute` plus `--raw-gb` (or shell `--skip-bench`); the direct benchmark accepts only a disposable loopback HTTP endpoint. Running against an existing database is destructive; use the runner's dedicated disposable Compose instance, not production or a port-forward. Use a new output directory/path so a failed run cannot be mistaken for earlier success.
- **Bounds:** estimated raw target **0.0003–100 decimal GB**, batch size **1,005–100,000 rows**, workers **1–8**, map target **0–1 GB** (0 skips); at most 400 million planned rows per base table. Target sizing uses the historical `291.45 B/line` estimate, rounds up to a complete batch, and reduces a single tiny batch to its planned row count. The actual fixture byte estimate and exact body-plus-args and rollup counts are reported separately; the estimated volume is not a serialization-level wire measurement. The offline full plan has **343,200,000 rows**, **3,432 batches**, **3,431,120 comparator rows maximum**, and an estimated **42 GiB** peak disk requirement before the 25 GiB reserve. The shell checks disk before starting Docker for a benchmark; the benchmark checks again before connecting. Disk estimates are guardrails for local host space, not measured Docker VM capacity or a guarantee. Individual Go HTTP requests are bounded to 30 minutes and the load phase to 24 hours.
- **UTC fixture date:** the historical run used **2026-11-26** and the generator's original relative paid/free day distribution and deterministic per-batch xorshift seed. The runner now records `--anchor-utc YYYY-MM-DD` (defaults to current UTC date) and passes that day into dated witnesses. Historical dates can be planned offline; execution requires current UTC day (the Go benchmark also checks the server date), avoiding immediate TTL expiry on later reruns. The dedicated TTL witness still uses real relative ages and validates canonical lightweight updates and local hot/cold movement.
- **Identical comparison slice:** the loaded benchmark creates a disposable typed-slot clone of canonical `events`, selects project 1001 once with `ORDER BY rec_seq LIMIT <cap>`, and copies precisely that slice into the map comparator. Both tables are optimized and measured independently. Counts and a multiset difference on `rec_seq` must agree; the comparison fails on mismatched results even when the cap binds. Map casts preserve NULLs. Per-query samples carry response-correlated IDs, result rows, elapsed times and read counts; the median time and bytes read come from the same timed sample. No speed threshold is inferred from prior measurements.
- **Failure and text checks:** the load producer and outstanding requests cancel immediately on first worker failure; workers are joined before returning, and partial loads cannot yield a successful report. Warmups and every timed slot/map result must agree. Indexed and full-scan text queries compare deterministic needle record identities, not just counts. Query IDs identify their individual responses; mismatched IDs or explicit exception responses fail measurement. The row-policy and TTL witness contracts were not replaced or weakened.

### New verification (offline; no live database)

```bash
(cd evals/storage/bench && GOTOOLCHAIN=local GOWORK=off GOPROXY=off GOSUMDB=off go test -race -count=1 ./...)
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s evals/storage -p test_recovery.py -v
bash -n evals/storage/run_spike.sh
```

**PASS (recovery, offline only):** Linux x86_64, Go 1.26.4; 10 top-level Go tests (race detector enabled), 7 Python tests, and shell syntax check. The scoped checks exercise planning/invalid bounds, deterministic fixture accounting, one- and multiple-worker failure cancellation, cap/row-identity checks, response correlation and median-sample selection without network calls. The offline plan test uses a Docker sentinel and a nonexistent output path. All **52 canonical SQL files** were also compared byte-for-byte with `6459afa` using read-only Git object access.

**Recovery status:** historical scaled calibration preserved; offline harness checks only. **100 GB/live ClickHouse rerun and live R2 remain pending.** New SQL behavior (including capped comparison clone/queries), real migration replays, and performance measurements must be checked on the pinned ClickHouse instance during the authorized staging run.

### Hosted bounded fixture preflight

The [first current hosted attempt](https://github.com/snowdamiz/bind/actions/runs/46722664184/job/142912009050) stopped before ClickHouse execution: 10.73 GiB available, 2.00 GiB projected peak, 25 GiB minimum remaining. The disposable 0.01 GB CI fixture now explicitly requests a 5 GiB remaining reserve; both disk guards stay enabled, and the normal 100 GB benchmark retains its 25 GiB default. This is a runner-capacity adjustment, not a live storage acceptance result.

The [next hosted attempt](https://github.com/snowdamiz/bind/actions/runs/46790644287/job/143151911313) passed both canonical migration-history passes and all five witnesses, loaded 40,000 synthetic rows per base table, populated the event rollup and reached the compression guard after `OPTIMIZE ... FINAL`. It failed with a generic missing-metrics message; no measured metric values or part formats were logged. The source-level diagnosis is that daily log partitions at this scale are likely Compact, which do not expose per-column sizes through `system.parts_columns` ([ClickHouse documentation](https://clickhouse.com/docs/knowledgebase/count-parts-by-type)). The exact failing metrics remain unobserved.

The proposed bounded qualification explicitly opts into `--bounded-wide-parts` (only a target at or below 0.01 decimal GB and no more than 40,000 planned rows; rejected above either bound). On the disposable benchmark instance, **after** canonical migrations and the five unchanged witnesses and **before** inserting the benchmark data, this mode configures the four measurement tables to write Wide parts. Both physical comparator tables use the same format. This is a bounded instrumentation choice: Wide parts expose actual per-column sizes, but their storage and latency are not representative of a canonical-default small-part workload. The report labels the mode and records active part-format counts; the bounded run rejects non-Wide measurement parts as well as any non-positive originally required metric. On metric failure the harness logs all nine guard inputs and the correlated system-table metric responses. It does not estimate missing bytes, resize the fixture, or skip the comparator, index or rollup measurements.

The canonical migration files, their real replay, witness behavior, row-count/rollup accounting, indexed/full-scan identity checks, binding comparator cap and exact result checks, disk settings and normal 100 GB execution are unchanged. The default is still the canonical physical layout (no Wide override); never use the bounded-mode disposable instance for a full-scale measurement. **New bounded-mode live qualification remains pending.** A successful bounded run would not complete the full 100 GB or live R2 gates.

### Replica clone correction and bounded local live receipt (2026-12-02)

The [hosted bounded run at `c1bc819`](https://github.com/snowdamiz/bind/actions/runs/46794685491/job/143165735213) reached comparison creation and failed with ClickHouse code 253 (`REPLICA_ALREADY_EXISTS`). The original `CREATE TABLE ... AS bind.events` copies the already-expanded Keeper table path. Local reproduction against pinned ClickHouse 26.3.72.6 gave the exact same error for `/clickhouse/tables/01/bind/events/replicas/replica01`. A second negative control, `CREATE TABLE ... AS bind.events ENGINE = ReplicatedMergeTree`, created a distinct path but its `SHOW CREATE TABLE` silently omitted the canonical TTL, storage policy and other table settings.

The Go benchmark now reads the realized canonical `SHOW CREATE TABLE bind.events FORMAT TSVRaw`, keeps its column types/codecs, partition and ordering keys, TTL and settings, and regenerates the replica arguments through the configured table-name-dependent defaults. The map replaces only the typed-field block; both comparison tables inherit the same physical storage clauses (including any explicitly bounded Wide settings). The benchmark reads back both definitions and requires three distinct Keeper paths before loading either comparison table. It synchronously drops both scratch tables on success or error, and treats cleanup failure as a benchmark failure. No migration, functional witness, acceptance predicate, full-scale disk requirement, or CI workflow was changed.

**PASS — bounded direct benchmark only.** Local Apple Silicon host; isolated Compose project `bind49-clone-3d3d5f49`, temporary volume and ephemeral localhost HTTP port 55350, image pinned by the existing digest, container capped at 2 CPUs and 1.5 GiB RAM. All 28 existing ClickHouse SQL migrations applied in order twice via `apply_migrations.sh`; this is not a new run of the PostgreSQL-backed canonical migration history gate or the five functional witnesses.

```bash
# With the loopback port of the disposable, migrated instance (not a live DB):
(cd evals/storage/bench && GOTOOLCHAIN=local GOWORK=off GOPROXY=off GOSUMDB=off \
  go run . --execute --url "http://127.0.0.1:${PORT}" --raw-gb 0.01 \
  --map-max-gb 0.002 --workers 2 --batch-rows 10000 --bounded-wide-parts \
  --out-json "${FRESH_RECEIPT_PATH}")
```

Raw machine-generated [bounded measurement receipt](storage-replica-clone-bounded-2026-12-02.json) (SHA-256 `99ef298d626745e10cec39005649ded5d0514d017d6e9be43a43734fff40f55c`):

- 40,000 logs and events each; 11,660,249 estimated raw bytes; all nine required positive compression/index/rollup metrics present, both rollups accounted for 40,000 records/events. All active measurement parts were Wide.
- Indexed and scan queries returned exactly the five expected needle IDs. `EXPLAIN` named `idx_body_text`; indexed query read 8,192 rows / 1,503,136 bytes versus scan 40,000 rows / 7,240,797 bytes; the index occupied 2,292,457 compressed bytes.
- Project 1001 contained 14,033 events; the 6,862-row cap bound. Both physical tables contained 6,862 rows with an empty multiset difference on `rec_seq`. Both had zero active non-Wide parts. All four query result pairs (one warmup, three timed) matched, with five groups totaling 333 qualifying rows.
- Slots: 195,799 on-disk bytes, 64,839 read bytes in each measured query. Map: 225,815 on-disk bytes, 110,227 read bytes in each measured query. Both read 6,862 rows in every sample. Median timed wall times: slots 8.009 ms (5.836–15.673 ms), map 7.442 ms (6.774–9.290 ms). **Inconclusive for relative latency:** a single bounded Wide fixture on a shared busy machine, not a production-scale performance comparison.
- The realized definitions matched the canonical storage contract, with the explicit bounded Wide override, and `system.replicas` had three distinct Keeper paths. After completion `system.tables`, `system.replicas` and the parent Keeper directory contained only the canonical `events` entry of the three compared names; the isolated container, network and named volume were subsequently removed.
- Go race tests (including DDL preservation and partial-create cleanup), all seven Python offline recovery tests, and shell syntax validation passed.

**Outstanding:** fresh hosted bounded qualification of the corrected head (including canonical migration history and all five witnesses), fresh independent Sol review, and remaining repository checks. The 100 GB run was not started: free host disk fell to 82.57 GiB at execution, the Docker VM had about 7.75 GiB RAM shared with several other active jobs, and safe full-scale capacity was not demonstrated. T0.3.8's 100 GB acceptance and T0.3.12's live R2 acceptance remain open. The local cold-disk fixture and bounded Wide measurements do not qualify either.

### Combined qualification: PostgreSQL role prerequisite (2026-12-02)

[Combined hosted run 46818725376, job 143246789381](https://github.com/snowdamiz/bind/actions/runs/46818725376/job/143246789381) failed before ClickHouse migration on the snapshot-read migration's explicit grant to `bind_loader`. The [parent migration gate](registry-snapshot.md) documents the provisioning prerequisite. The preceding registry migration also conditionally grants table access to existing runtime roles, so creating only the loader role after that migration would be insufficient.

The storage workflow now applies [the disposable PostgreSQL bootstrap](../../evals/storage/bootstrap_postgres.sql) **before** either canonical migration pass. It matches the seven roles in the parent snapshot fixture; none is a superuser or has role creation, database creation, replication, or RLS bypass privileges. The isolated `bind_storage` database is owned by `bind_migrator`, which runs both migrations instead of the bootstrapping superuser. Only the migrator needs the disposable password. No schema file, canonical migration runner, ClickHouse witness, or storage benchmark acceptance bound changed.

For a local `--canonical-migrate` run, first provision the roles in a fresh disposable cluster and set `DATABASE_URL` to its `bind_migrator`-owned database. The workflow's fixture is intentionally not for existing or production databases. The general [migration instructions](../../scripts/migrate.md) assume pre-provisioned databases and roles; production provisioning of the actual restricted service identities is separate from this storage task.

**PASS — focused canonical migration integration:** on Darwin arm64, disposable containers from the same pinned PostgreSQL 18.7 and ClickHouse 26.3.72.6 images, capped at 512 MiB and 1536 MiB RAM respectively, with ephemeral loopback ports. Applied the exact bootstrap using `psql -X -w -v ON_ERROR_STOP=1 -v migrator_password=bind-disposable -f evals/storage/bootstrap_postgres.sql` against the fresh cluster's administrative database. Ran the real `make migrate` twice as `bind_migrator` against the two isolated databases.

- All seven PostgreSQL pairs and all 28 ClickHouse migrations applied; both migration histories were byte-identical on replay (7 PostgreSQL rows and 56 ClickHouse phase rows).
- PostgreSQL catalogs confirmed the seven restricted role attributes and no role memberships, the loader's table SELECT and snapshot-function EXECUTE privileges, API and worker conditional SELECT grants, no loader INSERT on project snapshots, no API EXECUTE on the loader function, forced RLS and migrator ownership on the snapshot table, and SECURITY INVOKER on the function.
- Go race tests, all seven Python offline recovery tests, and runner shell syntax passed. The isolated containers and their volumes were removed.

This focused rerun did not execute the five witnesses or the bounded benchmark again. Fresh combined hosted qualification and independent review of this CI change remain required; the 100 GB and live R2 gates remain pending.
