from EventVisibility import EventDeletionJournal
from Kinds.Breakdown.Compiler import (
  BreakdownColumn,
  BreakdownComparison,
  BreakdownFilter,
  BreakdownPredicate,
  compile_event_filters
)
from Kinds.Scalar.Expressions import (
  Expression,
  ScalarAggregate,
  ScalarFormulaTerm,
  ScalarMeasure,
  ScalarMeasureBody,
  compile_formula,
  parameter
)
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

pub type EntitiesTarget do
  Builtin(EntitySlot)
  Registry(ResolvedEntity)
end

pub type EntitiesDistinctColumn do
  Role(EntitySlot)
  EventId
  TemplateId
  Env
  Service
  Release
  Severity
  RegistryField(String)
end

pub type EntitiesAggregation do
  RowCount
  Distinct(EntitiesDistinctColumn)
  NumericField(NumericAggregate, String)
  RowsPerSecond
end

pub type EntitiesMeasureBody do
  Aggregate(EntitiesAggregation, List<BreakdownFilter>)
  Formula(List<ScalarFormulaTerm>)
end

pub struct EntitiesMeasure do
  name :: String
  body :: EntitiesMeasureBody
end

pub type EntitiesDirection do
  Ascending
  Descending
end

pub type EntitiesOrder do
  Measure(String, EntitiesDirection)
  FirstSeen(EntitiesDirection)
  LastSeen(EntitiesDirection)
end

pub struct EntitiesSpec do
  entity :: EntitiesTarget
  filters :: List<BreakdownFilter>
  measures :: List<EntitiesMeasure>
  order :: Option<EntitiesOrder>
  limit :: Int
  compare_previous :: Bool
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

fn rate_sql(count :: String) -> String do
  "#{count} * 1e9 / toFloat64(toInt128({entities_until_ns:Int64}) - toInt128({entities_from_ns:Int64}))"
end

fn rate_parameters(window :: QueryWindow) -> List<QueryParameter> do
  [parameter("entities_from_ns", "#{window.from_ns}"),
    parameter("entities_until_ns", "#{window.until_ns}")]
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
    Rate -> Ok(rate_sql("count()"))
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
  let duration = if has_rate do rate_parameters(window) else [] end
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
      ++ duration
  })
end

fn role_column(slot :: EntitySlot) -> String do
  case slot do
    EntitySlot.Actor -> "actor"
    EntitySlot.Account -> "account"
  end
end

fn target_projection(target :: EntitiesTarget,
  event_ids :: List<U64>) -> (String, String, List<QueryParameter>)!String do
  case target do
    EntitiesTarget.Builtin(slot) ->
      let column = role_column(slot)
      Ok((column, column, []))
    EntitiesTarget.Registry(entity) ->
      let actors = actor_events(entity, event_ids)?
      Ok((entity.entity_id,
        "if(has({entities_actor_events:Array(UInt64)}, event_id), actor, account)",
        [parameter("entities_actor_events", actors)]))
  end
end

fn measure_indices(measures :: List<EntitiesMeasure>) -> Map<String, Int>!String do
  let names = List.map(measures, fn measure -> measure.name end)
  if List.length(names) < 1 || List.length(names) > 16
    || Set.size(Set.from_list(names)) != List.length(names)
    || List.any(names, fn name -> !Regex.is_match(~r/\A[a-z][a-z0-9_]{0,63}\z/, name) end) do
    return Err("entities requires 1 to 16 unique measure names in snake case")
  end
  Ok(List.reduce(List.enumerate(names), Map.new(),
    fn(acc, (index, name)) -> Map.put(acc, name, index) end))
end

fn order_clause(order :: Option<EntitiesOrder>, indices :: Map<String, Int>) -> String!String do
  let (column, direction) = case order do
    None -> ("m0", EntitiesDirection.Descending)
    Some(EntitiesOrder.Measure(name, direction)) ->
      if !Map.has_key(indices, name) do
        return Err("entities sort must name a measure or a seen timestamp")
      end
      ("m#{Map.get(indices, name)}", direction)
    Some(EntitiesOrder.FirstSeen(direction)) -> ("first_seen", direction)
    Some(EntitiesOrder.LastSeen(direction)) -> ("last_seen", direction)
  end
  let direction_sql = case direction do
    EntitiesDirection.Ascending -> "ASC"
    EntitiesDirection.Descending -> "DESC"
  end
  Ok("#{column} #{direction_sql} NULLS LAST, entity_value ASC")
end

fn resolved_field(fields :: List<ResolvedReadField>, id :: String) -> (Int, ResolvedReadField)!String do
  case List.find(List.enumerate(fields), fn((_, field)) -> field.field_id == id end) do
    Some(entry) -> Ok(entry)
    None -> Err("entities field is outside the authorized relation")
  end
end

fn filter_predicate(fields :: List<ResolvedReadField>,
  filters :: List<BreakdownFilter>,
  prefix :: String) -> Expression!String do
  for filter in filters do
    case filter.column do
      BreakdownColumn.EventId -> return Err("entities filters require a registry field or filterable dimension")
      BreakdownColumn.TemplateId -> return Err("entities filters require a registry field or filterable dimension")
      BreakdownColumn.RegistryField(id) ->
        let (_, field) = resolved_field(fields, id)?
        case filter.predicate do
          BreakdownPredicate.Compare(BreakdownComparison.Eq, _) -> ()
          BreakdownPredicate.Compare(BreakdownComparison.Ne, _) -> ()
          BreakdownPredicate.Compare(_, _) ->
            case field.field_type do
              ReadFieldType.BoolField -> return Err("entities comparison requires an ordered field")
              ReadFieldType.JsonField -> return Err("entities comparison requires an ordered field")
              _ -> ()
            end
          BreakdownPredicate.Contains(value) when value == "" ->
            return Err("entities registry contains filter requires nonempty text")
          _ -> ()
        end
      _ -> ()
    end
  end
  # The relation projects JSON fields as nullable stored text.
  let operands = for field in fields do
    case field.field_type do
      ReadFieldType.JsonField -> %{field | field_type: ReadFieldType.TextField}
      _ -> field
    end
  end
  let (clause, parameters) = compile_event_filters(filters, operands, prefix)?
  let sql = if clause == "" do "1" else String.slice(clause, String.length("WHERE "), String.length(clause)) end
  Ok(Expression { sql: sql, parameters: parameters })
end

fn distinct_column(fields :: List<ResolvedReadField>, input :: EntitiesDistinctColumn) -> String!String do
  case input do
    EntitiesDistinctColumn.Role(slot) -> Ok("nullIf(#{role_column(slot)}, '')")
    EntitiesDistinctColumn.EventId -> Ok("event_id")
    EntitiesDistinctColumn.TemplateId -> Ok("template_id")
    EntitiesDistinctColumn.Env -> Ok("env")
    EntitiesDistinctColumn.Service -> Ok("service")
    EntitiesDistinctColumn.Release -> Ok("release")
    EntitiesDistinctColumn.Severity -> Ok("severity")
    EntitiesDistinctColumn.RegistryField(id) ->
      let (index, field) = resolved_field(fields, id)?
      case field.field_type do
        ReadFieldType.FloatField -> Ok("if(isFinite(f#{index}), f#{index}, NULL)")
        _ -> Ok("f#{index}")
      end
  end
end

fn options_aggregate(aggregation :: EntitiesAggregation,
  fields :: List<ResolvedReadField>,
  predicate :: String) -> String!String do
  case aggregation do
    EntitiesAggregation.RowCount -> Ok("countIf(#{predicate})")
    EntitiesAggregation.RowsPerSecond -> Ok(rate_sql("countIf(#{predicate})"))
    EntitiesAggregation.Distinct(input) ->
      let column = distinct_column(fields, input)?
      Ok("uniqExactIf(#{column}, #{predicate})")
    EntitiesAggregation.NumericField(aggregate, id) ->
      let (index, field) = resolved_field(fields, id)?
      case field.field_type do
        ReadFieldType.IntegerField ->
          let value = case aggregate do
            NumericAggregate.Sum -> "toInt128(f#{index})"
            _ -> "f#{index}"
          end
          Ok(numeric_sql(aggregate, "if(#{predicate}, #{value}, NULL)"))
        ReadFieldType.FloatField ->
          let value = numeric_sql(aggregate, "if(#{predicate} AND isFinite(f#{index}), f#{index}, NULL)")
          Ok("ifNotFinite(#{value}, NULL)")
        _ -> Err("entity numeric measure requires an integer or float field")
      end
  end
end

fn aggregate_columns(measures :: List<EntitiesMeasure>,
  fields :: List<ResolvedReadField>,
  compare_previous :: Bool) -> List<Expression>!String do
  let aggregates = List.flat_map(List.enumerate(measures),
    fn((index, measure)) -> case measure.body do
      EntitiesMeasureBody.Aggregate(aggregation, filters) -> [(index, aggregation, filters)]
      EntitiesMeasureBody.Formula(_) -> []
    end end)
  Ok(for (index, aggregation, filters) in aggregates do
    if List.length(filters) > 16 do
      return Err("entities measure supports up to 16 where filters")
    end
    let predicate = filter_predicate(fields, filters, "ent_where#{index}")?
    let current = options_aggregate(aggregation, fields, "in_current AND (#{predicate.sql})")?
    let columns = if compare_previous do
      let previous = options_aggregate(aggregation, fields, "NOT in_current AND (#{predicate.sql})")?
      "#{current} AS a#{index}, #{previous} AS pa#{index}"
    else
      "#{current} AS a#{index}"
    end
    Expression { sql: columns, parameters: predicate.parameters }
  end)
end

fn result_columns(measures :: List<EntitiesMeasure>,
  indices :: Map<String, Int>,
  previous :: Bool) -> List<Expression>!String do
  let aggregate_prefix = if previous do "pa" else "a" end
  let output_prefix = if previous do "pm" else "m" end
  # The shared formula renderer uses aggregate entries only as references to SQL aliases.
  let dependencies = for measure in measures do
    let body = case measure.body do
      EntitiesMeasureBody.Aggregate(_, _) -> ScalarMeasureBody.Aggregate(ScalarAggregate.Count, None, [])
      EntitiesMeasureBody.Formula(terms) -> ScalarMeasureBody.Formula(terms)
    end
    ScalarMeasure { name: measure.name, body: body }
  end
  Ok(for (index, measure) in List.enumerate(dependencies) do
    let name = "#{output_prefix}#{index}"
    let value = case measure.body do
      ScalarMeasureBody.Aggregate(_, _, _) -> Expression { sql: "#{aggregate_prefix}#{index}", parameters: [] }
      ScalarMeasureBody.Formula(terms) -> compile_formula(terms, dependencies, indices, "ent_#{name}", aggregate_prefix)?
    end
    let sql = if previous do "if(previous_count > 0, #{value.sql}, NULL)" else value.sql end
    Expression { sql: "#{sql} AS #{name}", parameters: value.parameters }
  end)
end

fn scan_start(window :: QueryWindow, compare_previous :: Bool) -> Int!String do
  if window.from_ns >= window.until_ns do
    return Err("entities requires a nonempty half-open time window")
  end
  if !compare_previous do
    return Ok(window.from_ns)
  end
  if window.from_ns < 0 && window.until_ns > 9_223_372_036_854_775_807 + window.from_ns do
    return Err("entities previous period starts outside Int64 nanoseconds")
  end
  let span = window.until_ns - window.from_ns
  if window.from_ns < -9_223_372_036_854_775_808 + span do
    return Err("entities previous period starts outside Int64 nanoseconds")
  end
  Ok(window.from_ns - span)
end

fn uses_rate(measure :: EntitiesMeasure) -> Bool do
  case measure.body do
    EntitiesMeasureBody.Aggregate(EntitiesAggregation.RowsPerSecond, _) -> true
    _ -> false
  end
end

## Compile closed EntitiesQuery options over an authorized event relation.
## Results rank current entities. Previous measures, when requested, use the same entity key.
pub fn compile_entities_options(project_id :: Int,
  window :: QueryWindow,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  spec :: EntitiesSpec) -> CompiledEntities!String do
  let event_ids = case source do
    RelationSource.LogRows -> return Err("entities requires an event source")
    RelationSource.EventRows(_, ids) -> ids
  end
  let ids = List.map(event_ids, U64.to_string)
  if List.length(ids) < 1 || List.length(ids) > 32
    || List.contains(ids, "0") || Set.size(Set.from_list(ids)) != List.length(ids) do
    return Err("entities requires 1 to 32 distinct event IDs")
  end
  if spec.limit < 1 || spec.limit > 500 do
    return Err("entities result limit must be between 1 and 500")
  end
  let field_ids = List.map(fields, fn field -> field.field_id end)
  if Set.size(Set.from_list(field_ids)) != List.length(field_ids) do
    return Err("entities requires unique registry field IDs")
  end
  let (entity_id, entity_sql, entity_parameters) = target_projection(spec.entity, event_ids)?
  let from = scan_start(window, spec.compare_previous)?
  let relation = compile_relation(project_id, %{window | from_ns: from}, source, journal, fields)?
  let indices = measure_indices(spec.measures)?
  let order = order_clause(spec.order, indices)?
  let filters = filter_predicate(fields, spec.filters, "ent_filter")?
  let aggregates = aggregate_columns(spec.measures, fields, spec.compare_previous)?
  let current = result_columns(spec.measures, indices, false)?
  let (split, previous_count, previous, split_parameters) = if spec.compare_previous do
    ("ts >= fromUnixTimestamp64Nano({entities_split_ns:Int64}, 'UTC')",
      ["countIf(NOT in_current) AS previous_count"],
      result_columns(spec.measures, indices, true)?,
      [parameter("entities_split_ns", "#{window.from_ns}")])
  else
    ("toUInt8(1)", [], [], [])
  end
  let seen = ["minIf(ts, in_current) AS first_seen", "maxIf(ts, in_current) AS last_seen"]
  let grouped_columns = String.join(seen ++ previous_count ++ List.map(aggregates, fn value -> value.sql end), ",\n    ")
  let output = current ++ previous
  let columns = String.join(List.map(output, fn value -> value.sql end), ",\n  ")
  let sql = """
SELECT entity_value, first_seen, last_seen,
  #{columns}
FROM (
  WITH #{entity_sql} AS entity_value, #{split} AS in_current
  SELECT entity_value, #{grouped_columns}
  FROM (
#{relation.sql}
  ) AS scoped
  WHERE entity_value != '' AND (#{filters.sql})
  GROUP BY entity_value
  HAVING countIf(in_current) > 0
) AS entity_measures
ORDER BY #{order}
LIMIT {entities_limit:UInt32}
"""
  let duration = if List.any(spec.measures, uses_rate) do rate_parameters(window) else [] end
  let parameters = relation.parameters ++ entity_parameters ++ split_parameters ++ duration
    ++ filters.parameters ++ List.flat_map(aggregates ++ output, fn value -> value.parameters end)
    ++ [parameter("entities_limit", "#{spec.limit}")]
  let size = List.reduce(parameters,
    0,
    fn total, item -> total + String.length(item.name) + String.length(item.value) + 2 end)
  if size > 6000 || List.length(parameters) > 512 || Bytes.length(Bytes.from_utf8(sql)) > 196608 do
    return Err("entities query exceeds the ClickHouse statement budget")
  end
  Ok(CompiledEntities { project_id: relation.project_id, entity_id: entity_id, sql: sql, parameters: parameters })
end
