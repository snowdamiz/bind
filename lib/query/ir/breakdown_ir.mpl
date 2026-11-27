from Ir.AggregateIr import AggregateIr, BreakdownOptions, IrFilter, measure_names, resolve_aggregate_inputs, resolve_filter_inputs
from Kinds.Breakdown.Compiler import (
  BreakdownAggregation,
  BreakdownColumn,
  BreakdownComparison,
  BreakdownDirection,
  BreakdownFilter,
  BreakdownFormulaTerm,
  BreakdownMeasure,
  BreakdownMeasureExpression,
  BreakdownOrder,
  BreakdownPredicate,
  BreakdownSpec,
  BreakdownValue
)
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

pub fn breakdown_column(ref :: SeriesColumn) -> BreakdownColumn do
  case ref do
    SeriesColumn.Env -> BreakdownColumn.Env
    SeriesColumn.Service -> BreakdownColumn.Service
    SeriesColumn.Release -> BreakdownColumn.Release
    SeriesColumn.Severity -> BreakdownColumn.Severity
    SeriesColumn.Event -> BreakdownColumn.EventId
    SeriesColumn.Template -> BreakdownColumn.TemplateId
    SeriesColumn.Field(id) -> BreakdownColumn.RegistryField(id)
  end
end

fn operand(value :: SeriesValue) -> BreakdownValue do
  case value do
    SeriesValue.Integer(number) -> BreakdownValue.IntegerValue(number)
    SeriesValue.Text(text) -> BreakdownValue.TextValue(text)
    SeriesValue.Number(number) -> BreakdownValue.FloatValue(number)
    SeriesValue.Boolean(flag) -> BreakdownValue.BoolValue(flag)
    SeriesValue.TimestampMs(millis) -> BreakdownValue.TimestampMillis(millis)
    SeriesValue.Identity(id) -> BreakdownValue.IdValue(id)
  end
end

fn comparison(op :: SeriesComparison) -> BreakdownComparison do
  case op do
    SeriesComparison.Eq -> BreakdownComparison.Eq
    SeriesComparison.Ne -> BreakdownComparison.Ne
    SeriesComparison.Gt -> BreakdownComparison.Gt
    SeriesComparison.Gte -> BreakdownComparison.Gte
    SeriesComparison.Lt -> BreakdownComparison.Lt
    SeriesComparison.Lte -> BreakdownComparison.Lte
  end
end

fn lower_filter(filter :: SeriesFilter) -> BreakdownFilter do
  let (ref, predicate) = case filter do
    SeriesFilter.Compare(ref, op, value) -> (ref,
      BreakdownPredicate.Compare(comparison(op), operand(value)))
    SeriesFilter.In(ref, values) -> (ref, BreakdownPredicate.In(List.map(values, operand)))
    SeriesFilter.Contains(ref, needle) -> (ref, BreakdownPredicate.Contains(needle))
    SeriesFilter.Exists(ref) -> (ref, BreakdownPredicate.Exists)
    SeriesFilter.Missing(ref) -> (ref, BreakdownPredicate.Missing)
  end
  BreakdownFilter { column: breakdown_column(ref), predicate: predicate }
end

pub fn resolve_event_filters(ir :: AggregateIr,
  fields :: List<ResolvedReadField>) -> List<BreakdownFilter>!String do
  resolve_predicates(ir.filters, fields)
end

pub fn resolve_predicates(filters :: List<IrFilter>,
  fields :: List<ResolvedReadField>) -> List<BreakdownFilter>!String do
  let typed = resolve_filter_inputs(filters, fields)?
  Ok(List.map(typed, lower_filter))
end

fn aggregation(op :: SeriesAggregation) -> BreakdownAggregation do
  case op do
    SeriesAggregation.Count -> BreakdownAggregation.Count
    SeriesAggregation.CountDistinct -> BreakdownAggregation.CountDistinct
    SeriesAggregation.Sum -> BreakdownAggregation.Sum
    SeriesAggregation.Avg -> BreakdownAggregation.Avg
    SeriesAggregation.Min -> BreakdownAggregation.Min
    SeriesAggregation.Max -> BreakdownAggregation.Max
    SeriesAggregation.P50 -> BreakdownAggregation.P50
    SeriesAggregation.P90 -> BreakdownAggregation.P90
    SeriesAggregation.P95 -> BreakdownAggregation.P95
    SeriesAggregation.P99 -> BreakdownAggregation.P99
    SeriesAggregation.Rate -> BreakdownAggregation.Rate
  end
end

fn formula_term(term :: SeriesFormulaTerm) -> BreakdownFormulaTerm do
  case term do
    SeriesFormulaTerm.Constant(number) -> BreakdownFormulaTerm.Constant(number)
    SeriesFormulaTerm.MeasureRef(name) -> BreakdownFormulaTerm.MeasureRef(name)
    SeriesFormulaTerm.Operation(SeriesArithmetic.Add) -> BreakdownFormulaTerm.Add
    SeriesFormulaTerm.Operation(SeriesArithmetic.Subtract) -> BreakdownFormulaTerm.Subtract
    SeriesFormulaTerm.Operation(SeriesArithmetic.Multiply) -> BreakdownFormulaTerm.Multiply
    SeriesFormulaTerm.Operation(SeriesArithmetic.Divide) -> BreakdownFormulaTerm.Divide
  end
end

fn lower_measure(measure :: SeriesMeasure) -> BreakdownMeasure do
  let (name, expression) = case measure do
    SeriesMeasure.Aggregate(name, op, ref, filters) ->
      (name,
        BreakdownMeasureExpression.Aggregate(aggregation(op),
          Option.map(ref, breakdown_column),
          List.map(filters, lower_filter)))
    SeriesMeasure.Formula(name, terms) ->
      (name, BreakdownMeasureExpression.Formula(List.map(terms, formula_term)))
  end
  BreakdownMeasure { name: name, expression: expression }
end

fn sort_order(ir :: AggregateIr, options :: BreakdownOptions) -> BreakdownOrder!String do
  let names = measure_names(ir)
  case options.sort do
    None ->
      case names do
        first :: _ -> Ok(BreakdownOrder.Measure(first, BreakdownDirection.Descending))
        [] -> Err("Breakdown needs a ranking measure.")
      end
    Some((name, direction)) ->
      if List.contains(names, name) do
        return Ok(BreakdownOrder.Measure(name, direction))
      end
      case List.find(List.enumerate(ir.group_names), fn((_, group)) -> group == name end) do
        Some((index, _)) -> Ok(BreakdownOrder.Dimension(index, direction))
        None -> Err("Breakdown sort must name a measure or grouped dimension.")
      end
  end
end

pub fn resolve_breakdown_ir(ir :: AggregateIr,
  options :: BreakdownOptions,
  fields :: List<ResolvedReadField>) -> BreakdownSpec!String do
  let (filters, measures) = resolve_aggregate_inputs(ir, fields)?
  Ok(BreakdownSpec {
    dimensions: List.map(ir.groups, breakdown_column),
    filters: List.map(filters, lower_filter),
    measures: List.map(measures, lower_measure),
    order: sort_order(ir, options)?,
    top: options.top,
    other_bucket: options.other_bucket
  })
end
