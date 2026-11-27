from Catalog.QueryCatalog import CatalogEntity
from Catalog.StorageHistory import EntityColumn
from EventVisibility import EventDeletionJournal, EventVisibilitySnapshot
from Kinds.Breakdown.Compiler import BreakdownColumn, BreakdownFilter, compile_event_filters, previous_query_start
from QueryRelation import (
  QueryParameter,
  QueryWindow,
  ReadFieldType,
  RelationSource,
  ResolvedReadField,
  ScopedRelation,
  compile_relation
)

pub type RetentionEntity do
  Actor
  Account
end

pub type RetentionPeriod do
  Hour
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

pub type RetentionEntityRef do
  Builtin(RetentionEntity)
  Registered(CatalogEntity)
end

pub type RetentionReturn do
  AnySourceEvent
  SelectedEvents(List<U64>)
end

pub struct RetentionQuerySpec do
  source_event_ids :: List<U64>
  read_window :: QueryWindow
  cohort_until_ns :: Int
  cohort_event_id :: U64
  cohort_filters :: List<BreakdownFilter>
  return_events :: RetentionReturn
  return_filters :: List<BreakdownFilter>
  filters :: List<BreakdownFilter>
  entity :: RetentionEntityRef
  period :: RetentionPeriod
  periods_shown :: Int
end

pub fn compile_retention(project_id :: Int,
  visibility :: EventVisibilitySnapshot,
  journal :: EventDeletionJournal,
  query :: RetentionQuery) -> ScopedRelation!String do
  let event_ids = if query.anchor_event_id == query.return_event_id do
    [query.anchor_event_id]
  else
    [query.anchor_event_id, query.return_event_id]
  end
  compile_retention_spec(project_id, visibility, journal, [], RetentionQuerySpec {
    source_event_ids: event_ids,
    read_window: query.read_window,
    cohort_until_ns: query.cohort_until_ns,
    cohort_event_id: query.anchor_event_id,
    cohort_filters: [],
    return_events: RetentionReturn.SelectedEvents([query.return_event_id]),
    return_filters: [],
    filters: [],
    entity: RetentionEntityRef.Builtin(query.entity),
    period: query.period,
    periods_shown: query.periods_shown
  })
end

## Supply event IDs, fields and any registered entity resolved for this project.
pub fn compile_retention_query(project_id :: Int,
  visibility :: EventVisibilitySnapshot,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  query :: RetentionQuerySpec) -> ScopedRelation!String do
  if !valid_event_list(query.source_event_ids) do
    return Err("retention source requires 1 to 32 distinct event IDs")
  end
  if !List.contains(query.source_event_ids, query.cohort_event_id) do
    return Err("retention cohort event is outside the authorized source")
  end
  let return_ids = case query.return_events do
    AnySourceEvent -> query.source_event_ids
    SelectedEvents(ids) ->
      if !valid_event_list(ids)
        || !List.all(ids, fn id -> List.contains(query.source_event_ids, id) end) do
        return Err("retention requires 1 to 32 distinct return event IDs from the authorized source")
      end
      ids
  end
  if query.periods_shown < 1 || query.periods_shown > 52 do
    return Err("retention query requires 1 to 52 periods")
  end
  if List.length(query.cohort_filters) > 16 || List.length(query.return_filters) > 16 do
    return Err("retention supports up to 16 filters per cohort or return selector")
  end
  if Set.size(Set.from_list(List.map(fields, fn field -> field.field_id end))) != List.length(fields) do
    return Err("retention resolved field IDs must be distinct")
  end
  check_filter_fields(query.filters, fields, query.source_event_ids)?
  check_filter_fields(query.cohort_filters, fields, [query.cohort_event_id])?
  check_filter_fields(query.return_filters, fields, return_ids)?
  compile_retention_spec(project_id, visibility, journal, fields, query)
end

## Each comparison range has its own anchors and observation cutoff.
pub fn compile_retention_periods(project_id :: Int,
  visibility :: EventVisibilitySnapshot,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  query :: RetentionQuerySpec,
  compare_previous :: Bool) -> (ScopedRelation, Int)!String do
  let current = compile_retention_query(project_id, visibility, journal, fields, query)?
  let first = "SELECT 0 AS period, cohort_start, period_index, cohort_size, returning_entities\nFROM (\n#{current.sql}\n)"
  if !compare_previous do
    return Ok((%{current | sql: first <> "\nORDER BY cohort_start, period_index"}, query.read_window.from_ns))
  end
  let earliest = previous_query_start(query.read_window)?
  let span = query.read_window.from_ns - earliest
  let previous = compile_retention_query(project_id, visibility, journal, fields, %{query |
    read_window: QueryWindow { from_ns: earliest, until_ns: query.read_window.from_ns },
    cohort_until_ns: query.cohort_until_ns - span
  })?
  # Both branches use the same event, field, and filter bindings. Only time differs.
  let time_names = ["read_from", "read_until", "ret_cohort_until"]
  let previous_sql = List.reduce(time_names, previous.sql, fn(sql, name) ->
    String.replace(sql, "{#{name}:", "{previous_#{name}:")
  end)
  let time_params = List.map(time_names, fn name -> "param_#{name}" end)
  let parameters = for parameter in previous.parameters when List.contains(time_params, parameter.name) do
    %{parameter | name: "param_previous_" <> String.slice(parameter.name, 6, String.length(parameter.name))}
  end
  let sql = """
SELECT period, cohort_start, period_index, cohort_size, returning_entities
FROM (
#{first}
UNION ALL
SELECT 1 AS period, cohort_start, period_index, cohort_size, returning_entities
FROM (
#{previous_sql}
))
ORDER BY period, cohort_start, period_index
"""
  if Bytes.length(Bytes.from_utf8(sql)) > 196608 do
    return Err("retention comparison exceeds the ClickHouse SQL body budget")
  end
  Ok((%{current | sql: sql, parameters: current.parameters ++ parameters}, earliest))
end

fn valid_event_list(event_ids :: List<U64>) -> Bool do
  let count = List.length(event_ids)
  count >= 1 && count <= 32 && Set.size(Set.from_list(event_ids)) == count
end

fn check_filter_fields(filters :: List<BreakdownFilter>,
  fields :: List<ResolvedReadField>,
  event_ids :: List<U64>) -> Unit!String do
  for filter in filters do
    case filter.column do
      RegistryField(id) ->
        let field = Option.ok_or(List.find(fields, fn field -> field.field_id == id end),
          "retention filter field is unresolved")?
        if !List.contains(event_ids, field.event_id) do
          return Err("retention filter field is outside its event selector")
        end
      EventId -> return Err("retention filters require a registry field or a built-in filter dimension")
      TemplateId -> return Err("retention filters require a registry field or a built-in filter dimension")
      _ -> ()
    end
  end
  Ok(())
end

fn filter_conjunction(filters :: List<BreakdownFilter>,
  fields :: List<ResolvedReadField>,
  prefix :: String) -> (String, List<QueryParameter>)!String do
  let (clause, parameters) = compile_event_filters(filters, fields, prefix)?
  if clause == "" do
    Ok(("", parameters))
  else
    let predicate = String.slice(clause, String.length("WHERE "), String.length(clause))
    Ok((" AND " <> predicate, parameters))
  end
end

fn return_predicate(selection :: RetentionReturn) -> (String, List<QueryParameter>) do
  case selection do
    AnySourceEvent -> ("1", [])
    SelectedEvents([id]) ->
      ("event_id = {ret_return_event:UInt64}",
        [QueryParameter { name: "param_ret_return_event", value: U64.to_string(id) }])
    SelectedEvents(ids) ->
      let bindings = for (index, id) in List.enumerate(ids) do
        QueryParameter { name: "param_ret_return_event_#{index}", value: U64.to_string(id) }
      end
      let placeholders = for (index, _) in List.enumerate(ids) do
        "{ret_return_event_#{index}:UInt64}"
      end
      ("event_id IN (#{String.join(placeholders, ", ")})", bindings)
  end
end

fn entity_column(entity :: RetentionEntityRef) -> String do
  case entity do
    RetentionEntityRef.Builtin(RetentionEntity.Actor) -> "actor"
    RetentionEntityRef.Builtin(RetentionEntity.Account) -> "account"
    RetentionEntityRef.Registered(binding) ->
      case binding.column do
        ActorColumn -> "actor"
        AccountColumn -> "account"
      end
  end
end

fn compile_retention_spec(project_id :: Int,
  visibility :: EventVisibilitySnapshot,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  query :: RetentionQuerySpec) -> ScopedRelation!String do
  if query.cohort_until_ns <= query.read_window.from_ns
    || query.cohort_until_ns > query.read_window.until_ns do
    return Err("retention cohort cutoff must be inside the read window or equal to its end")
  end
  if query.periods_shown < 1 || query.periods_shown > 10000 do
    return Err("retention requires 1 to 10000 periods")
  end
  let relation = compile_relation(project_id,
    query.read_window,
    RelationSource.EventRows(visibility, query.source_event_ids),
    journal,
    fields)?
  # Registry JSON is projected as a nullable serialized string.
  let filter_fields = for field in fields do
    case field.field_type do
      JsonField -> %{field | field_type: ReadFieldType.TextField}
      _ -> field
    end
  end
  let (global_filter, global_params) = filter_conjunction(query.filters, filter_fields, "ret_filter")?
  let (cohort_filter, cohort_params) = filter_conjunction(query.cohort_filters, filter_fields, "ret_cohort_filter")?
  let (return_filter, return_params) = filter_conjunction(query.return_filters, filter_fields, "ret_return_filter")?
  let (return_match, return_event_params) = return_predicate(query.return_events)
  let (unit, period_start) = case query.period do
    Hour -> ("hour", "instant - toIntervalMillisecond(positiveModulo(toUnixTimestamp64Milli(instant), 3600000))")
    Day -> ("day", "toDate32(instant, 'UTC')")
    Week -> ("week", "subtractDays(toDate32(instant, 'UTC'), toDayOfWeek(instant, 0, 'UTC') - 1)")
    Month -> ("month", "subtractDays(toDate32(instant, 'UTC'), toDayOfMonth(instant, 'UTC') - 1)")
  end
  # An exclusive bound between event ticks rounds up, as in QueryRelation.
  let cutoff_ms = query.cohort_until_ns / 1000000
  let cohort_until_ms = if query.cohort_until_ns > 0 && query.cohort_until_ns % 1000000 != 0 do
    cutoff_ms + 1
  else
    cutoff_ms
  end
  let sql = """
WITH (instant -> #{period_start}) AS start_of_period,
     start_of_period(fromUnixTimestamp64Milli({read_until:Int64} - 1, 'UTC')) AS last_observed_period,
     scoped_events AS (
#{relation.sql}
), entity_periods AS (
  SELECT #{entity_column(query.entity)} AS entity_key,
         start_of_period(ts) AS event_period,
         minOrNullIf(ts, event_id = {ret_anchor_event:UInt64}
           AND ts < fromUnixTimestamp64Milli({ret_cohort_until:Int64}, 'UTC')#{cohort_filter}) AS first_anchor,
         maxOrNullIf(ts, #{return_match}#{return_filter}) AS last_return
  FROM scoped_events
  WHERE notEmpty(entity_key)#{global_filter}
  GROUP BY entity_key, event_period
), entity_cohorts AS (
  SELECT event_period, last_return, min(first_anchor) OVER (PARTITION BY entity_key) AS anchor
  FROM entity_periods
), entity_offsets AS (
  SELECT start_of_period(assumeNotNull(anchor)) AS cohort_start,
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
  dateDiff('#{unit}', cohort_start, last_observed_period, 'UTC') + 1))) AS period_index
ORDER BY cohort_start, period_index
"""
  let parameters = relation.parameters
    ++ [
      QueryParameter {
        name: "param_ret_anchor_event",
        value: U64.to_string(query.cohort_event_id)
      }
    ] ++ return_event_params ++ [
      QueryParameter { name: "param_ret_cohort_until", value: "#{cohort_until_ms}" },
      QueryParameter { name: "param_ret_periods", value: "#{query.periods_shown}" }
    ] ++ global_params ++ cohort_params ++ return_params
  Ok(%{relation | sql: sql, parameters: parameters})
end
