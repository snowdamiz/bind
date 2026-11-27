from EventVisibility import EventDeletionJournal, EventVisibilitySnapshot
from Kinds.Breakdown.Compiler import BreakdownColumn, BreakdownFilter
from Kinds.Funnel.Filters import compile_funnel_filters
from QueryRelation import (
  QueryParameter, QueryWindow, RelationSource, ResolvedReadField, ScopedRelation, compile_relation
)
from QueryTime import duration_ns

pub type FunnelEntityColumn do
  Actor
  Account
end deriving(Eq)

pub struct FunnelStep do
  event_id :: U64
  entity_id :: String
  entity_column :: FunnelEntityColumn
end

pub struct FunnelQuery do
  window_ms :: Int
  steps :: List<FunnelStep>
end

pub struct FunnelStepSpec do
  binding :: FunnelStep
  where_filters :: List<BreakdownFilter>
end

pub struct FunnelSpec do
  window :: String
  steps :: List<FunnelStepSpec>
  filters :: List<BreakdownFilter>
  group_by :: Option<BreakdownColumn>
end

## Use the authorized registry's entity binding for each step across its parser eras.
## The result has one row per step, with a one-based step and a cumulative entities count.
pub fn compile_funnel(project_id :: Int,
  range :: QueryWindow,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  funnel :: FunnelQuery) -> ScopedRelation!String do
  let steps = funnel.steps
  let step_count = List.length(steps)
  if step_count < 2 || step_count > 32 do
    return Err("funnel requires 2 to 32 ordered steps")
  end
  if funnel.window_ms < 1 do
    return Err("funnel window must be positive milliseconds")
  end
  let (snapshot, _, event_ids, entity_column) = resolve_steps(source, steps)?
  if Set.size(Set.from_list(event_ids)) != step_count do
    return Err("funnel step events must be distinct")
  end
  let relation = compile_relation(project_id, range,
    RelationSource.EventRows(snapshot, event_ids), journal, [])?
  let step_filters = List.map(steps, fn _step -> ("", []) end)
  render_funnel(relation, entity_column, funnel.window_ms, event_ids, step_filters, ("", []))
end

## The caller resolves each step and registry field under the authorized source.
## Compile one read period. Step filters only affect their own step condition.
pub fn compile_funnel_options(project_id :: Int,
  range :: QueryWindow,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  funnel :: FunnelSpec) -> ScopedRelation!String do
  case funnel.group_by do
    Some(_) -> return Err("funnel breakdown requires a group attribution rule")
    None -> ()
  end
  let step_count = List.length(funnel.steps)
  if step_count < 2 || step_count > 10 do
    return Err("funnel requires 2 to 10 ordered steps")
  end
  let window_ms = duration_ns(funnel.window)? / 1_000_000
  let steps = List.map(funnel.steps, fn step -> step.binding end)
  let (snapshot, authorized_ids, event_ids, entity_column) = resolve_steps(source, steps)?
  let field_ids = List.map(fields, fn field -> field.field_id end)
  if Set.size(Set.from_list(field_ids)) != List.length(fields) do
    return Err("funnel requires unique registry field IDs")
  end
  for field in fields do
    if !List.contains(authorized_ids, field.event_id) do
      return Err("funnel field is outside the authorized source")
    end
  end
  let global_filters = compile_funnel_filters(funnel.filters, fields, None, "funnel_filter")?
  let step_filters = for (index, step) in List.enumerate(funnel.steps) do
    if List.length(step.where_filters) > 16 do
      return Err("funnel step supports up to 16 where filters")
    end
    compile_funnel_filters(step.where_filters, fields, Some(step.binding.event_id), "funnel_step_#{index + 1}")?
  end
  let step_events = unique_events(event_ids)
  let projected_events = unique_events(step_events ++ List.map(fields, fn field -> field.event_id end))
  let relation = compile_relation(project_id, range,
    RelationSource.EventRows(snapshot, projected_events), journal, fields)?
  let (filter_sql, filter_parameters) = global_filters
  # Fields owned by other authorized events are NULL on the selected step rows.
  let scan_filter = if projected_events == step_events do
    filter_sql
  else
    let ids = String.join(List.map(step_events, U64.to_string), ",")
    String.join(List.filter(["event_id IN (#{ids})", filter_sql], fn sql -> sql != "" end), " AND ")
  end
  render_funnel(relation, entity_column, window_ms, event_ids, step_filters, (scan_filter, filter_parameters))
end

fn unique_events(ids :: List<U64>) -> List<U64> do
  List.reduce(ids, [], fn events, id ->
    if List.contains(events, id) do events else List.append(events, id) end
  end)
end

fn resolve_steps(source :: RelationSource,
  steps :: List<FunnelStep>) -> (EventVisibilitySnapshot, List<U64>, List<U64>, String)!String do
  let (snapshot, authorized_ids) = case source do
    RelationSource.EventRows(snapshot, event_ids) -> (snapshot, event_ids)
    RelationSource.LogRows -> return Err("funnel requires an authorized event source")
  end
  let first = List.head(steps)
  let entity_column = case first.entity_column do
    Actor -> "actor"
    Account -> "account"
  end
  let event_ids = for step in steps do
    if first.entity_id == "" || step.entity_id != first.entity_id
      || step.entity_column != first.entity_column do
      return Err("funnel steps must share one registered entity and column")
    end
    if U64.to_string(step.event_id) == "0" || !List.contains(authorized_ids, step.event_id) do
      return Err("funnel step event is outside the authorized source")
    end
    step.event_id
  end
  Ok((snapshot, authorized_ids, event_ids, entity_column))
end

fn render_funnel(relation :: ScopedRelation,
  entity_column :: String,
  window_ms :: Int,
  event_ids :: List<U64>,
  step_filters :: List<(String, List<QueryParameter>)>,
  global_filters :: (String, List<QueryParameter>)) -> ScopedRelation!String do
  let step_parameters = for (index, event_id) in List.enumerate(event_ids) do
    QueryParameter { name: "param_funnel_event_#{index + 1}", value: U64.to_string(event_id) }
  end
  let conditions = for (index, (predicate, _)) in List.enumerate(step_filters) do
    let matches_event = "event_id = {funnel_event_#{index + 1}:UInt64}"
    if predicate == "" do
      matches_event
    else
      # An absent field only disqualifies this step. A nullable aggregate argument
      # can otherwise cause ClickHouse to discard the row for every step.
      "#{matches_event} AND ifNull((#{predicate}), 0)"
    end
  end
  let counts = for step in 1..(List.length(conditions) + 1) do
    "countIf(level >= #{step})"
  end
  let (predicate, global_parameters) = global_filters
  let global_where = if predicate == "" do "" else " AND (#{predicate})" end
  let sql = """
SELECT step, entities
FROM (
  SELECT [#{String.join(counts, ", ")}] AS reached
  FROM (
    SELECT windowFunnel({funnel_window_ms:UInt64}, 'strict_increase', 'strict_once')(
      toUInt64(toUnixTimestamp64Milli(ts) - {read_from:Int64}),
      #{String.join(conditions, ",\n      ")}
    ) AS level
    FROM (
#{relation.sql}
    ) AS scoped_events
    WHERE notEmpty(#{entity_column})#{global_where}
    GROUP BY #{entity_column}
  ) AS entity_levels
) AS step_counts
ARRAY JOIN arrayEnumerate(reached) AS step, reached AS entities
ORDER BY step
"""
  if Bytes.length(Bytes.from_utf8(sql)) > 196608 do
    return Err("funnel exceeds the ClickHouse SQL body budget")
  end
  let duration = QueryParameter { name: "param_funnel_window_ms", value: "#{window_ms}" }
  let parameters = relation.parameters ++ [duration] ++ step_parameters ++ global_parameters
    ++ List.flat_map(step_filters, fn ((_, bindings)) -> bindings end)
  Ok(%{relation | sql: sql, parameters: parameters})
end
