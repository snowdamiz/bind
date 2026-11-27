-- interval_seconds = 1
-- param_read_from = 1795737599000000000
-- param_read_until = 1795737602000000000
-- param_series_step = 1
-- param_series_from = 1795737600500000000
-- param_series_until = 1795737602000000000
-- param_series_shift = 1500000000
-- param_series_q_0 = 617069
-- param_series_q_1 = 78275c090ae99baa
-- param_series_q_2_0 = 17
-- param_series_q_2_1 = 9
-- param_series_m1_0 = 17
-- param_series_m2_0 = 17
-- param_series_m3_1 = 0.0
-- param_series_m5_1 = 1.0
-- param_series_m5_3 = 2.0
SELECT period, bucket, g0, m0, m1, m2, (toFloat64(m0) / nullIf({series_m3_1:Float64}, 0)) AS m3, (toFloat64(m5) + toFloat64(m0)) AS m4, ((toFloat64(m0) - {series_m5_1:Float64}) * {series_m5_3:Float64}) AS m5
FROM (
  SELECT toUInt8(ts < fromUnixTimestamp64Nano({series_from:Int64}, 'UTC')) AS period, toStartOfInterval(addNanoseconds(ts, if(ts < fromUnixTimestamp64Nano({series_from:Int64}, 'UTC'), {series_shift:Int64}, 0)), INTERVAL {series_step:UInt32} SECOND, fromUnixTimestamp64Nano(0, 'UTC'), 'UTC') AS bucket, severity AS g0, countIf(1) AS m0, countIf(ifNull(severity >= {series_m1_0:UInt8}, 0)) / ((least({series_until:Int64} - toUnixTimestamp64Nano(bucket), toInt64({series_step:UInt32}) * 1000000000) - greatest({series_from:Int64} - toUnixTimestamp64Nano(bucket), 0)) / 1000000000) AS m1, countIf(ifNull(severity >= {series_m2_0:UInt8}, 0)) AS m2
  FROM (
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, body
FROM bind.logs
WHERE project_id = 1 AND rec_seq NOT IN (5)
  AND ts >= fromUnixTimestamp64Nano({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Nano({read_until:Int64}, 'UTC')
  ) AS scoped
WHERE position(service, unhex({series_q_0:String})) > 0 AND release = unhex({series_q_1:String}) AND severity IN ({series_q_2_0:UInt8}, {series_q_2_1:UInt8})
  GROUP BY period, bucket, g0
) AS buckets
ORDER BY period, bucket, g0
