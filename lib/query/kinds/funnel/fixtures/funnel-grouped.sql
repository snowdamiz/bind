WITH step_events AS (
  SELECT actor AS entity,
    toUInt64(toUnixTimestamp64Milli(ts) - {read_from:Int64}) AS offset_ms,
    f3 AS event_dimension,
    (event_id = {funnel_event_1:UInt64} AND ifNull((f0 >= {funnel_step_1_0:Int64}), 0)) AS hit_1,
    (event_id = {funnel_event_2:UInt64} AND ifNull((position(f1, unhex({funnel_step_2_0:String})) > 0), 0)) AS hit_2,
    (event_id = {funnel_event_3:UInt64} AND ifNull((f2 = {funnel_step_3_0:Bool}), 0)) AS hit_3
  FROM (
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account, if(event_id = 9007199254740993, multiIf(template_id = 15 AND parser_version = 1, i01, template_id = 15 AND parser_version = 2, i02, CAST(NULL AS Nullable(Int64))), CAST(NULL AS Nullable(Int64))) AS f0, if(event_id = 102, multiIf(template_id = 15 AND parser_version = 1, if(mapContains(extra, unhex('666c645f436f6e74657874')), extra[unhex('666c645f436f6e74657874')], NULL), CAST(NULL AS Nullable(String))), CAST(NULL AS Nullable(String))) AS f1, if(event_id = 103, multiIf(template_id = 15 AND parser_version = 1, b01, template_id = 15 AND parser_version = 2, b02, CAST(NULL AS Nullable(Bool))), CAST(NULL AS Nullable(Bool))) AS f2, if(event_id = 9007199254740993, multiIf(template_id = 15 AND parser_version = 1, if(mapContains(extra, unhex('666c645f506c616e')), extra[unhex('666c645f506c616e')], NULL), template_id = 15 AND parser_version = 2, s02, CAST(NULL AS Nullable(String))), CAST(NULL AS Nullable(String))) AS f3
FROM bind.events
WHERE (project_id = 1 AND rec_seq NOT IN (18446744073709551613) AND gen NOT IN (7) AND (gen = 0 OR (edge = 0 AND (template_id, parser_version, gen, rec_seq) IN ((15,2,8,400),(15,2,8,410)))) AND (edge != 0 OR (template_id, parser_version, gen, rec_seq) NOT IN ((15,1,0,400)))) AND event_id IN (9007199254740993,102,103)
  AND ts >= fromUnixTimestamp64Milli({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({read_until:Int64}, 'UTC')
  ) AS scoped_events
  WHERE notEmpty(actor) AND (env = unhex({funnel_filter_0:String}) AND service IN (unhex({funnel_filter_1_0:String}), unhex({funnel_filter_1_1:String})) AND severity >= {funnel_filter_2:UInt8})
), entity_hits AS (
  SELECT groupUniqArrayIf(tuple(event_dimension), hit_1) AS start_keys,
    groupArray(tuple(offset_ms, event_dimension, hit_1, hit_2, hit_3)) AS hits
  FROM step_events
  WHERE hit_1 OR hit_2 OR hit_3
  GROUP BY entity
  HAVING notEmpty(start_keys)
), entity_levels AS (
  SELECT start_key.1 AS d0,
    arrayReduce(concat('windowFunnel(', toString({funnel_window_ms:UInt64}), ', ''strict_increase'', ''strict_once'')'),
      arrayMap(hit -> hit.1, hits),
      arrayMap(hit -> hit.3 AND isNotDistinctFrom(hit.2, start_key.1), hits),
      arrayMap(hit -> hit.4, hits),
      arrayMap(hit -> hit.5, hits)
    ) AS level
  FROM entity_hits
  ARRAY JOIN start_keys AS start_key
)
SELECT d0, step, entities
FROM (
  SELECT d0, [countIf(level >= 1), countIf(level >= 2), countIf(level >= 3)] AS reached
  FROM entity_levels
  GROUP BY d0
) AS step_counts
ARRAY JOIN arrayEnumerate(reached) AS step, reached AS entities
ORDER BY d0 ASC NULLS LAST, step
