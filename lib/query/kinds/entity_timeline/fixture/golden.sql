SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account, f0
FROM (
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account, if(event_id = 9007199254740993, multiIf(template_id = 9223372036854775807 AND parser_version = 1, i01, template_id = 9223372036854775807 AND parser_version = 2, toInt64OrNull(if(mapContains(extra, unhex('666c645f616d6f756e74')), extra[unhex('666c645f616d6f756e74')], NULL)), CAST(NULL AS Nullable(Int64))), CAST(NULL AS Nullable(Int64))) AS f0
FROM bind.events
WHERE (project_id = 1 AND rec_seq NOT IN (18446744073709551606) AND gen NOT IN (8) AND (gen = 0 OR (edge = 0 AND (template_id, parser_version, gen, rec_seq) IN ((9223372036854775807,2,7,18446744073709551611)))) AND (edge != 0 OR (template_id, parser_version, gen, rec_seq) NOT IN ((9223372036854775807,1,0,18446744073709551611)))) AND event_id IN (9007199254740993,9007199254740995)
  AND ts >= fromUnixTimestamp64Milli({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({read_until:Int64}, 'UTC')
) AS scoped
WHERE actor = unhex({timeline_entity:String})
  AND position(service, unhex({timeline_filter_0:String})) > 0
  AND severity IN ({timeline_filter_1_0:UInt8}, {timeline_filter_1_1:UInt8})
  AND f0 >= {timeline_filter_2:Int64}
  AND (ts, rec_seq) > (fromUnixTimestamp64Milli({timeline_after_ms:Int64}, 'UTC'), {timeline_after_seq:UInt64})
  AND (ts, rec_seq) < (fromUnixTimestamp64Milli({timeline_before_ms:Int64}, 'UTC'), {timeline_before_seq:UInt64})
ORDER BY ts ASC, rec_seq ASC
LIMIT {timeline_limit:UInt64}
