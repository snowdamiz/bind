-- Migration: 20261126000001_create_logs.sql
-- Plan §6: `logs` table for log viewer, live tail, full-text search, and re-parsing.
-- Pinned ClickHouse version: 26.3.72.6 LTS (>= 26.2 for GA `text` index).
--
-- Notes verified by T0.3.8 storage spike on ClickHouse 26.3.72.6:
--   1. `project_id` stays UInt32 (positive UInt32-compatible IDs from Postgres bigint).
--   2. `INDEX idx_body_text lower(body) TYPE text(tokenizer = 'splitByNonAlpha')` uses the
--      GA inverted text index with exact semantic parity between indexed and non-indexed
--      evaluation of `hasToken(lower(body), ...)`, `hasAllTokens`, and `hasAnyTokens`.
--   3. `ttl_only_drop_parts = 0` is required because mixed-plan tenants share daily
--      partitions with different `retention_days` values (setting 1 would retain 7-day
--      rows for 30 days whenever any 30-day row occupies the same part).
--   4. `enable_block_number_column = 1` and `enable_block_offset_column = 1` enable
--      lightweight `UPDATE` on `retention_days` for plan upgrades (§6 Retention).

CREATE DATABASE IF NOT EXISTS bind;

CREATE TABLE IF NOT EXISTS bind.logs
(
    project_id      UInt32,
    env             LowCardinality(String),
    service         LowCardinality(String),
    release         LowCardinality(String),
    ts              DateTime64(9, 'UTC') CODEC(Delta(8), ZSTD(1)),
    ingest_ts       DateTime64(3, 'UTC') CODEC(Delta(8), ZSTD(1)),
    severity        UInt8 CODEC(ZSTD(1)),
    template_id     UInt64 CODEC(ZSTD(1)),
    event_id        UInt64 CODEC(ZSTD(1)),
    parser_version  UInt32 CODEC(ZSTD(1)),
    body            String CODEC(ZSTD(3)),
    args            String CODEC(ZSTD(3)),
    src             UInt8 CODEC(ZSTD(1)),
    attrs           Map(LowCardinality(String), String) CODEC(ZSTD(1)),
    callsite_id     UInt64 CODEC(ZSTD(1)),
    trace_id        String CODEC(ZSTD(1)),
    span_id         String CODEC(ZSTD(1)),
    rec_seq         UInt64 CODEC(Delta(8), ZSTD(1)),
    retention_days  UInt16 CODEC(ZSTD(1)),
    INDEX idx_body_text lower(body) TYPE text(tokenizer = 'splitByNonAlpha'),
    INDEX idx_template_id template_id TYPE set(1024) GRANULARITY 4
)
ENGINE = ReplicatedMergeTree
PARTITION BY toDate(ts)
ORDER BY (project_id, env, service, ts)
TTL toDateTime(ts) + toIntervalDay(retention_days)
SETTINGS
    index_granularity = 8192,
    ttl_only_drop_parts = 0,
    enable_block_number_column = 1,
    enable_block_offset_column = 1;
