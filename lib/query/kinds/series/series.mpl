from EventVisibility import EventDeletionJournal
from QueryRelation import (
  QueryParameter,
  QueryWindow,
  ReadFieldType,
  RelationSource,
  ResolvedReadField,
  compile_relation
)

pub type SeriesColumn do
  Env
  Service
  Release
  Severity
  Event
  Template
  Field(String)
end

pub type SeriesValue do
  Text(String)
  Integer(Int)
  Number(Float)
  Boolean(Bool)
  Identity(U64)
  TimestampMs(Int)
end

pub type SeriesComparison do
  Eq
  Ne
  Gt
  Gte
  Lt
  Lte
end

pub type SeriesFilter do
  Compare(SeriesColumn, SeriesComparison, SeriesValue)
  In(SeriesColumn, List<SeriesValue>)
  Contains(SeriesColumn, String)
  Exists(SeriesColumn)
  Missing(SeriesColumn)
end

pub type SeriesAggregation do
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

pub type SeriesArithmetic do
  Add
  Subtract
  Multiply
  Divide
end

pub type SeriesFormulaTerm do
  Constant(Float)
  MeasureRef(String)
  Operation(SeriesArithmetic)
end

pub type SeriesMeasure do
  Aggregate(String, SeriesAggregation, Option<SeriesColumn>, List<SeriesFilter>)
  Formula(String, List<SeriesFormulaTerm>)
end

pub type SeriesInterval do
  Auto
  Seconds(Int)
end

pub type SeriesPeriods do
  Current
  PreviousPeriod
end

pub struct SeriesQuery do
  window :: QueryWindow
  interval :: SeriesInterval
  periods :: SeriesPeriods
  group_by :: List<SeriesColumn>
  filters :: List<SeriesFilter>
  measures :: List<SeriesMeasure>
end

pub struct CompiledSeries do
  project_id :: Int
  sql :: String
  parameters :: List<QueryParameter>
  interval_seconds :: Int
end

type ColumnKind do
  TextColumn
  IntegerColumn
  FloatColumn
  BoolColumn
  IdentityColumn
  TimestampColumn
  SeverityColumn
end

struct Column do
  sql :: String
  kind :: ColumnKind
end

struct Expression do
  sql :: String
  parameters :: List<QueryParameter>
end

struct MeasureSQL do
  aggregate :: Bool
  expression :: Expression
  references :: List<Int>
end

fn field_kind(field_type :: ReadFieldType) -> ColumnKind do
  case field_type do
    ReadFieldType.TextField -> TextColumn
    ReadFieldType.IntegerField -> IntegerColumn
    ReadFieldType.FloatField -> FloatColumn
    ReadFieldType.BoolField -> BoolColumn
    ReadFieldType.TimestampField -> TimestampColumn
    ReadFieldType.JsonField -> TextColumn
  end
end

fn resolve_column(fields :: Map<String, Column>, ref :: SeriesColumn) -> Column!String do
  case ref do
    SeriesColumn.Env -> Ok(Column { sql: "env", kind: TextColumn })
    SeriesColumn.Service -> Ok(Column { sql: "service", kind: TextColumn })
    SeriesColumn.Release -> Ok(Column { sql: "release", kind: TextColumn })
    SeriesColumn.Severity -> Ok(Column { sql: "severity", kind: SeverityColumn })
    SeriesColumn.Event -> Ok(Column { sql: "event_id", kind: IdentityColumn })
    SeriesColumn.Template -> Ok(Column { sql: "template_id", kind: IdentityColumn })
    SeriesColumn.Field(id) ->
      if !Map.has_key(fields, id) do
        return Err("series field requires an authorized relation projection")
      end
      Ok(Map.get(fields, id))
  end
end

fn parameter(name :: String, value :: String) -> QueryParameter do
  QueryParameter { name: "param_#{name}", value: value }
end

fn bound(name :: String, sql :: String, value :: String) -> Expression do
  Expression { sql: sql, parameters: [parameter(name, value)] }
end

fn finite_parameter(name :: String, value :: Float) -> Expression!String do
  # Infinity minus infinity and NaN minus NaN both produce NaN.
  if !(value - value == 0.0) do
    return Err("series numeric value must be finite")
  end
  Ok(bound(name, "{#{name}:Float64}", Float.to_string(value)))
end

fn literal(name :: String, kind :: ColumnKind, value :: SeriesValue) -> Expression!String do
  case (kind, value) do
    (TextColumn, SeriesValue.Text(text)) ->
      let bytes = Bytes.from_utf8(text)
      if Bytes.length(bytes) > 256 do
        return Err("series text filter value exceeds 256 bytes")
      end
      Ok(bound(name, "unhex({#{name}:String})", Bytes.to_hex(bytes)))
    (IntegerColumn, SeriesValue.Integer(number)) ->
      Ok(bound(name, "{#{name}:Int64}", "#{number}"))
    (SeverityColumn, SeriesValue.Integer(number)) ->
      if number < 0 || number > 255 do
        return Err("series severity is outside UInt8")
      end
      Ok(bound(name, "{#{name}:UInt8}", "#{number}"))
    (FloatColumn, SeriesValue.Number(number)) -> finite_parameter(name, number)
    (BoolColumn, SeriesValue.Boolean(flag)) -> Ok(bound(name, "{#{name}:Bool}", "#{flag}"))
    (IdentityColumn, SeriesValue.Identity(id)) -> Ok(bound(name, "{#{name}:UInt64}", U64.to_string(id)))
    (TimestampColumn, SeriesValue.TimestampMs(ms)) ->
      Ok(bound(name, "fromUnixTimestamp64Milli({#{name}:Int64}, 'UTC')", "#{ms}"))
    _ -> Err("series filter value does not match the column type")
  end
end

fn comparison_sql(op :: SeriesComparison) -> String do
  case op do
    SeriesComparison.Eq -> "="
    SeriesComparison.Ne -> "!="
    SeriesComparison.Gt -> ">"
    SeriesComparison.Gte -> ">="
    SeriesComparison.Lt -> "<"
    SeriesComparison.Lte -> "<="
  end
end

fn compile_filter(fields :: Map<String, Column>, filter :: SeriesFilter, name :: String) -> Expression!String do
  case filter do
    SeriesFilter.Compare(ref, op, value) ->
      let column = resolve_column(fields, ref)?
      let rhs = literal(name, column.kind, value)?
      Ok(%{rhs | sql: "#{column.sql} #{comparison_sql(op)} #{rhs.sql}"})
    SeriesFilter.In(ref, values) ->
      let column = resolve_column(fields, ref)?
      if List.length(values) == 0 || List.length(values) > 32 do
        return Err("series IN requires 1 to 32 values")
      end
      let terms = for index in 0..List.length(values) do
        literal("#{name}_#{index}", column.kind, List.get(values, index))?
      end
      let expressions = String.join(List.map(terms, fn term -> term.sql end), ", ")
      Ok(Expression {
        sql: "#{column.sql} IN (#{expressions})",
        parameters: List.flat_map(terms, fn term -> term.parameters end)
      })
    SeriesFilter.Contains(ref, text) ->
      let column = resolve_column(fields, ref)?
      let needle = literal(name, column.kind, SeriesValue.Text(text))?
      Ok(%{needle | sql: "position(#{column.sql}, #{needle.sql}) > 0"})
    SeriesFilter.Exists(ref) ->
      let column = resolve_column(fields, ref)?
      Ok(Expression { sql: "isNotNull(#{column.sql})", parameters: [] })
    SeriesFilter.Missing(ref) ->
      let column = resolve_column(fields, ref)?
      Ok(Expression { sql: "isNull(#{column.sql})", parameters: [] })
  end
end

fn compile_filters(fields :: Map<String, Column>, filters :: List<SeriesFilter>, namespace :: String) -> Expression!String do
  if List.length(filters) > 16 do
    return Err("series filter list exceeds 16 predicates")
  end
  let predicates = for index in 0..List.length(filters) do
    compile_filter(fields, List.get(filters, index), "#{namespace}_#{index}")?
  end
  Ok(Expression {
    sql: String.join(List.map(predicates, fn predicate -> predicate.sql end), " AND "),
    parameters: List.flat_map(predicates, fn predicate -> predicate.parameters end)
  })
end

fn numeric_aggregate(op :: SeriesAggregation) -> (String, String)!String do
  case op do
    SeriesAggregation.Sum -> Ok(("sumOrNullIf", ""))
    SeriesAggregation.Avg -> Ok(("avgOrNullIf", ""))
    SeriesAggregation.Min -> Ok(("minOrNullIf", ""))
    SeriesAggregation.Max -> Ok(("maxOrNullIf", ""))
    SeriesAggregation.P50 -> Ok(("quantileExactOrNullIf", "(0.50)"))
    SeriesAggregation.P90 -> Ok(("quantileExactOrNullIf", "(0.90)"))
    SeriesAggregation.P95 -> Ok(("quantileExactOrNullIf", "(0.95)"))
    SeriesAggregation.P99 -> Ok(("quantileExactOrNullIf", "(0.99)"))
    _ -> Err("series aggregation requires a supported column")
  end
end

fn compile_aggregate(fields :: Map<String, Column>,
  op :: SeriesAggregation,
  ref :: Option<SeriesColumn>,
  predicates :: Expression) -> Expression!String do
  let condition = if predicates.sql == "" do "1" else "ifNull(#{predicates.sql}, 0)" end
  let sql = case (op, ref) do
    (SeriesAggregation.Count, None) -> "countIf(#{condition})"
    (SeriesAggregation.Count, Some(field)) ->
      let column = resolve_column(fields, field)?
      "countIf(isNotNull(#{column.sql}) AND #{condition})"
    (SeriesAggregation.Rate, None) ->
      let bucket_ns = "toUnixTimestamp64Nano(bucket)"
      let span = "least({series_until:Int64} - #{bucket_ns}, toInt64({series_step:UInt32}) * 1000000000)"
        <> " - greatest({series_from:Int64} - #{bucket_ns}, 0)"
      "countIf(#{condition}) / ((#{span}) / 1000000000)"
    (SeriesAggregation.Rate, Some(_)) -> return Err("series rate counts qualifying rows")
    (SeriesAggregation.CountDistinct, Some(field)) ->
      let column = resolve_column(fields, field)?
      "uniqExactIf(#{column.sql}, #{condition})"
    (_, None) -> return Err("series aggregation requires a column")
    (_, Some(field)) ->
      let column = resolve_column(fields, field)?
      case column.kind do
        IntegerColumn -> ()
        FloatColumn -> ()
        SeverityColumn -> ()
        _ -> return Err("series numeric aggregation requires a numeric column")
      end
      let (function, argument) = numeric_aggregate(op)?
      "#{function}#{argument}(#{column.sql}, #{condition})"
  end
  Ok(%{predicates | sql: sql})
end

fn compile_formula_terms(terms :: List<SeriesFormulaTerm>,
  stack :: List<MeasureSQL>,
  names :: Map<String, Int>,
  namespace :: String,
  index :: Int) -> MeasureSQL!String do
  if List.length(terms) == 0 do
    if List.length(stack) != 1 do
      return Err("series postfix formula must produce one result")
    end
    return Ok(List.head(stack))
  end
  let (expr, references, rest) = case List.head(terms) do
    SeriesFormulaTerm.Constant(value) ->
      (finite_parameter("#{namespace}_#{index}", value)?, [], stack)
    SeriesFormulaTerm.MeasureRef(ref) ->
      if !Map.has_key(names, ref) do
        return Err("series formula references an unknown measure")
      end
      let measure_index = Map.get(names, ref)
      (Expression { sql: "toFloat64(m#{measure_index})", parameters: [] }, [measure_index], stack)
    SeriesFormulaTerm.Operation(op) ->
      if List.length(stack) < 2 do
        return Err("series postfix formula operator needs two operands")
      end
      let right = List.head(stack)
      let left = List.get(stack, 1)
      let a = left.expression.sql
      let b = right.expression.sql
      let sql = case op do
        SeriesArithmetic.Add -> "(#{a} + #{b})"
        SeriesArithmetic.Subtract -> "(#{a} - #{b})"
        SeriesArithmetic.Multiply -> "(#{a} * #{b})"
        SeriesArithmetic.Divide -> "(#{a} / nullIf(#{b}, 0))"
      end
      let combined = Expression { sql: sql, parameters: left.expression.parameters ++ right.expression.parameters }
      (combined, left.references ++ right.references, List.drop(stack, 2))
  end
  let measure = MeasureSQL { aggregate: false, expression: expr, references: references }
  compile_formula_terms(List.tail(terms), [measure] ++ rest, names, namespace, index + 1)
end

fn compile_formula(terms :: List<SeriesFormulaTerm>, names :: Map<String, Int>, namespace :: String) -> MeasureSQL!String do
  if List.length(terms) > 64 do
    return Err("series postfix formula exceeds 64 terms")
  end
  compile_formula_terms(terms, [], names, namespace, 0)
end

fn spend_formula_budget(measures :: List<MeasureSQL>, index :: Int, path :: Set<Int>, budget :: Int) -> Int!String do
  let measure = List.get(measures, index)
  if measure.aggregate do
    return Ok(budget)
  end
  if Set.contains(path, index) do
    return Err("series formula contains a measure cycle")
  end
  let remaining = budget - Bytes.length(Bytes.from_utf8(measure.expression.sql))
  if remaining < 0 do
    return Err("series formula exceeds the expanded expression budget")
  end
  let next = Set.add(path, index)
  List.reduce(measure.references, Ok(remaining), fn(acc, ref) do
    let available = acc?
    spend_formula_budget(measures, ref, next, available)
  end)
end

fn measure_name(measure :: SeriesMeasure) -> String do
  case measure do
    SeriesMeasure.Aggregate(name, _, _, _) -> name
    SeriesMeasure.Formula(name, _) -> name
  end
end

fn compile_measures(fields :: Map<String, Column>, measures :: List<SeriesMeasure>) -> List<MeasureSQL>!String do
  if List.length(measures) == 0 || List.length(measures) > 16 do
    return Err("series requires 1 to 16 measures")
  end
  let keys = List.map(measures, measure_name)
  let names = List.reduce(List.enumerate(keys), Map.new(),
    fn acc, (index, name) -> Map.put(acc, name, index) end)
  if Map.size(names) != List.length(keys)
    || List.any(keys, fn key -> key == "" || Bytes.length(Bytes.from_utf8(key)) > 128 end) do
    return Err("series measure names must be unique and contain 1 to 128 bytes")
  end
  let compiled = for index in 0..List.length(measures) do
    let namespace = "series_m#{index}"
    case List.get(measures, index) do
      SeriesMeasure.Aggregate(_, op, column, filters) ->
        let predicates = compile_filters(fields, filters, namespace)?
        let expr = compile_aggregate(fields, op, column, predicates)?
        MeasureSQL { aggregate: true, expression: expr, references: [] }
      SeriesMeasure.Formula(_, terms) -> compile_formula(terms, names, namespace)?
    end
  end
  for (index, _) in List.enumerate(compiled) do
    let _ = spend_formula_budget(compiled, index, Set.new(), 8192)?
  end
  Ok(compiled)
end

fn bucket_count(window :: QueryWindow, seconds :: Int) -> Int do
  let width = seconds * 1000000000
  (window.until_ns - 1) / width - window.from_ns / width + 1
end

fn select_interval(window :: QueryWindow, interval :: SeriesInterval) -> Int!String do
  case interval do
    SeriesInterval.Seconds(seconds) ->
      if seconds < 1 || seconds > 1209600 || bucket_count(window, seconds) > 1000 do
        return Err("series interval must be 1 second to 14 days and yield at most 1000 buckets")
      end
      Ok(seconds)
    SeriesInterval.Auto ->
      let choices = [1, 5, 15, 60, 300, 900, 3600, 21600, 43200, 86400, 172800, 604800, 1209600]
      case List.find(choices, fn seconds -> bucket_count(window, seconds) <= 48 end) do
        Some(seconds) -> Ok(seconds)
        None -> Err("series could not select an interval")
      end
  end
end

fn time_sql(periods :: SeriesPeriods, window :: QueryWindow) -> (Int, String, String, List<QueryParameter>)!String do
  case periods do
    SeriesPeriods.Current -> Ok((window.from_ns, "toUInt8(0)", "toDateTime64(ts, 9, 'UTC')", []))
    SeriesPeriods.PreviousPeriod ->
      let duration = window.until_ns - window.from_ns
      if duration > window.from_ns do
        return Err("series previous period starts before the Unix epoch")
      end
      let candidate = "ts < fromUnixTimestamp64Nano({series_from:Int64}, 'UTC')"
      Ok((window.from_ns - duration,
        "toUInt8(#{candidate})",
        "addNanoseconds(ts, if(#{candidate}, {series_shift:Int64}, 0))",
        [parameter("series_shift", "#{duration}")]))
  end
end

## Compile with the authorized read inputs used by QueryRelation.
pub fn compile_series(project_id :: Int,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  query :: SeriesQuery) -> CompiledSeries!String do
  let window = query.window
  if window.from_ns < 0 || window.until_ns <= window.from_ns
    || window.until_ns - window.from_ns > 396 * 86400000000000 do
    return Err("series requires a nonempty UTC window of at most 396 days from the Unix epoch")
  end
  let seconds = select_interval(window, query.interval)?
  let (read_from, period, aligned_ts, shift) = time_sql(query.periods, window)?
  let relation = compile_relation(project_id, %{window | from_ns: read_from}, source, journal, fields)?
  let columns = List.reduce(List.enumerate(fields), Map.new(), fn acc, (index, field) ->
    Map.put(acc, field.field_id, Column { sql: "f#{index}", kind: field_kind(field.field_type) })
  end)
  if Map.size(columns) != List.length(fields) do
    return Err("series field bindings must have unique IDs")
  end

  if List.length(query.group_by) > 6 do
    return Err("series supports up to 6 group columns")
  end
  let groups = for ref in query.group_by do
    let column = resolve_column(columns, ref)?
    column.sql
  end
  if Set.size(Set.from_list(groups)) != List.length(groups) do
    return Err("series group columns must be unique")
  end
  let keys = ["period", "bucket"] ++ List.map(List.enumerate(groups), fn ((index, _)) -> "g#{index}" end)
  let keys_sql = String.join(keys, ", ")
  let group_select = List.map(List.enumerate(groups), fn ((index, column)) -> "#{column} AS g#{index}" end)

  let filter = compile_filters(columns, query.filters, "series_q")?
  let where_sql = if filter.sql == "" do "" else "WHERE #{filter.sql}\n" end
  let measures = compile_measures(columns, query.measures)?
  let indexed = List.enumerate(measures)
  let aggregate_select = List.flat_map(indexed, fn ((index, measure)) ->
    if measure.aggregate do ["#{measure.expression.sql} AS m#{index}"] else [] end
  end)
  let result_select = List.map(indexed, fn ((index, measure)) ->
    if measure.aggregate do "m#{index}" else "#{measure.expression.sql} AS m#{index}" end
  end)

  let bucket = "toStartOfInterval(#{aligned_ts}, INTERVAL {series_step:UInt32} SECOND, fromUnixTimestamp64Nano(0, 'UTC'), 'UTC')"
  let inner = String.join(["#{period} AS period", "#{bucket} AS bucket"] ++ group_select ++ aggregate_select, ", ")
  let outer = String.join(keys ++ result_select, ", ")
  let sql = """
SELECT #{outer}
FROM (
  SELECT #{inner}
  FROM (
#{relation.sql}
  ) AS scoped
#{where_sql}  GROUP BY #{keys_sql}
) AS buckets
ORDER BY #{keys_sql}
"""
  let parameters = relation.parameters ++ [parameter("series_step", "#{seconds}"),
    parameter("series_from", "#{window.from_ns}"), parameter("series_until", "#{window.until_ns}")] ++ shift
    ++ filter.parameters ++ List.flat_map(measures, fn measure -> measure.expression.parameters end)
  let parameter_bytes = List.reduce(parameters, 0, fn bytes, entry ->
    bytes + Bytes.length(Bytes.from_utf8(entry.name)) + Bytes.length(Bytes.from_utf8(entry.value)) + 8
  end)
  if parameter_bytes > 24576 || Bytes.length(Bytes.from_utf8(sql)) > 196608 do
    return Err("series exceeds the ClickHouse query budget")
  end
  Ok(CompiledSeries { project_id: relation.project_id, sql: sql, parameters: parameters, interval_seconds: seconds })
end
