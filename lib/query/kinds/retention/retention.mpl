from EventVisibility import EventDeletionJournal, EventVisibilitySnapshot
from QueryRelation import (
  QueryParameter,
  QueryWindow,
  RelationSource,
  ScopedRelation,
  compile_relation
)

pub type RetentionEntity do
  Actor
  Account
end

pub type RetentionPeriod do
  Day
  Week
  Month
end

pub struct RetentionQuery do
  read_window :: QueryWindow
  cohort_until_ns :: Int
  anchor_event_id :: U64
  return_event_id :: U64
  entity :: RetentionEntity
  period :: RetentionPeriod
  periods_shown :: Int
end

pub fn compile_retention(project_id :: Int,
  visibility :: EventVisibilitySnapshot,
  journal :: EventDeletionJournal,
  query :: RetentionQuery) -> ScopedRelation!String do
  if query.cohort_until_ns <= query.read_window.from_ns
    || query.cohort_until_ns > query.read_window.until_ns do
    return Err("retention cohort cutoff must be inside the read window or equal to its end")
  end
  if query.periods_shown < 1 || query.periods_shown > 10000 do
    return Err("retention requires 1 to 10000 periods")
  end
  let event_ids = if query.anchor_event_id == query.return_event_id do
    [query.anchor_event_id]
  else
    [query.anchor_event_id, query.return_event_id]
  end
  let relation = compile_relation(project_id,
    query.read_window,
    RelationSource.EventRows(visibility, event_ids),
    journal,
    [])?
  let entity_column = case query.entity do
    Actor -> "actor"
    Account -> "account"
  end
  let (unit, period_start) = case query.period do
    Day -> ("day", "utc_day")
    Week -> ("week", "subtractDays(utc_day, toDayOfWeek(utc_day, 0) - 1)")
    Month -> ("month", "subtractDays(utc_day, toDayOfMonth(utc_day) - 1)")
  end
  # An exclusive bound between event ticks rounds up, as in QueryRelation.
  let cutoff_ms = query.cohort_until_ns / 1000000
  let cohort_until_ms = if query.cohort_until_ns % 1000000 > 0 do
    cutoff_ms + 1
  else
    cutoff_ms
  end
  let sql = """
WITH (utc_day -> #{period_start}) AS start_of_period,
     toDate32(fromUnixTimestamp64Milli({read_until:Int64} - 1, 'UTC'), 'UTC') AS last_observed_day,
     scoped_events AS (
#{relation.sql}
), entity_periods AS (
  SELECT #{entity_column} AS entity_key,
         start_of_period(toDate32(ts, 'UTC')) AS event_period,
         minOrNullIf(ts, event_id = {ret_anchor_event:UInt64}
           AND ts < fromUnixTimestamp64Milli({ret_cohort_until:Int64}, 'UTC')) AS first_anchor,
         maxOrNullIf(ts, event_id = {ret_return_event:UInt64}) AS last_return
  FROM scoped_events
  WHERE notEmpty(entity_key)
  GROUP BY entity_key, event_period
), entity_cohorts AS (
  SELECT event_period, last_return, min(first_anchor) OVER (PARTITION BY entity_key) AS anchor
  FROM entity_periods
), entity_offsets AS (
  SELECT start_of_period(toDate32(assumeNotNull(anchor), 'UTC')) AS cohort_start,
         dateDiff('#{unit}', cohort_start, event_period, 'UTC') AS period_offset,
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
  dateDiff('#{unit}', cohort_start, last_observed_day, 'UTC') + 1))) AS period_index
ORDER BY cohort_start, period_index
"""
  let parameters = relation.parameters
    ++ [
      QueryParameter {
        name: "param_ret_anchor_event",
        value: U64.to_string(query.anchor_event_id)
      },
      QueryParameter {
        name: "param_ret_return_event",
        value: U64.to_string(query.return_event_id)
      },
      QueryParameter { name: "param_ret_cohort_until", value: "#{cohort_until_ms}" },
      QueryParameter { name: "param_ret_periods", value: "#{query.periods_shown}" }
    ]
  Ok(%{relation | sql: sql, parameters: parameters})
end
