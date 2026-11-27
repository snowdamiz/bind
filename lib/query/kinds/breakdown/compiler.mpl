from EventVisibility import EventDeletionJournal
from HistoricalGrid import HistoricalGrid, expand_history
from Kinds.Scalar.Scalar import ScalarScope
from QueryRelation import (
  QueryParameter,
  QueryWindow,
  ReadFieldType,
  RelationSource,
  ResolvedReadField,
  ScopedRelation,
  compile_relation
)

pub type BreakdownColumn do
  EventId
  TemplateId
  Env
  Service
  Release
  Severity
  RegistryField(String)
end

pub type BreakdownValue do
  TextValue(String)
  IdValue(U64)
  IntegerValue(Int)
  FloatValue(Float)
  BoolValue(Bool)
  TimestampMillis(Int)
end

pub type BreakdownComparison do
  Eq
  Ne
  Gt
  Gte
  Lt
  Lte
end

pub type BreakdownPredicate do
  Compare(BreakdownComparison, BreakdownValue)
  In(List<BreakdownValue>)
  Contains(String)
  Exists
  Missing
end

pub struct BreakdownFilter do
  column :: BreakdownColumn
  predicate :: BreakdownPredicate
end

pub type BreakdownAggregation do
  Count
  CountDistinct
  Sum
  Avg
  Min
  Max
  P50
  P90
  P95
  P99
  Rate
end

pub type BreakdownFormulaTerm do
  MeasureRef(String)
  Constant(Float)
  Add
  Subtract
  Multiply
  Divide
end

pub type BreakdownMeasureExpression do
  Aggregate(BreakdownAggregation, Option<BreakdownColumn>, List<BreakdownFilter>)
  Formula(List<BreakdownFormulaTerm>)
end

pub struct BreakdownMeasure do
  name :: String
  expression :: BreakdownMeasureExpression
end

pub type BreakdownDirection do
  Ascending
  Descending
end

pub type BreakdownOrder do
  Measure(String, BreakdownDirection)
  Dimension(Int, BreakdownDirection)
end

pub struct BreakdownSpec do
  dimensions :: List<BreakdownColumn>
  filters :: List<BreakdownFilter>
  measures :: List<BreakdownMeasure>
  order :: BreakdownOrder
  top :: Int
  other_bucket :: Bool
end

pub struct CompiledBreakdown do
  statement :: ScopedRelation
  from_ns :: Int
end

type BreakdownValueType do
  IdColumn
  SeverityColumn
  TextColumn
  IntegerColumn
  FloatColumn
  BoolColumn
  TimestampColumn
  JsonColumn
end deriving(Eq)

struct ResolvedBreakdownColumn do
  sql :: String
  value_type :: BreakdownValueType
end

struct Expression do
  sql :: String
  parameters :: List<QueryParameter>
end

struct StateMeasure do
  initialize :: String
  merge :: String
  rate :: Bool
  parameters :: List<QueryParameter>
end

type CompiledMeasure do
  State(StateMeasure)
  Calculated(Expression)
end

fn resolve_column(column :: BreakdownColumn,
  fields :: List<ResolvedReadField>) -> ResolvedBreakdownColumn!String do
  let (sql, value_type) = case column do
    BreakdownColumn.EventId -> ("event_id", IdColumn)
    BreakdownColumn.TemplateId -> ("template_id", IdColumn)
    BreakdownColumn.Env -> ("env", TextColumn)
    BreakdownColumn.Service -> ("service", TextColumn)
    BreakdownColumn.Release -> ("release", TextColumn)
    BreakdownColumn.Severity -> ("severity", SeverityColumn)
    BreakdownColumn.RegistryField(id) ->
      case List.find(List.enumerate(fields),
        fn entry do
          let (_, field) = entry
          field.field_id == id
        end) do
        None -> return Err("breakdown column is outside the resolved relation fields")
        Some(entry) ->
          let (index, field) = entry
          let alias = "f#{index}"
          case field.field_type do
            ReadFieldType.TextField -> (alias, TextColumn)
            ReadFieldType.IntegerField -> (alias, IntegerColumn)
            ReadFieldType.FloatField -> ("if(isFinite(#{alias}), if(#{alias} = 0, 0., #{alias}), NULL)",
              FloatColumn)
            ReadFieldType.BoolField -> (alias, BoolColumn)
            ReadFieldType.TimestampField -> (alias, TimestampColumn)
            ReadFieldType.JsonField -> (alias, JsonColumn)
          end
      end
  end
  Ok(ResolvedBreakdownColumn { sql: sql, value_type: value_type })
end

fn parameter(name :: String, value :: String) -> QueryParameter do
  QueryParameter { name: "param_#{name}", value: value }
end

fn bind_value(value :: BreakdownValue,
  value_type :: BreakdownValueType,
  name :: String) -> Expression!String do
  let (sql, encoded) = case (value_type, value) do
    (TextColumn, BreakdownValue.TextValue(text)) ->
      let bytes = Bytes.from_utf8(text)
      if Bytes.length(bytes) > 256 do
        return Err("breakdown text parameter exceeds 256 bytes")
      end
      ("unhex({#{name}:String})", Bytes.to_hex(bytes))
    (IdColumn, BreakdownValue.IdValue(id)) -> ("{#{name}:UInt64}", U64.to_string(id))
    (IntegerColumn, BreakdownValue.IntegerValue(number)) -> ("{#{name}:Int64}", "#{number}")
    (SeverityColumn, BreakdownValue.IntegerValue(number)) when number >= 0 && number <= 255 ->
      ("{#{name}:UInt8}", "#{number}")
    (FloatColumn, BreakdownValue.FloatValue(number)) ->
      if !(number >= -1.7976931348623157e308 && number <= 1.7976931348623157e308) do
        return Err("breakdown float parameter must be finite")
      end
      ("{#{name}:Float64}", Float.to_string(number))
    (BoolColumn, BreakdownValue.BoolValue(flag)) -> ("{#{name}:Bool}", "#{flag}")
    (TimestampColumn, BreakdownValue.TimestampMillis(epoch)) ->
      ("fromUnixTimestamp64Milli({#{name}:Int64}, 'UTC')", "#{epoch}")
    _ -> return Err("breakdown parameter does not match the resolved column type")
  end
  Ok(Expression { sql: sql, parameters: [parameter(name, encoded)] })
end

fn comparison_sql(comparison :: BreakdownComparison) -> String do
  case comparison do
    BreakdownComparison.Eq -> "="
    BreakdownComparison.Ne -> "!="
    BreakdownComparison.Gt -> ">"
    BreakdownComparison.Gte -> ">="
    BreakdownComparison.Lt -> "<"
    BreakdownComparison.Lte -> "<="
  end
end

fn compile_filter(filter :: BreakdownFilter,
  fields :: List<ResolvedReadField>,
  name :: String) -> Expression!String do
  let column = resolve_column(filter.column, fields)?
  let value = column.sql
  case filter.predicate do
    BreakdownPredicate.Compare(operator, input) ->
      let bound = bind_value(input, column.value_type, name)?
      Ok(%{bound | sql: "#{value} #{comparison_sql(operator)} #{bound.sql}"})
    BreakdownPredicate.In(inputs) ->
      if List.length(inputs) < 1 || List.length(inputs) > 64 do
        return Err("breakdown IN filter requires 1 to 64 values")
      end
      let bounds = for index in 0..List.length(inputs) do
        bind_value(List.get(inputs, index), column.value_type, "#{name}_#{index}")?
      end
      let terms = String.join(List.map(bounds, fn bound -> bound.sql end), ", ")
      Ok(Expression {
        sql: "#{value} IN (#{terms})",
        parameters: List.flat_map(bounds, fn bound -> bound.parameters end)
      })
    BreakdownPredicate.Contains(input) ->
      let bound = bind_value(BreakdownValue.TextValue(input), column.value_type, name)?
      Ok(%{bound | sql: "position(#{value}, #{bound.sql}) > 0"})
    BreakdownPredicate.Exists ->
      Ok(Expression { sql: "isNotNull(#{value})", parameters: [] })
    BreakdownPredicate.Missing ->
      Ok(Expression { sql: "isNull(#{value})", parameters: [] })
  end
end

fn compile_filters(filters :: List<BreakdownFilter>,
  fields :: List<ResolvedReadField>,
  name :: String,
  limit :: Int) -> Expression!String do
  if List.length(filters) > limit do
    return Err("breakdown supports up to #{limit} filters in this predicate list")
  end
  let terms = for (index, condition) in List.enumerate(filters) do
    compile_filter(condition, fields, "#{name}_#{index}")?
  end
  Ok(Expression {
    sql: String.join(List.map(terms, fn term -> term.sql end), " AND "),
    parameters: List.flat_map(terms, fn term -> term.parameters end)
  })
end

pub fn compile_event_filters(filters :: List<BreakdownFilter>,
  fields :: List<ResolvedReadField>,
  prefix :: String) -> (String, List<QueryParameter>)!String do
  let expression = compile_filters(filters, fields, prefix, 32)?
  let clause = if expression.sql == "" do
    ""
  else
    "WHERE #{expression.sql}"
  end
  Ok((clause, expression.parameters))
end

fn aggregate_function(op :: BreakdownAggregation) -> (String, String) do
  case op do
    BreakdownAggregation.Count -> ("count", "")
    BreakdownAggregation.Rate -> ("count", "")
    BreakdownAggregation.CountDistinct -> ("uniqExact", "")
    BreakdownAggregation.Sum -> ("sumOrNull", "")
    BreakdownAggregation.Avg -> ("avgOrNull", "")
    BreakdownAggregation.Min -> ("minOrNull", "")
    BreakdownAggregation.Max -> ("maxOrNull", "")
    BreakdownAggregation.P50 -> ("quantileExactOrNull", "(0.50)")
    BreakdownAggregation.P90 -> ("quantileExactOrNull", "(0.90)")
    BreakdownAggregation.P95 -> ("quantileExactOrNull", "(0.95)")
    BreakdownAggregation.P99 -> ("quantileExactOrNull", "(0.99)")
  end
end

fn compile_state(op :: BreakdownAggregation,
  input :: Option<BreakdownColumn>,
  filters :: List<BreakdownFilter>,
  fields :: List<ResolvedReadField>,
  name :: String) -> StateMeasure!String do
  let (function, level) = aggregate_function(op)
  let is_count = function == "count"
  let numeric = !is_count && function != "uniqExact"
  let filter = compile_filters(filters, fields, name, 16)?
  let argument = case input do
    None ->
      if !is_count do
        return Err("breakdown aggregation requires a column")
      end
      if filter.sql == "" do
        ""
      else
        "toUInt8(1)"
      end
    Some(key) ->
      let column = resolve_column(key, fields)?
      let numeric_column = case column.value_type do
        BreakdownValueType.SeverityColumn -> true
        BreakdownValueType.IntegerColumn -> true
        BreakdownValueType.FloatColumn -> true
        _ -> false
      end
      if column.value_type == JsonColumn || (numeric && !numeric_column) do
        return Err("breakdown aggregation does not support the resolved column type")
      end
      if function == "sumOrNull" && column.value_type == IntegerColumn do
        "toInt128(#{column.sql})"
      else
        column.sql
      end
  end
  let value = if filter.sql == "" do
    argument
  else
    "if(#{filter.sql}, #{argument}, NULL)"
  end
  let rate = case op do
    BreakdownAggregation.Rate -> true
    _ -> false
  end
  Ok(StateMeasure {
    initialize: "#{function}State#{level}(#{value})",
    merge: "#{function}Merge#{level}",
    rate: rate,
    parameters: filter.parameters
  })
end

fn measure_index(names :: List<String>, name :: String) -> Int!String do
  case List.find(List.enumerate(names),
    fn entry do
      let (_, label) = entry
      label == name
    end) do
    None -> Err("breakdown measure reference is outside the available measures")
    Some(entry) ->
      let (index, _) = entry
      Ok(index)
  end
end

fn compile_formula_terms(terms :: List<BreakdownFormulaTerm>,
  names :: List<String>,
  prefix :: String,
  index :: Int,
  stack :: List<Expression>) -> Expression!String do
  if index == List.length(terms) do
    if List.length(stack) != 1 do
      return Err("breakdown formula must produce one value")
    end
    return Ok(List.head(stack))
  end
  let term = List.get(terms, index)
  let next = case term do
    BreakdownFormulaTerm.MeasureRef(name) ->
      let measure = measure_index(names, name)?
      [Expression { sql: "toFloat64(m#{measure})", parameters: [] }] ++ stack
    BreakdownFormulaTerm.Constant(number) ->
      let bound = bind_value(BreakdownValue.FloatValue(number), FloatColumn, "#{prefix}_#{index}")?
      [bound] ++ stack
    _ ->
      if List.length(stack) < 2 do
        return Err("breakdown formula operator requires two operands")
      end
      let left = List.get(stack, 1)
      let right = List.head(stack)
      let sql = case term do
        BreakdownFormulaTerm.Add -> "(#{left.sql} + #{right.sql})"
        BreakdownFormulaTerm.Subtract -> "(#{left.sql} - #{right.sql})"
        BreakdownFormulaTerm.Multiply -> "(#{left.sql} * #{right.sql})"
        BreakdownFormulaTerm.Divide -> "(#{left.sql} / nullIf(#{right.sql}, 0))"
        _ -> return Err("breakdown formula has an invalid operator")
      end
      [Expression { sql: sql, parameters: left.parameters ++ right.parameters }]
        ++ List.drop(stack, 2)
  end
  compile_formula_terms(terms, names, prefix, index + 1, next)
end

fn compile_measure(measure :: BreakdownMeasure,
  index :: Int,
  names :: List<String>,
  fields :: List<ResolvedReadField>) -> CompiledMeasure!String do
  case measure.expression do
    BreakdownMeasureExpression.Aggregate(op, column, filters) -> Ok(State(compile_state(op,
      column,
      filters,
      fields,
      "breakdown_m#{index}")?))
    BreakdownMeasureExpression.Formula(terms) ->
      if List.length(terms) > 64 do
        return Err("breakdown formula supports up to 64 terms")
      end
      Ok(Calculated(compile_formula_terms(terms,
        List.take(names, index),
        "breakdown_f#{index}",
        0,
        [])?))
  end
end

fn state_value(state :: StateMeasure, expression :: String) -> String do
  if state.rate do
    let duration_ns = "(toInt128({breakdown_until_ns:Int64}) - toInt128({breakdown_from_ns:Int64}))"
    "(#{expression} / (#{duration_ns} / 1000000000))"
  else
    expression
  end
end

fn with_formulas(sql :: String, measures :: List<(Int, CompiledMeasure)>) -> String do
  List.reduce(measures,
    sql,
    fn input, entry do
      let (index, measure) = entry
      case measure do
        CompiledMeasure.State(_) -> input
        CompiledMeasure.Calculated(formula) -> "SELECT *, #{formula.sql} AS m#{index}\nFROM (\n#{input}\n)"
      end
    end)
end

fn state_projections(measures :: List<(Int, CompiledMeasure)>) -> (List<String>, List<String>) do
  let states = List.flat_map(measures,
    fn entry do
      let (index, measure) = entry
      case measure do
        CompiledMeasure.State(state) -> ["#{state.initialize} AS s#{index}"]
        CompiledMeasure.Calculated(_) -> []
      end
    end)
  let finals = List.flat_map(measures,
    fn entry do
      let (index, measure) = entry
      case measure do
        CompiledMeasure.State(state) -> [
          "#{state_value(state, "finalizeAggregation(s#{index})")} AS m#{index}"
        ]
        CompiledMeasure.Calculated(_) -> []
      end
    end)
  (states, finals)
end

fn render_sql(relation :: ScopedRelation,
  groups :: List<ResolvedBreakdownColumn>,
  filters :: Expression,
  measures :: List<(Int, CompiledMeasure)>,
  order :: String,
  other :: Bool,
  compare_previous :: Bool) -> String do
  let keys = for (index, _) in List.enumerate(groups) do
    "key#{index}"
  end
  let dimensions = for (index, column) in List.enumerate(groups) do
    "#{column.sql} AS key#{index}"
  end
  let outputs = for (index, _) in List.enumerate(groups) do
    "d#{index}"
  end
  let measured = List.map(measures,
    fn entry do
      let (index, _) = entry
      "m#{index}"
    end)
  let (states, finals) = state_projections(measures)
  let where_clause = if filters.sql == "" do
    ""
  else
    "WHERE #{filters.sql}\n"
  end
  let period = if compare_previous do
    ["period"]
  else
    []
  end
  let classify = if compare_previous do
    ["toUInt8(ts < fromUnixTimestamp64Nano({breakdown_split:Int64}, 'UTC')) AS period"]
  else
    []
  end
  let grouped = """
WITH grouped AS (
SELECT #{String.join(classify ++ dimensions ++ states,
    ", ")}
FROM (#{relation.sql}) AS scoped
#{where_clause}GROUP BY #{String.join(period ++ keys,
    ", ")}
)
"""
  let ranked_input = with_formulas("SELECT #{String.join(["*"] ++ finals, ", ")} FROM grouped",
    measures)
  if !other do
    let projected_keys = for (index, key) in List.enumerate(keys) do
      "#{key} AS d#{index}"
    end
    let partition_order = if compare_previous do
      "period ASC, " <> order
    else
      order
    end
    let by_period = if compare_previous do
      " BY period"
    else
      ""
    end
    return """
#{String.trim(grouped)}
SELECT #{String.join(period
        ++ ["false AS is_other"]
        ++ projected_keys
        ++ measured,
      ", ")}
FROM (#{ranked_input})
ORDER BY #{partition_order}
LIMIT {breakdown_top:UInt64}#{by_period}
"""
  end
  let collapsed_keys = for (index, key) in List.enumerate(keys) do
    "if(is_other, NULL, #{key}) AS d#{index}"
  end
  let merged = List.flat_map(measures,
    fn entry do
      let (index, measure) = entry
      case measure do
        CompiledMeasure.State(state) -> [
          "#{state_value(state, "#{state.merge}(s#{index})")} AS m#{index}"
        ]
        CompiledMeasure.Calculated(_) -> []
      end
    end)
  let partition_by = if compare_previous do
    "PARTITION BY period "
  else
    ""
  end
  let period_projection = if compare_previous do
    "period, "
  else
    ""
  end
  let collapsed = """
SELECT #{period_projection}toBool(group_rank > {breakdown_top:UInt64}) AS is_other,
       #{String.join(collapsed_keys
      ++ merged,
    ", ")},
       min(group_rank) AS output_position
FROM ranked
GROUP BY #{String.join(period
      ++ ["is_other"]
      ++ outputs,
    ", ")}
"""
  """
#{String.trim(grouped)},
ranked AS (
SELECT *, row_number() OVER (#{partition_by}ORDER BY #{order}) AS group_rank
FROM (#{ranked_input})
)
SELECT #{String.join(period
      ++ ["is_other"]
      ++ outputs
      ++ measured,
    ", ")}
FROM (#{with_formulas(String.trim(collapsed),
    measures)})
ORDER BY #{period_projection}output_position
"""
end

fn measure_parameters(measures :: List<(Int, CompiledMeasure)>) -> List<QueryParameter> do
  List.flat_map(measures,
    fn entry do
      let (_, measure) = entry
      case measure do
        CompiledMeasure.State(state) -> state.parameters
        CompiledMeasure.Calculated(formula) -> formula.parameters
      end
    end)
end

## Groups remain stable across the replay. The reader refuses an over-limit
## history instead of silently applying a different top-N set every window.
pub fn compile_breakdown_history(scope :: ScalarScope,
  spec :: BreakdownSpec,
  grid :: HistoricalGrid,
  measure :: String) -> ScopedRelation!String do
  let names = List.map(spec.measures, fn item -> item.name end)
  let index = measure_index(names, measure)?
  let group = case spec.dimensions do
    [ref] -> resolve_column(ref, scope.fields)?
    _ -> return Err("Historical breakdown requires exactly one dimension.")
  end
  if group.value_type == JsonColumn do
    return Err("Historical breakdown cannot group by a JSON field.")
  end
  let base = compile_relation(scope.project_id,
    scope.window,
    scope.source,
    scope.journal,
    scope.fields)?
  let relation = expand_history(base, grid)
  let filters = compile_filters(spec.filters, scope.fields, "breakdown_where", 32)?
  let measures = for (index, item) in List.enumerate(spec.measures) do
    (index, compile_measure(item, index, names, scope.fields)?)
  end
  let (states, finals) = state_projections(measures)
  let where_clause = if filters.sql == "" do
    ""
  else
    "WHERE #{filters.sql}"
  end
  let grouped = """
SELECT #{String.join([
      "history_slot",
      "history_period",
      "#{group.sql} AS history_group"
    ]
      ++ states,
    ", ")}
FROM (#{relation.sql}) AS scoped
#{where_clause}
GROUP BY history_slot, history_period, history_group
"""
  let calculated = with_formulas("SELECT #{String.join(["*"] ++ finals, ", ")} FROM (#{grouped})",
    measures)
  let sql = """
SELECT toJSONString([hex(toString(history_group))]) AS history_key,
  history_slot, history_period, toString(m#{index}) AS history_value
FROM (#{calculated})
"""
  Ok(%{relation |
    sql: sql,
    parameters: relation.parameters
      ++ filters.parameters
      ++ measure_parameters(measures)
      ++ [parameter("breakdown_from_ns", "0"), parameter("breakdown_until_ns", "#{grid.window_ns}")]
  })
end

pub fn compile_breakdown(project_id :: Int,
  window :: QueryWindow,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  spec :: BreakdownSpec) -> ScopedRelation!String do
  let compiled = compile_breakdown_periods(project_id,
    window,
    false,
    source,
    journal,
    fields,
    spec)?
  Ok(compiled.statement)
end

fn order_clause(order :: BreakdownOrder,
  names :: List<String>,
  group_count :: Int) -> String!String do
  let (key, direction) = case order do
    BreakdownOrder.Measure(name, direction) -> ("m#{measure_index(names, name)?}", direction)
    BreakdownOrder.Dimension(index, direction) ->
      if index < 0 || index >= group_count do
        return Err("breakdown sort needs a grouped dimension")
      end
      ("key#{index}", direction)
  end
  let direction_sql = case direction do
    BreakdownDirection.Ascending -> "ASC"
    BreakdownDirection.Descending -> "DESC"
  end
  let ties = for index in 0..group_count when "key#{index}" != key do
    "key#{index} ASC NULLS LAST"
  end
  Ok(String.join(["#{key} #{direction_sql} NULLS LAST"] ++ ties, ", "))
end

pub fn previous_query_start(window :: QueryWindow) -> Int!String do
  let minimum = -9_223_372_036_854_775_808
  let maximum = 9_223_372_036_854_775_807
  if window.from_ns >= window.until_ns do
    return Err("Comparison requires a nonempty half-open time window.")
  end
  if window.from_ns < 0 && window.until_ns > maximum + window.from_ns do
    return Err("Query period is outside Int64 nanoseconds.")
  end
  let span = window.until_ns - window.from_ns
  if window.from_ns < minimum + span do
    return Err("Previous period starts outside Int64 nanoseconds.")
  end
  Ok(window.from_ns - span)
end

pub fn compile_breakdown_periods(project_id :: Int,
  window :: QueryWindow,
  compare_previous :: Bool,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  spec :: BreakdownSpec) -> CompiledBreakdown!String do
  if window.from_ns >= window.until_ns do
    return Err("breakdown requires a nonempty half-open time window")
  end
  if List.length(spec.dimensions) < 1 || List.length(spec.dimensions) > 2 do
    return Err("breakdown requires one or two dimensions")
  end
  if spec.top < 1 || spec.top > 500 do
    return Err("breakdown top must be between 1 and 500")
  end
  let names = List.map(spec.measures, fn measure -> measure.name end)
  if List.length(names) < 1
    || List.length(names) > 16
    || List.any(names, fn name -> name == "" || Bytes.length(Bytes.from_utf8(name)) > 128 end)
    || Set.size(Set.from_list(names)) != List.length(names) do
    return Err("breakdown requires 1 to 16 distinct, nonempty measure names of up to 128 bytes")
  end
  let scan = if compare_previous do
    %{window | from_ns: previous_query_start(window)?}
  else
    window
  end
  let relation = compile_relation(project_id, scan, source, journal, fields)?
  if Set.size(Set.from_list(List.map(fields,
    fn field -> field.field_id end))) != List.length(fields) do
    return Err("breakdown relation has duplicate registry field IDs")
  end
  let groups = for key in spec.dimensions do
    let column = resolve_column(key, fields)?
    if column.value_type == JsonColumn do
      return Err("breakdown cannot group by a JSON field")
    end
    column
  end
  if Set.size(Set.from_list(List.map(groups,
    fn column -> column.sql end))) != List.length(groups) do
    return Err("breakdown dimensions must be distinct")
  end
  let order = order_clause(spec.order, names, List.length(groups))?
  let filters = compile_filters(spec.filters, fields, "breakdown_where", 32)?
  let measures = for (index, measure) in List.enumerate(spec.measures) do
    (index, compile_measure(measure, index, names, fields)?)
  end
  let parameters_for_measures = measure_parameters(measures)
  let has_rate = List.any(measures,
    fn entry do
      let (_, measure) = entry
      case measure do
        CompiledMeasure.State(state) -> state.rate
        CompiledMeasure.Calculated(_) -> false
      end
    end)
  let time_parameters = if has_rate do
    [
      parameter("breakdown_from_ns", "#{window.from_ns}"),
      parameter("breakdown_until_ns", "#{window.until_ns}")
    ]
  else
    []
  end
  let parameters = relation.parameters
    ++ filters.parameters
    ++ parameters_for_measures
    ++ time_parameters
    ++ (if compare_previous do
      [parameter("breakdown_split", "#{window.from_ns}")]
    else
      []
    end)
    ++ [parameter("breakdown_top", "#{spec.top}")]
  let size = List.reduce(parameters,
    0,
    fn total, item -> total + String.length(item.name) + String.length(item.value) + 2 end)
  if size > 6000 do
    return Err("breakdown parameters exceed 6000 bytes")
  end
  let sql = render_sql(relation,
    groups,
    filters,
    measures,
    order,
    spec.other_bucket,
    compare_previous)
  if Bytes.length(Bytes.from_utf8(sql)) > 196608 do
    return Err("breakdown exceeds the ClickHouse SQL body budget")
  end
  Ok(CompiledBreakdown {
    statement: %{relation | sql: sql, parameters: parameters},
    from_ns: scan.from_ns
  })
end
