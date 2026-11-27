from Ir.AggregateIr import AggregateIr, resolve_aggregate_inputs
from Kinds.Scalar.Expressions import (
  ScalarAggregate,
  ScalarColumn,
  ScalarComparison,
  ScalarFilter,
  ScalarFormulaTerm,
  ScalarMeasure,
  ScalarMeasureBody,
  ScalarValue
)
from Kinds.Scalar.Scalar import ScalarComparisonPeriod, ScalarQuery
from Kinds.Series.Series import (
  SeriesAggregation,
  SeriesArithmetic,
  SeriesColumn,
  SeriesComparison,
  SeriesFilter,
  SeriesFormulaTerm,
  SeriesMeasure,
  SeriesValue
)
from QueryRelation import ResolvedReadField
from QueryTime import QueryTime

fn column(ref :: SeriesColumn) -> ScalarColumn do
  case ref do
    SeriesColumn.Env -> ScalarColumn.Env
    SeriesColumn.Service -> ScalarColumn.Service
    SeriesColumn.Release -> ScalarColumn.Release
    SeriesColumn.Severity -> ScalarColumn.Severity
    SeriesColumn.Event -> ScalarColumn.Event
    SeriesColumn.Template -> ScalarColumn.Template
    SeriesColumn.Field(id) -> ScalarColumn.Field(id)
  end
end

fn value(ref :: SeriesColumn, operand :: SeriesValue) -> ScalarValue!String do
  case (ref, operand) do
    (SeriesColumn.Severity, SeriesValue.Integer(level)) -> Ok(ScalarValue.SeverityValue(level))
    (_, SeriesValue.Integer(number)) -> Ok(ScalarValue.IntegerValue(number))
    (_, SeriesValue.Text(text)) -> Ok(ScalarValue.TextValue(text))
    (_, SeriesValue.Number(number)) -> Ok(ScalarValue.FloatValue(number))
    (_, SeriesValue.Boolean(flag)) -> Ok(ScalarValue.BoolValue(flag))
    (_, SeriesValue.TimestampMs(millis)) -> Ok(ScalarValue.TimestampMillis(millis))
    _ -> Err("Scalar filters require a field or a filterable built-in dimension.")
  end
end

fn comparison(op :: SeriesComparison) -> ScalarComparison do
  case op do
    SeriesComparison.Eq -> ScalarComparison.Eq
    SeriesComparison.Ne -> ScalarComparison.Ne
    SeriesComparison.Gt -> ScalarComparison.Gt
    SeriesComparison.Gte -> ScalarComparison.Gte
    SeriesComparison.Lt -> ScalarComparison.Lt
    SeriesComparison.Lte -> ScalarComparison.Lte
  end
end

fn lower_filter(filter :: SeriesFilter) -> ScalarFilter!String do
  case filter do
    SeriesFilter.Compare(ref, op, rhs) -> Ok(ScalarFilter.Compare(column(ref),
      comparison(op),
      value(ref, rhs)?))
    SeriesFilter.In(ref, operands) ->
      let values = for operand in operands do
        value(ref, operand)?
      end
      Ok(ScalarFilter.In(column(ref), values))
    SeriesFilter.Contains(ref, needle) -> Ok(ScalarFilter.Contains(column(ref), needle))
    SeriesFilter.Exists(ref) -> Ok(ScalarFilter.Exists(column(ref)))
    SeriesFilter.Missing(ref) -> Ok(ScalarFilter.Missing(column(ref)))
  end
end

fn aggregation(op :: SeriesAggregation) -> ScalarAggregate do
  case op do
    SeriesAggregation.Count -> ScalarAggregate.Count
    SeriesAggregation.CountDistinct -> ScalarAggregate.Distinct
    SeriesAggregation.Sum -> ScalarAggregate.Sum
    SeriesAggregation.Avg -> ScalarAggregate.Average
    SeriesAggregation.Min -> ScalarAggregate.Min
    SeriesAggregation.Max -> ScalarAggregate.Max
    SeriesAggregation.P50 -> ScalarAggregate.P50
    SeriesAggregation.P90 -> ScalarAggregate.P90
    SeriesAggregation.P95 -> ScalarAggregate.P95
    SeriesAggregation.P99 -> ScalarAggregate.P99
    SeriesAggregation.Rate -> ScalarAggregate.Rate
  end
end

fn scalar_formula_term(term :: SeriesFormulaTerm) -> ScalarFormulaTerm do
  case term do
    SeriesFormulaTerm.Constant(number) -> ScalarFormulaTerm.Constant(number)
    SeriesFormulaTerm.MeasureRef(name) -> ScalarFormulaTerm.Reference(name)
    SeriesFormulaTerm.Operation(SeriesArithmetic.Add) -> ScalarFormulaTerm.Add
    SeriesFormulaTerm.Operation(SeriesArithmetic.Subtract) -> ScalarFormulaTerm.Subtract
    SeriesFormulaTerm.Operation(SeriesArithmetic.Multiply) -> ScalarFormulaTerm.Multiply
    SeriesFormulaTerm.Operation(SeriesArithmetic.Divide) -> ScalarFormulaTerm.Divide
  end
end

pub fn scalar_formula_terms(terms :: List<SeriesFormulaTerm>) -> List<ScalarFormulaTerm> do
  for term in terms do
    scalar_formula_term(term)
  end
end

fn lower_measure(measure :: SeriesMeasure) -> ScalarMeasure!String do
  case measure do
    SeriesMeasure.Aggregate(name, op, ref, filters) ->
      let predicates = for filter in filters do
        lower_filter(filter)?
      end
      let body = ScalarMeasureBody.Aggregate(aggregation(op), Option.map(ref, column), predicates)
      Ok(ScalarMeasure { name: name, body: body })
    SeriesMeasure.Formula(name, terms) ->
      Ok(ScalarMeasure { name: name, body: ScalarMeasureBody.Formula(scalar_formula_terms(terms)) })
  end
end

pub fn resolve_scalar_ir(ir :: AggregateIr,
  fields :: List<ResolvedReadField>) -> ScalarQuery!String do
  let (input_filters, input_measures) = resolve_aggregate_inputs(ir, fields)?
  let filters = for filter in input_filters do
    lower_filter(filter)?
  end
  let measures = for measure in input_measures do
    lower_measure(measure)?
  end
  let time :: QueryTime = ir.timing
  let comparison = if time.compare_previous do
    ScalarComparisonPeriod.PreviousPeriod
  else
    ScalarComparisonPeriod.CurrentOnly
  end
  Ok(ScalarQuery { filters: filters, measures: measures, comparison: comparison })
end
