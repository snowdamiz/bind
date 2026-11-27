SELECT toString(toUnixTimestamp64Nano(r.ts)) AS ts_ns, toString(r.rec_seq) AS rec_seq, toString(r.event_id) AS event_id, r.env AS env, toString(r.template_id) AS template_id, r.severity AS severity, toString(r.f0) AS f0
FROM (
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account, if(event_id = 18446744073709551614, multiIf(template_id = 18446744073709551615 AND parser_version = 1, i01, template_id = 18446744073709551615 AND parser_version = 2, toInt64OrNull(if(mapContains(extra, unhex('666c645f616d6f756e74')), extra[unhex('666c645f616d6f756e74')], NULL)), CAST(NULL AS Nullable(Int64))), CAST(NULL AS Nullable(Int64))) AS f0
FROM bind.events
WHERE (project_id = 101 AND rec_seq NOT IN (99) AND gen NOT IN (8) AND (gen = 0 OR (edge = 0 AND (template_id, parser_version, gen, rec_seq) IN ((18446744073709551615,2,7,11)))) AND (edge != 0 OR (template_id, parser_version, gen, rec_seq) NOT IN ((18446744073709551615,1,0,11)))) AND event_id IN (18446744073709551614,9007199254740993)
  AND ts >= fromUnixTimestamp64Milli({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({read_until:Int64}, 'UTC')
) AS r
WHERE (r.ts, r.rec_seq) < (fromUnixTimestamp64Milli({rows_after_ms:Int64}, 'UTC'), {rows_after_seq:UInt64})
ORDER BY r.ts DESC, r.rec_seq DESC
LIMIT {rows_fetch_limit:UInt64}
FORMAT JSON
