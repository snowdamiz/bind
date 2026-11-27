-- interval_seconds = 21600
-- param_read_from = 1795219200000
-- param_read_until = 1795824000000
-- param_series_step = 21600
-- param_series_from = 1795219200000000000
-- param_series_until = 1795824000000000000
-- param_series_q_0 = 70726f64756374696f6e
-- param_series_m1_0 = 17
-- param_series_m12_0 = 17
SELECT period, bucket, g0, g1, m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12
FROM (
  SELECT toUInt8(0) AS period, toStartOfInterval(toDateTime64(ts, 9, 'UTC'), INTERVAL {series_step:UInt32} SECOND, fromUnixTimestamp64Nano(0, 'UTC'), 'UTC') AS bucket, service AS g0, f1 AS g1, countIf(1) AS m0, countIf(ifNull(severity >= {series_m1_0:UInt8}, 0)) AS m1, countIf(isNotNull(f0) AND 1) AS m2, uniqExactIf(f0, 1) AS m3, sumOrNullIf(f0, 1) AS m4, avgOrNullIf(f0, 1) AS m5, minOrNullIf(f0, 1) AS m6, maxOrNullIf(f0, 1) AS m7, quantileExactOrNullIf(0.50)(f0, 1) AS m8, quantileExactOrNullIf(0.90)(f0, 1) AS m9, quantileExactOrNullIf(0.95)(f0, 1) AS m10, quantileExactOrNullIf(0.99)(f0, 1) AS m11, sumOrNullIf(f0, ifNull(severity >= {series_m12_0:UInt8} AND isNotNull(f0), 0)) AS m12
  FROM (
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account, if(event_id = 9007199254740995, multiIf(template_id = 9223372036854775807 AND parser_version = 1, i01, template_id = 9223372036854775807 AND parser_version = 2, toInt64OrNull(if(mapContains(extra, unhex('666c645f30314a443851324d3942')), extra[unhex('666c645f30314a443851324d3942')], NULL)), CAST(NULL AS Nullable(Int64))), CAST(NULL AS Nullable(Int64))) AS f0, if(event_id = 9007199254740995, multiIf(template_id = 9223372036854775807 AND parser_version = 1, s01, template_id = 9223372036854775807 AND parser_version = 2, if(mapContains(extra, unhex('666c645f74696572')), extra[unhex('666c645f74696572')], NULL), CAST(NULL AS Nullable(String))), CAST(NULL AS Nullable(String))) AS f1
FROM bind.events
WHERE (project_id = 1 AND rec_seq NOT IN (4) AND gen NOT IN (3) AND (gen = 0 OR (edge = 0 AND (template_id, parser_version, gen, rec_seq) IN ((9223372036854775807,2,2,2)))) AND (edge != 0 OR (template_id, parser_version, gen, rec_seq) NOT IN ((9223372036854775807,1,0,2)))) AND event_id IN (9007199254740995)
  AND ts >= fromUnixTimestamp64Milli({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({read_until:Int64}, 'UTC')
  ) AS scoped
WHERE env = unhex({series_q_0:String})
  GROUP BY period, bucket, g0, g1
) AS buckets
ORDER BY period, bucket, g0, g1
