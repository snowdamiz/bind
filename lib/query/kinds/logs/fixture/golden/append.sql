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
WHERE rec_seq > {append_after:UInt64}
ORDER BY rec_seq ASC
LIMIT {page_size:UInt64}
FORMAT JSON
