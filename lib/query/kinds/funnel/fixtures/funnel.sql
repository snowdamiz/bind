SELECT step, entities
FROM (
  SELECT [countIf(level >= 1), countIf(level >= 2), countIf(level >= 3)] AS reached
  FROM (
    SELECT windowFunnel({funnel_window_ms:UInt64}, 'strict_increase', 'strict_once')(
      toUInt64(toUnixTimestamp64Milli(ts) - {read_from:Int64}),
      event_id = {funnel_event_1:UInt64},
      event_id = {funnel_event_2:UInt64},
      event_id = {funnel_event_3:UInt64}
    ) AS level
    FROM (
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account
FROM bind.events
WHERE (project_id = 1 AND rec_seq NOT IN (18446744073709551615) AND gen NOT IN (7) AND (gen = 0 OR (edge = 0 AND (template_id, parser_version, gen, rec_seq) IN ((15,2,8,200),(15,2,8,210)))) AND (edge != 0 OR (template_id, parser_version, gen, rec_seq) NOT IN ((15,1,0,200)))) AND event_id IN (9007199254740993,102,103)
  AND ts >= fromUnixTimestamp64Milli({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({read_until:Int64}, 'UTC')
    ) AS scoped_events
    WHERE notEmpty(actor)
    GROUP BY actor
  ) AS entity_levels
) AS step_counts
ARRAY JOIN arrayEnumerate(reached) AS step, reached AS entities
ORDER BY step
