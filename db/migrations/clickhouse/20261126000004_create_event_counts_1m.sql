-- Migration: 20261126000004_create_event_counts_1m.sql
-- Plan §6: 1-minute event volume and distinct-actor rollup populated by the worker job
-- from visible `bind.events` rows behind the shard watermark (recomputed on `rollup_dirty`).
-- Not a materialized view because `events` mutates via backfill cutovers and deletions.

CREATE TABLE IF NOT EXISTS bind.event_counts_1m
(
    project_id      UInt32,
    event_id        UInt64,
    env             LowCardinality(String),
    minute          DateTime('UTC') CODEC(Delta(4), ZSTD(1)),
    event_count     SimpleAggregateFunction(sum, UInt64),
    actors_hll      AggregateFunction(uniqHLL12, String)
)
ENGINE = ReplicatedAggregatingMergeTree
PARTITION BY toYYYYMM(minute)
ORDER BY (project_id, event_id, env, minute)
TTL minute + INTERVAL 396 DAY DELETE
SETTINGS
    index_granularity = 8192,
    ttl_only_drop_parts = 1;
