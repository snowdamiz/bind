from Ir.AggregateIr import AggregateIr, IrMeasure
from Ir.BreakdownIr import resolve_predicates
from Ir.ScalarIr import scalar_formula_terms
from Kinds.Entities.Entities import (
  EntitiesAggregation,
  EntitiesDistinctColumn,
  EntitiesMeasure,
  EntitiesMeasureBody,
  NumericAggregate
)
from Kinds.Series.Series import SeriesAggregation, SeriesColumn
from QueryRelation import ResolvedReadField

fn distinct_column(field :: SeriesColumn) -> EntitiesDistinctColumn do
  case field do
    SeriesColumn.Event -> EntitiesDistinctColumn.EventId
    SeriesColumn.Template -> EntitiesDistinctColumn.TemplateId
    SeriesColumn.Env -> EntitiesDistinctColumn.Env
    SeriesColumn.Service -> EntitiesDistinctColumn.Service
    SeriesColumn.Release -> EntitiesDistinctColumn.Release
    SeriesColumn.Severity -> EntitiesDistinctColumn.Severity
    SeriesColumn.Field(id) -> EntitiesDistinctColumn.RegistryField(id)
  end
end

fn numeric_aggregate(aggregate :: SeriesAggregation) -> NumericAggregate!String do
  case aggregate do
    SeriesAggregation.Sum -> Ok(NumericAggregate.Sum)
    SeriesAggregation.Avg -> Ok(NumericAggregate.Average)
    SeriesAggregation.Min -> Ok(NumericAggregate.Minimum)
    SeriesAggregation.Max -> Ok(NumericAggregate.Maximum)
    SeriesAggregation.P50 -> Ok(NumericAggregate.P50)
    SeriesAggregation.P90 -> Ok(NumericAggregate.P90)
    SeriesAggregation.P95 -> Ok(NumericAggregate.P95)
    SeriesAggregation.P99 -> Ok(NumericAggregate.P99)
    _ -> Err("Use a numeric aggregation for a registry field.")
  end
end

fn lower_aggregate(aggregate :: SeriesAggregation,
  field :: Option<SeriesColumn>) -> EntitiesAggregation!String do
  case (aggregate, field) do
    (SeriesAggregation.Count, None) -> Ok(EntitiesAggregation.RowCount)
    (SeriesAggregation.Rate, None) -> Ok(EntitiesAggregation.RowsPerSecond)
    (SeriesAggregation.CountDistinct, Some(column)) -> Ok(EntitiesAggregation.Distinct(distinct_column(column)))
    (_, Some(SeriesColumn.Field(id))) -> Ok(EntitiesAggregation.NumericField(numeric_aggregate(aggregate)?,
      id))
    _ -> Err("Use a valid field for the entity aggregation.")
  end
end

pub fn resolve_entity_measures(ir :: AggregateIr,
  fields :: List<ResolvedReadField>) -> List<EntitiesMeasure>!String do
  let measures = for measure in ir.measures do
    case measure do
      IrMeasure.Formula(name, terms) ->
        EntitiesMeasure {
          name: name,
          body: EntitiesMeasureBody.Formula(scalar_formula_terms(terms))
        }
      IrMeasure.Aggregate(name, aggregate, field, filters) ->
        EntitiesMeasure {
          name: name,
          body: EntitiesMeasureBody.Aggregate(lower_aggregate(aggregate, field)?,
            resolve_predicates(filters, fields)?)
        }
      IrMeasure.EntityDistinct(name, role, filters) ->
        EntitiesMeasure {
          name: name,
          body: EntitiesMeasureBody.Aggregate(EntitiesAggregation.Distinct(EntitiesDistinctColumn.Role(role)),
            resolve_predicates(filters, fields)?)
        }
    end
  end
  Ok(measures)
end
