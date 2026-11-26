# Storage research fact sheet

Researched 2026-11-26. Status column: **V** = verified (read on the source page this session), **U** = unverified (memory or secondary source), **C** = my arithmetic on verified inputs. Latest ClickHouse releases on the day: `v26.11.3.10-stable`, `v26.3.72.6-lts` (V, https://api.github.com/repos/ClickHouse/ClickHouse/releases).

Source keys used below:

| Key | URL |
|---|---|
| JSON | https://clickhouse.com/docs/sql-reference/data-types/newjson |
| JSONBP | https://clickhouse.com/docs/best-practices/use-json-where-appropriate |
| OBS | https://clickhouse.com/docs/use-cases/observability/schema-design |
| OTELSQL | https://raw.githubusercontent.com/open-telemetry/opentelemetry-collector-contrib/main/exporter/clickhouseexporter/internal/sqltemplates/logs_table.sql |
| OTELJSON | https://raw.githubusercontent.com/open-telemetry/opentelemetry-collector-contrib/main/exporter/clickhouseexporter/internal/sqltemplates/logs_json_table.sql |
| OTELREADME | https://raw.githubusercontent.com/open-telemetry/opentelemetry-collector-contrib/main/exporter/clickhouseexporter/README.md |
| CSTACK | https://clickhouse.com/docs/use-cases/observability/clickstack/ingesting-data/schemas |
| TEXT | https://clickhouse.com/docs/engines/table-engines/mergetree-family/textindexes |
| PRICE | https://clickhouse.com/pricing |
| MT | https://clickhouse.com/docs/cloud/bestpractices/multi-tenancy |
| OTELINT | https://clickhouse.com/docs/guides/use-cases/observability/build-your-own/integrating-opentelemetry |

## 1. Attribute storage

| Fact | St | Source |
|---|---|---|
| Native `JSON` type is production-ready in open-source ClickHouse from **25.3**. Not recommended in production before that. | V | JSON |
| `max_dynamic_paths` default **1024**. Docs advise at most 10,000 on local disk and **1024 on remote (object) storage**. Best-practices page says "keep it below 10,000". | V | JSON, JSONBP |
| `max_dynamic_types` default 32, range 1 to 255. | V | JSON |
| Paths beyond the limit go to a "shared data" structure. Still readable as sub-columns, less efficiently. Serialization modes: `map`, `map_with_buckets`, `advanced`, `advanced_chunked` (`object_shared_data_serialization_version`). | V | JSON |
| Typed path hints: `JSON(max_dynamic_paths=N, some.path Type, SKIP path, SKIP REGEXP '...')`. A hinted path is stored like an ordinary column. | V | JSON, JSONBP |
| Costs stated by ClickHouse: slower inserts than `String`, slower whole-object reads, storage overhead. `null` and absent key are the same. Dotted keys become nested unless `json_type_escape_dots_in_keys` (25.8+). | V | JSON |
| Changing `max_dynamic_paths` on existing data via `MODIFY COLUMN` starts a heavy mutation. `enable_json_lazy_type_hints` adds hints as metadata only, with query-time conversion cost. | V | JSON |
| Guidance: use `JSON` only when structure is dynamic and you query specific paths. Known structure goes in normal columns. Opaque blobs go in `String`. JSON is "faster than Map or parsing strings for field-level queries". | V | JSONBP |
| Map caveat: "when querying a subkey of a Map type, the entire parent column is loaded". Frequently queried keys should be promoted to a root column (`MATERIALIZED`). | V | OBS |
| OTel exporter default `otel_logs` uses `Map(LowCardinality(String), String)` for `ResourceAttributes`, `ScopeAttributes`, `LogAttributes`. A JSON variant exists behind `json: true`, labelled "Experimental JSON support", "ClickHouse v25+ is recommended". | V | OTELSQL, OTELREADME |
| ClickStack / HyperDX `otel_logs` also uses `Map(LowCardinality(String), String)`, with materialized columns for k8s attributes and `text` indexes. | V | CSTACK |
| ClickStack JSON-type support status (beta or GA) | not found | Searched CSTACK page only. It does not mention JSON. |

Default `otel_logs` DDL in the OTel exporter (V, OTELSQL, verbatim excerpts):

```sql
`Timestamp` DateTime64(9) CODEC(Delta(8), ZSTD(3)),
`Body` String CODEC(ZSTD(3)),
`LogAttributes` Map(LowCardinality(String), String) CODEC(ZSTD(3)),
-- default branch (no full-text search):
INDEX idx_trace_id TraceId TYPE bloom_filter(0.001) GRANULARITY 1,
INDEX idx_res_attr_key mapKeys(ResourceAttributes) TYPE bloom_filter(0.01) GRANULARITY 1,
INDEX idx_res_attr_value mapValues(ResourceAttributes) TYPE bloom_filter(0.01) GRANULARITY 1,
INDEX idx_log_attr_key mapKeys(LogAttributes) TYPE bloom_filter(0.01) GRANULARITY 1,
INDEX idx_log_attr_value mapValues(LogAttributes) TYPE bloom_filter(0.01) GRANULARITY 1,
INDEX idx_lower_body lower(Body) TYPE tokenbf_v1(32768, 3, 0) GRANULARITY 8,
INDEX idx_event_name EventName TYPE bloom_filter(0.01) GRANULARITY 1
-- HasFullTextSearch branch:
INDEX idx_log_attr_key mapKeys(LogAttributes) TYPE text(tokenizer = 'array'),
INDEX idx_lower_body lower(Body) TYPE text(tokenizer = 'splitByNonAlpha')
) ENGINE = {{.Engine}}
PARTITION BY toDate(Timestamp)
ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp)
{{.TTL}}
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1
```

Same scope indexes exist for `ScopeAttributes`. All string columns use `CODEC(ZSTD(3))`. The JSON variant adds `PRIMARY KEY (toStartOfFiveMinutes(Timestamp), ServiceName)` and `*AttributesKeys Array(LowCardinality(String))` columns with bloom filters (V, OTELJSON). The exporter README says to set `create_schema: false` and manage DDL yourself in production (V, OTELREADME). The ClickHouse docs page shows an older ordering key `(ServiceName, SeverityText, toUnixTimestamp(Timestamp), TraceId)` (V, OBS). The two sources disagree, and the repo is the current one.

## 2. Typed values per template

| Option | Published guidance or limit | St | Source |
|---|---|---|---|
| `JSON` with typed path hints | Hinted paths behave as real columns. Unhinted paths cap at `max_dynamic_paths` (1024 advised on object storage), overflow goes to shared data. | V | JSON |
| `Dynamic` | `max_types` default 32, range 0 to 254. Overflow types stored together in binary shared form. Not allowed in `ORDER BY` / `GROUP BY` keys unless `allow_suspicious_types_in_order_by` / `_group_by`. GA version not stated on the page. | V | https://clickhouse.com/docs/sql-reference/data-types/dynamic |
| `Variant(T1, T2, ...)` | Read one type as sub-column `col.T`. No `Nullable` or nested `Variant` members. Similar types (`UInt32`, `Int64`) discouraged. Same key restriction as Dynamic. GA version and max variant count not stated on the page. | V | https://clickhouse.com/docs/sql-reference/data-types/variant |
| One shared table, `TemplateNumber` + `Map(LowCardinality(String), String)` | ClickHouse's own log-clustering experiment: 22x compression, versus 18 to 19x for raw logs. | V | https://clickhouse.com/blog/improve-compression-log-clustering |
| One table per service with typed columns, `ORDER BY (TemplateNumber, ...)` | Same experiment: 45x. Body rebuilt at query time by an `ALIAS` column. 269M rows. Post calls the work "exploratory". About 0.03% of lines unparsed. | V | same |
| One table per template or tenant | Multi-tenancy guide: separate tables "doesn't scale for 1000s of tenants". Same part and metadata pressure applies to tables per template (my inference). | V / inference | MT |
| Parallel arrays (`keys Array`, `values Array`) | No current ClickHouse guidance found. | not found | Searched OBS, JSONBP. |
| One wide table with sparse columns | No numeric column limit found in the pages read. | not found | Searched OBS, JSONBP, JSON. |

## 3. Compression, cost, text search

| Dataset | Uncompressed | On disk | Ratio | Bytes/row on disk | St | Source |
|---|---|---|---|---|---|---|
| ClickHouse LogHouse (mixed production logs, 2026-06-30) | 431 PiB, 1.59e15 rows | 27 PiB | ~16x | ~19 (C), ~305 raw (C) | V | https://clickhouse.com/blog/a-quadrillion-rows-across-the-three-cloud-scaling-loghouse |
| OTel exporter performance guide | 20 TB/day | 1.8 to 2.85 TB | 7 to 11x | n/a | V | OTELREADME |
| nginx access log, one `String` column, ZSTD(1) | 20 GB, 66.7M rows | 575.62 MiB | 35x | 9.04 (C) | V | https://clickhouse.com/blog/log-compression-170x |
| nginx, typed columns + codecs, no sort | same | 218.42 MiB | 92x | 3.43 (C) | V | same |
| nginx, typed + sorted by non-time columns | same | 109.12 MiB | 178x | 1.78 (C) | V | same |
| nginx, typed + sorted by day first | same | 380.82 MiB | ~50x | 6.04 (C) | V | same |

Read this as: time-first ordering costs roughly 3.5x in compression against the best-case sort. Plan with 7 to 16x for mixed logs. Storage cost per raw GB-month in ClickHouse Cloud at $25.30/TB (AWS us-east-1): $0.0036 at 7x, $0.0016 at 16x (C, inputs from PRICE and the rows above). The pricing calculator itself assumes 10x (V, PRICE).

| Text search option | Status | St | Source |
|---|---|---|---|
| `text` index (inverted, full-text) | **GA in 26.2 and newer.** Tokenizers include `splitByNonAlpha`, `ngrams`, `sparseGrams`, `array`, `keyValuePairs`. Used by `hasToken`, `hasAnyTokens`, `hasAllTokens`, `LIKE`, `=`, `IN`, map functions. Works on `Map` via `mapKeys`/`mapValues` or `keyValuePairs`, and on JSON sub-columns. Phrase search is still experimental (`allow_experimental_text_index_phrase_search`). Index covers the whole part. No index-size figure published. | V | TEXT |
| `tokenbf_v1`, `ngrambf_v1` | "no longer recommended for full text search". Bloom filters "can also be expensive at insert and merge time". Default-schema secondary indices called "generally ineffective". | V | OBS |
| OTel exporter | Uses `text` indexes when `HasFullTextSearch` is set, bloom filters otherwise. Profiles table requires ClickHouse 26.2+. | V | OTELSQL, OTELREADME |

## 4. Changing history

| Mechanism | Mechanics and cost | St | Source |
|---|---|---|---|
| `ALTER TABLE ... UPDATE` (mutation) | Rewrites every affected part. "even a minor change (such as updating a single row) may result in large-scale rewrites". Cannot be rolled back, survives restarts, cancel with `KILL MUTATION`. Docs advise avoiding "frequent or large-scale mutations". Suited to bulk updates that rewrite whole columns. | V | https://clickhouse.com/docs/best-practices/avoid-mutations , https://clickhouse.com/docs/sql-reference/statements/update |
| Lightweight `UPDATE` (patch parts) | Needs `enable_block_number_column` and `enable_block_offset_column`. "designed to update small amounts of rows", up to about 10% of the table. Latency comparable to `INSERT SELECT`. ~40 bytes uncompressed overhead per updated row. Cannot update primary-key or partition-key columns. Skip indexes and projections are not used while patches exist. GA status not stated on the page. | V | https://clickhouse.com/docs/sql-reference/statements/update |
| Lightweight `DELETE` | Sets hidden `_row_exists`. Affected parts rewritten for that column, others hard-linked. Physical removal only at a later merge. Disabled by default on tables with projections (`lightweight_mutation_projection_mode`). | V | https://clickhouse.com/docs/sql-reference/statements/delete |
| `REPLACE PARTITION ... FROM` | Copies the partition from the source table and replaces it in the target. "The operation is atomic." Source keeps its data. Needs same structure, partition key, `ORDER BY`, primary key and storage policy. Target must have all source indices and projections. | V | https://clickhouse.com/docs/sql-reference/statements/alter/partition |
| `MOVE PARTITION TO TABLE`, `ATTACH PARTITION FROM`, `DROP PARTITION` | Same structural conditions. `DROP PARTITION` deletes on all replicas. | V | same |
| `EXCHANGE TABLES` | Atomic swap of two tables. Not read this session. | U | https://clickhouse.com/docs/sql-reference/statements/exchange |
| Materialized views | Run at insert time on new blocks only. They do not re-parse existing rows. Backfill needs an explicit `INSERT SELECT`. Not read this session. | U | https://clickhouse.com/docs/materialized-view/incremental-materialized-view |

Recommended way to rewrite a subset of rows: ClickHouse publishes no single ranked answer. The pages read point one way. Small subset (under ~10% of rows, non-key columns): lightweight `UPDATE`. Large or key-changing rewrite: `INSERT SELECT` re-parsed rows into a staging table with identical structure, then `REPLACE PARTITION` per partition. That path is atomic per partition, restartable, and leaves the original intact until the swap. This ranking is my inference from the verified rows above. A re-parse that changes a column in the ordering key cannot use an in-place update at all (V, update page).

Design consequence: the partition key bounds the smallest unit you can swap. Daily partitions (`toDate(Timestamp)`) make a re-parse of one template rewrite every tenant's data for those days.

## 5. Retention

| Fact | St | Source |
|---|---|---|
| Table TTL: `TTL timestamp + INTERVAL 12 HOUR`. Applied only during merges. `merge_with_ttl_timeout` default 14400 s. | V | https://clickhouse.com/docs/guides/developer/ttl |
| Conditional TTL, several rules per table: `TTL time + INTERVAL 1 MONTH DELETE WHERE event != 'error', time + INTERVAL 6 MONTH DELETE WHERE event = 'error'`. This is the mechanism for retention classes inside a shared table. | V | same |
| Partition by the TTL date field so whole partitions drop. Daily partitions for TTLs of days or weeks, monthly for months or years. | V | same |
| `ttl_only_drop_parts = 1` is set in the OTel exporter and ClickStack schemas. | V | OTELSQL, CSTACK |
| Tiered storage with `TTL ... TO VOLUME` / `TO DISK` is **not supported in ClickHouse Cloud**. Cloud already stores data on object storage. Self-managed supports it via storage policies. | V | same TTL page |
| Per-tenant retention in a shared table: no dedicated ClickHouse guide found. | not found | Searched MT, TTL guide. |

Workable patterns from the verified pieces (my inference): (a) a small set of retention classes, one table per class, each with its own TTL, tenant routed at insert; (b) a `retention_days` column and `TTL Timestamp + toIntervalDay(retention_days)`, which rewrites parts and defeats `ttl_only_drop_parts`; (c) retention class in the partition key so drops stay whole-part. Option (b)'s exact behaviour is unverified.

## 6. Multi-tenancy and safe LLM SQL

| Fact | St | Source |
|---|---|---|
| Shared table: "We recommend this approach as this is the simplest to manage." Scales to "potentially millions" of tenants. Tenant field "should be included in the primary key", example `ORDER BY (tenant_id, timestamp)`. | V | MT |
| Separate tables or databases per tenant: for differing schemas or a few very large tenants. "doesn't scale for 1000s of tenants". | V | MT |
| Separate services per tenant: for data residency or strict isolation, with per-service overhead. Warehouses (compute-compute separation) can give a tenant its own compute over shared storage, with a cap on combined replicas. | V | MT |
| Row policies: `CREATE ROW POLICY name ON db.t USING tenant_id = '...' AS PERMISSIVE\|RESTRICTIVE TO role`. Permissive combine with OR, restrictive with AND. | V | https://clickhouse.com/docs/sql-reference/statements/create/row-policy |
| Row policy warnings: "make sense only for users with readonly access". A user with no matching policy sees all rows unless `throw_on_unmatched_row_policies` is on. Keep `serialize_query_plan = 0`. Policies do not hide `read_rows` progress counts. | V | same, https://clickhouse.com/docs/operations/access-rights |
| `readonly = 1`: reads only, no `SET`. `readonly = 2`: also allows `SET`, temp tables and `RESTORE`. Use settings constraints to pin limits. `BACKUP` is not blocked by `readonly`. | V | https://clickhouse.com/docs/operations/settings/permissions-for-queries |
| Quotas: `CREATE QUOTA q KEYED BY client_key FOR INTERVAL 1 hour MAX queries = N, read_rows = N, read_bytes = N, execution_time = N, result_rows = N TO role`. Keys include `user_name`, `client_key`, `ip_address`. | V | https://clickhouse.com/docs/sql-reference/statements/create/quota |
| Per-query limits exist: `max_execution_time`, `max_rows_to_read`, `max_bytes_to_read`, `max_memory_usage`, `max_result_rows`, `max_result_bytes`, `max_rows_to_group_by`, `max_ast_depth`, `max_ast_elements`, with `*_overflow_mode` default `throw`. Defaults not listed on the page. Limits are checked per processed block, so a query can overshoot. | V | https://clickhouse.com/docs/operations/settings/query-complexity |
| Passing the tenant through a custom setting read by the policy (`getSetting('SQL_tenant')`), or one DB user per tenant | U | Common pattern, not read this session. |

OTel README caveat for shared tables (V, OTELREADME): filtering a shared table by a resource attribute that is not in the ordering key still reads granules holding other values' rows.

## 7. Ingest

| Fact | St | Source |
|---|---|---|
| Sync inserts: "at least 1,000 rows, and ideally between 10,000–100,000 rows" per insert, about one insert per second. | V | https://clickhouse.com/docs/best-practices/selecting-an-insert-strategy |
| Async inserts: "Our strong recommendation is to use `async_insert=1,wait_for_async_insert=1`". `wait_for_async_insert=0` acknowledges before flush and is called "very risky". | V | same, https://clickhouse.com/docs/optimize/asynchronous-inserts |
| Flush triggers: `async_insert_max_data_size` 100 MiB, `async_insert_busy_timeout_max_ms` 200 ms (1000 ms on Cloud), `async_insert_max_query_number` 450. Adaptive timeout on since 24.2. | V | https://clickhouse.com/docs/optimize/asynchronous-inserts |
| Since 26.2 async inserts deduplicate too (`deduplicate_insert`, default `enable`). Plain `MergeTree` needs `non_replicated_deduplication_window` > 0. Retries are safe only for identical batches. | V | both pages above |
| A parse error in any row rejects that whole insert query. High-cardinality partition keys still cause "too many parts" under async inserts. | V | https://clickhouse.com/docs/optimize/asynchronous-inserts |
| Formats: `Native` most efficient, `RowBinary` next, `JSONEachRow` expensive to parse. | V | insert-strategy page |
| Kafka: "we recommend avoiding the complexity of Kafka" unless you need strong delivery guarantees or replay. | V | OTELINT |
| OTel gateway batching: batch of at least 10,000 with a 5 s timeout. | V | OTELINT |
| Collector throughput: gateway with 3 cores and 12 GB handles ~60k events/s (~20k/core, C). Exporter README: ~40k log entries/s per collector core. | V | OTELINT, OTELREADME |
| Server throughput: one 32-core, 128 GB instance handles ~20 TB (20 billion logs) per day. That is ~7,200 rows/s per core (C). | V | OTELREADME |
| LogHouse uses OTel collectors, async inserts and an S3 spill for failed batches. Kafka is not mentioned. | V | LogHouse blog (section 3) |

## 8. ClickHouse Cloud

| Item | AWS us-east-1 | AWS eu-west-1 | AWS eu-central-1 | GCP us-east1 | GCP europe-west4 | St |
|---|---|---|---|---|---|---|
| Basic, $/compute-unit-hour | 0.21811 | 0.24320 | 0.26250 | 0.18289 | 0.20133 | V |
| Scale, $/compute-unit-hour | 0.29846 | 0.33280 | 0.35921 | 0.25027 | 0.27550 | V |
| Enterprise, $/compute-unit-hour | 0.39030 | 0.43520 | 0.46974 | 0.32727 | 0.36027 | V |
| Storage, $/TB-month (compressed) | 25.30 | 25.30 | 26.95 | 22.00 | 22.00 | V |
| Egress to internet, $/GB | 0.115 | 0.115 | 0.115 | 0.114 | 0.114 | V |

All from PRICE. One compute unit = 8 GiB RAM + 2 vCPU. A month is 732 hours in their formula.

| Fact | St | Source |
|---|---|---|
| Basic: 1 replica, 8 to 12 GiB, up to 1 TB storage, fixed size, daily backup kept 1 day. Scale: 1+ replicas, autoscaling, private connectivity, warehouses. Enterprise: SSO, CMEK, HIPAA, PCI. | V | PRICE, https://clickhouse.com/docs/manage/scaling |
| No monthly minimum. Trial is $300 credit over 30 days. | V | PRICE |
| Minimum always-on Basic (1 x 8 GiB, AWS us-east-1): **~$160/month** compute, single replica, no HA. | C | PRICE |
| Minimum always-on Scale with 2 replicas x 8 GiB: **$436.95/month** compute. Page example at 5 TB raw ingest/month, 1 month retention: $449.60 total. 35 TB: $743.97. 200 TB: $4,001.56. | V | PRICE |
| Backups billed at the storage rate. Incrementals estimated at 1% of a full backup. Ingress is free. Inter-region egress $0.031/GB (AWS US and EU). | V | PRICE |
| ClickPipes streaming: $0.20/hr per unit plus $0.04/GB. That per-GB fee is 16 to 40% of a $0.10 to $0.25 ingest price, so insert directly. | V / C | PRICE |
| Idling: compute scales to zero when idle, storage and backups still billed. Timeout is configured per service, API minimum 5 minutes (U, from search snippet of the API reference). Not idled while merges run or parts exceed 10,000. Connections "can time out while it is paused". "not recommended for customer-facing features used frequently". No wake time published. | V | https://clickhouse.com/docs/products/cloud/features/autoscaling/idling |
| A service with continuous ingest never idles, so idling does not lower the bill for a log service. | inference | same |
| Public US regions: AWS us-east-1, us-east-2, us-west-2. GCP us-east1 (us-central1 is restricted). Azure eastus2, westus3. Public EU: AWS eu-central-1, eu-west-1. GCP europe-west4. Azure germanywestcentral. London is available on AWS and GCP. | V | https://clickhouse.com/docs/cloud/reference/supported-regions |
| BYOC: GA on AWS, GCP and Azure. Not self-serve. "requires customers to sign a committed contract" and targets "large-scale deployments". Spans three AZs. Minimum commitment amount is not published. | V | https://clickhouse.com/docs/cloud/reference/byoc/overview |
| Compliance: SOC 2 Type II since 2022, ISO 27001 since 2023, HIPAA since 2024 (Enterprise plan, BAA), PCI DSS since 2025 (Enterprise). GDPR and CCPA programs. Data residency is by region choice. No separate residency attestation on the page. | V | https://clickhouse.com/docs/cloud/security/compliance-overview |

## 9. Self-managed ClickHouse

| Fact | St | Source |
|---|---|---|
| Keeper "provides the coordination system for data replication and distributed DDL queries execution". Docs examples use 3 nodes. A 3-node ensemble tolerates 1 failure. | V | https://clickhouse.com/docs/guides/sre/keeper/clickhouse-keeper |
| Altinity operator: Apache-2.0, active, latest `release-0.27.4` (2026-09-24). | V | https://api.github.com/repos/Altinity/clickhouse-operator/releases |
| ClickHouse Inc. now ships its own "Official Kubernetes Operator for ClickHouse", Apache-2.0, latest `v0.0.8` (2026-09-25). The 0.0.x version says early. | V | https://api.github.com/repos/ClickHouse/clickhouse-operator/releases |
| Operator duties: Keeper ensemble, backups (`BACKUP ... TO S3` or `clickhouse-backup`), version upgrades roughly monthly stable and twice-yearly LTS, disk growth, schema-on-cluster, monitoring. | U | From memory. Not read this session. |
| AWS instance prices | not found | Tried instances.vantage.sh (no parseable price). AWS pricing pages not fetched. |

Unverified cost sketch, from memory of 2025 on-demand prices: 2 x m7g.xlarge (4 vCPU, 16 GiB, ~$0.163/hr) = ~$239, 3 x t4g.small Keeper = ~$37, 2 x 500 GB gp3 = ~$80, S3 backups and transfer ~$20 to $50. Roughly **$380 to $420/month** before any savings plan. Confirm every number against the AWS calculator before it enters the cost model. That buys 8 vCPU and 32 GiB replicated, about twice the hardware of the $437 Scale minimum (2 x 2 vCPU, 8 GiB), with all operations on the founder.

## 10. Alternatives

| Option | Maturity for multi-tenant log analytics SaaS | Cost signal | St | Source |
|---|---|---|---|---|
| Iceberg or Parquet lakehouse + DataFusion or DuckDB | You build ingest batching, compaction, catalog, tenant isolation and query serving yourself. ClickHouse can read lake tables. Its Iceberg writes shipped in 25.7 to 25.8 and are described as beta in a March 2026 post, with `UPDATE`/`MERGE` listed as unsupported in the support matrix. | Cheapest storage (S3 list price). Highest engineering cost. | U (search summary only) | https://clickhouse.com/docs/guides/use-cases/data-warehousing/support-matrix |
| Quickwit | Acquired by Datadog (announced January 2025). Repo is Apache-2.0, not archived, with releases `v0.9.1` to `v0.9.3` between 2026-09-23 and 2026-10-22. Core team builds a private Datadog fork. Search and Elasticsearch-style aggregations, no SQL confirmed. Largest reported deployment: 3,000 indexes. | Object-storage native, low storage cost. Roadmap risk sits with Datadog. | V (repo), U (rest) | https://api.github.com/repos/quickwit-oss/quickwit/releases , https://www.datadoghq.com/blog/datadog-acquires-quickwit/ |
| GreptimeDB | Apache-2.0, object-storage engine for metrics, logs, traces. Active, on `v1.4.0` nightlies. SQL support. Younger for logs than ClickHouse. | Managed from $290/month. BYOC custom. No per-unit prices on the page. | V | https://api.github.com/repos/GreptimeTeam/greptimedb , https://greptime.com/pricing |
| OpenObserve | AGPL-3.0, `v1.2.0` (2026-11-24), 23k stars. It is a full observability product, so embedding it in a hosted SaaS brings AGPL obligations and UI overlap. | Cloud: $0.50/GB ingest, $0.01/GB queried, $0.02/GB per extra 30 days. Self-hosted Enterprise free to 50 GB/day. Their retail price is above your target price. | V | https://openobserve.ai/pricing/ , https://api.github.com/repos/openobserve/openobserve |
| Parseable | AGPL-3.0, `v3.2.7` (2026-11-17). Rust, Parquet on object storage. Same AGPL and product-overlap concern. | Cloud $49/month plus $0.39/GB after 50 GB, 365-day retention. Enterprise from $15,000/year. | V | https://www.parseable.com/pricing , https://api.github.com/repos/parseablehq/parseable |
| Tinybird (managed ClickHouse) | Mature API layer over ClickHouse with tokens and JWT. Shared infra below Enterprise. You get their abstraction (pipes, data sources), not raw cluster control. Multi-tenant row-level rules not described on the pricing page. | Developer $49/month (page also shows "Starting at $25/month"), 0.5 vCPU base, 25 GB included. Storage $0.058/GB, 2.3x ClickHouse Cloud's $0.0253. vCPU overage $0.0002/s ($0.72/vCPU-hour, C). | V | https://www.tinybird.co/pricing |

## 11. Local development

| Option | Fact | St | Source |
|---|---|---|---|
| Single-node ClickHouse container | Same server binary, full MergeTree, row policies, quotas, TTL. Only gap is Cloud's `SharedMergeTree` and cluster behaviour. | U | Not read this session (general knowledge). |
| `clickhouse-local` | Same SQL dialect, no server. Persists data by default, `--path` sets location. "Only one instance can work with the same directory at a time." "must not be used for multi-user scenarios". Docs steer MergeTree loading to a real server. | V | https://clickhouse.com/docs/operations/utilities/clickhouse-local |
| chDB | In-process ClickHouse engine, Apache-2.0. Bindings for Python, Go, Rust, Node, Bun, C/C++. Docs page says "powered by ClickHouse v25.8.2.1". Latest chDB release `v4.5.1` (2026-11-18). An engine on 25.8 predates GA text indexes (26.2), so parity with a 26.x production server is not guaranteed. | V | https://clickhouse.com/docs/chdb , https://api.github.com/repos/chdb-io/chdb/releases |
| DuckDB dialect | PostgreSQL-based. Time buckets are `time_bucket(width, ts)` and `date_trunc(part, ts)`. No `toStartOfInterval`, `toStartOfHour`, `toStartOfFiveMinutes`. | V | https://duckdb.org/docs/2.0/sql/functions/timestamp.html |
| DuckDB aggregates | `quantile_cont`, `quantile_disc`, `approx_quantile`, `approx_count_distinct`, `arg_max` (alias `argmax`), `countif`, `FILTER (WHERE ...)`. No `uniq`, `uniqExact`, `sumIf`, `quantileTDigest`, and no `-If` combinator family. | V | https://duckdb.org/docs/2.0/sql/functions/aggregates.html |

ClickHouse does accept `date_trunc` and `approx_count_distinct`-style standard spellings for some functions (U). The larger gaps have no shared spelling: `Map` and `JSON` sub-column access, `LowCardinality`, `-If`/`-State`/`-Merge` combinators, `PREWHERE`, `FINAL`, row policies, quotas, TTL, partitions, skip and text indexes, and the per-query limit settings in section 6. A DuckDB dev environment cannot exercise the tenant isolation or the query guardrails at all. A single-node ClickHouse container costs one `docker run` and removes the second dialect.

## Assumptions checked

| Assumption | Verdict |
|---|---|
| ClickHouse Cloud is the lowest-ops choice and its minimum bill is a few hundred dollars a month | **Partly true.** There is no minimum. An always-on Basic service is ~$160/month with one replica. A two-replica Scale service is ~$437/month. Idling will not help under continuous ingest. |
| Shared table with tenant ID first in the ordering key is the standard layout | **True** for ClickHouse's multi-tenancy guide. Note the OTel and ClickStack log schemas order by time bucket then service, with no tenant column, so their DDL cannot be copied as is. |
| Rewriting history is cheapest as `INSERT SELECT` into a new table or partition | **Partly true.** True for large or key-changing rewrites, paired with atomic `REPLACE PARTITION`. For small subsets (up to ~10% of rows, non-key columns) ClickHouse now positions lightweight `UPDATE` with patch parts. No published head-to-head cost numbers. |
| DuckDB for dev and ClickHouse for prod means two dialects | **True**, and understated. It also drops row policies, quotas, query limits, TTL and index behaviour from dev. |
