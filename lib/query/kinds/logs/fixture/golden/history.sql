SELECT toString(toUnixTimestamp64Nano(ts)) AS ts_ns, toString(rec_seq) AS seq,
       env, service, release, severity, toString(template_id) AS template,
       toString(event_id) AS event, body
FROM (
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, body
FROM bind.logs
WHERE project_id = 101 AND rec_seq NOT IN (18446744073709551614)
  AND ts >= fromUnixTimestamp64Nano({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Nano({read_until:Int64}, 'UTC')
) AS scoped_logs
WHERE env = unhex({filter0:String}) AND severity IN ({filter1_0:UInt8}, {filter1_1:UInt8}) AND template_id = {filter2:UInt64} AND notEmpty(tokens(lower(unhex({search:String})), 'splitByNonAlpha')) AND hasAllTokens(lower(body), lower(unhex({search:String}))) AND (ts, rec_seq) < (fromUnixTimestamp64Nano({cursor_ns:Int64}), {cursor_seq:UInt64})
ORDER BY ts DESC, rec_seq DESC
LIMIT {page_size:UInt64}
FORMAT JSON
