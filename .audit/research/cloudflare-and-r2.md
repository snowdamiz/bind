# Cloudflare Basin, R2 and R2-like analytics stores: fact sheet

Researched 2026-11-26. `V` = verified (read on the source page this session). `U` = unverified. Pages were read through a fetch tool that summarises, so short quotes are as that tool reported them.

Source keys used below (all under `https://developers.cloudflare.com` unless a full URL is given):

- SQL = /basin-sql/ (also /r2-sql/). SQLP = /basin-sql/platform/pricing/. SQLL = /basin-sql/reference/limitations-best-practices/. SQLR = /basin-sql/sql-reference/ with /aggregate-functions/ and /scalar-functions/. SQLT = /basin-sql/troubleshooting/. SQLQ = /basin-sql/query-data/.
- CAT = /basin-catalog/ (also /r2/data-catalog/), /manage-catalogs/, /table-maintenance/. CATP = /basin-catalog/platform/pricing/.
- PIPE = /basin-pipelines/ (also /pipelines/), /sinks/, /streams/writing-to-streams/. PIPEP = /basin-pipelines/platform/pricing/. PIPEL = /basin-pipelines/platform/limits/.
- CL = /changelog/product/basin/ and /changelog/product/basin-sql/. BLOG = https://blog.cloudflare.com/cloudflare-basin/ (2026-10-01). R2P = /r2/pricing/.

## 1. Naming and status

| Old name | Current name | Status | Billing live | Source |
|---|---|---|---|---|
| Cloudflare Data Platform | Cloudflare Basin | GA 2026-10-01 | n/a | V: BLOG, CL |
| R2 SQL | Basin SQL | GA 2026-10-01 (open beta 2025-09-25) | Yes, since 2026-08-03 on non-enterprise accounts | V: SQL, CL |
| R2 Data Catalog | Basin Catalog | GA 2026-10-01 | Yes, since 2026-08-03 | V: CAT, CL |
| Cloudflare Pipelines | Basin Pipelines | GA 2026-10-01, Workers Paid plan only | Yes, since 2026-08-03 | V: PIPE, CL |

- Old APIs and configs "continue to work and will be deprecated in the future". V: SQL, CAT.
- CLI is now `wrangler basin ...`. V: SQLQ, BLOG.

## 2. Basin SQL

| Item | Fact | Source |
|---|---|---|
| Price | $0.0025 per GB scanned ($2.50 per TB), compressed bytes read from R2 | V: SQLP |
| Included | 10 GB scanned per month | V: SQLP |
| Minimum charge | 10 MB per query | V: SQLP |
| Not charged | Failed queries, `EXPLAIN`, `SHOW`, `DESCRIBE` | V: SQLP |
| Extra charges | File reads bill as R2 Class B operations. Catalog request charges also apply | V: SQLP |
| Access | Wrangler, dashboard editor, HTTPS REST `POST https://api.sql.cloudflarestorage.com/api/v1/accounts/{ACCOUNT_ID}/basin-sql/query/{BUCKET_NAME}` with Bearer token. No Workers binding documented | V: SQLQ |
| Read-only | No `INSERT`, `UPDATE`, `DELETE`, `CREATE`, `DROP`, `ALTER`. Parquet only | V: SQLL |

Supported SQL (V: SQLR, SQLL, CL):

| Feature | Supported | Notes |
|---|---|---|
| Aggregates, `GROUP BY`, `HAVING` | Yes | Also `GROUPING SETS`, `ROLLUP`, `CUBE` |
| Joins | Yes (inner, left, right, full, cross, self, multi-way) | No nested/parenthesised joins, no `LATERAL`. Added 2026-05-15 |
| CTEs, subqueries, set operations | Yes | `NOT IN` unsupported on nullable columns |
| Window functions, `QUALIFY` | Yes | No named `WINDOW` clause. Added 2026-06-22 |
| Approx distinct | `approx_distinct` | |
| Approx quantiles | `approx_percentile_cont`, `approx_percentile_cont_with_weight`, `approx_median`, `approx_top_k` | Exact `PERCENTILE_CONT`, `MEDIAN` exist. No `PERCENTILE_DISC` |
| Time bucketing | `date_trunc`, `date_bin`, `date_part` | |
| JSON | `json_get`, `json_get_str`, `json_get_int`, `json_get_float`, `json_get_bool`, `json_get_json`, `json_get_array`, `json_contains`, `json_length`, `json_as_text` | |
| Struct, array, map | `col['field']`, 1-indexed arrays, `map_keys()` | No `UNNEST`, `PIVOT` |

Documented limits:

| Limit | Value | Source |
|---|---|---|
| `LIMIT` | 1 to 10,000 rows | V: SQLT |
| Query timeout | Exists, duration `not found` ("may time out") | V: SQLL |
| Heavy functions | `MEDIAN`, `PERCENTILE_CONT`, `ARRAY_AGG`, `STRING_AGG`, any `DISTINCT` aggregate and window functions are budget-gated. Query is rejected with 400 if it would scan too much. Threshold `not found` | V: SQLL |
| Heavy joins | Can return HTTP 502 or time out | V: SQLT |
| Concurrency, rate limit, result bytes | `not found` (checked SQLL, SQLT, SQLQ, SQLP) | |
| Published latency numbers | `not found` (checked BLOG, CL, SQL docs). Blog says only that queries are split into tasks across Workers | |

Positioning. Cloudflare's own pricing example 1 is labelled "ad-hoc analytics" (V: SQLP). No page describes it as a dashboard serving engine. The 10 MB per-query minimum, 10,000-row cap and absence of latency or concurrency guarantees point to ad hoc and batch use (inference, not a Cloudflare statement).

## 3. Basin Catalog

| Item | Fact | Source |
|---|---|---|
| Interface | "standard Iceberg REST catalog interface" | V: CAT |
| Compaction | Automatic, per table. Target file size 64 MB to 512 MB. Also consolidates manifests (2026-07-13) | V: CAT, CL |
| Snapshot expiry | Defaults: older than 30 days and retain last 5. Also deletes unreferenced data files (2026-04-22). Never-referenced orphan files are not cleaned | V: CAT |
| Jurisdictions | Not supported on R2 buckets in a non-default jurisdiction (so no EU-jurisdiction catalog today). Listed as roadmap | V: CAT, BLOG |
| Table and namespace limits | `not found` (checked CAT overview, manage-catalogs, table-maintenance) | |
| Iceberg spec version | `not found` in docs. V3 is listed as roadmap | V: BLOG |
| Catalog operations | 1M per month included, then $9.00 per million | V: CATP |
| Compaction data | 10 GB per month included, then $0.005 per GB processed | V: CATP |
| Compaction objects | 1M per month included, then $2.00 per million | V: CATP |
| Snapshot expiry | Free | V: CATP |

Outside engines:

| Engine | Cloudflare config guide | Source |
|---|---|---|
| DuckDB, PyIceberg, Spark (Python, Scala), Snowflake, Trino, StarRocks, Polars | Yes | V: /basin-catalog/llms.txt index |
| ClickHouse | No Cloudflare guide. Named only as an engine that "supports Iceberg" generally | V: CAT |
| DataFusion | `not found` | |

## 4. Basin Pipelines

| Item | Fact | Source |
|---|---|---|
| Ingest paths | HTTP `POST https://{stream-id}.ingest.cloudflare.com` (JSON array, optional Bearer auth), Workers binding `env.STREAM.send()`, Cloudflare Logpush | V: PIPE, BLOG |
| Payload | 5 MB per ingestion request | V: PIPEL |
| Throughput | 1 GB/s per stream (raised from 5 MB/s on 2026-10-01). The blog summary reported 3 GB/s. Treat 1 GB/s as the documented limit | V: PIPEL, CL |
| Account limits | 20 streams, 20 sinks, 20 pipelines | V: PIPEL |
| SQL transforms | `INSERT INTO sink SELECT ... FROM stream`, `WHERE`, `WITH`, `UNNEST`, scalar, regex, JSON, hashing functions. Aggregations, joins and materialised views are roadmap ("stateful processing") | V: PIPE SQL reference, BLOG |
| Schema | Structured streams drop invalid events ("accepted but dropped") | V: PIPE |
| Delivery | "Sinks provide exactly-once delivery guarantees" | V: PIPE /sinks/ |
| Outputs | Iceberg tables (Parquet, zstd default) via Basin Catalog, or JSON / Parquet files on R2 | V: PIPE |
| Ingest to queryable | Roll interval default 300 s, minimum 60 s. No end-to-end figure published | V: PIPE catalog sink page |
| Limits | Cannot sink into an existing Iceberg table. Custom partitioning is roadmap | V: PIPE, BLOG |

| Pricing dimension | Included per month | Then | Source |
|---|---|---|---|
| Stream ingress | Unlimited | Free | V: PIPEP |
| SQL transforms | 50 GB | $0.04 per GB | V: PIPEP |
| Sink to R2 JSON (uncompressed) | 50 GB | $0.03 per GB | V: PIPEP |
| Sink to Parquet / Iceberg (uncompressed) | 50 GB | $0.06 per GB | V: PIPEP |

Transform plus Iceberg sink is $0.10 per uncompressed GB. That equals the low end of the $0.10 to $0.25 per GB selling price.

## 5. R2

| Item | Standard | Infrequent Access | Source |
|---|---|---|---|
| Storage | $0.015 per GB-month | $0.01 per GB-month | V: R2P |
| Class A ops | $4.50 per million | $9.00 per million | V: R2P |
| Class B ops | $0.36 per million | $0.90 per million | V: R2P |
| Retrieval | None | $0.01 per GB | V: R2P |
| Egress | Free | Free | V: R2P |
| Minimum duration | None | 30 days | V: R2P |
| Free tier per month | 10 GB, 1M Class A, 10M Class B | None | V: R2P |

- Lifecycle rules: expire by age or date and prefix, transition Standard to IA, abort multipart. Max 1,000 rules per bucket. Deletion typically within 24 hours. Each IA transition bills a Class A op. V: /r2/buckets/object-lifecycles/
- Jurisdictions: `eu`, `us`, `fedramp`. Fixed at bucket creation. S3 endpoint `https://<ACCOUNT_ID>.<JURISDICTION>.r2.cloudflarestorage.com`. Location hints (wnam, enam, weur, eeur, apac, oc) are best-effort. V: /r2/reference/data-location/
- Event notifications: `object-create` and `object-delete` to Cloudflare Queues, up to 100 rules per bucket, 5,000 messages per second per queue. Queue can be pulled over HTTP from outside Workers. V: /r2/buckets/event-notifications/
- S3 API gaps relevant to engines: no object tagging, no bucket versioning, no bucket policy or ACL calls, region is `auto`. V: /r2/api/s3/api/

## 6. Workers Analytics Engine (WAE)

| Item | Fact | Source |
|---|---|---|
| What | "unlimited-cardinality analytics at scale", written from Workers, queried by SQL API | V: /analytics/analytics-engine/ |
| Write path | Workers binding `writeDataPoint()` only. No external write API documented | V: /analytics/analytics-engine/get-started/ |
| Data point shape | Up to 20 blobs, 20 doubles, 1 index. Blobs 16 KB total. Index 96 bytes | V: /analytics/analytics-engine/limits/ |
| Writes per invocation | 250 data points per Worker invocation | V: same |
| Retention | 3 months | V: same |
| Sampling | Downsampled on write and read at high volume. Queries must weight by `_sample_interval` | V: /analytics/analytics-engine/sql-api/ |
| SQL API | `POST https://api.cloudflare.com/client/v4/accounts/<account_id>/analytics_engine/sql`, Bearer token, callable from any HTTP client | V: same |
| Pricing | "not currently billing". Published future rates on Workers Paid: 10M data points and 1M read queries included, then $0.25 per million points and $1.00 per million queries | V: /analytics/analytics-engine/pricing/ |
| Backing engine | `not found` in current docs (commonly said to be ClickHouse, U) | |

Fit for pre-aggregated dashboard metrics: partly. Cheap per query and reachable over HTTP, but a native binary must write through a Worker shim, the schema is fixed (20 doubles, 20 blobs), data is sampled so exact counts are not guaranteed, retention is 3 months, and join support and rate limits were `not found`.

## 7. ClickHouse with R2

| Question | Finding | Source |
|---|---|---|
| Self-managed ClickHouse with R2 as `s3` disk | Not documented by ClickHouse or Cloudflare. ClickHouse docs describe `s3` disks for "S3 compatible storage" generically and name GCS, not R2. One third-party 2026 blog lists R2 as working | V (absence): https://clickhouse.com/docs/integrations/s3 , https://clickhouse.com/docs/sql-reference/table-functions/s3 . U: https://oneuptime.com/blog/post/2026-03-31-clickhouse-s3-storage-disk/view |
| Caveats | Zero-copy replication "isn't production ready". R2 lacks tagging and versioning calls. Every part read or merge bills R2 Class A/B ops | V: ClickHouse S3 page, /r2/api/s3/api/, R2P |
| ClickHouse reading an Iceberg REST catalog | `DataLakeCatalog` engine with `catalog_type = 'rest'` is Beta (`allow_database_iceberg = 1`), read path documented. R2 / Basin not named. Cloud availability not stated on the page | V: https://clickhouse.com/docs/use-cases/data-lake/rest-catalog |
| ClickHouse Cloud querying Parquet on R2 | `s3()` table function is used in Cloud and reads S3-compatible endpoints. No R2-specific page found. Treat as "expected to work, test first" | V (function), U (R2 specifically) |
| Transfer cost, Cloudflare side | $0 egress. Class B ops at $0.36 per million. IA adds $0.01 per GB retrieval | V: R2P |
| Transfer cost, ClickHouse Cloud side | Ingress free. Egress $0.115 per GB public internet (AWS us-east-1) | V: https://clickhouse.com/pricing |

## 8. Worked cost example

Inputs: 1 TB (1,000 GB) raw logs per month, 30 days retention, 2,000,000 aggregate queries per month. Revenue at $0.10 to $0.25 per GB is $100 to $250 per month.

Assumptions (all mine, marked A):
- A1. Parquet zstd compresses raw logs 8x, so 125 GB on R2. ClickHouse compresses 10x, so 100 GB (ClickHouse's own pricing page uses 10x).
- A2. Each Basin SQL query costs one catalog operation and 10 R2 Class B reads. A3. Compaction processes each compressed byte once (125 GB).
- A4. ClickHouse Cloud never idles (one query every 1.3 s plus continuous ingest). 732 hours per month, AWS us-east-1. A5. One 8 GiB / 2 vCPU unit is enough for this load. Untested.
- A6. Query results average 20 KB, so 40 GB egress from ClickHouse Cloud. A7. Scale tier minimum is 2 replicas of 8 GiB each. Replica count verified, size not.

(a) All-Cloudflare (Pipelines, Catalog, R2, Basin SQL)

| Line | Arithmetic | USD/month |
|---|---|---|
| Workers Paid plan | flat | 5.00 |
| Pipelines SQL transform | (1,000 - 50) x 0.04 | 38.00 |
| Pipelines Iceberg sink | (1,000 - 50) x 0.06 | 57.00 |
| R2 storage | (125 - 10) x 0.015 | 1.73 |
| Compaction | (125 - 10) x 0.005 | 0.58 |
| Catalog ops (A2) | (2M - 1M) x 9.00 per M | 9.00 |
| R2 Class B (A2) | (20M - 10M) x 0.36 per M | 3.60 |
| Basin SQL, floor | 2M x 10 MB minimum = 20,000 GB. (20,000 - 10) x 0.0025 | 49.98 |
| **Total, floor** | | **164.89** |
| Basin SQL at 100 MB scanned per query | (200,000 - 10) x 0.0025 | 499.98 |
| **Total at 100 MB per query** | | **614.89** |

Skipping Pipelines (the native binary writes Iceberg itself) removes $95.00: floor $69.89, or $519.89 at 100 MB per query. Query cost scales with query count, not data size, and no latency is guaranteed.

(b) ClickHouse Cloud

| Line | Basic (1 replica) | Scale (2 replicas, A7) |
|---|---|---|
| Compute | 732 x 0.21811 = 159.66 | 2 x 732 x 0.29846 = 436.95 |
| Storage 0.1 TB x 25.30 | 2.53 | 2.53 |
| Backup, one full copy | 2.53 | 2.53 |
| Egress (A6) 40 x 0.115 | 4.60 | 4.60 |
| **Total** | **169.32** | **446.61** |

Basic caps storage at 1 TB per service and has one replica in one zone (V: https://clickhouse.com/docs/cloud/manage/cloud-tiers). Query count does not change the bill until compute saturates.

(c) ClickHouse Cloud serving plus R2 Parquet archive (binary writes Parquet to R2 directly)

| Line | Arithmetic | USD/month |
|---|---|---|
| ClickHouse Cloud Basic | from (b) | 169.32 |
| R2 archive, 30 days | (125 - 10) x 0.015 | 1.73 |
| R2 Class A writes | about 2,000 objects, inside free 1M | 0.00 |
| **Total, 30-day archive** | | **171.05** |
| R2 archive, 12 months instead | (1,500 - 10) x 0.015 = 22.35 | **191.67** total |

With Scale tier, (c) is $448.34 (446.61 + 1.73). Reading the archive back into ClickHouse Cloud costs $0 transfer on both sides plus Class B ops.

## 9. Other usage-priced stores

| Store | Pricing model | Minimum bill | Sub-second dashboards on fresh data | Source |
|---|---|---|---|---|
| MotherDuck | Compute: Pulse $0.60 per CU-hour billed per query (1 CU-second minimum), Standard $2.40/h, Jumbo $4.80/h. Storage $0.04 per GB-month | Lite $0 platform fee. Business $250 per org per month plus usage | Plausible for small aggregates on one instance. Up to 16 read replicas on Business. No latency figure on the page | V: https://motherduck.com/pricing/ |
| Tinybird | Plan fee plus vCPU overage $0.0002 per second, storage $0.058 per GB, egress $0.01 to $0.10 per GB | Free $0 (1k requests per day). Developer $49 per month (0.5 vCPU, 25 GB) | Built for this (managed ClickHouse with HTTP endpoints, U). Developer tier's 0.5 vCPU is small for 1 TB per month | V: https://www.tinybird.co/pricing |
| BigQuery | On-demand $6.25 per TiB scanned, first 1 TiB per month free. Storage about $0.023 per GiB-month. Storage Write API $0.025 per GiB after 2 TiB free | $0 | Poor for 2M small queries (per-query scan billing, seconds-class latency). BI Engine reservation gives "low-latency" at extra cost | U: search snippets of https://cloud.google.com/bigquery/pricing (page fetch failed). V for BI Engine: https://docs.cloud.google.com/bigquery/docs/bi-engine-intro |
| Athena | $5 per TB scanned, 10 MB minimum per query. Provisioned capacity $0.30 per DPU-hour | $0 | Poor. 2M queries x 10 MB minimum = 20 TB = $100 floor, and latency is seconds | V (from page examples, region not stated): https://aws.amazon.com/athena/pricing/ |

## 10. Hosting a native Linux binary

Cloudflare Containers: GA since 2026-04-13 (U for the date, from search listing of /changelog/post/2026-04-13-containers-sandbox-ga/). Workers Paid plan. Always fronted by a Worker and Durable Object. V unless marked: /containers/, /containers/platform-details/limits/, /containers/platform-details/placement/, /containers/pricing/, /containers/faq/.

| Item | Cloudflare Containers |
|---|---|
| Instance types | lite 1/16 vCPU 256 MiB 2 GB. basic 1/4 vCPU 1 GiB 4 GB. standard-1 1/2 vCPU 4 GiB 8 GB. standard-2 1 vCPU 6 GiB 12 GB. standard-3 2 vCPU 8 GiB 16 GB. standard-4 4 vCPU 12 GiB 20 GB |
| Pricing | $0.000020 per vCPU-second (active CPU only), $0.0000025 per GiB-second, $0.00000007 per GB-second disk. Included: 375 vCPU-minutes, 25 GiB-hours, 200 GB-hours |
| Egress | $0.025 per GB NA and EU after 1 TB included |
| Regions | ENAM, WNAM, EEUR, WEUR, APAC, SAM, plus limited ME, OC, AFR. Jurisdictions `eu`, `us`, `fedramp` |
| Always-on | No guarantee. "Cloudflare does not guarantee that any container instance will run for a set period." Host restarts happen |
| Disk | Ephemeral. Fresh disk on each start |
| Networking | HTTP through the Worker. Inbound raw TCP is public beta. No autoscaling yet |
| Cold start | "1-3 second range" |

Managed Postgres on Cloudflare: none of its own (V by absence on /hyperdrive/). PlanetScale Postgres can be created and billed through Cloudflare since 2026-06-18, operated by PlanetScale at PlanetScale prices (V: /changelog/post/2026-06-18-planetscale-databases-cloudflare-billing/). Hyperdrive is a pooler and cache for external Postgres and MySQL, included in Workers Free (100,000 queries per day) and Paid (unlimited), documented for use from Workers only (V: /hyperdrive/, /hyperdrive/platform/pricing/).

| Platform | One small always-on container (30 days) | Persistent disk | Managed Postgres | Source |
|---|---|---|---|---|
| Cloudflare Containers | basic: 6.48 memory + 0.73 disk + up to 12.96 CPU = up to $20.17, plus $5 plan. standard-1: up to $53.29 | No | No (PlanetScale partner) | V: pages above, arithmetic mine |
| Fly.io | shared-cpu-1x 1 GB $6.70. shared-cpu-2x 2 GB $13.39. performance-1x 2 GB $33.00 (iad). Egress $0.02 per GB NA/EU | Volumes $0.15 per GB-month | Yes. Basic 1 GB $38, Starter 2 GB $72, Launch 8 GB $282, storage $0.28 per GB. HA on all plans | V: https://docs.fly.io/about/pricing , https://docs.fly.io/mpg/ |
| Railway | $20 per vCPU-month, $10 per GB RAM-month. 0.5 vCPU + 1 GB = $20. Pro plan $20 per month includes $20 usage. Egress $0.05 per GB | $0.15 per GB-month | Template container "that Railway maintains". Backups and HA are opt-in | V: https://docs.railway.com/reference/pricing/plans , https://docs.railway.com/guides/postgresql |
| Hetzner Cloud | CPX22 2 vCPU 4 GB 80 GB: EUR 19.99 (FSN/NBG), EUR 16.99 (HEL), 20 TB traffic. US CPX11 2 vCPU 2 GB: EUR 17.99, 1 TB traffic. Excl. VAT | Included NVMe | `not found` on Hetzner pages. Third parties run managed Postgres on Hetzner (U) | V: https://www.hetzner.com/cloud/regular-performance/ |
| AWS ECS on Fargate | 0.5 vCPU + 1 GB x86: 730 x (0.5 x 0.040478 + 0.004446) = $18.02 (us-east-1, rates derived from the page's per-second examples). AWS egress extra, rate not fetched | 20 GB ephemeral included | RDS for PostgreSQL. Instance prices `not found` (pricing tables did not render) | V: https://aws.amazon.com/fargate/pricing/ |

## Assumption check

| Assumption | Verdict |
|---|---|
| Basin SQL costs about $2.50 per TB and supports GROUP BY, joins, CTEs, window functions | True. Caveats: 10 MB minimum per query, window functions and exact distinct are budget-gated, `LIMIT` max 10,000, read-only |
| R2 has no egress fee, so another cloud can read it without a Cloudflare transfer charge | True for Standard class. Partly true overall: Class B ops are billed ($0.36 per million) and Infrequent Access adds $0.01 per GB retrieval |
| No Cloudflare product matches ClickHouse for sub-second aggregates on fresh data | Not disproved, not proven. Cloudflare publishes no latency or concurrency figures for Basin SQL, freshness is 60 s at best, and WAE is sampled with Workers-only writes |

**Not found.** Basin SQL timeout duration, concurrency, rate limits, result byte cap and latency benchmarks (searched SQL, SQLL, SQLT, SQLQ, SQLP, BLOG, CL). Basin Catalog table and namespace limits and Iceberg spec version (CAT pages). Any ClickHouse or Cloudflare page documenting ClickHouse against R2 or Basin Catalog. BigQuery pricing page content (fetch returned an empty page). RDS instance prices. A Hetzner managed database.
