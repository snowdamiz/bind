SELECT toString(toUnixTimestamp64Nano(r.ts)) AS ts, transform(r.event_id, [18446744073709551614, 9007199254740993], [{rows_event_0:String}, {rows_event_1:String}], '') AS event, toString(r.f0) AS fld_amount
FROM (
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account, if(event_id = 18446744073709551614, multiIf(template_id = 18446744073709551615 AND parser_version = 1, i01, template_id = 18446744073709551615 AND parser_version = 2, toInt64OrNull(if(mapContains(extra, unhex('666c645f616d6f756e74')), extra[unhex('666c645f616d6f756e74')], NULL)), CAST(NULL AS Nullable(Int64))), CAST(NULL AS Nullable(Int64))) AS f0
FROM bind.events
WHERE (project_id = 101 AND rec_seq NOT IN (99) AND gen NOT IN (8) AND (gen = 0 OR (edge = 0 AND (template_id, parser_version, gen, rec_seq) IN ((18446744073709551615,2,7,11)))) AND (edge != 0 OR (template_id, parser_version, gen, rec_seq) NOT IN ((18446744073709551615,1,0,11)))) AND event_id IN (18446744073709551614,9007199254740993)
  AND ts >= fromUnixTimestamp64Milli({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({read_until:Int64}, 'UTC')
) AS r
WHERE severity >= {rows_filter_0:UInt8}
ORDER BY r.f0 ASC NULLS LAST, r.ts DESC, r.rec_seq DESC, r.event_id DESC, r.template_id DESC
LIMIT {rows_limit:UInt64}
