-- interval_seconds = 86400
-- param_read_from = 1790640000000
-- param_read_until = 1795824000000
-- param_series_step = 86400
-- param_series_from = 1793232000000000000
-- param_series_until = 1795824000000000000
-- param_series_shift = 2592000000000000
-- param_series_q_0 = 70726f64756374696f6e
SELECT period, bucket, m0, m1, (toFloat64(m0) / nullIf(toFloat64(m1), 0)) AS m2
FROM (
  SELECT toUInt8(ts < fromUnixTimestamp64Nano({series_from:Int64}, 'UTC')) AS period, toStartOfInterval(addNanoseconds(ts, if(ts < fromUnixTimestamp64Nano({series_from:Int64}, 'UTC'), {series_shift:Int64}, 0)), INTERVAL {series_step:UInt32} SECOND, fromUnixTimestamp64Nano(0, 'UTC'), 'UTC') AS bucket, sumOrNullIf(f0, 1) AS m0, countIf(1) AS m1
  FROM (
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account, if(event_id = 9007199254740995, multiIf(template_id = 9223372036854775807 AND parser_version = 1, i01, template_id = 9223372036854775807 AND parser_version = 2, toInt64OrNull(if(mapContains(extra, unhex('666c645f30314a443851324d3942')), extra[unhex('666c645f30314a443851324d3942')], NULL)), CAST(NULL AS Nullable(Int64))), CAST(NULL AS Nullable(Int64))) AS f0, if(event_id = 9007199254740995, multiIf(template_id = 9223372036854775807 AND parser_version = 1, s01, template_id = 9223372036854775807 AND parser_version = 2, if(mapContains(extra, unhex('666c645f74696572')), extra[unhex('666c645f74696572')], NULL), CAST(NULL AS Nullable(String))), CAST(NULL AS Nullable(String))) AS f1
FROM bind.events
WHERE (project_id = 1 AND rec_seq NOT IN (4) AND gen NOT IN (3) AND (gen = 0 OR (edge = 0 AND (template_id, parser_version, gen, rec_seq) IN ((9223372036854775807,2,2,2)))) AND (edge != 0 OR (template_id, parser_version, gen, rec_seq) NOT IN ((9223372036854775807,1,0,2)))) AND event_id IN (9007199254740995)
  AND ts >= fromUnixTimestamp64Milli({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({read_until:Int64}, 'UTC')
  ) AS scoped
WHERE env = unhex({series_q_0:String})
  GROUP BY period, bucket
) AS buckets
ORDER BY period, bucket
