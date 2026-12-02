-- Bind ClickHouse Backup Gate Schema (pinned 26.3 LTS line)
-- Matches docs/plan/06-ingest-storage.md and docs/plan/15-reliability-operations.md:
--   - logs (with GA text index on body, set index on template_id, column-based TTL)
--   - events (with typed slot columns s01..s24, i01..i12, f01..f12, b01..b04, t01..t04, extra)
--   - template_counts_1m + template_counts_1m_mv (MV-fed SummingMergeTree rollup on logs)
--   - event_counts_1m (worker-maintained AggregatingMergeTree rollup with HyperLogLog uniqState)
--
-- Single-node disposable verification uses MergeTree / SummingMergeTree / AggregatingMergeTree
-- (per section 6 "Local development: A single-node ClickHouse container runs the same DDL (A5)").

CREATE DATABASE IF NOT EXISTS {{DATABASE}};

CREATE TABLE {{DATABASE}}.logs
(
    project_id      UInt32,
    env             LowCardinality(String),
    service         LowCardinality(String),
    release         LowCardinality(String),
    ts              DateTime64(9, 'UTC') CODEC(Delta, ZSTD(1)),
    ingest_ts       DateTime64(3, 'UTC') CODEC(Delta, ZSTD(1)),
    severity        UInt8,
    template_id     UInt64,
    event_id        UInt64,
    parser_version  UInt32,
    body            String CODEC(ZSTD(3)),
    args            String CODEC(ZSTD(3)),
    src             UInt8,
    attrs           Map(LowCardinality(String), String) CODEC(ZSTD(1)),
    callsite_id     UInt64,
    trace_id        String,
    span_id         String,
    rec_seq         UInt64 CODEC(Delta, ZSTD(1)),
    retention_days  UInt16,
    INDEX idx_body_text body TYPE text(tokenizer = 'splitByNonAlpha') GRANULARITY 64,
    INDEX idx_template_id template_id TYPE set(1000) GRANULARITY 4
)
ENGINE = MergeTree
PARTITION BY toDate(ts)
ORDER BY (project_id, env, service, ts)
TTL toDateTime(ts) + toIntervalDay(retention_days);

CREATE TABLE {{DATABASE}}.events
(
    project_id      UInt32,
    event_id        UInt64,
    template_id     UInt64,
    parser_version  UInt32,
    ts              DateTime64(3, 'UTC') CODEC(Delta, ZSTD(1)),
    ingest_ts       DateTime64(3, 'UTC') CODEC(Delta, ZSTD(1)),
    env             LowCardinality(String),
    service         LowCardinality(String),
    release         LowCardinality(String),
    severity        UInt8,
    actor           String,
    account         String,
    s01 String, s02 String, s03 String, s04 String, s05 String, s06 String,
    s07 String, s08 String, s09 String, s10 String, s11 String, s12 String,
    s13 String, s14 String, s15 String, s16 String, s17 String, s18 String,
    s19 String, s20 String, s21 String, s22 String, s23 String, s24 String,
    i01 Nullable(Int64), i02 Nullable(Int64), i03 Nullable(Int64), i04 Nullable(Int64),
    i05 Nullable(Int64), i06 Nullable(Int64), i07 Nullable(Int64), i08 Nullable(Int64),
    i09 Nullable(Int64), i10 Nullable(Int64), i11 Nullable(Int64), i12 Nullable(Int64),
    f01 Nullable(Float64), f02 Nullable(Float64), f03 Nullable(Float64), f04 Nullable(Float64),
    f05 Nullable(Float64), f06 Nullable(Float64), f07 Nullable(Float64), f08 Nullable(Float64),
    f09 Nullable(Float64), f10 Nullable(Float64), f11 Nullable(Float64), f12 Nullable(Float64),
    b01 Nullable(Bool), b02 Nullable(Bool), b03 Nullable(Bool), b04 Nullable(Bool),
    t01 Nullable(DateTime64(3, 'UTC')), t02 Nullable(DateTime64(3, 'UTC')),
    t03 Nullable(DateTime64(3, 'UTC')), t04 Nullable(DateTime64(3, 'UTC')),
    extra           Map(LowCardinality(String), String),
    rec_seq         UInt64 CODEC(Delta, ZSTD(1)),
    gen             UInt32,
    edge            UInt8,
    retention_days  UInt16
)
ENGINE = MergeTree
PARTITION BY toMonday(ts)
ORDER BY (project_id, event_id, ts)
TTL toDateTime(ts) + toIntervalDay(retention_days) DELETE;

CREATE TABLE {{DATABASE}}.template_counts_1m
(
    project_id      UInt32,
    env             LowCardinality(String),
    service         LowCardinality(String),
    template_id     UInt64,
    event_id        UInt64,
    severity        UInt8,
    minute          DateTime('UTC'),
    record_count    UInt64,
    body_bytes      UInt64
)
ENGINE = SummingMergeTree((record_count, body_bytes))
PARTITION BY toYYYYMM(minute)
ORDER BY (project_id, env, service, template_id, event_id, severity, minute);

CREATE MATERIALIZED VIEW {{DATABASE}}.template_counts_1m_mv
TO {{DATABASE}}.template_counts_1m
AS
SELECT
    project_id,
    env,
    service,
    template_id,
    event_id,
    severity,
    toStartOfMinute(toDateTime(ts)) AS minute,
    toUInt64(count()) AS record_count,
    toUInt64(sum(length(body))) AS body_bytes
FROM {{DATABASE}}.logs
GROUP BY
    project_id,
    env,
    service,
    template_id,
    event_id,
    severity,
    minute;

CREATE TABLE {{DATABASE}}.event_counts_1m
(
    project_id      UInt32,
    event_id        UInt64,
    env             LowCardinality(String),
    minute          DateTime('UTC'),
    event_count     AggregateFunction(sum, UInt64),
    distinct_actors AggregateFunction(uniq, String)
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMM(minute)
ORDER BY (project_id, event_id, env, minute);
