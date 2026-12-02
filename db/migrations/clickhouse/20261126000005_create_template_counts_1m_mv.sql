-- Migration: 20261126000005_create_template_counts_1m_mv.sql
-- Plan §6: Materialized view feeding `template_counts_1m` from inserts into `logs`.

CREATE MATERIALIZED VIEW IF NOT EXISTS template_counts_1m_mv
TO template_counts_1m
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
FROM logs
GROUP BY
    project_id,
    env,
    service,
    template_id,
    event_id,
    severity,
    minute;
