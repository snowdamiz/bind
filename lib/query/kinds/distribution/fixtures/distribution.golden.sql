SELECT
  count() AS row_count,
  count(sample) AS sample_count,
  row_count - sample_count AS missing_count,
  if(sample_count = 0, [], histogram({distribution_buckets:UInt64})(sample)) AS histogram,
  if(sample_count = 0, [], quantiles({distribution_q0:UInt16} / 10000, {distribution_q1:UInt16} / 10000, {distribution_q2:UInt16} / 10000, {distribution_q3:UInt16} / 10000, {distribution_q4:UInt16} / 10000)(sample)) AS quantiles
FROM (
  SELECT if(isFinite(f0), f0, NULL) AS sample
  FROM (
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account, if(event_id = 101, multiIf(template_id = 501 AND parser_version = 1, i01, template_id = 501 AND parser_version = 2, toInt64OrNull(if(mapContains(extra, unhex('666c645f76616c7565')), extra[unhex('666c645f76616c7565')], NULL)), CAST(NULL AS Nullable(Int64))), CAST(NULL AS Nullable(Int64))) AS f0
FROM bind.events
WHERE (project_id = 1 AND rec_seq NOT IN (16) AND gen NOT IN (8) AND (gen = 0 OR (edge = 0 AND (template_id, parser_version, gen, rec_seq) IN ((501,2,7,14)))) AND (edge != 0 OR (template_id, parser_version, gen, rec_seq) NOT IN ((501,1,0,14)))) AND event_id IN (101,102)
  AND ts >= fromUnixTimestamp64Milli({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({read_until:Int64}, 'UTC')
  )
)
