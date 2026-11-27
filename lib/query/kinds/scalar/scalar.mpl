from EventVisibility import EventDeletionJournal
from HistoricalGrid import HistoricalGrid, expand_history
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import (
  QueryParameter,
  QueryWindow,
  RelationSource,
  ResolvedReadField,
  ScopedRelation,
  compile_relation
)
from Kinds.Scalar.Expressions import (
  Expression,
  ScalarAggregate,
  ScalarFilter,
  ScalarMeasure,
  ScalarMeasureBody,
  aggregate_projection,
  compile_filters,
  compile_formula,
  parameter,
  render_aggregate
)

pub struct ScalarScope do
  project_id :: Int
  window :: QueryWindow
  source :: RelationSource
  journal :: EventDeletionJournal
  fields :: List<ResolvedReadField>
end

pub type ScalarComparisonPeriod do
  CurrentOnly
  PreviousPeriod
end

pub struct ScalarQuery do
  measures :: List<ScalarMeasure>
  filters :: List<ScalarFilter>
  comparison :: ScalarComparisonPeriod
end

pub struct ScalarStatement do
  project_id :: Int
  sql :: String
  parameters :: List<QueryParameter>
end

pub struct ScalarCell do
  name :: String
  value :: Option<String>
end

pub struct ScalarRow do
  current :: List<ScalarCell>
  previous :: Option<List<ScalarCell>>
end

struct ScalarPeriod do
  condition :: String
  aggregate_prefix :: String
  result_prefix :: String
end

fn periods(window :: QueryWindow,
  comparison :: ScalarComparisonPeriod) -> (QueryWindow, List<ScalarPeriod>, List<QueryParameter>)!String do
  case comparison do
    ScalarComparisonPeriod.CurrentOnly ->
      Ok((window, [ScalarPeriod { condition: "1", aggregate_prefix: "a", result_prefix: "m" }], []))
    ScalarComparisonPeriod.PreviousPeriod ->
      let span = duration(window)?
      let minimum = -9223372036854775807 - 1
      if window.from_ns < minimum + span do
        return Err("scalar previous period starts outside Int64 nanoseconds")
      end
      let scan = %{window | from_ns: window.from_ns - span}
      let split = "fromUnixTimestamp64Nano({scalar_split_ns:Int64}, 'UTC')"
      Ok((scan,
        [
          ScalarPeriod { condition: "ts >= #{split}", aggregate_prefix: "a", result_prefix: "m" },
          ScalarPeriod { condition: "ts < #{split}", aggregate_prefix: "pa", result_prefix: "pm" }
        ],
        [parameter("scalar_split_ns", "#{window.from_ns}")]))
  end
end

fn duration(window :: QueryWindow) -> Int!String do
  if window.from_ns >= window.until_ns do
    return Err("scalar query requires a nonempty half-open time window")
  end
  if window.from_ns < 0 && window.until_ns > 9223372036854775807 + window.from_ns do
    return Err("scalar query duration exceeds Int64 nanoseconds")
  end
  Ok(window.until_ns - window.from_ns)
end

fn measure_indices(measures :: List<ScalarMeasure>) -> Map<String, Int>!String do
  if List.length(measures) == 0 || List.length(measures) > 32 do
    return Err("scalar query requires 1 to 32 measures")
  end
  let names = List.map(measures, fn measure -> measure.name end)
  if Set.size(Set.from_list(names)) != List.length(names) do
    return Err("scalar measure names must be unique")
  end
  if List.any(names, fn name -> name == "" || Bytes.length(Bytes.from_utf8(name)) > 128 end) do
    return Err("scalar measure names require 1 to 128 bytes")
  end
  Ok(List.reduce(List.enumerate(names),
    Map.new(),
    fn(acc, (index, name)) -> Map.put(acc, name, index) end))
end

fn measure_needs_duration(measure :: ScalarMeasure) -> Bool do
  case measure.body do
    ScalarMeasureBody.Aggregate(ScalarAggregate.Rate, _, _) -> true
    _ -> false
  end
end

fn aggregate_columns(fields :: List<ResolvedReadField>,
  measures :: List<ScalarMeasure>,
  ranges :: List<ScalarPeriod>) -> Expression!String do
  let entries = List.flat_map(List.enumerate(measures),
    fn((index, measure)) -> case measure.body do
      ScalarMeasureBody.Aggregate(op, column, local_filters) -> [
        (index, (op, column, local_filters))
      ]
      ScalarMeasureBody.Formula(_) -> []
    end end)
  let groups = for (index, (op, column, local_filters)) in entries do
    let projection = aggregate_projection(fields, column)?
    let filters = compile_filters(fields, local_filters, "scalar_local#{index}_")?
    let columns = for range in ranges do
      let condition = "#{range.condition} AND #{filters.sql}"
      let aggregate = render_aggregate(op, projection, condition)?
      "#{aggregate} AS #{range.aggregate_prefix}#{index}"
    end
    Expression { sql: String.join(columns, ",\n  "), parameters: filters.parameters }
  end
  let definitions = List.map(groups, fn group -> group.sql end)
  # Keep the inner SELECT aggregate-shaped even for a constant-only formula.
  let sql = if List.length(definitions) == 0 do
    "count() AS input_count"
  else
    String.join(definitions, ",\n  ")
  end
  Ok(Expression { sql: sql, parameters: List.flat_map(groups, fn group -> group.parameters end) })
end

fn result_columns(range :: ScalarPeriod,
  measures :: List<ScalarMeasure>,
  indices :: Map<String, Int>) -> List<Expression>!String do
  Ok(for (index, measure) in List.enumerate(measures) do
    let alias = "#{range.result_prefix}#{index}"
    case measure.body do
      ScalarMeasureBody.Aggregate(_, _, _) ->
        Expression {
          sql: "toString(#{range.aggregate_prefix}#{index}) AS #{alias}",
          parameters: []
        }
      ScalarMeasureBody.Formula(formula) ->
        let result = compile_formula(formula,
          measures,
          indices,
          "scalar_#{alias}",
          range.aggregate_prefix)?
        Expression { sql: "toString(#{result.sql}) AS #{alias}", parameters: result.parameters }
    end
  end)
end

## The scope carries one authorization and visibility decision for both periods.
## Only this compiler's generated aliases can appear outside the scoped relation.
pub fn compile_scalar_relation(scope :: ScalarScope,
  query :: ScalarQuery) -> ScopedRelation!String do
  let indices = measure_indices(query.measures)?
  let field_ids = List.map(scope.fields, fn field -> field.field_id end)
  if Set.size(Set.from_list(field_ids)) != List.length(field_ids) do
    return Err("scalar relation has duplicate field IDs")
  end
  let (scan, ranges, split_parameters) = periods(scope.window, query.comparison)?
  let relation = compile_relation(scope.project_id,
    scan,
    scope.source,
    scope.journal,
    scope.fields)?
  let duration_parameters = if List.any(query.measures, measure_needs_duration) do
    let span = duration(scope.window)?
    [parameter("scalar_duration_ns", "#{span}")]
  else
    []
  end
  let filters = compile_filters(scope.fields, query.filters, "scalar_filter")?
  let aggregates = aggregate_columns(scope.fields, query.measures, ranges)?
  let results = for range in ranges do
    result_columns(range, query.measures, indices)?
  end
  let columns = List.flat_map(results, fn group -> group end)
  let output = String.join(List.map(columns, fn column -> column.sql end), ",\n  ")
  let sql = """
SELECT #{output}
FROM (
  SELECT #{aggregates.sql}
  FROM (#{relation.sql}) AS scoped
  WHERE #{filters.sql}
) AS measures
"""
  let parameters = relation.parameters
    ++ split_parameters
    ++ duration_parameters
    ++ filters.parameters
    ++ aggregates.parameters
    ++ List.flat_map(columns, fn column -> column.parameters end)
  let parameter_bytes = List.reduce(parameters,
    0,
    fn size, binding -> size
      + Bytes.length(Bytes.from_utf8(binding.name))
      + Bytes.length(Bytes.from_utf8(binding.value))
      + 2 end)
  if parameter_bytes > 12288 || Bytes.length(Bytes.from_utf8(sql)) + 26 > 196608 do
    return Err("scalar query exceeds its ClickHouse statement budget")
  end
  Ok(ScopedRelation { project_id: relation.project_id, sql: sql, parameters: parameters })
end

## Reuse scalar measures and filters over the occupied windows of the rule grid.
pub fn compile_scalar_history(scope :: ScalarScope,
  query :: ScalarQuery,
  grid :: HistoricalGrid,
  measure :: String) -> ScopedRelation!String do
  let indices = measure_indices(query.measures)?
  if !Map.has_key(indices, measure) do
    return Err("Historical scalar measure is unavailable.")
  end
  let index = Map.get(indices, measure)
  let range = ScalarPeriod { condition: "1", aggregate_prefix: "a", result_prefix: "m" }
  let base = compile_relation(scope.project_id,
    scope.window,
    scope.source,
    scope.journal,
    scope.fields)?
  let relation = expand_history(base, grid)
  let filters = compile_filters(scope.fields, query.filters, "scalar_filter")?
  let aggregates = aggregate_columns(scope.fields, query.measures, [range])?
  let results = result_columns(range, query.measures, indices)?
  let output = List.get(results, index)
  let sql = """
SELECT '' AS history_key, history_slot, history_period, m#{index} AS history_value
FROM (
  SELECT history_slot, history_period, #{output.sql}
  FROM (
    SELECT history_slot, history_period, #{aggregates.sql}
    FROM (#{relation.sql}) AS scoped
    WHERE #{filters.sql}
    GROUP BY history_slot, history_period
  ) AS measures
)
"""
  let duration_parameters = if List.any(query.measures, measure_needs_duration) do
    [parameter("scalar_duration_ns", "#{grid.window_ns}")]
  else
    []
  end
  Ok(%{relation |
    sql: sql,
    parameters: relation.parameters
      ++ duration_parameters
      ++ filters.parameters
      ++ aggregates.parameters
      ++ output.parameters
  })
end

pub fn compile_scalar(scope :: ScalarScope, query :: ScalarQuery) -> ScalarStatement!String do
  let relation = compile_scalar_relation(scope, query)?
  Ok(ScalarStatement {
    project_id: relation.project_id,
    sql: relation.sql <> "\nFORMAT JSONCompactEachRow",
    parameters: relation.parameters
  })
end

fn decode_cells(row :: Json,
  measures :: List<ScalarMeasure>,
  offset :: Int) -> List<ScalarCell>!String do
  Ok(for (index, measure) in List.enumerate(measures) do
    let cell = Json.array_get(row, offset + index)?
    let value = if Json.is_null(cell) do
      None
    else
      Some(Json.as_string(cell)?)
    end
    ScalarCell { name: measure.name, value: value }
  end)
end

fn decode_row(body :: String, query :: ScalarQuery) -> ScalarRow!String do
  let row = Json.parse(body)?
  let measures = query.measures
  let count = List.length(measures)
  let expected = case query.comparison do
    ScalarComparisonPeriod.CurrentOnly -> count
    ScalarComparisonPeriod.PreviousPeriod -> 2 * count
  end
  if Json.array_length(row)? != expected do
    return Err("unexpected scalar column count in ClickHouse response")
  end
  let current = decode_cells(row, measures, 0)?
  let previous = case query.comparison do
    ScalarComparisonPeriod.CurrentOnly -> None
    ScalarComparisonPeriod.PreviousPeriod -> Some(decode_cells(row, measures, count)?)
  end
  Ok(ScalarRow { current: current, previous: previous })
end

pub fn read_scalar(reader :: ClickHouseLogReader,
  scope :: ScalarScope,
  query :: ScalarQuery) -> ScalarRow!String do
  let statement = compile_scalar(scope, query)?
  let request = List.reduce(statement.parameters,
    scoped_log_request(reader, statement.project_id, 12000, 8192),
    fn handle, binding -> Http.query(handle, binding.name, binding.value) end)
  case Http.send(Http.body(request, statement.sql)) do
    Ok(response) when response.status == 200 ->
      Result.map_err(decode_row(response.body, query),
        fn _ -> "invalid ClickHouse scalar response" end)
    Ok(response) -> Err("ClickHouse scalar read failed: HTTP #{response.status}")
    Err(_) -> Err("ClickHouse scalar transport failed")
  end
end
