SELECT step, entities
FROM (
  SELECT [countIf(level >= 1), countIf(level >= 2), countIf(level >= 3)] AS reached
  FROM (
    SELECT windowFunnel({funnel_window_ms:UInt64}, 'strict_increase', 'strict_once')(
      toUInt64(toUnixTimestamp64Milli(ts) - {read_from:Int64}),
      event_id = {funnel_event_1:UInt64} AND ifNull((f0 >= {funnel_step_1_0:Int64}), 0),
      event_id = {funnel_event_2:UInt64} AND ifNull((position(f1, unhex({funnel_step_2_0:String})) > 0), 0),
      event_id = {funnel_event_3:UInt64} AND ifNull((f2 = {funnel_step_3_0:Bool}), 0)
    ) AS level
    FROM (
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account, if(event_id = 9007199254740993, multiIf(template_id = 15 AND parser_version = 1, i01, template_id = 15 AND parser_version = 2, i02, CAST(NULL AS Nullable(Int64))), CAST(NULL AS Nullable(Int64))) AS f0, if(event_id = 102, multiIf(template_id = 15 AND parser_version = 1, if(mapContains(extra, unhex('666c645f436f6e74657874')), extra[unhex('666c645f436f6e74657874')], NULL), CAST(NULL AS Nullable(String))), CAST(NULL AS Nullable(String))) AS f1, if(event_id = 103, multiIf(template_id = 15 AND parser_version = 1, b01, template_id = 15 AND parser_version = 2, b02, CAST(NULL AS Nullable(Bool))), CAST(NULL AS Nullable(Bool))) AS f2
FROM bind.events
WHERE (project_id = 1 AND rec_seq NOT IN (18446744073709551614) AND gen NOT IN (7) AND (gen = 0 OR (edge = 0 AND (template_id, parser_version, gen, rec_seq) IN ((15,2,8,300),(15,2,8,310)))) AND (edge != 0 OR (template_id, parser_version, gen, rec_seq) NOT IN ((15,1,0,300)))) AND event_id IN (9007199254740993,102,103)
  AND ts >= fromUnixTimestamp64Milli({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({read_until:Int64}, 'UTC')
    ) AS scoped_events
    WHERE notEmpty(actor) AND (env = unhex({funnel_filter_0:String}) AND service IN (unhex({funnel_filter_1_0:String}), unhex({funnel_filter_1_1:String})) AND severity >= {funnel_filter_2:UInt8})
    GROUP BY actor
  ) AS entity_levels
) AS step_counts
ARRAY JOIN arrayEnumerate(reached) AS step, reached AS entities
ORDER BY step
