-- Migration: 20261126000002_create_template_counts_1m.sql
-- Plan §6: 1-minute log/template rollup fed by a materialized view on `bind.logs`.
-- Stays on NVMe for the full 13-month (396-day) rollup retention (§6 / D16).

CREATE TABLE IF NOT EXISTS bind.template_counts_1m
(
    project_id      UInt32,
    env             LowCardinality(String),
    service         LowCardinality(String),
    template_id     UInt64,
    event_id        UInt64,
    severity        UInt8,
    minute          DateTime('UTC') CODEC(Delta(4), ZSTD(1)),
    record_count    UInt64,
    raw_bytes       UInt64
)
ENGINE = ReplicatedSummingMergeTree((record_count, raw_bytes))
PARTITION BY toYYYYMM(minute)
ORDER BY (project_id, env, service, template_id, event_id, severity, minute)
TTL minute + INTERVAL 396 DAY DELETE
SETTINGS
    index_granularity = 8192,
    ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS bind.template_counts_1m_mv
TO bind.template_counts_1m
AS
SELECT
    project_id,
    env,
    service,
    template_id,
    event_id,
    severity,
    toStartOfMinute(ts) AS minute,
    count() AS record_count,
    sum(toUInt64(length(body)) + toUInt64(length(args))) AS raw_bytes
FROM bind.logs
GROUP BY
    project_id,
    env,
    service,
    template_id,
    event_id,
    severity,
    minute;
