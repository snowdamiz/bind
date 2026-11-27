from QueryRelation import QueryParameter, ReadFieldType, ResolvedReadField

pub type ScalarColumn do
  Env
  Service
  Release
  Severity
  Event
  Template
  Field(String)
end

pub type ScalarValue do
  TextValue(String)
  SeverityValue(Int)
  IntegerValue(Int)
  FloatValue(Float)
  BoolValue(Bool)
  TimestampMillis(Int)
end

pub type ScalarComparison do
  Eq
  Ne
  Gt
  Gte
  Lt
  Lte
end

pub type ScalarFilter do
  Compare(ScalarColumn, ScalarComparison, ScalarValue)
  In(ScalarColumn, List<ScalarValue>)
  Contains(ScalarColumn, String)
  Exists(ScalarColumn)
  Missing(ScalarColumn)
end

pub type ScalarAggregate do
  Count
  Distinct
  Sum
  Average
  Min
  Max
  P50
  P90
  P95
  P99
  Rate
end

pub type ScalarFormulaTerm do
  Reference(String)
  Constant(Float)
  Add
  Subtract
  Multiply
  Divide
end

pub type ScalarMeasureBody do
  Aggregate(ScalarAggregate, Option<ScalarColumn>, List<ScalarFilter>)
  Formula(List<ScalarFormulaTerm>)
end

pub struct ScalarMeasure do
  name :: String
  body :: ScalarMeasureBody
end

pub struct Expression do
  sql :: String
  parameters :: List<QueryParameter>
end

type ColumnType do
  BytesColumn
  SeverityColumn
  IntegerColumn
  FloatColumn
  BoolColumn
  TimestampColumn
  JsonColumn
  IdentityColumn
end

struct Projection do
  sql :: String
  kind :: ColumnType
end

fn field_type(kind :: ReadFieldType) -> ColumnType do
  case kind do
    ReadFieldType.TextField -> BytesColumn
    ReadFieldType.IntegerField -> IntegerColumn
    ReadFieldType.FloatField -> FloatColumn
    ReadFieldType.BoolField -> BoolColumn
    ReadFieldType.TimestampField -> TimestampColumn
    ReadFieldType.JsonField -> JsonColumn
  end
end

fn resolve_column(fields :: List<ResolvedReadField>, column :: ScalarColumn) -> Projection!String do
  case column do
    ScalarColumn.Env -> Ok(Projection { sql: "env", kind: BytesColumn })
    ScalarColumn.Service -> Ok(Projection { sql: "service", kind: BytesColumn })
    ScalarColumn.Release -> Ok(Projection { sql: "release", kind: BytesColumn })
    ScalarColumn.Severity -> Ok(Projection { sql: "severity", kind: SeverityColumn })
    ScalarColumn.Event -> Ok(Projection { sql: "event_id", kind: IdentityColumn })
    ScalarColumn.Template -> Ok(Projection { sql: "template_id", kind: IdentityColumn })
    ScalarColumn.Field(id) ->
      case List.find(List.enumerate(fields),
        fn((_, field) :: (Int, ResolvedReadField)) -> field.field_id == id end) do
        None -> Err("scalar field is outside the authorized relation")
        Some((index, field)) -> Ok(Projection {
          sql: "f#{index}",
          kind: field_type(field.field_type)
        })
      end
  end
end

pub fn parameter(name :: String, value :: String) -> QueryParameter do
  QueryParameter { name: "param_#{name}", value: value }
end

fn binding(name :: String, kind :: String, value :: String) -> Expression do
  Expression { sql: "{#{name}:#{kind}}", parameters: [parameter(name, value)] }
end

fn text_binding(name :: String, value :: String) -> Expression!String do
  let bytes = Bytes.from_utf8(value)
  if Bytes.length(bytes) > 256 do
    return Err("scalar text parameter exceeds 256 bytes")
  end
  let term = binding(name, "String", Bytes.to_hex(bytes))
  Ok(%{term | sql: "unhex(#{term.sql})"})
end

fn float_binding(name :: String, value :: Float) -> Expression!String do
  let encoded = Float.to_string(value)
  if encoded == "NaN" || encoded == "inf" || encoded == "-inf" do
    return Err("scalar number must be finite")
  end
  Ok(binding(name, "Float64", encoded))
end

fn value_binding(name :: String, kind :: ColumnType, value :: ScalarValue) -> Expression!String do
  case (kind, value) do
    (BytesColumn, ScalarValue.TextValue(text)) -> text_binding(name, text)
    (JsonColumn, ScalarValue.TextValue(text)) -> text_binding(name, text)
    (SeverityColumn, ScalarValue.SeverityValue(number)) when number >= 0 && number <= 255 ->
      Ok(binding(name, "UInt8", "#{number}"))
    (IntegerColumn, ScalarValue.IntegerValue(number)) -> Ok(binding(name, "Int64", "#{number}"))
    (FloatColumn, ScalarValue.FloatValue(number)) -> float_binding(name, number)
    (BoolColumn, ScalarValue.BoolValue(flag)) ->
      Ok(binding(name,
        "UInt8",
        if flag do
          "1"
        else
          "0"
        end))
    (TimestampColumn, ScalarValue.TimestampMillis(millis)) ->
      let term = binding(name, "Int64", "#{millis}")
      Ok(%{term | sql: "fromUnixTimestamp64Milli(#{term.sql}, 'UTC')"})
    _ -> Err("scalar filter value does not match its column type")
  end
end

fn comparison_sql(comparison :: ScalarComparison, kind :: ColumnType) -> String!String do
  let ordered = case kind do
    BoolColumn -> false
    JsonColumn -> false
    _ -> true
  end
  case comparison do
    ScalarComparison.Eq -> Ok("=")
    ScalarComparison.Ne -> Ok("!=")
    ScalarComparison.Gt when ordered -> Ok(">")
    ScalarComparison.Gte when ordered -> Ok(">=")
    ScalarComparison.Lt when ordered -> Ok("<")
    ScalarComparison.Lte when ordered -> Ok("<=")
    _ -> Err("scalar filter comparison requires an ordered column")
  end
end

fn compile_filter(fields :: List<ResolvedReadField>,
  filter :: ScalarFilter,
  name :: String) -> Expression!String do
  case filter do
    ScalarFilter.Compare(column, op, value) ->
      let projection = resolve_column(fields, column)?
      let operator = comparison_sql(op, projection.kind)?
      let term = value_binding(name, projection.kind, value)?
      Ok(%{term | sql: "#{projection.sql} #{operator} #{term.sql}"})
    ScalarFilter.In(column, values) ->
      let projection = resolve_column(fields, column)?
      if List.length(values) == 0 || List.length(values) > 16 do
        return Err("scalar IN filter requires 1 to 16 values")
      end
      let terms = for index in 0..List.length(values) do
        value_binding("#{name}_#{index}", projection.kind, List.get(values, index))?
      end
      let values_sql = String.join(List.map(terms, fn term -> term.sql end), ", ")
      Ok(Expression {
        sql: "#{projection.sql} IN (#{values_sql})",
        parameters: List.flat_map(terms, fn term -> term.parameters end)
      })
    ScalarFilter.Contains(column, value) ->
      let projection = resolve_column(fields, column)?
      case projection.kind do
        BytesColumn ->
          let term = text_binding(name, value)?
          Ok(%{term | sql: "position(#{projection.sql}, #{term.sql}) > 0"})
        _ -> Err("scalar contains filter requires a text column")
      end
    ScalarFilter.Exists(column) ->
      let projection = resolve_column(fields, column)?
      Ok(Expression { sql: "isNotNull(#{projection.sql})", parameters: [] })
    ScalarFilter.Missing(column) ->
      let projection = resolve_column(fields, column)?
      Ok(Expression { sql: "isNull(#{projection.sql})", parameters: [] })
  end
end

pub fn compile_filters(fields :: List<ResolvedReadField>,
  filters :: List<ScalarFilter>,
  prefix :: String) -> Expression!String do
  if List.length(filters) > 16 do
    return Err("scalar filter list exceeds 16 predicates")
  end
  let terms = for index in 0..List.length(filters) do
    compile_filter(fields, List.get(filters, index), "#{prefix}#{index}")?
  end
  let sql = if List.length(terms) == 0 do
    "1"
  else
    String.join(List.map(terms, fn term -> term.sql end), " AND ")
  end
  Ok(Expression { sql: sql, parameters: List.flat_map(terms, fn term -> term.parameters end) })
end

pub fn aggregate_projection(fields :: List<ResolvedReadField>,
  column :: Option<ScalarColumn>) -> Option<Projection>!String do
  case column do
    None -> Ok(None)
    Some(value) -> Ok(Some(resolve_column(fields, value)?))
  end
end

fn count_sql(column :: Option<Projection>, predicate :: String) -> String do
  case column do
    None -> "countIf(#{predicate})"
    Some(value) -> "countIf(#{predicate} AND isNotNull(#{value.sql}))"
  end
end

fn numeric_sql(op :: ScalarAggregate,
  kind :: ColumnType,
  column :: String,
  predicate :: String) -> String!String do
  let filter_sql = case kind do
    IntegerColumn -> predicate
    SeverityColumn -> predicate
    FloatColumn -> "#{predicate} AND isFinite(#{column})"
    _ -> return Err("scalar numerical aggregate requires a numeric column")
  end
  let sql = case op do
    ScalarAggregate.Sum ->
      case kind do
        IntegerColumn -> "sumOrNullIf(toInt128(#{column}), #{filter_sql})"
        _ -> "sumOrNullIf(#{column}, #{filter_sql})"
      end
    ScalarAggregate.Average ->
      case kind do
        IntegerColumn -> "avgOrNullIf(toInt128(#{column}), #{filter_sql})"
        _ -> "avgOrNullIf(#{column}, #{filter_sql})"
      end
    ScalarAggregate.Min -> "minOrNullIf(#{column}, #{filter_sql})"
    ScalarAggregate.Max -> "maxOrNullIf(#{column}, #{filter_sql})"
    ScalarAggregate.P50 -> "quantileOrNullIf(0.50)(#{column}, #{filter_sql})"
    ScalarAggregate.P90 -> "quantileOrNullIf(0.90)(#{column}, #{filter_sql})"
    ScalarAggregate.P95 -> "quantileOrNullIf(0.95)(#{column}, #{filter_sql})"
    ScalarAggregate.P99 -> "quantileOrNullIf(0.99)(#{column}, #{filter_sql})"
    _ -> return Err("scalar aggregate is not numerical")
  end
  case (op, kind) do
    (ScalarAggregate.Sum, FloatColumn) -> Ok("ifNotFinite(#{sql}, NULL)")
    (ScalarAggregate.Average, _) -> Ok("ifNotFinite(#{sql}, NULL)")
    (ScalarAggregate.P50, _) -> Ok("ifNotFinite(#{sql}, NULL)")
    (ScalarAggregate.P90, _) -> Ok("ifNotFinite(#{sql}, NULL)")
    (ScalarAggregate.P95, _) -> Ok("ifNotFinite(#{sql}, NULL)")
    (ScalarAggregate.P99, _) -> Ok("ifNotFinite(#{sql}, NULL)")
    _ -> Ok(sql)
  end
end

pub fn render_aggregate(op :: ScalarAggregate,
  column :: Option<Projection>,
  predicate :: String) -> String!String do
  case (op, column) do
    (ScalarAggregate.Count, _) -> Ok(count_sql(column, predicate))
    (ScalarAggregate.Rate, _) -> Ok("#{count_sql(column,
      predicate)} * 1000000000.0 / {scalar_duration_ns:Int64}")
    (ScalarAggregate.Distinct, Some(value)) -> Ok("uniqExactIf(#{value.sql}, #{predicate})")
    (_, Some(value)) -> numeric_sql(op, value.kind, value.sql, predicate)
    _ -> Err("scalar aggregate requires a column")
  end
end

struct FormulaContext do
  measures :: List<ScalarMeasure>
  indices :: Map<String, Int>
  prefix :: String
  alias_prefix :: String
end

struct FormulaState do
  stack :: List<Expression>
  budget :: Int
end

fn render_formula(terms :: List<ScalarFormulaTerm>,
  context :: FormulaContext,
  budget :: Int) -> (Expression, Int)!String do
  if List.length(terms) > budget do
    return Err("scalar formula is cyclic or exceeds 128 expanded terms")
  end
  let initial = FormulaState { stack: [], budget: budget }
  let result = List.reduce(terms,
    Ok(initial),
    fn state, term -> Result.and_then(state,
      fn current -> render_term(term, context, current) end) end)?
  if List.length(result.stack) != 1 do
    return Err("scalar formula must produce exactly one value")
  end
  Ok((List.head(result.stack), result.budget))
end

fn render_term(term :: ScalarFormulaTerm,
  context :: FormulaContext,
  state :: FormulaState) -> FormulaState!String do
  if state.budget == 0 do
    return Err("scalar formula is cyclic or exceeds 128 expanded terms")
  end
  let next = %{state | budget: state.budget - 1}
  case term do
    ScalarFormulaTerm.Reference(name) ->
      if !Map.has_key(context.indices, name) do
        return Err("scalar formula references an unknown measure")
      end
      let index = Map.get(context.indices, name)
      let measure = List.get(context.measures, index)
      let (value, remaining) = case measure.body do
        ScalarMeasureBody.Aggregate(_, _, _) ->
          (Expression { sql: "toFloat64(#{context.alias_prefix}#{index})", parameters: [] },
            next.budget)
        ScalarMeasureBody.Formula(other) -> render_formula(other, context, next.budget)?
      end
      Ok(FormulaState { stack: [value] ++ state.stack, budget: remaining })
    ScalarFormulaTerm.Constant(value) ->
      let expression = float_binding("#{context.prefix}_#{state.budget}", value)?
      Ok(%{next | stack: [expression] ++ state.stack})
    ScalarFormulaTerm.Add -> render_binary("+", next)
    ScalarFormulaTerm.Subtract -> render_binary("-", next)
    ScalarFormulaTerm.Multiply -> render_binary("*", next)
    ScalarFormulaTerm.Divide -> render_binary("/", next)
  end
end

fn render_binary(op :: String, state :: FormulaState) -> FormulaState!String do
  if List.length(state.stack) < 2 do
    return Err("scalar formula operator requires two operands")
  end
  let right = List.head(state.stack)
  let left = List.get(state.stack, 1)
  let sql = if op == "/" do
    "divideOrNull(#{left.sql}, #{right.sql})"
  else
    "(#{left.sql} #{op} #{right.sql})"
  end
  let value = Expression {
    sql: "ifNotFinite(#{sql}, NULL)",
    parameters: left.parameters ++ right.parameters
  }
  Ok(%{state | stack: [value] ++ List.drop(state.stack, 2)})
end

pub fn compile_formula(terms :: List<ScalarFormulaTerm>,
  measures :: List<ScalarMeasure>,
  indices :: Map<String, Int>,
  prefix :: String,
  alias_prefix :: String) -> Expression!String do
  let context = FormulaContext {
    measures: measures,
    indices: indices,
    prefix: prefix,
    alias_prefix: alias_prefix
  }
  let (result, _) = render_formula(terms, context, 128)?
  Ok(result)
end
