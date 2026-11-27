from EventVisibility import EventDeletionJournal
from QueryRelation import (
  QueryParameter,
  QueryWindow,
  ReadFieldType,
  RelationSource,
  ResolvedReadField,
  compile_relation
)

pub type EntitySlot do
  Actor
  Account
end

pub struct EntityEventBinding do
  event_id :: U64
  slot :: EntitySlot
end

pub struct ResolvedEntity do
  entity_id :: String
  bindings :: List<EntityEventBinding>
end

pub type NumericAggregate do
  Sum
  Average
  Minimum
  Maximum
  P50
  P90
  P95
  P99
end

pub type EntityMeasure do
  Count
  CountDistinct(Int)
  Numeric(NumericAggregate, Int)
  Rate
end

pub struct EntitiesQuery do
  entity :: ResolvedEntity
  fields :: List<ResolvedReadField>
  measures :: List<EntityMeasure>
  rank_by :: Int
  limit :: Int
end

pub struct CompiledEntities do
  project_id :: Int
  entity_id :: String
  sql :: String
  parameters :: List<QueryParameter>
end

fn actor_events(entity :: ResolvedEntity, event_ids :: List<U64>) -> String!String do
  if !String.starts_with(entity.entity_id, "ent_") || String.length(entity.entity_id) <= 4 do
    return Err("entities requires a resolved registry entity ID")
  end
  let count = List.length(event_ids)
  if count == 0 || count > 64 || List.length(entity.bindings) != count do
    return Err("entities requires one binding for each of 1 to 64 event types")
  end
  let bindings = Set.from_list(List.map(entity.bindings,
    fn binding -> U64.to_string(binding.event_id) end))
  let selected = Set.from_list(List.map(event_ids, U64.to_string))
  if Set.size(bindings) != count
    || Set.size(selected) != count
    || !List.all(event_ids, fn event_id -> Set.contains(bindings, U64.to_string(event_id)) end) do
    return Err("entity bindings must match the selected event types exactly")
  end
  let actors = List.flat_map(entity.bindings,
    fn binding -> case binding.slot do
      Actor -> [U64.to_string(binding.event_id)]
      Account -> []
    end end)
  Ok("[" <> String.join(actors, ",") <> "]")
end

fn measure_field(fields :: List<ResolvedReadField>, index :: Int) -> ReadFieldType!String do
  if index < 0 || index >= List.length(fields) do
    return Err("entity measure field is outside the projected registry fields")
  end
  Ok(List.get(fields, index).field_type)
end

fn numeric_sql(aggregate :: NumericAggregate, field :: String) -> String do
  case aggregate do
    Sum -> "sumOrNull(#{field})"
    Average -> "avgOrNull(#{field})"
    Minimum -> "minOrNull(#{field})"
    Maximum -> "maxOrNull(#{field})"
    P50 -> "quantileExactOrNull(0.5)(#{field})"
    P90 -> "quantileExactOrNull(0.9)(#{field})"
    P95 -> "quantileExactOrNull(0.95)(#{field})"
    P99 -> "quantileExactOrNull(0.99)(#{field})"
  end
end

fn measure_sql(measure :: EntityMeasure, fields :: List<ResolvedReadField>) -> String!String do
  case measure do
    Count -> Ok("count()")
    CountDistinct(index) ->
      let _ = measure_field(fields, index)?
      Ok("uniqExact(f#{index})")
    Numeric(aggregate, index) ->
      case measure_field(fields, index)? do
        IntegerField -> Ok(numeric_sql(aggregate, "f#{index}"))
        FloatField -> Ok(numeric_sql(aggregate, "f#{index}"))
        _ -> Err("entity numeric measure requires an integer or float field")
      end
    Rate ->
      Ok("count() * 1e9 / toFloat64(toInt128({entities_until_ns:Int64}) - toInt128({entities_from_ns:Int64}))")
  end
end

## Compile a ranking from a single authorized event source and deletion decision.
## Field and ranking indices are zero-based. The caller resolves the entity ID to
## one reserved slot per event and resolves measure fields to their parser eras.
pub fn compile_entities(project_id :: Int,
  window :: QueryWindow,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  query :: EntitiesQuery) -> CompiledEntities!String do
  let actors = case source do
    LogRows -> return Err("entities requires an event source")
    EventRows(_, event_ids) -> actor_events(query.entity, event_ids)?
  end
  let count = List.length(query.measures)
  if count < 1 || count > 32 || query.rank_by < 0 || query.rank_by >= count do
    return Err("entities requires 1 to 32 measures and a valid ranking index")
  end
  if query.limit < 1 || query.limit > 10000 do
    return Err("entities result limit must be between 1 and 10000")
  end
  let measures = for (index, measure) in List.enumerate(query.measures) do
    let expression = measure_sql(measure, query.fields)?
    "#{expression} AS m#{index}"
  end
  let relation = compile_relation(project_id, window, source, journal, query.fields)?
  let has_rate = List.any(query.measures,
    fn measure -> case measure do
      Rate -> true
      _ -> false
    end end)
  let rate_parameters = if has_rate do
    [
      QueryParameter { name: "param_entities_from_ns", value: "#{window.from_ns}" },
      QueryParameter { name: "param_entities_until_ns", value: "#{window.until_ns}" }
    ]
  else
    []
  end
  let projections = String.join(measures, ", ")
  let sql = """
WITH if(has({entities_actor_events:Array(UInt64)}, event_id), actor, account) AS entity_value
SELECT entity_value, #{projections}
FROM (
#{relation.sql}
) AS scoped
WHERE entity_value != ''
GROUP BY entity_value
ORDER BY m#{query.rank_by} DESC NULLS LAST, entity_value ASC
LIMIT {entities_limit:UInt32}
"""
  if Bytes.length(Bytes.from_utf8(sql)) > 196608 do
    return Err("entities query exceeds the ClickHouse SQL body budget")
  end
  Ok(CompiledEntities {
    project_id: relation.project_id,
    entity_id: query.entity.entity_id,
    sql: sql,
    parameters: relation.parameters
      ++ [
        QueryParameter { name: "param_entities_actor_events", value: actors },
        QueryParameter { name: "param_entities_limit", value: "#{query.limit}" }
      ]
      ++ rate_parameters
  })
end
