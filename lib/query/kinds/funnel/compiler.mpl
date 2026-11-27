from EventVisibility import EventDeletionJournal
from QueryRelation import QueryParameter, QueryWindow, RelationSource, ScopedRelation, compile_relation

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

## Use the authorized registry's entity binding for each step across its parser eras.
## The result has one row per step, with a one-based step and a cumulative entities count.
pub fn compile_funnel(project_id :: Int,
  range :: QueryWindow,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  funnel :: FunnelQuery) -> ScopedRelation!String do
  let step_count = List.length(funnel.steps)
  if step_count < 2 || step_count > 32 do
    return Err("funnel requires 2 to 32 ordered steps")
  end
  if funnel.window_ms < 1 do
    return Err("funnel window must be positive milliseconds")
  end
  let (snapshot, authorized_ids) = case source do
    RelationSource.EventRows(snapshot, event_ids) -> (snapshot, event_ids)
    RelationSource.LogRows -> return Err("funnel requires an authorized event source")
  end
  let first = List.head(funnel.steps)
  let entity_column = case first.entity_column do
    Actor -> "actor"
    Account -> "account"
  end
  let event_ids = for step in funnel.steps do
    if first.entity_id == "" || step.entity_id != first.entity_id
      || step.entity_column != first.entity_column do
      return Err("funnel steps must share one registered entity and column")
    end
    if U64.to_string(step.event_id) == "0" || !List.contains(authorized_ids, step.event_id) do
      return Err("funnel step event is outside the authorized source")
    end
    step.event_id
  end
  if Set.size(Set.from_list(event_ids)) != step_count do
    return Err("funnel step events must be distinct")
  end
  let relation = compile_relation(project_id, range,
    RelationSource.EventRows(snapshot, event_ids), journal, [])?
  let step_parameters = for (index, event_id) in List.enumerate(event_ids) do
    QueryParameter { name: "param_funnel_event_#{index + 1}", value: U64.to_string(event_id) }
  end
  let conditions = for step in 1..(step_count + 1) do
    "event_id = {funnel_event_#{step}:UInt64}"
  end
  let counts = for step in 1..(step_count + 1) do
    "countIf(level >= #{step})"
  end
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
    WHERE notEmpty(#{entity_column})
    GROUP BY #{entity_column}
  ) AS entity_levels
) AS step_counts
ARRAY JOIN arrayEnumerate(reached) AS step, reached AS entities
ORDER BY step
"""
  let duration = QueryParameter { name: "param_funnel_window_ms", value: "#{funnel.window_ms}" }
  Ok(%{relation | sql: sql, parameters: relation.parameters ++ [duration] ++ step_parameters})
end
