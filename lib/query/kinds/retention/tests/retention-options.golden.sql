WITH (instant -> toDate32(instant, 'UTC')) AS start_of_period,
     start_of_period(fromUnixTimestamp64Milli({read_until:Int64} - 1, 'UTC')) AS last_observed_period,
     scoped_events AS (
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account, if(event_id = 101, multiIf(template_id = 998 AND parser_version = 1, i01, template_id = 998 AND parser_version = 2, i02, CAST(NULL AS Nullable(Int64))), CAST(NULL AS Nullable(Int64))) AS f0, if(event_id = 102, multiIf(template_id = 998 AND parser_version = 1, if(mapContains(extra, unhex('666c645f52657475726e4d65746164617461')), extra[unhex('666c645f52657475726e4d65746164617461')], NULL), CAST(NULL AS Nullable(String))), CAST(NULL AS Nullable(String))) AS f1
FROM bind.events
WHERE (project_id = 1 AND rec_seq NOT IN (62,63) AND gen NOT IN (9) AND (gen = 0 OR (edge = 0 AND (template_id, parser_version, gen, rec_seq) IN ((998,2,7,47),(998,2,7,48),(998,2,7,58),(998,2,7,59)))) AND (edge != 0 OR (template_id, parser_version, gen, rec_seq) NOT IN ((998,1,0,47),(998,1,0,48),(998,1,0,58),(998,1,0,59)))) AND event_id IN (101,102,103)
  AND ts >= fromUnixTimestamp64Milli({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({read_until:Int64}, 'UTC')
), entity_periods AS (
  SELECT actor AS entity_key,
         start_of_period(ts) AS event_period,
         minOrNullIf(ts, event_id = {ret_anchor_event:UInt64}
           AND ts < fromUnixTimestamp64Milli({ret_cohort_until:Int64}, 'UTC') AND f0 >= {ret_cohort_filter_0:Int64}) AS first_anchor,
         maxOrNullIf(ts, event_id IN ({ret_return_event_0:UInt64}, {ret_return_event_1:UInt64}) AND position(service, unhex({ret_return_filter_0:String})) > 0) AS last_return
  FROM scoped_events
  WHERE notEmpty(entity_key) AND env IN (unhex({ret_filter_0_0:String}))
  GROUP BY entity_key, event_period
), entity_cohorts AS (
  SELECT event_period, last_return, min(first_anchor) OVER (PARTITION BY entity_key) AS anchor
  FROM entity_periods
), entity_offsets AS (
  SELECT start_of_period(assumeNotNull(anchor)) AS cohort_start,
         dateDiff('day', cohort_start, event_period, 'UTC') AS period_offset,
         ifNull(last_return > anchor, false) AS returned
  FROM entity_cohorts
  WHERE anchor IS NOT NULL
), cohorts AS (
  SELECT cohort_start, countIf(period_offset = 0) AS cohort_size,
         sumMap(map(toUInt64(period_offset), toUInt64(returned))) AS returns_by_period
  FROM entity_offsets
  WHERE period_offset >= 0 AND period_offset < {ret_periods:UInt16}
  GROUP BY cohort_start
)
SELECT cohort_start, period_index, cohort_size, returns_by_period[period_index] AS returning_entities
FROM cohorts
ARRAY JOIN range(toUInt64(least(toInt64({ret_periods:UInt16}),
  dateDiff('day', cohort_start, last_observed_period, 'UTC') + 1))) AS period_index
ORDER BY cohort_start, period_index
