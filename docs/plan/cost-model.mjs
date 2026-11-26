#!/usr/bin/env node
// Cost model behind docs/plan/16-cost-model-pricing.md.
// Run `node cost-model.mjs`. Section 16 quotes this output and nothing else.
// Run `node cost-model.mjs --check 16-cost-model-pricing.md` to confirm that every quoted table row
// and every number in section 16 is in this output.
// To test a change, edit an input below, rerun, and requote the tables.
// Inputs marked with a section number were read from that section on 2026-11-26.
import { readFileSync } from "node:fs";

const INPUTS = Object.freeze({
	// ---- Log volume ----
	// 06-ingest-storage.md, design targets: "Assumes 250 bytes per line".
	BYTES_PER_LINE: 250,
	// Assumption. A 30-day month reproduces section 6's "about 7,700 lines per second" at 5 TB.
	DAYS_PER_MONTH: 30,

	// ---- Retention ----
	// 06-ingest-storage.md, retention: 30 days of `logs`, 396 days of `events` on the paid plan.
	PAID_PLAN: { logsDays: 30, eventsDays: 396 },
	// Assumption, proposed in section 16. The spine names no free-plan retention.
	FREE_PLAN: { logsDays: 7, eventsDays: 30 },
	// 06-ingest-storage.md, hot and cold storage: the move TTL is 60 days and `events` is partitioned by week, so a
	// part moves between 60 and 67 days after its rows were written. The model holds 67 days on NVMe, because the
	// disk must have room on the day before a weekly part moves. `logs` and the rollups stay on NVMe throughout.
	// Set to 396 for the fallback with no cold volume.
	EVENTS_HOT_DAYS: 67,
	// 06-ingest-storage.md, DDL: `events` is partitioned by week and `logs` by day.
	EVENTS_PARTITION_DAYS: 7,
	LOGS_PARTITION_DAYS: 1,
	// 02-architecture.md, data ownership: R2 `segments` are kept 7 days.
	SEGMENT_DAYS: 7,

	// ---- Compressed bytes per row ----
	// The line size at which the ratios below are stated. Compressed bytes per row stay fixed when BYTES_PER_LINE changes.
	RATIO_REFERENCE_BYTES: 250,
	// storage.md section 3: plan with 7 to 16x for mixed logs. The ClickHouse pricing calculator assumes 10x.
	// The ratio covers every `logs` column except `rec_seq` and `args`.
	LOGS_RATIO: 10,
	// 06-ingest-storage.md, `logs` DDL: no table stores a random record ID, and `rec_seq` "compresses to about a byte
	// per row". The value assumes exactly 1 byte.
	LOGS_ID_BYTES: 1,
	// 06-ingest-storage.md, `logs` DDL: `args` holds the SDK-captured arguments as JSON for a record that carried `tpl`.
	// Both values are assumptions, and nothing is measured. Half of all records come through an SDK template API.
	// The arguments are the values that `events` stores again, so one `args` value takes the bytes of one row of
	// `events` content at the planning ratio, 250 / 22.
	ARGS_RECORD_SHARE: 0.5,
	ARGS_BYTES_PER_RECORD: 11.4,
	// storage.md section 2: ClickHouse measured 22x for one shared table that holds a template number and a map of
	// variables, and 45x for typed columns sorted by template. Section 6 uses the second layout. The planning value
	// takes the 22x and no more, because `events` also stores entity IDs and nothing is measured yet.
	// The ratio covers every `events` column except the three below.
	EVENTS_CONTENT_RATIO: 22,
	EVENTS_CONTENT_RATIO_HIGH: 45,
	// storage.md section 2: the raw logs of that experiment compressed 18 to 19x. The low case carries over only the
	// gain of the map layout over raw logs, 22 / 18.5, and applies it to Bind's own `logs` ratio.
	EXPERIMENT_RAW_RATIO: 18.5,
	// 06-ingest-storage.md, `events` DDL: `rec_seq` "compresses to about a byte per row".
	// Assumption: `ingest_ts` has the same codec and also takes 1 byte.
	EVENTS_ID_BYTES: 2,
	// 06-ingest-storage.md: `gen` is 0 for every row the loader writes. Assumption: a column that holds one value
	// through a whole part compresses to 0.1 byte per row.
	EVENTS_GEN_BYTES: 0.1,
	// 06-ingest-storage.md: "A random 128-bit ID does not compress." Used only for the first design in table T3d.
	RANDOM_ID_BYTES: 16,
	// Assumption. Share of `logs` content bytes. storage.md section 3: no index-size figure is published for the `text` index.
	TEXT_INDEX_OVERHEAD: 0.3,
	// Assumption, kept from the first pass, which took 5% of a 25-byte `events` row for `template_counts_1m` and
	// `event_counts_1m`. Rollups stay on NVMe for the whole `events` retention.
	ROLLUP_BYTES_PER_LINE: 1.25,
	// 06-ingest-storage.md, rollups: `event_counts_1m` carries template, parser version and generation in its key.
	// Assumption: that table is half of the 1.25 bytes, and the wider key adds about half to it.
	ROLLUP_WIDER_KEY_BYTES_PER_LINE: 0.3,
	// Assumption. Row-oriented zstd NDJSON, set at the low end of storage.md's 7 to 16x.
	SEGMENT_RATIO: 7,
	// Assumption. cloudflare-and-r2.md section 8 assumes 8x for zstd Parquet.
	ARCHIVE_RATIO: 8,

	// ---- OVHcloud US servers ----
	// us-hosting.md section 2: Rise-5, EPYC 7413 24 cores, 2 x 1.92 TB NVMe, $199 + $48, 1 Gbps unmetered.
	DATA_NODE_USD: 247,
	DATA_NODE_BASE_USD: 199,
	// Assumption. Both drives hold data with no RAID 1, because the second replica is the second copy.
	DATA_NODE_NVME_GB: 3840,
	DATA_NODE_CORES: 24,
	DATA_NODE_LINK_GBPS: 1,
	// us-hosting.md section 2: Rise-1, Xeon-E 2386G 6 cores, 32 GB, $70.
	SMALL_NODE_USD: 70,
	SMALL_NODE_CORES: 6,
	// 15-reliability-operations.md, disk growth: "Merges need free space, so 75% is the working ceiling."
	NVME_CEILING: 0.75,
	// 06-ingest-storage.md, hot and cold storage: the cold volume has "a local read cache of up to 20% of each data
	// node's NVMe". The planning case reserves the full 20%, so the tables may fill 55%. The fallback has no cold
	// volume and no cache, so its tables may fill 75%.
	READ_CACHE_SHARE: 0.2,
	// 06-ingest-storage.md: ReplicatedMergeTree. us-hosting.md section 9: two data nodes.
	REPLICAS: 2,
	// Data nodes that CPU needs for each one that disk needs. The model has no measured CPU figure, so the value is 1.
	// Section 17's load test sets the real count. Table T6b shows 2.
	DATA_NODE_CPU_FACTOR: 1,
	// us-hosting.md section 2: the install fee equals one month of the base price and is waived on a 12-month commitment.
	INSTALL_FEE_MONTHS: 1,
	// 15-reliability-operations.md, footprint table: server counts and the R2 line of each stage. The first two
	// stages run every Mesh process on 3 shared core hosts. Public launch splits them into 2 edge hosts for
	// `gateway` and 3 app hosts for `loader`, `api` and `worker`. `shards` is an assumption.
	STAGES: [
		{ name: "Design partners", dataPairs: 1, smallNodes: 5, roles: "3 core, 2 Postgres", r2LineUsd: 30, layout: "shared", gatewayHosts: 3, loaderHosts: 3, shards: 1 },
		{ name: "Private beta", dataPairs: 1, smallNodes: 9, roles: "3 Keeper, 3 core, 2 Postgres, 1 operations", r2LineUsd: 30, layout: "shared", gatewayHosts: 3, loaderHosts: 3, shards: 1 },
		{ name: "Public launch", dataPairs: 1, smallNodes: 13, roles: "3 Keeper, 2 edge, 3 app, 1 sandbox, 2 Postgres, 1 operations, 1 recovery seed", r2LineUsd: 60, layout: "split", gatewayHosts: 2, loaderHosts: 3, shards: 2 },
	],
	// Assumption. Cores of a 6-core Rise-1 that each ingest process may use. On a shared core host the four Mesh
	// processes and Envoy share the cores. On an edge host Envoy and the OS take 2. On an app host `api`, `worker`,
	// Envoy and the OS take 3. No load figure exists for `api` or `worker`, so the model reserves cores for them
	// and does not size them.
	HOST_CORES: { shared: { gateway: 2, loader: 2 }, split: { gateway: 4, loader: 3 } },

	// ---- Cloudflare R2 ----
	// cloudflare-and-r2.md section 5: Standard class.
	R2_USD_PER_GB_MONTH: 0.015,
	R2_CLASS_A_USD_PER_M: 4.5,
	R2_CLASS_B_USD_PER_M: 0.36,
	R2_FREE_GB: 10,
	R2_FREE_CLASS_A_M: 1,
	R2_FREE_CLASS_B_M: 10,
	// https://developers.cloudflare.com/r2/pricing/, read 2026-11-26: `ListObjects`, `PutObject`, `UploadPart` and
	// `CopyObject` are Class A. `GetObject` and `HeadObject` are Class B. `DeleteObject` is free.

	// ---- The `segments` bucket ----
	// 06-ingest-storage.md, gateway: one stream per shard per gateway process. A group flushes at 500 ms, so a
	// stream writes at most 2 objects per second.
	FLUSHES_PER_SECOND: 2,
	// Assumption. Share of 500 ms windows in which a stream has a record to write. 1 is the maximum.
	SEGMENT_BUSY_SHARE: 1,
	// 06-ingest-storage.md, gateway step 8: an idle stream writes a heartbeat segment every 30 seconds.
	HEARTBEAT_SECONDS: 30,
	// 06-ingest-storage.md, loader discovery: the loader lists each open stream every second and its shard's
	// stream prefixes every 10 seconds.
	STREAM_LIST_SECONDS: 1,
	PREFIX_LIST_SECONDS: 10,

	// ---- Backups ----
	// 15-reliability-operations.md, backups: monthly full, daily incremental. The bucket keeps the current chain,
	// and the previous chain for 7 days after a new full completes.
	BACKUP_FULL_EVERY_DAYS: 30,
	BACKUP_PREVIOUS_CHAIN_DAYS: 7,
	// storage.md section 8: ClickHouse Cloud estimates an incremental at 1% of a full backup.
	BACKUP_INCREMENTAL_SHARE: 0.01,

	// ---- R2 requests of the cold volume and of backups ----
	// Every value in this block is an assumption until the cold volume gate (T0.3.12 in section 21) counts the
	// real requests. Set COUNT_PART_REQUESTS to false to count none.
	COUNT_PART_REQUESTS: true,
	// https://clickhouse.com/docs/engines/table-engines/mergetree-family/mergetree, read 2026-11-26: "In `Wide`
	// format each column is stored in a separate file", and each column also stores marks. The model counts one
	// R2 object per file and every part as wide. `columns` and `nullable` are counted from section 6's DDL:
	// `events` has 12 named columns, 56 slots of which the 32 `i`, `f`, `b` and `t` slots are Nullable, and `extra`,
	// `rec_seq`, `gen` and `retention_days`. Assumption: a Nullable column has a second stream for its null map.
	// `extraFiles` is an assumption: 6 for the dictionaries of 3 LowCardinality columns, 6 for the extra streams of
	// the map column, and for `logs` 6 more for the `text` index and the set index.
	TABLE_FILES: { events: { columns: 72, nullable: 32, extraFiles: 12 }, logs: { columns: 19, nullable: 0, extraFiles: 18 } },
	// A data file and a marks file per stream.
	FILES_PER_STREAM: 2,
	// Checksums, column list, row count, primary index, partition and TTL files of a part.
	PART_METADATA_FILES: 10,
	// Parts left in one partition on one replica once merges settle.
	PARTS_PER_PARTITION: 8,
	// MB per request for the bytes of a file: one multipart piece on upload, one ranged read on download.
	R2_UPLOAD_PART_MB: 16,
	R2_READ_REQUEST_MB: 8,
	// Times a part is rewritten on the cold volume by a merge or by the retention TTL. The MergeTree page above
	// advises against `prefer_not_to_merge`, so merges continue there.
	COLD_REWRITES_PER_PART: 1,
	// 14-privacy-security-compliance.md, deletion: one monthly job rewrites every part that holds a deleted row, "on
	// the cold volume too, and a person's or a project's rows sit in almost every weekly partition". A merged part
	// spans every project, so one old project or person per month touches every part. The value is the share of
	// parts rewritten each month.
	DELETE_PASS_PART_SHARE: 1,
	// The job runs just before the monthly full backup, so the full uploads the rewritten parts and no incremental
	// does. Section 14's 38 days for deleted data to leave every backup need the same order. Set to false to price
	// the other order.
	DELETE_PASS_BEFORE_FULL: true,
	// Share of the cold volume that queries read from R2 each month because the cache did not hold it.
	COLD_QUERY_READ_SHARE: 0.1,

	// ---- Compute ----
	// Assumption. No Mesh number exists. Section 17 measures it as a gate.
	GATEWAY_LINES_PER_CORE_SECOND: 25000,
	// 06-ingest-storage.md, design targets.
	LOADER_LINES_PER_CORE_SECOND: 50000,
	// 06-ingest-storage.md, design targets: a burst of 10 times the average for 10 minutes. `gateway` must accept it.
	PEAK_TO_AVERAGE: 10,
	// 17-testing-evaluation.md, load tests: loader lag is back under 30 seconds within 30 minutes of the burst.
	// The loader therefore needs (10 x 600 + 1,800) / 2,400 = 3.25 times the average rate.
	BURST_SECONDS: 600,
	BURST_RECOVERY_SECONDS: 1800,
	// storage.md section 7: about 7,200 rows per second per core on a ClickHouse server.
	CLICKHOUSE_ROWS_PER_CORE_SECOND: 7200,
	// 06-ingest-storage.md: one `logs` row and one `events` row per record.
	ROWS_PER_LINE: 2,
	// 06-ingest-storage.md, miner: a cluster becomes a new-shape job at 5 records.
	CLUSTER_JOB_THRESHOLD: 5,

	// ---- Fixed services ----
	// Every amount is an assumption in USD per month at the three stages. The research has no price for any of
	// them. market-and-pricing.md section 4 lists one responder seat at Better Stack at $34, the only data point.
	FIXED_SERVICES: [
		{ name: "Cloudflare plan for WAF and rate rules", usd: [25, 25, 250] },
		{ name: "Cloudflare Load Balancing", usd: [25, 25, 25] },
		{ name: "Uptime checks, phone paging and status page", usd: [50, 50, 50] },
		{ name: "Email provider", usd: [20, 20, 20] },
		{ name: "Domains", usd: [5, 5, 5] },
	],
	// Assumption. 14-privacy-security-compliance.md: one outside test with a retest before public launch.
	// The model spreads it over the first 12 months of that stage.
	PEN_TEST: { usd: 12000, months: 12, stage: "Public launch" },

	// ---- LLM prices, USD per 1M tokens, US zero-retention endpoints ----
	// openrouter-deepseek.md section 2a: `inference-net/us`, the top of the "realistic" range.
	FAST_PRICE: { in: 0.08, out: 0.666 },
	// openrouter-deepseek.md section 2a: `wafer/us`, the cheapest healthy endpoint.
	FAST_PRICE_LOW: { in: 0.036, out: 0.5 },
	// openrouter-deepseek.md section 2a: `together/us`, the cheapest endpoint above the low-price group.
	FAST_PRICE_HIGH: { in: 0.375, out: 1.5 },
	// openrouter-deepseek.md section 10: `anthropic/claude-sonnet-5.5` and `openai/gpt-6.2-sol` on the US domain.
	STRONG_PRICE: { in: 2.2, out: 11 },
	// openrouter-deepseek.md section 10: `moonshotai/kimi-k3.1-pro`, "from" prices.
	STRONG_PRICE_LOW: { in: 0.253, out: 8.8 },
	// openrouter-deepseek.md section 10: `anthropic/claude-opus-5.5` on the US domain.
	STRONG_PRICE_HIGH: { in: 4.4, out: 22 },
	// openrouter-deepseek.md section 2a: cached input on `inference-net/us`. Used only in the cache-read case.
	FAST_CACHE_READ_PRICE: 0.008,
	// openrouter-deepseek.md section 7: 8% credit purchase fee on the Business plan.
	OPENROUTER_FEE: 0.08,
	// Reasoning tokens are billed as output. openrouter-deepseek.md section 11 did not measure their count,
	// so every `reasoningOut` below is an assumption. Sections 8 and 10 set reasoning effort `low`.

	// ---- Structuring calls, 10-structuring-agent.md ----
	// An `enrich` request targets 14,000 input tokens and caps output at 4,000, reasoning included.
	ENRICH: { tokensIn: 14000, visibleOut: 3000, reasoningOut: 1000 },
	// A batch holds up to 8 shapes of one file. Assumption: 2 per call at steady state, 8 at onboarding.
	SHAPES_PER_ENRICH: 2,
	SHAPES_PER_ENRICH_ONBOARDING: 8,
	// `repair` is at most one `fast` call per shape. Tokens are 17-testing-evaluation.md's per-call assumption plus reasoning.
	REPAIR: { tokensIn: 6000, visibleOut: 1500, reasoningOut: 1000 },
	// Assumption. Share of new templates that need a `repair` call.
	REPAIR_SHARE: 0.2,
	// `investigate` runs on `strong`: up to 8 turns, 32,000 input tokens per turn, 120,000 per run.
	// Assumption inside those caps: 6 turns of 12,000 input tokens.
	INVESTIGATE: { turns: 6, tokensIn: 12000, visibleOut: 600, reasoningOut: 400 },
	// Assumption. With the shares above, calls per new template equal 17-testing-evaluation.md's target of 1.3.
	INVESTIGATE_SHARE: 0.1,
	// 17-testing-evaluation.md, metrics: 80 model calls per million lines on a cold benchmark replay.
	REPLAY_CALLS_PER_M_LINES: 80,
	// 10-structuring-agent.md: a project's starting daily budget is 500 `fast` calls and 20 `strong` runs.
	DAILY_FAST_CALLS: 500,
	DAILY_STRONG_RUNS: 20,

	// ---- Dashboard agent calls, 08-dashboard-agent.md ----
	// One `fast` call per run, never `strong`. A `weekly_review` with changes: 5,500 in, 1,400 out, of which 1,000 reasoning.
	DASHBOARD_CALL: { tokensIn: 5500, visibleOut: 400, reasoningOut: 1000 },
	// "About 12 calls in its first month and 5 to 8 per month after that." The model takes 8.
	DASHBOARD_CALLS_PER_MONTH: 8,
	DASHBOARD_CALLS_FIRST_MONTH: 12,

	// ---- Chat requests, 09-chat-agent.md, cost per request. Tokens are totals over the request's calls ----
	// Simple answer: 2 calls, 14,000 in, 650 out of which 250 reasoning. 6,600 of the input can be cache reads.
	CHAT_SIMPLE: { calls: 2, tokensIn: 14000, visibleOut: 400, reasoningOut: 250, cachedIn: 6600 },
	// Multi-step answer: 5 calls, 55,000 in, 2,000 out of which 750 reasoning. About 80% of the input can be cache reads.
	CHAT_MULTI: { calls: 5, tokensIn: 55000, visibleOut: 1250, reasoningOut: 750, cachedIn: 44000 },
	// Thread compaction, about once per 8 turns: 7,000 in, 400 out.
	CHAT_COMPACTION: { tokensIn: 7000, visibleOut: 400, reasoningOut: 0 },
	CHAT_COMPACTION_SHARE: 0.125,
	// Number repair: 8,000 in, 150 out. Its rate is an assumption.
	CHAT_NUMBER_REPAIR: { tokensIn: 8000, visibleOut: 150, reasoningOut: 0 },
	CHAT_NUMBER_REPAIR_SHARE: 0.1,
	// Assumption. Share of chat requests that are multi-step.
	CHAT_MULTI_SHARE: 0.3,
	// "The starting assumption for section 16 is that 5% of turns" move to `strong`.
	// Assumption: an escalated turn is a multi-step answer.
	CHAT_STRONG_SHARE: 0.05,
	// Section 9 asks for the price with no cache reads. Set to true for the cache-read case.
	CHAT_CACHE_READS: false,

	// ---- Project sizes. Volumes are from the brief. Use per month is an assumption ----
	SIZES: [
		{ name: "Small", gb: 5, newTemplates: 10, onboardingTemplates: 150, chats: 15 },
		{ name: "Medium", gb: 100, newTemplates: 40, onboardingTemplates: 400, chats: 200 },
		{ name: "Large", gb: 2000, newTemplates: 150, onboardingTemplates: 2000, chats: 1500 },
	],
	// Assumption. Projects per 10 paying projects in the reference mix.
	MIX: { Medium: 9, Large: 1 },
	// Assumption. Free projects per paying project at public launch.
	FREE_PER_PAID: 10,

	// ---- Pricing (decision D13: one meter, per GB ingested, AI included, unlimited seats) ----
	// Every price, allowance and budget in this block is a proposal of section 16.
	// Each one is an assumption until the founder approves it.
	FREE_GB: 5,
	// The three candidate lists, USD per GB at each step, in whole cents. The founder asked for a price near the
	// middle of the market.
	PRICE_LISTS: [[0.3, 0.24, 0.18], [0.4, 0.32, 0.25], [0.5, 0.4, 0.3]],
	// Monthly ingest up to which each step applies.
	STEP_BOUNDS_GB: [100, 1000, Infinity],
	// The rule that picks a list. Both numbers are reference-mix margins before the fixed floor.
	RULE_PLANNING_MARGIN: 0.6,
	RULE_FALLBACK_MARGIN: 0.3,
	// Proposal. A record bills as at least this many bytes. Set to 0 for no minimum.
	MIN_BILLABLE_BYTES: 200,
	// market-and-pricing.md section 4: vendors that price per record, USD per 1M records.
	PER_RECORD_VENDORS: [
		{ name: "Dash0", usd: 0.6 },
		{ name: "Datadog's 15-day index on annual terms", usd: 1.7 },
	],
	// Add-on: USD per GB ingested for each extra 30 days of `logs` in ClickHouse.
	LOGS_EXTRA_30D_USD: 0.1,
	// Add-on: USD per GB ingested for each month a Parquet archive of `logs` stays in R2.
	ARCHIVE_USD_PER_GB_MONTH: 0.01,
	// The customer-facing allowance, per organization per month. 13-product-surface.md: chat pauses at the cap.
	CHAT_ALLOWANCE: { free: 50, paidBase: 100, paidPerGb: 3 },
	// The operator's structuring budget in new shapes, per project per month.
	// 15-reliability-operations.md: section 16 sets the amounts.
	SHAPE_BUDGET: { free: 50, paidBase: 100, paidPerGb: 1 },
	// The same budget during a project's first 30 days. These are the first pass's amounts.
	// They cover the onboarding templates assumed for each project size.
	ONBOARDING_SHAPE_BUDGET: { free: 150, paidBase: 300, paidPerGb: 1 },
	// The margin a paying project must keep when it spends the chat allowance and the structuring budget in full.
	// It was 40% before the planning case priced 67 days on NVMe, the read cache and `args`.
	WORST_CASE_MARGIN: 0.35,
	// Proposal for sections 10 and 17. Structuring model calls per 1M lines after warm-up,
	// counted over all projects that are older than 30 days.
	WARM_TARGET_CALLS_PER_M_LINES: 0.25,
	// The share of revenue that the task set for structuring cost on the Medium project.
	STRUCTURING_REVENUE_SHARE: 0.05,
	// Free-plan daily structuring budget. The paid plan keeps section 10's 500 and 20.
	FREE_DAILY_FAST_CALLS: 50,
	FREE_DAILY_STRONG_RUNS: 2,
	// Starting values. Global budgets per day in USD at the three stages, per purpose.
	GLOBAL_DAILY_USD: { structuring: [60, 180, 600], chat: [10, 30, 100], dashboard: [5, 15, 50] },
	// https://stripe.com/pricing, read 2026-11-26: card charge 2.9% + $0.30, Billing 0.7% of volume, Tax 0.5% per transaction.
	STRIPE_CARD_PERCENT: 0.029,
	STRIPE_BILLING_PERCENT: 0.007,
	STRIPE_TAX_PERCENT: 0.005,
	STRIPE_FIXED_USD: 0.3,

	// ---- Competitor list prices, market-and-pricing.md sections 1, 3 and 4 ----
	COMPETITORS: [
		{ name: "PostHog Logs", freeGb: 10, steps: [{ upToGb: 300, usd: 0.25 }, { upToGb: Infinity, usd: 0.15 }], platformUsd: 0, minimumUsd: 0, includedGb: 0, retention: "14 days" },
		{ name: "ClickStack, list after GA", freeGb: 0, steps: [{ upToGb: Infinity, usd: 0.2 }], platformUsd: 0, minimumUsd: 0, includedGb: 0, retention: "30 days" },
		{ name: "SigNoz Cloud", freeGb: 0, steps: [{ upToGb: Infinity, usd: 0.3 }], platformUsd: 0, minimumUsd: 49, includedGb: 0, retention: "15 days" },
		{ name: "New Relic, data only", freeGb: 100, steps: [{ upToGb: Infinity, usd: 0.4 }], platformUsd: 0, minimumUsd: 0, includedGb: 0, retention: "not stated" },
		{ name: "Sentry Logs, Team plan", freeGb: 5, steps: [{ upToGb: Infinity, usd: 0.5 }], platformUsd: 29, minimumUsd: 0, includedGb: 0, retention: "30 to 90 days" },
		{ name: "Sazabi, Startup plan, ingest only", freeGb: 0, steps: [{ upToGb: Infinity, usd: 0.1 }], platformUsd: 200, minimumUsd: 0, includedGb: 200, retention: "30 days" },
	],

	// ---- Scenario multipliers. All are 1 in the base case ----
	STRONG_SHARE_SCALE: 1,
	REASONING_SCALE: 1,
	CHAT_SCALE: 1,
	NEW_TEMPLATE_SCALE: 1,
});


const stepsOf = (usdPerStep) => INPUTS.STEP_BOUNDS_GB.map((upToGb, i) => ({ upToGb, usd: usdPerStep[i] }));
// The storage design if no object store passes the cold volume gate: every `events` row stays on NVMe.
const FALLBACK = { EVENTS_HOT_DAYS: INPUTS.PAID_PLAN.eventsDays };
// The first design: every `events` row on NVMe, a random `rec_id` in both tables, no `rec_seq`, `ingest_ts`, `args`
// or `gen`, the narrow rollup key, and a weekly full backup whose previous chain is kept 7 days.
const FIRST_DESIGN = { ...FALLBACK, LOGS_ID_BYTES: INPUTS.RANDOM_ID_BYTES, EVENTS_ID_BYTES: INPUTS.RANDOM_ID_BYTES, EVENTS_GEN_BYTES: 0, ARGS_RECORD_SHARE: 0, ROLLUP_WIDER_KEY_BYTES_PER_LINE: 0, BACKUP_FULL_EVERY_DAYS: 7 };
// The same design as the first pass costed it: both tables at 10x with the IDs inside the ratio, 1.3 backup copies,
// tables filling 70% of NVMe, no R2 requests for parts or backups, and `gateway` and `loader` pooled on whole hosts
// at the 10x peak.
const FIRST_DESIGN_AS_PUBLISHED = { ...FIRST_DESIGN, EVENTS_CONTENT_RATIO: 10, LOGS_ID_BYTES: 0, EVENTS_ID_BYTES: 0, BACKUP_COPIES: 1.3, NVME_CEILING: 0.7, COUNT_PART_REQUESTS: false, LOADER_PEAK_TO_AVERAGE: INPUTS.PEAK_TO_AVERAGE, HOST_CORES: { ...INPUTS.HOST_CORES, split: { gateway: INPUTS.SMALL_NODE_CORES, loader: INPUTS.SMALL_NODE_CORES } } };
const FIRST_DESIGN_PUBLISHED_USD_PER_GB = 0.3195;
// The design changes since, in the order they were adopted. Each `set` is applied on top of the rows above it,
// and the last row is the planning case.
const DESIGN_STEPS = [
	{ label: "First design, as the first pass costed it", state: FIRST_DESIGN_AS_PUBLISHED },
	{ label: "The same design, costed with this model's method", state: FIRST_DESIGN },
	{ label: "No random record ID. `rec_seq` in both tables, `ingest_ts` in `events`", set: { LOGS_ID_BYTES: INPUTS.LOGS_ID_BYTES, EVENTS_ID_BYTES: INPUTS.EVENTS_ID_BYTES } },
	{ label: "`events` on the cold volume after 60 days, weekly partitions, read cache", set: { EVENTS_HOT_DAYS: INPUTS.EVENTS_HOT_DAYS } },
	{ label: "A monthly full backup in place of a weekly one", set: { BACKUP_FULL_EVERY_DAYS: INPUTS.BACKUP_FULL_EVERY_DAYS } },
	{ label: "`args` in `logs`, `gen` in `events`, the wider `event_counts_1m` key", set: { ARGS_RECORD_SHARE: INPUTS.ARGS_RECORD_SHARE, EVENTS_GEN_BYTES: INPUTS.EVENTS_GEN_BYTES, ROLLUP_WIDER_KEY_BYTES_PER_LINE: INPUTS.ROLLUP_WIDER_KEY_BYTES_PER_LINE } },
];

function model(overrides = {}) {
	const p = { ...INPUTS, ...overrides };
	p.STRIPE_PERCENT = p.STRIPE_CARD_PERCENT + p.STRIPE_BILLING_PERCENT + p.STRIPE_TAX_PERCENT;
	const secondsPerMonth = p.DAYS_PER_MONTH * 86400;
	const linesPerGb = 1e9 / p.BYTES_PER_LINE;
	// Billed bytes per measured byte under the minimum billable size. The model gives every record the same size.
	const billFactor = Math.max(1, p.MIN_BILLABLE_BYTES / p.BYTES_PER_LINE);

	// Cost of one call or request. `cached` input tokens pay the cache-read price.
	const callUsd = (c, price, cached = 0) =>
		(((c.tokensIn - cached) * price.in + cached * p.FAST_CACHE_READ_PRICE + (c.visibleOut + c.reasoningOut * p.REASONING_SCALE) * price.out) / 1e6) * (1 + p.OPENROUTER_FEE);
	const share = (x) => Math.min(1, x * p.STRONG_SHARE_SCALE);

	const enrichCall = callUsd(p.ENRICH, p.FAST_PRICE);
	const repairCall = callUsd(p.REPAIR, p.FAST_PRICE);
	const investigateRun = p.INVESTIGATE.turns * callUsd(p.INVESTIGATE, p.STRONG_PRICE);
	const template = (shapesPerCall) => {
		const fast = enrichCall / shapesPerCall + p.REPAIR_SHARE * repairCall;
		const strong = share(p.INVESTIGATE_SHARE) * investigateRun;
		return { fast, strong, total: fast + strong, calls: 1 / shapesPerCall + p.REPAIR_SHARE + share(p.INVESTIGATE_SHARE) * p.INVESTIGATE.turns };
	};
	const structuring = { enrichCall, repairCall, investigateRun, ...template(p.SHAPES_PER_ENRICH), onboarding: template(p.SHAPES_PER_ENRICH_ONBOARDING) };
	structuring.dailyBudgetUsd = (fastCalls, strongRuns) => fastCalls * enrichCall + strongRuns * investigateRun;
	const dashboard = { total: callUsd(p.DASHBOARD_CALL, p.FAST_PRICE) };

	const cachedOf = (c) => (p.CHAT_CACHE_READS ? c.cachedIn : 0);
	const chat = {
		simple: callUsd(p.CHAT_SIMPLE, p.FAST_PRICE, cachedOf(p.CHAT_SIMPLE)),
		multi: callUsd(p.CHAT_MULTI, p.FAST_PRICE, cachedOf(p.CHAT_MULTI)),
		multiStrong: callUsd(p.CHAT_MULTI, p.STRONG_PRICE),
		compaction: callUsd(p.CHAT_COMPACTION, p.FAST_PRICE),
		numberRepair: callUsd(p.CHAT_NUMBER_REPAIR, p.FAST_PRICE),
	};
	chat.fast = (1 - p.CHAT_MULTI_SHARE) * chat.simple + p.CHAT_MULTI_SHARE * chat.multi + p.CHAT_COMPACTION_SHARE * chat.compaction + p.CHAT_NUMBER_REPAIR_SHARE * chat.numberRepair;
	chat.strong = share(p.CHAT_STRONG_SHARE) * chat.multiStrong;
	chat.total = chat.fast + chat.strong;
	const tokens = (c) => c.tokensIn + c.visibleOut + c.reasoningOut;
	chat.tokens = (1 - p.CHAT_MULTI_SHARE) * tokens(p.CHAT_SIMPLE) + (p.CHAT_MULTI_SHARE + share(p.CHAT_STRONG_SHARE)) * tokens(p.CHAT_MULTI) + p.CHAT_COMPACTION_SHARE * tokens(p.CHAT_COMPACTION) + p.CHAT_NUMBER_REPAIR_SHARE * tokens(p.CHAT_NUMBER_REPAIR);

	const rowBytes = { logsContent: p.RATIO_REFERENCE_BYTES / p.LOGS_RATIO, eventsContent: p.RATIO_REFERENCE_BYTES / p.EVENTS_CONTENT_RATIO, args: p.ARGS_RECORD_SHARE * p.ARGS_BYTES_PER_RECORD };
	rowBytes.logs = rowBytes.logsContent + p.LOGS_ID_BYTES + rowBytes.args;
	rowBytes.events = rowBytes.eventsContent + p.EVENTS_ID_BYTES + p.EVENTS_GEN_BYTES;

	// The design has a cold volume when `events` leave NVMe before the paid plan's retention ends.
	// Only then does the read cache take its share of the disk.
	const hasCold = p.EVENTS_HOT_DAYS < p.PAID_PLAN.eventsDays;
	const nvmeFill = p.NVME_CEILING - (hasCold ? p.READ_CACHE_SHARE : 0);
	// GB of tables that one data node carries. CPU can lower it below what the disk holds.
	const usableGbPerNode = (p.DATA_NODE_NVME_GB * nvmeFill) / p.DATA_NODE_CPU_FACTOR;
	const nvmeUsdPerGbMonth = p.DATA_NODE_USD / usableGbPerNode;

	// Compressed GB held per replica, per raw GB ingested each month. `maxDays` caps retention at a project's age.
	const held = (plan, maxDays = Infinity) => {
		const months = (days) => Math.min(days, maxDays) / p.DAYS_PER_MONTH;
		const perLine = (bytes) => bytes / p.BYTES_PER_LINE;
		const logs = months(plan.logsDays) * perLine(rowBytes.logsContent * (1 + p.TEXT_INDEX_OVERHEAD) + p.LOGS_ID_BYTES + rowBytes.args);
		const eventsPerMonth = perLine(rowBytes.events);
		const hotDays = Math.min(plan.eventsDays, p.EVENTS_HOT_DAYS);
		const eventsHot = months(hotDays) * eventsPerMonth;
		const eventsCold = (months(plan.eventsDays) - months(hotDays)) * eventsPerMonth;
		const rollups = months(plan.eventsDays) * perLine(p.ROLLUP_BYTES_PER_LINE + p.ROLLUP_WIDER_KEY_BYTES_PER_LINE);
		return { logs, eventsHot, eventsCold, rollups, eventsPerMonth, nvme: logs + eventsHot + rollups, all: logs + eventsHot + rollups + eventsCold };
	};
	const paidHeld = held(p.PAID_PLAN);
	const pairCapacityGb = usableGbPerNode / paidHeld.nvme;

	// Copies of every table that the backup bucket holds, averaged over a chain's life. The current chain is one
	// full and the incrementals taken so far. The previous chain is one full and all its incrementals, kept for
	// a few days of each chain.
	const chainDays = p.BACKUP_FULL_EVERY_DAYS;
	const backup = {
		fullsPerMonth: p.DAYS_PER_MONTH / chainDays,
		current: 1 + (p.BACKUP_INCREMENTAL_SHARE * (chainDays - 1)) / 2,
		previous: (Math.min(p.BACKUP_PREVIOUS_CHAIN_DAYS, chainDays) / chainDays) * (1 + p.BACKUP_INCREMENTAL_SHARE * (chainDays - 1)),
		peak: 2 + p.BACKUP_INCREMENTAL_SHARE * (chainDays - 1 + Math.min(p.BACKUP_PREVIOUS_CHAIN_DAYS, chainDays)),
	};
	backup.copies = p.BACKUP_COPIES ?? backup.current + backup.previous;
	// A delete pass that runs after the full makes the next incremental upload every rewritten part again.
	// That copy stays for half a chain on average, and then for as long as a previous chain is kept.
	backup.rewritten = p.DELETE_PASS_BEFORE_FULL ? 0 : p.DELETE_PASS_PART_SHARE * (0.5 + p.BACKUP_PREVIOUS_CHAIN_DAYS / chainDays);

	// R2 objects of one part: a data file and a marks file per stream, plus the part's own files.
	const filesOf = (t) => (t.columns + t.nullable) * p.FILES_PER_STREAM + t.extraFiles + p.PART_METADATA_FILES;
	const files = { events: filesOf(p.TABLE_FILES.events), logs: filesOf(p.TABLE_FILES.logs) };
	const partitions = {
		events: p.PAID_PLAN.eventsDays / p.EVENTS_PARTITION_DAYS,
		logs: p.PAID_PLAN.logsDays / p.LOGS_PARTITION_DAYS,
		cold: hasCold ? (p.PAID_PLAN.eventsDays - p.EVENTS_HOT_DAYS) / p.EVENTS_PARTITION_DAYS : 0,
		movedPerMonth: hasCold ? p.DAYS_PER_MONTH / p.EVENTS_PARTITION_DAYS : 0,
	};
	// R2 requests per month of the cold volume and of backups. `parts`, `objectsA` and `objectsB` belong to one
	// pair of data nodes, whatever it holds: one request per object written or read. `gbWritten` and `gbRead` are
	// compressed GB per raw GB ingested at retention `h`, and they add one request per multipart piece or ranged read.
	// Rollup parts are left out. They are two narrow tables.
	const requestRows = (h) => {
		if (!p.COUNT_PART_REQUESTS) return [];
		const [R, P, F] = [p.REPLICAS, p.PARTS_PER_PARTITION, files.events];
		const moved = R * partitions.movedPerMonth * P;
		const rewritten = moved * p.COLD_REWRITES_PER_PART;
		const deleted = R * partitions.cold * P * p.DELETE_PASS_PART_SHARE;
		const queried = R * partitions.cold * P * p.COLD_QUERY_READ_SHARE;
		const fulls = backup.fullsPerMonth;
		const incrementalDays = p.DAYS_PER_MONTH - fulls;
		const reuploaded = p.DELETE_PASS_BEFORE_FULL ? 0 : p.DELETE_PASS_PART_SHARE;
		// A project on the free plan never reaches the cold volume, so `h.eventsCold` is 0 and it moves no bytes.
		const movedGb = h.eventsCold > 0 ? R * h.eventsPerMonth : 0;
		return [
			{ label: "Move to the cold volume", parts: moved, objectsA: moved * F, objectsB: 0, gbWritten: movedGb, gbRead: 0 },
			{ label: "Merge or TTL rewrite on the cold volume", parts: rewritten, objectsA: rewritten * F, objectsB: rewritten * F, gbWritten: movedGb * p.COLD_REWRITES_PER_PART, gbRead: movedGb * p.COLD_REWRITES_PER_PART },
			{ label: "Monthly delete pass on the cold volume", parts: deleted, objectsA: deleted * F, objectsB: deleted * F, gbWritten: R * h.eventsCold * p.DELETE_PASS_PART_SHARE, gbRead: R * h.eventsCold * p.DELETE_PASS_PART_SHARE },
			{ label: "Queries that miss the read cache", parts: queried, objectsA: 0, objectsB: queried * F, gbWritten: 0, gbRead: R * h.eventsCold * p.COLD_QUERY_READ_SHARE },
			{ label: "Full backup, one replica", parts: fulls * P * (partitions.events + partitions.logs), objectsA: fulls * P * (partitions.events * F + partitions.logs * files.logs), objectsB: fulls * P * partitions.cold * F, gbWritten: fulls * h.all, gbRead: fulls * h.eventsCold },
			{ label: "Daily incremental backups, one replica", parts: incrementalDays * P * 2, objectsA: incrementalDays * P * (F + files.logs), objectsB: 0, gbWritten: (incrementalDays * p.BACKUP_INCREMENTAL_SHARE + reuploaded) * h.all, gbRead: 0 },
		];
	};
	const requests = (h) => {
		const rows = requestRows(h);
		const sum = (f) => rows.reduce((a, r) => a + f(r), 0);
		return { rows, objectsA: sum((r) => r.objectsA), objectsB: sum((r) => r.objectsB), bytesA: (sum((r) => r.gbWritten) * 1000) / p.R2_UPLOAD_PART_MB, bytesB: (sum((r) => r.gbRead) * 1000) / p.R2_READ_REQUEST_MB };
	};
	const pairRequests = requests(paidHeld);
	const requestUsd = (classA, classB) => (classA * p.R2_CLASS_A_USD_PER_M + classB * p.R2_CLASS_B_USD_PER_M) / 1e6;
	// The same for counts in millions, after the account's free requests.
	const billedRequestUsd = (classAM, classBM) => Math.max(0, classAM - p.R2_FREE_CLASS_A_M) * p.R2_CLASS_A_USD_PER_M + Math.max(0, classBM - p.R2_FREE_CLASS_B_M) * p.R2_CLASS_B_USD_PER_M;

	// Cores per GB of monthly ingest. `gateway` must accept the whole burst. The loader only has to drain it
	// within the recovery time, which takes a smaller multiple of the average rate.
	const linesPerSecondPerGb = linesPerGb / secondsPerMonth;
	const loaderPeak = p.LOADER_PEAK_TO_AVERAGE ?? (p.PEAK_TO_AVERAGE * p.BURST_SECONDS + p.BURST_RECOVERY_SECONDS) / (p.BURST_SECONDS + p.BURST_RECOVERY_SECONDS);
	const coresPerGb = { gateway: (linesPerSecondPerGb * p.PEAK_TO_AVERAGE) / p.GATEWAY_LINES_PER_CORE_SECOND, loader: (linesPerSecondPerGb * loaderPeak) / p.LOADER_LINES_PER_CORE_SECOND };
	// Unit tables price the public launch layout: a GB pays for its share of an edge host and of an app host.
	const hostUsdPerGb = (role) => (coresPerGb[role] / p.HOST_CORES.split[role]) * p.SMALL_NODE_USD;
	const segmentGb = p.SEGMENT_DAYS / p.DAYS_PER_MONTH / p.SEGMENT_RATIO;

	// Linear cost of one raw GB per month. Used for unit tables. Totals count real servers instead.
	const perGb = (plan, maxDays) => {
		const h = held(plan, maxDays);
		const nvme = h.nvme * p.REPLICAS * nvmeUsdPerGbMonth;
		const cold = h.eventsCold * p.REPLICAS * p.R2_USD_PER_GB_MONTH;
		const req = requests(h);
		// A pair's per-object requests are shared out like its price, by the NVMe that a GB holds.
		const pairShare = h.nvme / usableGbPerNode;
		const classA = req.bytesA + req.objectsA * pairShare;
		const classB = req.bytesB + req.objectsB * pairShare;
		const ops = requestUsd(classA, classB);
		const backupGb = h.all * (backup.copies + backup.rewritten);
		const backups = backupGb * p.R2_USD_PER_GB_MONTH;
		const segments = segmentGb * p.R2_USD_PER_GB_MONTH;
		const hosts = { gateway: hostUsdPerGb("gateway"), loader: hostUsdPerGb("loader") };
		const compute = hosts.gateway + hosts.loader;
		const storage = nvme + cold + ops + backups + segments;
		return { held: h, nvme, cold, ops, classA, classB, req, backups, segments, hosts, compute, storage, total: storage + compute, r2Gb: backupGb + h.eventsCold * p.REPLICAS + segmentGb };
	};

	const tiered = (gb, steps, freeGb) => {
		let usd = 0;
		let from = freeGb;
		for (const step of steps) {
			if (gb > from) usd += (Math.min(gb, step.upToGb) - from) * step.usd;
			from = Math.max(from, step.upToGb);
		}
		return usd;
	};
	const revenue = (billedGb) => tiered(billedGb, p.PRICE_STEPS, p.FREE_GB);
	const stripe = (usd) => (usd > 0 ? usd * p.STRIPE_PERCENT + p.STRIPE_FIXED_USD : 0);

	// `size.gb` is measured bytes. `use.free` models a project that stops at the free allowance.
	const project = (size, use = {}) => {
		const gb = use.free ? Math.min(size.gb, p.FREE_GB / billFactor) : size.gb;
		const billedGb = gb * billFactor;
		const free = use.free ?? billedGb <= p.FREE_GB;
		const plan = free ? p.FREE_PLAN : p.PAID_PLAN;
		const unit = perGb(plan);
		const shapes = use.shapes ?? size.newTemplates * p.NEW_TEMPLATE_SCALE;
		const chats = use.chats ?? size.chats * p.CHAT_SCALE;
		const rev = free ? 0 : revenue(billedGb);
		const c = {
			nvme: gb * unit.nvme,
			cold: gb * unit.cold,
			ops: gb * unit.ops,
			backups: gb * (unit.backups + unit.segments),
			compute: gb * unit.compute,
			structuring: shapes * structuring.total,
			dashboard: p.DASHBOARD_CALLS_PER_MONTH * dashboard.total,
			chat: chats * chat.total,
			stripe: stripe(rev),
		};
		c.llm = c.structuring + c.dashboard + c.chat;
		const cost = c.nvme + c.cold + c.ops + c.backups + c.compute + c.llm + c.stripe;
		return { size, gb, billedGb, free, plan, unit, shapes, rev, c, cost, margin: rev > 0 ? (rev - cost) / rev : null, onboarding: size.onboardingTemplates * structuring.onboarding.total + p.DASHBOARD_CALLS_FIRST_MONTH * dashboard.total, heldGb: gb * unit.held.nvme };
	};

	const cap = (billedGb, budget = p.SHAPE_BUDGET) => {
		const free = billedGb <= p.FREE_GB;
		return {
			chats: free ? p.CHAT_ALLOWANCE.free : p.CHAT_ALLOWANCE.paidBase + p.CHAT_ALLOWANCE.paidPerGb * billedGb,
			shapes: free ? budget.free : budget.paidBase + budget.paidPerGb * billedGb,
			dailyUsd: free ? structuring.dailyBudgetUsd(p.FREE_DAILY_FAST_CALLS, p.FREE_DAILY_STRONG_RUNS) : structuring.dailyBudgetUsd(p.DAILY_FAST_CALLS, p.DAILY_STRONG_RUNS),
		};
	};

	const sizeByName = Object.fromEntries(p.SIZES.map((s) => [s.name, s]));
	const paidPerUnit = Object.values(p.MIX).reduce((a, b) => a + b, 0);
	const unitProjects = [
		...Object.entries(p.MIX).map(([name, count]) => ({ p: project(sizeByName[name]), count })),
		{ p: project(sizeByName.Small, { free: true }), count: paidPerUnit * p.FREE_PER_PAID },
	];
	const sum = (f, keep = () => true) => unitProjects.reduce((a, u) => a + (keep(u.p) ? u.count * f(u.p) : 0), 0);
	const isPaid = (x) => !x.free;
	const unit = {
		gb: sum((x) => x.gb),
		billedGb: sum((x) => x.billedGb - p.FREE_GB, isPaid),
		rev: sum((x) => x.rev),
		cost: sum((x) => x.cost),
		heldGb: sum((x) => x.heldGb),
		r2Gb: sum((x) => x.gb * x.unit.r2Gb),
		bytesA: sum((x) => x.gb * x.unit.req.bytesA),
		bytesB: sum((x) => x.gb * x.unit.req.bytesB),
		llm: sum((x) => x.c.llm),
		stripe: sum((x) => x.c.stripe),
		shapes: sum((x) => x.shapes),
		projects: sum(() => 1),
		paid: paidPerUnit,
		// Cost lines of the mix. Every cost of a free project is in the last line.
		lines: {
			"NVMe on data nodes": sum((x) => x.c.nvme, isPaid),
			"Cold volume on R2": sum((x) => x.c.cold, isPaid),
			"R2 requests, cold volume and backups": sum((x) => x.c.ops, isPaid),
			"R2 backups and segments": sum((x) => x.c.backups, isPaid),
			"`gateway` and `loader` hosts": sum((x) => x.c.compute, isPaid),
			"LLM": sum((x) => x.c.llm, isPaid),
			"Stripe fees": sum((x) => x.c.stripe, isPaid),
			"Free projects, every cost": sum((x) => x.cost, (x) => x.free),
		},
	};
	unit.margin = (unit.rev - unit.cost) / unit.rev;
	// Average price per billed GB that gives the target margin on the reference mix.
	unit.priceFor = (target) => (unit.cost - unit.stripe + unit.paid * p.STRIPE_FIXED_USD) / (1 - p.STRIPE_PERCENT - target) / unit.billedGb;

	// R2 requests of the `segments` bucket per month, in millions. A stream writes at the flush rate while it has
	// records and one heartbeat per interval while it has none. The loader reads every segment once and lists.
	const segments = (stage, gateways = stage.gatewayHosts, busy = p.SEGMENT_BUSY_SHARE) => {
		const streams = gateways * stage.shards;
		const every = (seconds) => secondsPerMonth / seconds / 1e6;
		const puts = streams * (busy * p.FLUSHES_PER_SECOND * every(1) + (1 - busy) * every(p.HEARTBEAT_SECONDS));
		const streamLists = streams * every(p.STREAM_LIST_SECONDS);
		const prefixLists = stage.shards * every(p.PREFIX_LIST_SECONDS);
		const [classA, classB] = [puts + streamLists + prefixLists, puts];
		return { streams, puts, streamLists, prefixLists, classA, classB, usd: billedRequestUsd(classA, classB) };
	};
	// Hosts that run `gateway` and hosts that run `loader` at a volume. On a shared layout they are the same hosts.
	const hosts = (stage, gb) => {
		const cores = p.HOST_CORES[stage.layout];
		const need = (role) => Math.ceil((gb * coresPerGb[role]) / cores[role]);
		if (stage.layout === "shared") {
			const n = Math.max(stage.gatewayHosts, need("gateway"), need("loader"));
			return { gateway: n, loader: n, added: n - stage.gatewayHosts };
		}
		const [gateway, loader] = [Math.max(stage.gatewayHosts, need("gateway")), Math.max(stage.loaderHosts, need("loader"))];
		return { gateway, loader, added: gateway - stage.gatewayHosts + loader - stage.loaderHosts };
	};
	const hostCapacityGb = (stage) => {
		const cores = p.HOST_CORES[stage.layout];
		return { gateway: (stage.gatewayHosts * cores.gateway) / coresPerGb.gateway, loader: (stage.loaderHosts * cores.loader) / coresPerGb.loader };
	};
	const fixedServices = (stage) => {
		const i = p.STAGES.indexOf(stage);
		const monthly = p.FIXED_SERVICES.reduce((a, s) => a + s.usd[i], 0);
		const penTest = stage.name === p.PEN_TEST.stage ? p.PEN_TEST.usd / p.PEN_TEST.months : 0;
		return { monthly, penTest, total: monthly + penTest };
	};
	const floor = (stage) => {
		const servers = stage.dataPairs * p.REPLICAS * p.DATA_NODE_USD + stage.smallNodes * p.SMALL_NODE_USD;
		const install = (stage.dataPairs * p.REPLICAS * p.DATA_NODE_BASE_USD + stage.smallNodes * p.SMALL_NODE_USD) * p.INSTALL_FEE_MONTHS;
		return { servers, total: servers + stage.r2LineUsd, install, capacityGb: stage.dataPairs * pairCapacityGb };
	};

	// Whole-service month at a total ingest volume made of the reference mix, with real server counts.
	// R2 requests are those of the `segments` bucket, of each pair's parts, and of the bytes moved.
	const total = (stage, gb, withFixedServices = false) => {
		const n = gb / unit.gb;
		const dataPairs = Math.max(stage.dataPairs, Math.ceil((n * unit.heldGb) / usableGbPerNode));
		const h = hosts(stage, gb);
		const servers = dataPairs * p.REPLICAS * p.DATA_NODE_USD + (stage.smallNodes + h.added) * p.SMALL_NODE_USD;
		const seg = segments(stage, h.gateway);
		const r2Storage = Math.max(0, n * unit.r2Gb - p.R2_FREE_GB) * p.R2_USD_PER_GB_MONTH;
		const r2Requests = billedRequestUsd(seg.classA + (dataPairs * pairRequests.objectsA + n * unit.bytesA) / 1e6, seg.classB + (dataPairs * pairRequests.objectsB + n * unit.bytesB) / 1e6);
		const fixed = withFixedServices ? fixedServices(stage).total : 0;
		const cost = servers + r2Storage + r2Requests + fixed + n * unit.llm + n * unit.stripe;
		const rev = n * unit.rev;
		return { gb, paid: n * unit.paid, freeProjects: n * (unit.projects - unit.paid), dataNodes: dataPairs * p.REPLICAS, hosts: h, servers, r2Storage, r2Requests, fixed, llm: n * unit.llm, stripe: n * unit.stripe, cost, rev, margin: (rev - cost) / rev };
	};
	const breakEven = (stage, withFixedServices = false, stepGb = 50, maxGb = 500000) => {
		let lastLoss = -1;
		for (let gb = stepGb; gb <= maxGb; gb += stepGb) {
			const t = total(stage, gb, withFixedServices);
			if (t.rev < t.cost) lastLoss = gb;
		}
		return lastLoss + stepGb > maxGb ? null : lastLoss < 0 ? stepGb : lastLoss + stepGb;
	};

	return { p, secondsPerMonth, linesPerGb, billFactor, structuring, dashboard, chat, rowBytes, hasCold, nvmeFill, usableGbPerNode, nvmeUsdPerGbMonth, pairCapacityGb, backup, files, partitions, pairRequests, requestUsd, loaderPeak, coresPerGb, held, perGb, tiered, revenue, project, cap, unit, segments, hosts, hostCapacityGb, fixedServices, floor, total, breakEven, sizeByName };
}

const out = [];
const print = (text = "") => out.push(text);
const num = (x, d = 0) => x.toLocaleString("en-US", { minimumFractionDigits: d, maximumFractionDigits: d });
const usd = (x, d = 2) => (x < 0 ? "-$" : "$") + num(Math.abs(x), d);
const pct = (x, d = 0) => (x === null ? "n/a" : num(x * 100, d) + "%");
const table = (title, headers, rows) => {
	print(`\n### ${title}\n`);
	print(`| ${headers.join(" | ")} |`);
	print(`| ${headers.map(() => "---").join(" | ")} |`);
	for (const row of rows) print(`| ${row.join(" | ")} |`);
};
const note = (text) => print(`\n${text}`);
const checks = [];
const check = (ok, label) => checks.push({ ok, label });

// ---------- The rule picks the list that every later table uses
const meetsRule = (planning, fallback) => planning >= INPUTS.RULE_PLANNING_MARGIN && fallback >= INPUTS.RULE_FALLBACK_MARGIN;
const evaluate = (usdPerStep, design = {}) => {
	const steps = stepsOf(usdPerStep);
	const plan = model({ PRICE_STEPS: steps, ...design });
	const fb = model({ PRICE_STEPS: steps, ...design, ...FALLBACK });
	return { first: usdPerStep[0], steps, plan, fb, meets: meetsRule(plan.unit.margin, fb.unit.margin) };
};
const lists = INPUTS.PRICE_LISTS.map((usdPerStep) => evaluate(usdPerStep));
const recommended = lists.find((l) => l.meets) ?? null;
// Margins rise with price, so the last candidate is the closest one when no candidate meets the rule.
const working = recommended ?? lists.at(-1);
const listName = (l) => `${usd(l.first)} list`;
const run = (overrides = {}) => model({ PRICE_STEPS: working.steps, ...overrides });

const m = working.plan;
const fbm = working.fb;
const p = m.p;
const launch = p.STAGES[2];
const be = (gb) => (gb === null ? "none found" : `${num(gb)} GB`);

print("# Bind cost model output");
note(`Month: ${p.DAYS_PER_MONTH} days. Line: ${p.BYTES_PER_LINE} bytes. Lines per GB: ${num(m.linesPerGb)}. 5,000 GB per month is ${num((5000 * m.linesPerGb) / m.secondsPerMonth)} lines per second.`);
note(`Storage design: \`logs\` stay on NVMe for ${p.PAID_PLAN.logsDays} days. \`events\` are partitioned by week. The model holds them on NVMe for ${p.EVENTS_HOT_DAYS} days and then on a cold volume until day ${p.PAID_PLAN.eventsDays}, ${num(p.PAID_PLAN.eventsDays / p.DAYS_PER_MONTH, 1)} months. Rollups stay on NVMe for ${p.PAID_PLAN.eventsDays} days. No table stores a random record ID. Backups are a full every ${p.BACKUP_FULL_EVERY_DAYS} days with daily incrementals.`);
note(recommended
	? `Every table that needs a price uses the ${listName(working)}, the lowest candidate that meets the rule in table T6b.`
	: `No candidate list meets the rule in table T6b. Every table that needs a price uses the ${listName(working)}, the candidate that comes closest.`);

// ---------- T1
{
	const tokenPrice = (x) => `${usd(x.in, 3)} in, ${usd(x.out, 3)} out`;
	table("T1a. LLM prices per 1M tokens, US zero-retention endpoints", ["Tier", "Planning price", "Low case", "High case"], [
		["`fast`", tokenPrice(p.FAST_PRICE), tokenPrice(p.FAST_PRICE_LOW), tokenPrice(p.FAST_PRICE_HIGH)],
		["`strong`", tokenPrice(p.STRONG_PRICE), tokenPrice(p.STRONG_PRICE_LOW), tokenPrice(p.STRONG_PRICE_HIGH)],
	]);
	note(`OpenRouter fee on every dollar of inference: ${pct(p.OPENROUTER_FEE)}. Cached input on the \`fast\` planning endpoint: ${usd(p.FAST_CACHE_READ_PRICE, 3)} per 1M tokens, counted only in the cache-read case.`);

	const s = m.structuring;
	const c = m.chat;
	const row = (label, tier, calls, x, cost, d = 5) => [label, tier, calls, num(x.tokensIn * (x.turns ?? 1)), num(x.visibleOut * (x.turns ?? 1)), num(x.reasoningOut * (x.turns ?? 1)), usd(cost, d)];
	table("T1b. LLM cost per call or request", ["Call or request", "Tier", "Model calls", "Tokens in", "Visible tokens out", "Reasoning tokens", "Cost"], [
		row("`enrich`, one batch", "`fast`", 1, p.ENRICH, s.enrichCall),
		row("`repair`, one shape", "`fast`", 1, p.REPAIR, s.repairCall),
		row("`investigate`, one run", "`strong`", p.INVESTIGATE.turns, p.INVESTIGATE, s.investigateRun, 4),
		row("Dashboard run", "`fast`", 1, p.DASHBOARD_CALL, m.dashboard.total),
		row("Chat, simple answer", "`fast`", p.CHAT_SIMPLE.calls, p.CHAT_SIMPLE, c.simple),
		row("Chat, multi-step answer", "`fast`", p.CHAT_MULTI.calls, p.CHAT_MULTI, c.multi),
		row("Chat, multi-step answer", "`strong`", p.CHAT_MULTI.calls, p.CHAT_MULTI, c.multiStrong, 4),
		row("Chat, thread compaction", "`fast`", 1, p.CHAT_COMPACTION, c.compaction),
		row("Chat, number repair", "`fast`", 1, p.CHAT_NUMBER_REPAIR, c.numberRepair),
	]);

	const cached = run({ CHAT_CACHE_READS: true }).chat;
	const unit = (label, makeup, x) => [label, makeup, usd(x.fast, 5), usd(x.strong, 5), usd(x.total, 4), pct(x.strong / x.total)];
	const tpl = (x, shapes) => `${num(1 / shapes, 3)} \`enrich\`, ${p.REPAIR_SHARE} \`repair\`, ${p.INVESTIGATE_SHARE} \`investigate\`, ${num(x.calls, 2)} model calls`;
	const chatMix = `${pct(1 - p.CHAT_MULTI_SHARE)} simple, ${pct(p.CHAT_MULTI_SHARE)} multi-step, ${p.CHAT_COMPACTION_SHARE} compaction, ${p.CHAT_NUMBER_REPAIR_SHARE} number repair, ${pct(p.CHAT_STRONG_SHARE)} escalated`;
	table("T1c. LLM cost per unit of work", ["Unit", "Made of", "`fast` cost", "`strong` cost", "Cost per unit", "`strong` share of cost"], [
		unit("New template, steady state", tpl(s, p.SHAPES_PER_ENRICH), s),
		unit("New template, onboarding", tpl(s.onboarding, p.SHAPES_PER_ENRICH_ONBOARDING), s.onboarding),
		unit("Dashboard run", "1 call, never escalated", { fast: m.dashboard.total, strong: 0, total: m.dashboard.total }),
		unit("Chat request, no cache reads", chatMix, c),
		unit("Chat request, cache reads as in section 9", "same", cached),
	]);
	note(`An average chat request uses ${num(c.tokens)} tokens.`);
}

// ---------- T2
const paid = m.perGb(p.PAID_PLAN);
const linesM = (gb) => (gb * m.linesPerGb) / 1e6;
const perM = (x) => x / linesM(1);
const codePathPerM = perM(paid.total);
const firstStep = working.steps[0].usd;
const lastStep = working.steps.at(-1).usd;
const mediumProject = m.project(m.sizeByName.Medium);
{
	table("T2a. Code path, cost per 1 million lines, paid plan retention, planning case", ["Part", "Cost per 1M lines", "Cost per GB"], [
		["`gateway` hosts", usd(perM(paid.hosts.gateway), 5), usd(paid.hosts.gateway, 4)],
		["`loader` hosts", usd(perM(paid.hosts.loader), 5), usd(paid.hosts.loader, 4)],
		["NVMe on data nodes, both replicas", usd(perM(paid.nvme), 5), usd(paid.nvme, 4)],
		["Cold volume on R2, both copies", usd(perM(paid.cold), 5), usd(paid.cold, 4)],
		["R2 requests, cold volume and backups", usd(perM(paid.ops), 5), usd(paid.ops, 4)],
		["R2 backups", usd(perM(paid.backups), 5), usd(paid.backups, 4)],
		["R2 segments", usd(perM(paid.segments), 5), usd(paid.segments, 4)],
		["Code path total", usd(codePathPerM, 5), usd(paid.total, 4)],
	]);
	const s = m.structuring;
	const revPerM = perM(firstStep);
	table("T2b. Model path and blended cost per 1 million lines", ["New templates per 1M lines", "Lines that start a model job", "Model path", "Blended", "Model share of blended", "Model path as share of first-step revenue"],
		[0.01, 0.1, 1, 10, 100, 1000].map((rate) => {
			const modelUsd = rate * s.total;
			return [rate, pct(rate / 1e6, 6), usd(modelUsd, 5), usd(codePathPerM + modelUsd, 5), pct(modelUsd / (codePathPerM + modelUsd), 1), pct(modelUsd / revPerM, 1)];
		}));
	const rateForShare = (x) => (x * codePathPerM) / ((1 - x) * s.total);
	note(`First-step revenue per 1M lines: ${usd(revPerM, 4)}.`);
	note(`Model share of blended cost reaches 1% at ${num(rateForShare(0.01), 3)} new templates per 1M lines, 5% at ${num(rateForShare(0.05), 3)}, and 50% at ${num(rateForShare(0.5), 2)}.`);
	const jobsAtTarget = 1000 / p.CLUSTER_JOB_THRESHOLD;
	note(`If 99.9% of lines match a template and every other line sits in a cluster that starts a job at ${p.CLUSTER_JOB_THRESHOLD} records, that is ${num(jobsAtTarget)} jobs per 1M lines and ${usd(jobsAtTarget * s.total, 2)} of model cost.`);
	note(`With no escalation, a new template costs ${usd(s.fast, 5)}, and 1,000 per 1M lines cost ${usd(1000 * s.fast, 2)} against ${usd(codePathPerM, 4)} for the code path.`);

	const perCall = s.total / s.calls;
	const callsUsdPerGb = (rate) => rate * linesM(1) * perCall;
	const replay = p.REPLAY_CALLS_PER_M_LINES;
	note(`One structuring model call costs ${usd(perCall, 4)} on average, which is ${usd(s.total, 4)} per new template over ${num(s.calls, 2)} calls.`);
	note(`Section 17's cold benchmark replay runs at ${replay} model calls per 1M lines. In production that rate would be ${num(replay * linesM(1))} calls per GB and ${usd(callsUsdPerGb(replay), 4)} per GB, ${num(callsUsdPerGb(replay) / firstStep, 1)} times the first price step.`);
	const share = p.STRUCTURING_REVENUE_SHARE;
	const callsAtShare = (share * mediumProject.rev) / perCall;
	note(`Structuring cost is ${pct(share)} of the Medium project's revenue, ${usd(share * mediumProject.rev, 3)} of ${usd(mediumProject.rev)}, at ${num(callsAtShare, 1)} model calls per month. That is ${num(callsAtShare / linesM(mediumProject.gb), 3)} model calls per 1M lines.`);
	const t = p.WARM_TARGET_CALLS_PER_M_LINES;
	const tMedium = t * linesM(mediumProject.gb) * perCall;
	note(`Proposed warm-state target: ${t} structuring model calls per 1M lines, which is ${num(t * linesM(1), 2)} call per GB. It costs ${usd(callsUsdPerGb(t), 4)} per GB, ${pct(callsUsdPerGb(t) / firstStep, 1)} of the first price step and ${pct(callsUsdPerGb(t) / lastStep, 1)} of the last. On the Medium project it is ${num(t * linesM(mediumProject.gb))} calls and ${usd(tMedium)} per month, ${pct(tMedium / mediumProject.rev, 1)} of revenue.`);
	note(`The reference mix assumes ${num((m.unit.shapes * s.calls) / linesM(m.unit.gb), 3)} structuring model calls per 1M lines over all its projects.`);
	table("T2c. New-template rate of each project size", ["Project", "Lines per month", "New templates per month", "New templates per 1M lines", "Model calls per 1M lines", "Model share of blended"], p.SIZES.map((size) => {
		const rate = size.newTemplates / linesM(size.gb);
		const unit = perM(m.perGb(size.gb <= p.FREE_GB ? p.FREE_PLAN : p.PAID_PLAN).total);
		return [size.name, num(size.gb * m.linesPerGb), size.newTemplates, num(rate, 4), num(rate * s.calls, 3), pct((rate * s.total) / (unit + rate * s.total), 1)];
	}));
}

// ---------- T3
const lowOverrides = { LOGS_RATIO: 7, EVENTS_CONTENT_RATIO: (7 * p.EVENTS_CONTENT_RATIO) / p.EXPERIMENT_RAW_RATIO };
const highOverrides = { LOGS_RATIO: 16, EVENTS_CONTENT_RATIO: p.EVENTS_CONTENT_RATIO_HIGH };
const designs = [
	{ label: "Planning", o: {}, assumes: `\`logs\` content at ${p.LOGS_RATIO}x. \`events\` content at the ${p.EVENTS_CONTENT_RATIO}x that ClickHouse measured for a template number and a map of variables. \`events\` leave NVMe after ${p.EVENTS_HOT_DAYS} days. The tables may fill ${pct(m.nvmeFill)} of NVMe.` },
	{ label: "Low compression", o: lowOverrides, assumes: `\`logs\` content at 7x. \`events\` content gains only ${p.EVENTS_CONTENT_RATIO} / ${p.EXPERIMENT_RAW_RATIO} over those logs, the gain of the map layout in the same experiment.` },
	{ label: "High compression", o: highOverrides, assumes: `\`logs\` content at 16x. \`events\` content at the ${p.EVENTS_CONTENT_RATIO_HIGH}x that ClickHouse measured for typed columns sorted by template.` },
	{ label: "Fallback, `events` on NVMe", o: FALLBACK, assumes: `Planning bytes per row. No object store passed the gate, so every \`events\` row stays on NVMe. With no read cache the tables may fill ${pct(fbm.nvmeFill)} of it.` },
];
for (const d of designs) d.m = run(d.o);
const [pairGb, fallbackPairGb] = [m.pairCapacityGb, fbm.pairCapacityGb];
const fbPaid = fbm.perGb(p.PAID_PLAN);
{
	table("T3a. Compressed bytes per row, and what each case assumes", ["Case", "`logs` bytes per row", "`events` bytes per row", "`events` ratio on a 250-byte line", "Assumes"], designs.map((d) =>
		[d.label, num(d.m.rowBytes.logs, 1), num(d.m.rowBytes.events, 1), `${num(p.RATIO_REFERENCE_BYTES / d.m.rowBytes.events, 1)}x`, d.assumes]));
	note(`A planning \`logs\` row is ${num(m.rowBytes.logsContent, 1)} bytes of content, ${p.LOGS_ID_BYTES} byte for \`rec_seq\`, and ${num(m.rowBytes.args, 1)} bytes for \`args\`, which ${pct(p.ARGS_RECORD_SHARE)} of records carry at ${p.ARGS_BYTES_PER_RECORD} bytes each. The \`text\` index adds ${pct(p.TEXT_INDEX_OVERHEAD)} of the content on disk. A planning \`events\` row is ${num(m.rowBytes.eventsContent, 1)} bytes of content, ${p.EVENTS_ID_BYTES} bytes for \`rec_seq\` and \`ingest_ts\`, and ${p.EVENTS_GEN_BYTES} byte for \`gen\`.`);
	note(`\`events\` content in the planning case is ${num(m.rowBytes.eventsContent, 1)} bytes against ${num(m.rowBytes.logsContent, 1)} bytes of \`logs\` content, a gain of ${num(m.rowBytes.logsContent / m.rowBytes.eventsContent, 1)}. The experiment measured a gain of ${num(p.EVENTS_CONTENT_RATIO / p.EXPERIMENT_RAW_RATIO, 1)} for the map layout and ${num(p.EVENTS_CONTENT_RATIO_HIGH / p.EXPERIMENT_RAW_RATIO, 1)} for typed columns sorted by template, over raw logs at ${p.EXPERIMENT_RAW_RATIO}x.`);
	table("T3b. Storage per raw GB ingested, paid plan, once retention is full", ["Case", "NVMe GB per replica", "Cold GB per replica", "NVMe", "Cold volume, two copies", "R2 requests", "Backups and segments", "Storage per raw GB", "With `gateway` and `loader` hosts"], designs.map((d) => {
		const u = d.m.perGb(d.m.p.PAID_PLAN);
		return [d.label, num(u.held.nvme, 3), num(u.held.eventsCold, 3), usd(u.nvme, 4), usd(u.cold, 4), usd(u.ops, 4), usd(u.backups + u.segments, 4), usd(u.storage, 4), usd(u.total, 4)];
	}));
	const h = paid.held;
	note(`Planning case, compressed GB per replica for each raw GB ingested per month: \`logs\` ${num(h.logs, 3)}, \`events\` on NVMe ${num(h.eventsHot, 3)}, rollups ${num(h.rollups, 3)}, \`events\` on the cold volume ${num(h.eventsCold, 3)}.`);
	note(`A data node costs ${usd(p.DATA_NODE_USD, 0)} for ${num(p.DATA_NODE_NVME_GB)} GB of NVMe. Section 15 sets the working ceiling at ${pct(p.NVME_CEILING)}, and section 6 allows the cold volume a read cache of up to ${pct(p.READ_CACHE_SHARE)}. In the planning case the tables may fill ${pct(m.nvmeFill)}, which is ${num(m.usableGbPerNode)} GB at ${usd(m.nvmeUsdPerGbMonth, 4)} per GB per month per replica. In the fallback case there is no cache, so the tables may fill ${pct(fbm.nvmeFill)}, which is ${num(fbm.usableGbPerNode)} GB at ${usd(fbm.nvmeUsdPerGbMonth, 4)}. R2 costs ${usd(p.R2_USD_PER_GB_MONTH, 3)} per GB per month, ${usd(p.R2_CLASS_A_USD_PER_M)} per 1M Class A operations and ${usd(p.R2_CLASS_B_USD_PER_M)} per 1M Class B operations.`);
	const b = m.backup;
	note(`Backups: a full every ${p.BACKUP_FULL_EVERY_DAYS} days, a daily incremental of ${pct(p.BACKUP_INCREMENTAL_SHARE)} of a full, and the previous chain kept ${p.BACKUP_PREVIOUS_CHAIN_DAYS} days. The bucket holds ${num(b.current, 3)} copies in the current chain and ${num(b.previous, 3)} in the previous one on average, ${num(b.copies, 3)} in total, and ${num(b.peak, 2)} at its peak.`);
	note(`NVMe is ${pct(paid.nvme / paid.storage)} of planning storage cost, backups ${pct(paid.backups / paid.storage)}, and the cold volume ${pct(paid.cold / paid.storage)}. In the fallback case NVMe is ${pct(fbPaid.nvme / fbPaid.storage)}.`);
	note(`A weekly part leaves NVMe when its newest row is ${p.EVENTS_HOT_DAYS - p.EVENTS_PARTITION_DAYS} days old, so a row stays ${p.EVENTS_HOT_DAYS - p.EVENTS_PARTITION_DAYS} to ${p.EVENTS_HOT_DAYS} days and ${num(p.EVENTS_HOT_DAYS - p.EVENTS_PARTITION_DAYS / 2, 1)} days on average.`);
	const delta = (o) => paid.total - run(o).perGb(p.PAID_PLAN).total;
	note(`What the additions cost per raw GB in the planning case: \`args\` ${usd(delta({ ARGS_RECORD_SHARE: 0 }), 4)}, \`gen\` ${usd(delta({ EVENTS_GEN_BYTES: 0 }), 4)}, and the wider key of \`event_counts_1m\` ${usd(delta({ ROLLUP_WIDER_KEY_BYTES_PER_LINE: 0 }), 4)}.`);
	note(`The read cache costs ${usd(delta({ READ_CACHE_SHARE: 0 }), 4)} per raw GB at ${pct(p.READ_CACHE_SHARE)} of NVMe, and ${usd(delta({ READ_CACHE_SHARE: 0 }) - delta({ READ_CACHE_SHARE: 0.05 }), 4)} at 5%. Holding \`events\` for ${p.EVENTS_HOT_DAYS} days on NVMe and not 30 costs ${usd(delta({ EVENTS_HOT_DAYS: 30 }), 4)}.`);
	const freeUnit = m.perGb(p.FREE_PLAN);
	note(`Free plan (${p.FREE_PLAN.logsDays} days of \`logs\`, ${p.FREE_PLAN.eventsDays} days of \`events\`): storage ${usd(freeUnit.storage, 4)} per raw GB.`);
	const ageShare = (months) => m.perGb(p.PAID_PLAN, months * p.DAYS_PER_MONTH).storage / paid.storage;
	note(`A project that is 1 month old costs ${pct(ageShare(1))} of its full storage cost per GB, and a project that is 6 months old costs ${pct(ageShare(6))}.`);

	table("T3c. Each storage case against each candidate list", ["Case", "Cost per GB before LLM and fees", "One pair of data nodes holds", ...lists.map((l) => `Mix margin, ${listName(l)}`), `Average price per billed GB for a ${pct(p.RULE_PLANNING_MARGIN)} mix margin`], designs.map((d) => {
		const perList = lists.map((l) => model({ PRICE_STEPS: l.steps, ...d.o }));
		return [d.label, usd(d.m.perGb(d.m.p.PAID_PLAN).total, 4), `${num(d.m.pairCapacityGb)} GB per month`, ...perList.map((x) => pct(x.unit.margin, 1)), usd(d.m.unit.priceFor(p.RULE_PLANNING_MARGIN), 3)];
	}));

	let state = {};
	const steps = DESIGN_STEPS.map((st) => {
		state = st.state ?? { ...state, ...st.set };
		const x = run(state);
		return { label: st.label, x, unit: x.perGb(x.p.PAID_PLAN) };
	});
	table(`T3d. What each design change bought, from the first design to the planning case, ${listName(working)}`, ["Design", "Cost per GB before LLM and fees", "Change", "One pair of data nodes holds", "Mix margin before the floor"], steps.map((s, i) =>
		[s.label, usd(s.unit.total, 4), i ? usd(s.unit.total - steps[i - 1].unit.total, 4) : "", `${num(s.x.pairCapacityGb)} GB per month`, pct(s.x.unit.margin, 1)]));
	check(usd(steps[0].unit.total, 4) === usd(FIRST_DESIGN_PUBLISHED_USD_PER_GB, 4), `the first row of table T3d reproduces the first pass's ${usd(FIRST_DESIGN_PUBLISHED_USD_PER_GB, 4)} per GB`);
	check(usd(steps.at(-1).unit.total, 6) === usd(paid.total, 6), "the last row of table T3d is the planning case");
	const [first, weekly] = [steps[1], steps[3]];
	note(`In the first design a random ID was ${p.RANDOM_ID_BYTES} of the ${num(first.x.rowBytes.events, 1)} bytes of an \`events\` row, ${pct(p.RANDOM_ID_BYTES / first.x.rowBytes.events)}, and ${p.RANDOM_ID_BYTES} of the ${num(first.x.rowBytes.logs, 1)} bytes of a \`logs\` row, ${pct(p.RANDOM_ID_BYTES / first.x.rowBytes.logs)}.`);
	note(`With a weekly full the bucket held ${num(weekly.x.backup.copies, 2)} copies, and backups were ${pct(weekly.unit.backups / weekly.unit.storage)} of storage cost. With a monthly full they are ${pct(steps[4].unit.backups / steps[4].unit.storage)}.`);

	const mb = { a: 1000 / p.R2_UPLOAD_PART_MB, b: 1000 / p.R2_READ_REQUEST_MB };
	const rows = paid.req.rows.map((r) => {
		const [bytesA, bytesB] = [r.gbWritten * pairGb * mb.a, r.gbRead * pairGb * mb.b];
		return { ...r, bytesA, bytesB, usd: m.requestUsd(r.objectsA + bytesA, r.objectsB + bytesB) };
	});
	const sumOf = (f) => rows.reduce((a, r) => a + f(r), 0);
	const requestRow = (label, r) => [label, num(r.parts), num(r.objectsA), num(r.bytesA), num(r.objectsB), num(r.bytesB), usd(r.usd)];
	const totals = { parts: sumOf((r) => r.parts), objectsA: sumOf((r) => r.objectsA), bytesA: sumOf((r) => r.bytesA), objectsB: sumOf((r) => r.objectsB), bytesB: sumOf((r) => r.bytesB), usd: sumOf((r) => r.usd) };
	table(`T3e. R2 requests per month of the cold volume and of backups, for one pair of data nodes that holds ${num(pairGb)} GB of monthly ingest, planning case`, ["Step", "Parts", "Class A, one per object", `Class A, one per ${p.R2_UPLOAD_PART_MB} MB written`, "Class B, one per object", `Class B, one per ${p.R2_READ_REQUEST_MB} MB read`, "Cost"],
		[...rows.map((r) => requestRow(r.label, r)), requestRow("Total", totals)]);
	const t = p.TABLE_FILES;
	note(`An \`events\` part is ${m.files.events} objects: ${t.events.columns} columns and ${t.events.nullable} null maps at ${p.FILES_PER_STREAM} files each, ${t.events.extraFiles} files for dictionaries and the streams of the map, and ${p.PART_METADATA_FILES} files of the part itself. A \`logs\` part is ${m.files.logs}. A partition settles at ${p.PARTS_PER_PARTITION} parts per replica. The cold volume holds ${num(m.partitions.cold, 1)} weekly partitions, and ${num(m.partitions.movedPerMonth, 2)} move to it each month.`);
	const perObjectUsd = m.requestUsd(totals.objectsA, totals.objectsB);
	note(`Requests that follow parts and files cost ${usd(perObjectUsd)} per pair per month, whatever the pair holds. Requests that follow bytes cost ${usd(totals.usd - perObjectUsd)} at ${num(pairGb)} GB. Together they are ${usd(paid.ops, 4)} per raw GB, with ${num(paid.classA)} Class A and ${num(paid.classB)} Class B requests per raw GB.`);
	const manyParts = run({ PARTS_PER_PARTITION: 100 });
	note(`At 100 parts per partition the requests that follow parts cost ${usd(m.requestUsd(manyParts.pairRequests.objectsA, manyParts.pairRequests.objectsB))} per pair per month.`);
	const pass = rows[2];
	const passGb = p.DELETE_PASS_PART_SHARE * paid.held.eventsCold * pairGb;
	note(`The monthly delete pass rewrites ${pct(p.DELETE_PASS_PART_SHARE)} of the cold parts. That is ${num(pass.parts)} parts and ${usd(pass.usd)} of requests per pair. Each replica reads ${num(passGb)} GB from R2 and writes it back, which takes ${num((passGb * 8) / (p.DATA_NODE_LINK_GBPS * 3600), 1)} hours of a ${p.DATA_NODE_LINK_GBPS} Gbps link in each direction.`);
	note(`In the fallback case only backups make these requests. They cost ${usd(fbPaid.ops, 4)} per raw GB.`);
}

// ---------- T4
{
	const gbMonth = (x) => `${num(x)} GB per month`;
	table("T4a. Fixed floor per month at each stage, and the ingest each tier carries", ["Stage", "Rise-5 data nodes", "Rise-1 nodes", "Servers", "R2 line in section 15", "Floor", "One-time install fees", "Data nodes hold, planning", "Data nodes hold, fallback", "`gateway` hosts carry", "`loader` hosts carry"], p.STAGES.map((s) => {
		const f = m.floor(s);
		const c = m.hostCapacityGb(s);
		return [s.name, s.dataPairs * p.REPLICAS, `${s.smallNodes}: ${s.roles}`, usd(f.servers, 0), usd(s.r2LineUsd, 0), usd(f.total, 0), usd(f.install, 0), gbMonth(f.capacityGb), gbMonth(fbm.floor(s).capacityGb), gbMonth(c.gateway), gbMonth(c.loader)];
	}));
	check(p.STAGES.map((s) => m.floor(s).total).join() === "874,1154,1464", "the floors match section 15 at $874, $1,154 and $1,464");
	const targetGb = 5000;
	note(`One pair of data nodes holds ${num(pairGb)} GB of ingest per month at full retention in the planning case and ${num(fallbackPairGb)} GB in the fallback case. Section 6's target of ${num(targetGb)} GB per month needs ${Math.ceil(targetGb / pairGb)} pair in the planning case and ${Math.ceil(targetGb / fallbackPairGb)} pairs in the fallback case.`);
	const insertCores = (gb) => (((gb * m.linesPerGb) / m.secondsPerMonth) * p.ROWS_PER_LINE) / p.CLICKHOUSE_ROWS_PER_CORE_SECOND;
	const full = insertCores(pairGb);
	note(`The data-node count comes from disk alone. A pair that is full in the planning case takes ${num((pairGb * m.linesPerGb) / m.secondsPerMonth)} lines per second on average. At the published ${num(p.CLICKHOUSE_ROWS_PER_CORE_SECOND)} rows per second per core, inserts take ${num(full, 1)} of a node's ${p.DATA_NODE_CORES} cores on average, ${num(full * m.loaderPeak, 1)} while the loader drains a burst at ${num(m.loaderPeak, 2)} times the average, and ${num(full * p.PEAK_TO_AVERAGE, 1)} at the ${p.PEAK_TO_AVERAGE}x burst itself. That rate is one server's inserts. It leaves out replicated writes, the two materialized views, merges, dashboard and chat queries, alert evaluation and backfills.`);
	const c = p.HOST_CORES;
	note(`\`gateway\` needs ${num(m.coresPerGb.gateway * 1000, 2)} cores per 1,000 GB of monthly ingest to accept the ${p.PEAK_TO_AVERAGE}x burst, and \`loader\` needs ${num(m.coresPerGb.loader * 1000, 2)} to drain it at ${num(m.loaderPeak, 2)} times the average. A shared core host gives \`gateway\` ${c.shared.gateway} cores and \`loader\` ${c.shared.loader}. An edge host gives \`gateway\` ${c.split.gateway}, and an app host gives \`loader\` ${c.split.loader} and keeps ${p.SMALL_NODE_CORES - c.split.loader} for \`api\`, \`worker\` and Envoy.`);

	const millions = (x) => `${num(x, 2)}M`;
	table("T4b. R2 requests of the `segments` bucket per month", ["Stage", "Streams", "Segment writes at the maximum flush rate", "Segment writes when every stream is idle", "Stream listings", "Prefix listings", "Class A at the maximum", "Class B at the maximum", "Cost at the maximum", "Cost when every stream is idle"], p.STAGES.map((s) => {
		const [busy, idle] = [m.segments(s), m.segments(s, s.gatewayHosts, 0)];
		return [s.name, busy.streams, millions(busy.puts), millions(idle.puts), millions(busy.streamLists), millions(busy.prefixLists), millions(busy.classA), millions(busy.classB), usd(busy.usd), usd(idle.usd)];
	}));
	const [launchBusy, launchIdle] = [m.segments(launch), m.segments(launch, launch.gatewayHosts, 0)];
	note(`A stream writes at most ${p.FLUSHES_PER_SECOND} segments per second and one heartbeat every ${p.HEARTBEAT_SECONDS} seconds when idle. The loader lists each open stream ${p.STREAM_LIST_SECONDS} time per second and each shard's prefixes every ${p.PREFIX_LIST_SECONDS} seconds, and it reads every segment once. A listing is a Class A operation. Costs are after R2's free ${p.R2_FREE_CLASS_A_M} million Class A and ${p.R2_FREE_CLASS_B_M} million Class B operations.`);
	note(`At public launch the listings are ${millions(launchBusy.streamLists + launchBusy.prefixLists)} Class A operations and ${usd((launchBusy.streamLists + launchBusy.prefixLists) * p.R2_CLASS_A_USD_PER_M)} per month before the free operations, whether or not a record arrives. Heartbeats on idle streams are ${millions(launchIdle.puts)}.`);

	const services = p.STAGES.map((s) => m.fixedServices(s));
	const perStage = (f) => p.STAGES.map((s, i) => usd(f(s, i), 0));
	table("T4c. Fixed services per month. Every amount is an assumption", ["Service", ...p.STAGES.map((s) => s.name)], [
		...p.FIXED_SERVICES.map((x) => [x.name, ...x.usd.map((v) => usd(v, 0))]),
		[`Penetration test, ${usd(p.PEN_TEST.usd, 0)} spread over ${p.PEN_TEST.months} months`, ...services.map((x) => usd(x.penTest, 0))],
		["Fixed services", ...services.map((x) => usd(x.total, 0))],
		["Floor in section 15", ...perStage((s) => m.floor(s).total)],
		["Floor with fixed services", ...perStage((s, i) => m.floor(s).total + services[i].total)],
		["`segments` requests at the maximum flush rate", ...p.STAGES.map((s) => usd(m.segments(s).usd))],
	]);
}

// ---------- T5
const projects = p.SIZES.map((s) => m.project(s));
{
	const row = (label, f) => [label, ...projects.map(f)];
	table(`T5. Cost per active project per month, once retention is full, planning case, ${listName(working)}`, ["Line", ...projects.map((x) => `${x.size.name}, ${num(x.size.gb)} GB`)], [
		row("Plan", (x) => (x.free ? "Free" : "Paid")),
		row("Assumed use per month", (x) => `${x.size.newTemplates} new templates, ${p.DASHBOARD_CALLS_PER_MONTH} dashboard runs, ${num(x.size.chats)} chat requests`),
		row("NVMe on data nodes", (x) => usd(x.c.nvme)),
		row("Cold volume on R2", (x) => usd(x.c.cold)),
		row("R2 requests, cold volume and backups", (x) => usd(x.c.ops)),
		row("R2 backups and segments", (x) => usd(x.c.backups)),
		row("`gateway` and `loader` hosts", (x) => usd(x.c.compute)),
		row("LLM, structuring", (x) => usd(x.c.structuring)),
		row("LLM, dashboard agent", (x) => usd(x.c.dashboard)),
		row("LLM, chat", (x) => usd(x.c.chat)),
		row("Stripe fees", (x) => usd(x.c.stripe)),
		row("Total cost", (x) => usd(x.cost)),
		row("Cost per GB", (x) => usd(x.cost / x.gb, 3)),
		row("Revenue", (x) => usd(x.rev)),
		row("Gross margin", (x) => pct(x.margin)),
		row("Gross margin in the fallback case", (x) => pct(fbm.project(x.size).margin)),
		row("LLM share of revenue", (x) => (x.rev > 0 ? pct(x.c.llm / x.rev, 1) : "n/a")),
		row("One-time LLM cost at onboarding", (x) => `${usd(x.onboarding)} (${num(x.size.onboardingTemplates)} templates)`),
	]);
	note(`Stripe fees: ${pct(p.STRIPE_CARD_PERCENT, 1)} plus ${usd(p.STRIPE_FIXED_USD)} per charge, ${pct(p.STRIPE_BILLING_PERCENT, 1)} for Billing, ${pct(p.STRIPE_TAX_PERCENT, 1)} for Tax, ${pct(p.STRIPE_PERCENT, 1)} in total.`);
	const small = projects[0];
	note(`A Small free project costs ${usd(small.cost)}, of which ${usd(small.c.llm)} is LLM use. Gross profit of one Medium project pays for ${num((mediumProject.rev - mediumProject.cost) / small.cost, 1)} Small free projects.`);
	const smaller = run({ FREE_GB: 1 }).project({ ...m.sizeByName.Small, gb: 1 });
	const oneGb = { plan: run({ FREE_GB: 1, SIZES: p.SIZES.map((s) => (s.name === "Small" ? { ...s, gb: 1 } : s)) }), fb: run({ FREE_GB: 1, SIZES: p.SIZES.map((s) => (s.name === "Small" ? { ...s, gb: 1 } : s)), ...FALLBACK }) };
	note(`A free allowance of 1 GB would cut a free project to ${usd(smaller.cost)}. The first ${p.FREE_GB} GB of a paying project forgo ${usd(p.FREE_GB * firstStep)} of revenue per month. With a 1 GB allowance the mix margin is ${pct(oneGb.plan.unit.margin, 1)} in the planning case and ${pct(oneGb.fb.unit.margin, 1)} in the fallback case, against ${pct(m.unit.margin, 1)} and ${pct(fbm.unit.margin, 1)}.`);
}

// ---------- T6
{
	const bound = (s) => (s.upToGb === Infinity ? "above" : `up to ${num(s.upToGb)} GB`);
	table("T6a. The three candidate price lists, USD per GB", ["Monthly ingest", ...lists.map(listName)], [
		[`First ${p.FREE_GB} GB`, ...lists.map(() => "$0.00")],
		...working.steps.map((s, i) => [bound(s), ...lists.map((l) => usd(l.steps[i].usd))]),
	]);
	const breakEvenCell = (x, stage, withFixedServices) => {
		const gb = x.breakEven(stage, withFixedServices);
		return gb === null ? "none found" : `${num(gb)} GB, ${num(x.total(stage, gb).paid, 1)} paying`;
	};
	// The same list if CPU needs two data nodes for each one that disk needs.
	for (const l of lists) l.cpu = evaluate(l.steps.map((s) => s.usd), { DATA_NODE_CPU_FACTOR: 2 });
	const row = (label, f) => [label, ...lists.map(f)];
	const breakEvenRows = (label, key, withFixedServices) => p.STAGES.map((s) => row(`${label}: break-even, ${s.name}${withFixedServices ? ", with fixed services" : ""}`, (l) => breakEvenCell(l[key], s, withFixedServices)));
	const both = (l, f) => `${f(l.plan)} and ${f(l.fb)}`;
	table("T6b. The three lists side by side", ["Measure", ...lists.map(listName)], [
		row("Bill at 100 GB", (l) => usd(l.plan.revenue(100))),
		row("Bill at 2,000 GB", (l) => usd(l.plan.revenue(2000))),
		row("Planning: mix margin before the floor", (l) => pct(l.plan.unit.margin, 1)),
		row("Fallback: mix margin before the floor", (l) => pct(l.fb.unit.margin, 1)),
		row(`Planning half of the rule, at least ${pct(p.RULE_PLANNING_MARGIN)}`, (l) => (l.plan.unit.margin >= p.RULE_PLANNING_MARGIN ? "met" : "not met")),
		row(`Fallback half of the rule, at least ${pct(p.RULE_FALLBACK_MARGIN)}`, (l) => (l.fb.unit.margin >= p.RULE_FALLBACK_MARGIN ? "met" : "not met")),
		row("Meets the rule", (l) => (l.meets ? "yes" : "no")),
		...breakEvenRows("Planning", "plan", false),
		...breakEvenRows("Fallback", "fb", false),
		...breakEvenRows("Planning", "plan", true),
		...breakEvenRows("Fallback", "fb", true),
		row("Data nodes doubled for CPU: mix margin, planning and fallback", (l) => both(l.cpu, (x) => pct(x.unit.margin, 1))),
		row(`Data nodes doubled for CPU: break-even, ${launch.name}, planning and fallback`, (l) => both(l.cpu, (x) => be(x.breakEven(launch)))),
	]);
	note(`Rule: recommend the lowest list whose mix margin before the floor is at least ${pct(p.RULE_PLANNING_MARGIN)} in the planning case and at least ${pct(p.RULE_FALLBACK_MARGIN)} in the fallback case.`);
	note(recommended
		? `Result: the ${listName(recommended)} is the lowest candidate that meets the rule.`
		: `Result: no candidate meets the rule. The ${listName(working)} is closest, at ${pct(working.plan.unit.margin, 2)} against ${pct(p.RULE_PLANNING_MARGIN)} in the planning case and ${pct(working.fb.unit.margin, 2)} against ${pct(p.RULE_FALLBACK_MARGIN)} in the fallback case.`);
	const points = (x) => `${num(x * 100, 1)} points`;
	for (const l of lists) note(`The ${listName(l)} reaches ${pct(l.plan.unit.margin, 2)} in the planning case, ${points(Math.abs(l.plan.unit.margin - p.RULE_PLANNING_MARGIN))} ${l.plan.unit.margin >= p.RULE_PLANNING_MARGIN ? "above" : "below"} the rule, and ${pct(l.fb.unit.margin, 2)} in the fallback case, ${points(Math.abs(l.fb.unit.margin - p.RULE_FALLBACK_MARGIN))} ${l.fb.unit.margin >= p.RULE_FALLBACK_MARGIN ? "above" : "below"} the rule.`);
	note(`With data nodes doubled for CPU, one pair carries ${num(working.cpu.plan.pairCapacityGb)} GB of monthly ingest in the planning case and ${num(working.cpu.fb.pairCapacityGb)} GB in the fallback case, and a raw GB costs ${usd(working.cpu.plan.perGb(p.PAID_PLAN).total, 4)} and ${usd(working.cpu.fb.perGb(p.PAID_PLAN).total, 4)} before LLM and fees.`);
	if (!recommended) {
		// The lowest list in whole cents that meets the rule, with its steps in the proportions of the last candidate.
		const base = working.steps.map((s) => s.usd);
		const cents = (x) => Math.round(x * 100) / 100;
		let passing = null;
		for (let c = Math.round(base[0] * 100) + 1; c <= 300 && !passing; c++) {
			const l = evaluate(base.map((x) => cents(((c / 100) * x) / base[0])));
			if (l.meets) passing = l;
		}
		if (passing) note(`In whole cents, and with steps in the proportions of the ${listName(working)}, the lowest list that meets the rule is ${passing.steps.map((s) => usd(s.usd)).join(", ")}. It reaches ${pct(passing.plan.unit.margin, 1)} in the planning case and ${pct(passing.fb.unit.margin, 1)} in the fallback case, and its bills are ${usd(passing.plan.revenue(100))} at 100 GB and ${usd(passing.plan.revenue(2000))} at 2,000 GB.`);
	}

	const logs30 = paid.held.logs * (p.REPLICAS * m.nvmeUsdPerGbMonth + m.backup.copies * p.R2_USD_PER_GB_MONTH);
	const archive = p.R2_USD_PER_GB_MONTH / p.ARCHIVE_RATIO;
	table("T6c. Retention add-ons, per GB ingested", ["Add-on", "Cost", "Price", "Margin"], [
		["Each extra 30 days of `logs` in ClickHouse", usd(logs30, 4), usd(p.LOGS_EXTRA_30D_USD), pct((p.LOGS_EXTRA_30D_USD - logs30) / p.LOGS_EXTRA_30D_USD)],
		["Each month of Parquet archive in R2", usd(archive, 4), usd(p.ARCHIVE_USD_PER_GB_MONTH), pct((p.ARCHIVE_USD_PER_GB_MONTH - archive) / p.ARCHIVE_USD_PER_GB_MONTH)],
	]);

	const worst = projects.map((x) => {
		const c = m.cap(x.billedGb);
		const capped = m.project(x.size, { chats: c.chats, shapes: c.shapes });
		const cappedFb = fbm.project(x.size, { chats: c.chats, shapes: c.shapes });
		return { x, c, capped, cappedFb };
	});
	table(`T6d. AI allowance per month and its worst case, ${listName(working)}`, ["Project", "Chat questions, customer-facing", "Chat tokens per day at the allowance", "New shapes per month, structuring budget", "LLM cost at both limits", "Share of revenue", "Gross margin at both limits", "The same in the fallback case"], worst.map(({ x, c, capped, cappedFb }) =>
		[`${x.size.name}, ${num(x.size.gb)} GB`, num(c.chats), num((c.chats * m.chat.tokens) / p.DAYS_PER_MONTH), num(c.shapes), usd(capped.c.llm), x.rev > 0 ? pct(capped.c.llm / x.rev) : "n/a", pct(capped.margin), pct(cappedFb.margin)]));
	const a = p.CHAT_ALLOWANCE;
	const b = p.SHAPE_BUDGET;
	const ob = p.ONBOARDING_SHAPE_BUDGET;
	note(`Chat allowance: ${a.free} questions on the free plan, ${a.paidBase} plus ${a.paidPerGb} per GB on the paid plan. Structuring budget: ${b.free} new shapes on the free plan, ${b.paidBase} plus ${b.paidPerGb} per GB on the paid plan. In a project's first 30 days the structuring budget is ${ob.free} on the free plan and ${ob.paidBase} plus ${ob.paidPerGb} per GB on the paid plan.`);
	note(`Stated margin: a paying project that spends both limits in full keeps at least ${pct(p.WORST_CASE_MARGIN)} in the planning case.`);
	check(worst.filter((w) => !w.x.free).every((w) => w.capped.margin >= p.WORST_CASE_MARGIN), `a paying project at both AI limits keeps at least ${pct(p.WORST_CASE_MARGIN)} in the planning case`);
	check(projects.every((x) => m.cap(x.billedGb, ob).shapes >= x.size.onboardingTemplates), "the first-month structuring budget covers the onboarding templates of every project size");

	const paidDay = m.structuring.dailyBudgetUsd(p.DAILY_FAST_CALLS, p.DAILY_STRONG_RUNS);
	const freeDay = m.structuring.dailyBudgetUsd(p.FREE_DAILY_FAST_CALLS, p.FREE_DAILY_STRONG_RUNS);
	const g = p.GLOBAL_DAILY_USD;
	table("T6e. Model budgets read from `llm_calls`", ["Budget", "Amount", "Cost if spent in full"], [
		["Structuring, per paid project per day (section 10)", `${p.DAILY_FAST_CALLS} \`fast\` calls, ${p.DAILY_STRONG_RUNS} \`strong\` runs`, `${usd(paidDay)} per day, ${usd(paidDay * p.DAYS_PER_MONTH)} per month`],
		["Structuring, per free project per day", `${p.FREE_DAILY_FAST_CALLS} \`fast\` calls, ${p.FREE_DAILY_STRONG_RUNS} \`strong\` runs`, `${usd(freeDay)} per day, ${usd(freeDay * p.DAYS_PER_MONTH)} per month`],
		["Structuring, per project per month", `${b.free} new shapes free, ${b.paidBase} plus ${b.paidPerGb} per GB paid`, `${usd(b.free * m.structuring.total)} free, ${usd(m.cap(100).shapes * m.structuring.total)} at 100 GB, ${usd(m.cap(2000).shapes * m.structuring.total)} at 2,000 GB`],
		["Structuring, a project's first 30 days", `${ob.free} new shapes free, ${ob.paidBase} plus ${ob.paidPerGb} per GB paid`, `${usd(ob.free * m.structuring.onboarding.total)} free, ${usd(m.cap(100, ob).shapes * m.structuring.onboarding.total)} at 100 GB, ${usd(m.cap(2000, ob).shapes * m.structuring.onboarding.total)} at 2,000 GB`],
		...["structuring", "chat", "dashboard"].map((k) => [`Global, ${k}, per day`, p.STAGES.map((s, i) => `${usd(g[k][i], 0)} (${s.name})`).join(", "), ""]),
	]);
	note(`The Large project's onboarding costs ${usd(projects[2].onboarding)}, inside the first global structuring budget of ${usd(g.structuring[0], 0)} per day.`);
}

// ---------- T7
{
	const bill = (c, gb) => Math.max(c.minimumUsd, c.platformUsd + m.tiered(Math.max(gb, c.includedGb), c.steps, Math.max(c.freeGb, c.includedGb)));
	const vols = [100, 2000];
	const rows = p.COMPETITORS.map((c) => [c.name, usd(c.steps[0].usd), c.retention, ...vols.map((gb) => usd(bill(c, gb), 2))]);
	for (const l of lists) rows.push([`Bind, ${listName(l)}`, usd(l.first), `${p.PAID_PLAN.logsDays} days of \`logs\`, ${p.PAID_PLAN.eventsDays} days of \`events\``, ...vols.map((gb) => usd(l.plan.revenue(gb), 2))]);
	table("T7. Monthly bill at list price", ["Vendor", "First paid GB", "Retention included", ...vols.map((gb) => `${num(gb)} GB`)], rows);
}

// ---------- T8
{
	note(`Reference mix per 10 paying projects: ${Object.entries(p.MIX).map(([k, v]) => `${v} ${k}`).join(", ")}, and ${10 * p.FREE_PER_PAID} Small free projects. That is ${num(m.unit.gb)} GB, ${usd(m.unit.rev)} of revenue, and a ${pct(m.unit.margin, 1)} margin before the fixed floor in the planning case, ${pct(fbm.unit.margin, 1)} in the fallback case.`);
	const volumes = [1000, 2000, 5000, 10000, 20000, 50000];
	const whole = (x) => volumes.map((gb) => {
		const t = x.total(launch, gb);
		const fixed = x.total(launch, gb, true);
		return [`${num(gb)} GB`, num(t.paid, 1), num(t.freeProjects), t.dataNodes, `${t.hosts.gateway} and ${t.hosts.loader}`, usd(t.servers, 0), usd(t.r2Storage, 0), usd(t.r2Requests, 0), usd(t.llm, 0), usd(t.stripe, 0), usd(t.cost, 0), usd(t.rev, 0), pct(t.margin), pct(fixed.margin)];
	});
	const headers = ["Total ingest", "Paying projects", "Free projects", "Data nodes", "`gateway` and `loader` hosts", "Servers", "R2 storage", "R2 requests", "LLM", "Stripe", "Total cost", "Revenue", "Gross margin", "Gross margin with fixed services"];
	table(`T8a. Whole service per month at the public launch footprint, planning case, ${listName(working)}, once retention is full`, headers, whole(m));
	table(`T8b. The same in the fallback case`, headers, whole(fbm));
	const lineGb = (stage) => (m.unit.gb * (stage.r2LineUsd / p.R2_USD_PER_GB_MONTH + p.R2_FREE_GB)) / m.unit.r2Gb;
	note(`Each raw GB of the mix keeps ${num(m.unit.r2Gb / m.unit.gb, 2)} GB in R2 once retention is full. R2 storage passes section 15's R2 line at ${p.STAGES.map((s) => `${num(lineGb(s))} GB of ingest per month (${s.name}, ${usd(s.r2LineUsd, 0)})`).join(", ")}.`);
	table(`T8c. What the reference mix's cost is made of, per 10 paying projects, ${listName(working)}`, ["Line", "Planning", "Share of revenue", "Fallback", "Share of revenue"], [
		...Object.keys(m.unit.lines).map((k) => [k, usd(m.unit.lines[k]), pct(m.unit.lines[k] / m.unit.rev, 1), usd(fbm.unit.lines[k]), pct(fbm.unit.lines[k] / fbm.unit.rev, 1)]),
		["Total cost", usd(m.unit.cost), pct(m.unit.cost / m.unit.rev, 1), usd(fbm.unit.cost), pct(fbm.unit.cost / fbm.unit.rev, 1)],
		["Revenue", usd(m.unit.rev), pct(1, 1), usd(fbm.unit.rev), pct(1, 1)],
	]);
}

// ---------- T9
{
	const sweeps = [
		["`events` content ratio", "11.9x, only the gain carries over", { EVENTS_CONTENT_RATIO: (p.LOGS_RATIO * p.EVENTS_CONTENT_RATIO) / p.EXPERIMENT_RAW_RATIO }, "45x", { EVENTS_CONTENT_RATIO: p.EVENTS_CONTENT_RATIO_HIGH }],
		["`logs` content ratio", "7x", { LOGS_RATIO: 7 }, "16x", { LOGS_RATIO: 16 }],
		["Read cache, share of a data node's NVMe", "5%", { READ_CACHE_SHARE: 0.05 }, "20%, the most section 6 allows", {}],
		["Records that carry `args`", "none", { ARGS_RECORD_SHARE: 0 }, "all, at 25 bytes each", { ARGS_RECORD_SHARE: 1, ARGS_BYTES_PER_RECORD: 25 }],
		["Bytes for `rec_seq` in `logs`", "1", {}, "4", { LOGS_ID_BYTES: 4 }],
		["Bytes for `rec_seq` and `ingest_ts` in `events`", "2", {}, "6", { EVENTS_ID_BYTES: 6 }],
		["Bytes for `gen` in `events`", "0.1", {}, "1", { EVENTS_GEN_BYTES: 1 }],
		["Days before `events` leave NVMe", "63.5, the average row", { EVENTS_HOT_DAYS: 63.5 }, "90, monthly partitions", { EVENTS_HOT_DAYS: 90 }],
		["Rollup bytes per line, both tables", "0.5", { ROLLUP_BYTES_PER_LINE: 0.5, ROLLUP_WIDER_KEY_BYTES_PER_LINE: 0 }, "3.1, twice the planning value", { ROLLUP_BYTES_PER_LINE: 2.5, ROLLUP_WIDER_KEY_BYTES_PER_LINE: 0.6 }],
		["`text` index overhead", "10%", { TEXT_INDEX_OVERHEAD: 0.1 }, "60%", { TEXT_INDEX_OVERHEAD: 0.6 }],
		["Parts the monthly delete pass rewrites", "10%", { DELETE_PASS_PART_SHARE: 0.1 }, "100%", {}],
		["Order of the delete pass and the monthly full backup", "pass first", {}, "full first", { DELETE_PASS_BEFORE_FULL: false }],
		["Parts per partition", "2", { PARTS_PER_PARTITION: 2 }, "100", { PARTS_PER_PARTITION: 100 }],
		["MB per R2 request for bytes", "1", { R2_UPLOAD_PART_MB: 1, R2_READ_REQUEST_MB: 1 }, "64", { R2_UPLOAD_PART_MB: 64, R2_READ_REQUEST_MB: 64 }],
		["Daily incremental backup, share of a full", "0.5%", { BACKUP_INCREMENTAL_SHARE: 0.005 }, "3%", { BACKUP_INCREMENTAL_SHARE: 0.03 }],
		["Data nodes that CPU needs for each one that disk needs", "1", {}, "2", { DATA_NODE_CPU_FACTOR: 2 }],
		["Data node price", "$247", {}, "$370.50 (+50%)", { DATA_NODE_USD: 370.5 }],
		["Lines per second per `gateway` core", "50,000", { GATEWAY_LINES_PER_CORE_SECOND: 50000 }, "12,500", { GATEWAY_LINES_PER_CORE_SECOND: 12500 }],
		["Bytes per line, with the minimum billable size", "120", { BYTES_PER_LINE: 120 }, "500", { BYTES_PER_LINE: 500 }],
		["Share escalated to `strong`", "half", { STRONG_SHARE_SCALE: 0.5 }, "triple", { STRONG_SHARE_SCALE: 3 }],
		["`strong` price", "Kimi K3.1 Pro", { STRONG_PRICE: p.STRONG_PRICE_LOW }, "Opus 5.5", { STRONG_PRICE: p.STRONG_PRICE_HIGH }],
		["`fast` price", "`wafer/us`", { FAST_PRICE: p.FAST_PRICE_LOW }, "`together/us`", { FAST_PRICE: p.FAST_PRICE_HIGH }],
		["Reasoning tokens", "half", { REASONING_SCALE: 0.5 }, "4 times", { REASONING_SCALE: 4 }],
		["Chat cache reads", "as in section 9", { CHAT_CACHE_READS: true }, "none", {}],
		["Shapes per `enrich` call", "8", { SHAPES_PER_ENRICH: 8 }, "1", { SHAPES_PER_ENRICH: 1 }],
		["Chat requests per project", "half", { CHAT_SCALE: 0.5 }, "triple", { CHAT_SCALE: 3 }],
		["New templates per project", "half", { NEW_TEMPLATE_SCALE: 0.5 }, "5 times", { NEW_TEMPLATE_SCALE: 5 }],
		["Free projects per paying project", "5", { FREE_PER_PAID: 5 }, "30", { FREE_PER_PAID: 30 }],
	].map(([label, aLabel, a, bLabel, b]) => {
		const at = (o) => ({ plan: run(o).unit.margin, fb: run({ ...o, ...FALLBACK }).unit.margin });
		const [x, y] = [at(a), at(b)];
		return { label, aLabel, bLabel, x, y, swing: Math.abs(x.plan - y.plan) };
	}).sort((x, y) => y.swing - x.swing);
	const pair = (v) => `${pct(v.plan, 1)} and ${pct(v.fb, 1)}`;
	table(`T9a. Sensitivity of the reference mix at the ${listName(working)}. Base margin before the floor: ${pct(m.unit.margin, 1)} planning and ${pct(fbm.unit.margin, 1)} fallback`, ["Rank", "Input", "Value A", "Planning and fallback margin at A", "Value B", "Planning and fallback margin at B", "Swing in planning margin"],
		sweeps.map((s, i) => [i + 1, s.label, s.aLabel, pair(s.x), s.bLabel, pair(s.y), `${num(s.swing * 100, 1)} points`]));
	// The value of one input at which a list starts or stops meeting the rule, found by bisection between a value
	// that meets it and one that does not. Null when both ends give the same verdict.
	const boundary = (list, key, a, b, fixed = {}) => {
		const meets = (v) => evaluate(list.steps.map((x) => x.usd), { ...fixed, [key]: v }).meets;
		if (meets(a) === meets(b)) return null;
		let [fail, pass] = meets(a) ? [b, a] : [a, b];
		for (let i = 0; i < 50; i++) {
			const mid = (fail + pass) / 2;
			if (meets(mid)) pass = mid;
			else fail = mid;
		}
		return { value: pass, isMinimum: pass > fail };
	};
	// One decimal, rounded to the side that still meets the rule.
	const safe = (b, d = 1) => (b.isMinimum ? Math.ceil(b.value * 10 ** d) : Math.floor(b.value * 10 ** d)) / 10 ** d;
	// Bytes per row at a content ratio plus the bytes outside the ratio, rounded down so that the row still meets the rule.
	const rowAt = (ratio, extra) => num(Math.floor((p.RATIO_REFERENCE_BYTES / ratio + extra) * 10) / 10, 1);

	// What the storage spike or the evals could return, tried against the rule at the next lower list.
	const lower = recommended ? lists[lists.indexOf(recommended) - 1] : working;
	if (lower) {
		const levers = [
			["a read cache of 5% of NVMe", { READ_CACHE_SHARE: 0.05 }],
			["`events` content at 45x", { EVENTS_CONTENT_RATIO: p.EVENTS_CONTENT_RATIO_HIGH }],
			["`logs` content at 16x", { LOGS_RATIO: 16 }],
			["rollups at 0.5 bytes per line", { ROLLUP_BYTES_PER_LINE: 0.5, ROLLUP_WIDER_KEY_BYTES_PER_LINE: 0 }],
			["a `text` index of 10% of `logs` content", { TEXT_INDEX_OVERHEAD: 0.1 }],
			["half the share escalated to `strong`", { STRONG_SHARE_SCALE: 0.5 }],
		].map(([label, o]) => ({ label, o }));
		const tryLevers = (set) => {
			const l = evaluate(lower.steps.map((x) => x.usd), Object.assign({}, ...set.map((x) => x.o)));
			return { label: set.map((x) => x.label).join(" plus "), plan: l.plan.unit.margin, fb: l.fb.unit.margin, meets: l.meets };
		};
		const singles = levers.map((l) => tryLevers([l]));
		const pairs = levers.flatMap((a, i) => levers.slice(i + 1).map((b) => tryLevers([a, b])));
		table(`T9b. Single measurements that move the ${listName(lower)} toward the rule. Base: ${pct(lower.plan.unit.margin, 1)} planning and ${pct(lower.fb.unit.margin, 1)} fallback`, ["Measurement", "Planning margin", "Fallback margin", "Meets the rule"],
			singles.map((x) => [x.label, pct(x.plan, 1), pct(x.fb, 1), x.meets ? "yes" : "no"]));
		const passing = pairs.filter((x) => x.meets);
		note(`Of the ${pairs.length} pairs of these measurements, ${passing.length} meet the rule at the ${listName(lower)}${passing.length ? `: ${passing.map((x) => `${x.label} (${pct(x.plan, 1)} and ${pct(x.fb, 1)})`).join(", ")}` : ""}.`);
		const high = p.EVENTS_CONTENT_RATIO_HIGH;
		const eventsAlone = boundary(lower, "EVENTS_CONTENT_RATIO", p.EVENTS_CONTENT_RATIO, 1000);
		note(eventsAlone
			? `Threshold for the ${listName(lower)}, one measurement: \`events\` content at ${num(safe(eventsAlone), 1)}x or better. Every other input stays at its planning value. The highest ratio in the research is ${high}x.`
			: `No \`events\` content ratio alone lets the ${listName(lower)} meet the rule.`);
		const cacheAlone = boundary(lower, "READ_CACHE_SHARE", p.READ_CACHE_SHARE, 0);
		note(cacheAlone
			? `Threshold for the ${listName(lower)}, one measurement: a read cache of ${pct(safe(cacheAlone, 3), 1)} of NVMe or less.`
			: `No read cache size alone lets the ${listName(lower)} meet the rule. With no cache at all it reaches ${pct(tryLevers([{ label: "", o: { READ_CACHE_SHARE: 0 } }]).plan, 1)} in the planning case.`);
		const eventsWithCache = boundary(lower, "EVENTS_CONTENT_RATIO", p.EVENTS_CONTENT_RATIO, 1000, { READ_CACHE_SHARE: 0.05 });
		if (eventsWithCache) note(`Threshold for the ${listName(lower)}, two measurements: a read cache of 5% of NVMe and \`events\` content at ${num(safe(eventsWithCache), 1)}x or better, which is an \`events\` row of ${rowAt(safe(eventsWithCache), p.EVENTS_ID_BYTES + p.EVENTS_GEN_BYTES)} bytes or less. The planning row is ${num(m.rowBytes.events, 1)} bytes.`);
		const cacheWithEvents = boundary(lower, "READ_CACHE_SHARE", p.READ_CACHE_SHARE, 0, { EVENTS_CONTENT_RATIO: high });
		if (cacheWithEvents) note(`With \`events\` content at ${high}x, the ${listName(lower)} meets the rule with a read cache of ${pct(safe(cacheWithEvents, 3), 1)} of NVMe or less.`);
	}

	// How far one input can move before the recommended list stops meeting the rule.
	if (recommended) {
		// `digits` is the precision of the threshold in the input's own unit.
		const limit = (label, key, worse, digits, show) => {
			const b = boundary(recommended, key, p[key], worse);
			if (!b) return [label, show(p[key]), "not inside the range tried", ""];
			const past = evaluate(recommended.steps.map((x) => x.usd), { [key]: b.value + (b.isMinimum ? -1e-6 : 1e-6) });
			return [label, show(p[key]), `${b.isMinimum ? "below" : "above"} ${show(safe(b, digits))}`, past.plan.unit.margin < p.RULE_PLANNING_MARGIN ? "planning" : "fallback"];
		};
		const ratio = (x) => `${num(x, 1)}x`;
		const bytes = (x) => num(x, 1);
		table(`T9c. How far one measurement can move before the ${listName(recommended)} stops meeting the rule`, ["Measurement", "Planning value", "The list stops meeting the rule", "Half that fails first"], [
			limit("`events` content ratio", "EVENTS_CONTENT_RATIO", 5, 1, ratio),
			limit("`logs` content ratio", "LOGS_RATIO", 3, 1, ratio),
			limit("Bytes for `rec_seq` in `logs`", "LOGS_ID_BYTES", 16, 1, bytes),
			limit("Bytes for `rec_seq` and `ingest_ts` in `events`", "EVENTS_ID_BYTES", 16, 1, bytes),
			limit("Rollup bytes per line", "ROLLUP_BYTES_PER_LINE", 5, 2, (x) => num(x, 2)),
			limit("`text` index, share of `logs` content", "TEXT_INDEX_OVERHEAD", 2, 2, (x) => pct(x)),
			limit("Days before `events` leave NVMe", "EVENTS_HOT_DAYS", 120, 1, bytes),
			limit("Read cache, share of a data node's NVMe", "READ_CACHE_SHARE", 0.6, 3, (x) => pct(x, 1)),
			limit("Records that carry `args`", "ARGS_RECORD_SHARE", 5, 2, (x) => pct(x)),
		]);
	}
}

// ---------- T10
{
	const medium = m.sizeByName.Medium;
	const base = mediumProject;
	const capM = m.cap(base.billedGb);
	const row = (label, x, comment) => [label, usd(x.c.llm), usd(x.cost), pct(x.margin), comment];
	const orShock = run({ FAST_PRICE: p.FAST_PRICE_HIGH, STRONG_PRICE: p.STRONG_PRICE_HIGH });
	const ovh = run({ DATA_NODE_USD: p.DATA_NODE_USD * 1.87, SMALL_NODE_USD: p.SMALL_NODE_USD * 1.87 });
	const daily = { ...base, c: { ...base.c } };
	daily.c.llm = base.c.llm - base.c.structuring + capM.dailyUsd * p.DAYS_PER_MONTH;
	daily.cost = base.cost - base.c.structuring + capM.dailyUsd * p.DAYS_PER_MONTH;
	daily.margin = (base.rev - daily.cost) / base.rev;
	table(`T10a. Risk cases on the Medium project (100 GB per month), planning case, ${listName(working)}`, ["Case", "LLM cost", "Total cost", "Gross margin", "What changes"], [
		row("Base", base, `${medium.chats} chat requests, ${medium.newTemplates} new templates`),
		row("Chat-heavy, no allowance", m.project(medium, { chats: 5000 }), "5,000 chat requests"),
		row("Chat-heavy, at the allowance", m.project(medium, { chats: capM.chats }), `${num(capM.chats)} chat requests`),
		row("Shapes never stabilize, daily budget only", daily, `section 10's daily budget spent every day`),
		row("Shapes never stabilize, at the monthly budget", m.project(medium, { shapes: capM.shapes }), `${num(capM.shapes)} new templates`),
		row("OpenRouter: `fast` at `together/us`, `strong` at Opus 5.5", orShock.project(medium), `new template ${usd(orShock.structuring.total, 4)}, chat request ${usd(orShock.chat.total, 4)}`),
		row("OVHcloud raises every server price 87%", ovh.project(medium), `data node ${usd(ovh.p.DATA_NODE_USD, 2)}, public launch servers ${usd(ovh.floor(launch).servers, 2)}`),
	]);

	const min = p.MIN_BILLABLE_BYTES;
	const device = (bytes, o = {}) => run({ BYTES_PER_LINE: bytes, ...o }).project(medium);
	table(`T10b. The Medium project by record size, without and with a minimum billable size of ${min} bytes, ${listName(working)}`, ["Bytes per line", "Records in 100 GB", "Cost before Stripe fees", "Bill, no minimum", "Margin, no minimum", "Billed GB with the minimum", "Bill with the minimum", "Margin with the minimum", "Fallback margin, no minimum", "Fallback margin with the minimum"], [80, 120, 250].map((bytes) => {
		const [without, withMin] = [device(bytes, { MIN_BILLABLE_BYTES: 0 }), device(bytes)];
		return [bytes, num(medium.gb * 1e9 / bytes), usd(without.cost - without.c.stripe), usd(without.rev), pct(without.margin), num(withMin.billedGb, 1), usd(withMin.rev), pct(withMin.margin), pct(device(bytes, { MIN_BILLABLE_BYTES: 0, ...FALLBACK }).margin), pct(device(bytes, FALLBACK).margin)];
	}));
	note(`With other minimums, the margin at 80 bytes per line is ${[150, 250].map((v) => `${pct(device(80, { MIN_BILLABLE_BYTES: v }).margin)} at ${v} bytes`).join(" and ")}.`);
	const perMRecords = (min * 1e6 * firstStep) / 1e9;
	note(`A record at the minimum costs the customer ${usd(perMRecords)} per 1M records at the first price step and ${usd((min * 1e6 * lastStep) / 1e9, 4)} at the last. ${p.PER_RECORD_VENDORS.map((v) => `${v.name} costs ${usd(v.usd)} per 1M records`).join(". ")}.`);
	note(`The planning case stores one record for ${usd(paid.total / linesM(1), 4)} per 1M records, whatever its size.`);
}

// ---------- Checks
{
	print("\n### Checks\n");
	for (const c of checks) print(`- ${c.ok ? "pass" : "FAIL"}: ${c.label}`);
	if (checks.some((c) => !c.ok)) process.exitCode = 1;
}

// ---------- Inputs
{
	const show = (v) => (typeof v === "object" ? JSON.stringify(v, (k, x) => (x === Infinity ? "Infinity" : x)) : String(v));
	const rows = [];
	for (const [key, value] of Object.entries(INPUTS)) {
		if (Array.isArray(value) && typeof value[0] === "object") value.forEach((item, i) => rows.push([`${key}[${i}]`, show(item)]));
		else rows.push([key, show(value)]);
	}
	table("Inputs. Sources are in the comments at the top of cost-model.mjs", ["Input", "Value"], rows);
}

// ---------- Output, or a check of a document against it
const text = out.join("\n");
const checkAt = process.argv.indexOf("--check");
if (checkAt < 0) {
	console.log(text);
} else {
	// A table whose header row is in the output is a quoted table, and each of its rows must be in the output.
	// Elsewhere, every number that carries a sign, a separator, a decimal point or three digits must be in the output.
	// URLs, code spans and IDs such as D13 or T6b are skipped.
	const outputRows = new Set(out.flatMap((s) => s.split("\n")));
	const numbers = (s) => (s.match(/\d[\d,]*(?:\.\d+)?/g) ?? []).map((t) => t.replace(/,/g, ""));
	const known = new Set(numbers(text));
	const failures = [];
	let quoted = false;
	let inTable = false;
	readFileSync(process.argv[checkAt + 1], "utf8").split("\n").forEach((line, i) => {
		const isRow = line.startsWith("|");
		if (isRow && !inTable) quoted = outputRows.has(line);
		inTable = isRow;
		if (isRow && quoted) {
			if (!outputRows.has(line)) failures.push(`${i + 1}: table row is not in the output: ${line.slice(0, 80)}`);
			return;
		}
		const prose = line.replace(/https?:\/\/\S+/g, "").replace(/`[^`]*`/g, "").replace(/\b[A-Z]\d+[a-z]?\b/g, "");
		for (const token of prose.match(/[$]?\d[\d,]*(?:\.\d+)?%?/g) ?? []) {
			const bare = token.replace(/[$%,]/g, "");
			const weighty = /[$%.,]/.test(token) || bare.length >= 3;
			if (weighty && !known.has(bare)) failures.push(`${i + 1}: ${token} is not in the output`);
		}
	});
	console.log(failures.length ? failures.join("\n") : `${process.argv[checkAt + 1]}: every quoted table row and every number is in the output.`);
	if (failures.length) process.exitCode = 1;
}
