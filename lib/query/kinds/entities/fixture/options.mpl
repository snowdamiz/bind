from EventVisibility import EventDeletionJournal
from Kinds.Breakdown.Compiler import (
  BreakdownColumn, BreakdownComparison, BreakdownFilter, BreakdownPredicate, BreakdownValue
)
from Kinds.Entities.Entities import (
  CompiledEntities, EntitiesAggregation, EntitiesDirection, EntitiesDistinctColumn, EntitiesMeasure, EntitiesMeasureBody,
  EntitiesOrder, EntitiesQuery, EntitiesSpec, EntitiesTarget, EntitySlot, NumericAggregate, compile_entities_options
)
from Kinds.Scalar.Expressions import ScalarFormulaTerm
from QueryRelation import ParserFieldEra, QueryWindow, ReadFieldSlot, ReadFieldType, RelationSource, ResolvedReadField

fn measure(name :: String, aggregation :: EntitiesAggregation,
  filters :: List<BreakdownFilter>) -> EntitiesMeasure do
  EntitiesMeasure { name: name, body: EntitiesMeasureBody.Aggregate(aggregation, filters) }
end

fn formula(name :: String, terms :: List<ScalarFormulaTerm>) -> EntitiesMeasure do
  EntitiesMeasure { name: name, body: EntitiesMeasureBody.Formula(terms) }
end

pub fn compile_options(project :: Int,
  window :: QueryWindow,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  original :: EntitiesQuery) -> CompiledEntities!String do
  let order = case Env.get("FIXTURE_SORT", "") do
    "revenue" -> Some(EntitiesOrder.Measure("revenue", EntitiesDirection.Ascending))
    "first" -> Some(EntitiesOrder.FirstSeen(EntitiesDirection.Ascending))
    "last" -> Some(EntitiesOrder.LastSeen(EntitiesDirection.Descending))
    _ -> None
  end
  let entity = case Env.get("FIXTURE_ROLE", "") do
    "actor" -> EntitiesTarget.Builtin(EntitySlot.Actor)
    "account" -> EntitiesTarget.Builtin(EntitySlot.Account)
    _ -> EntitiesTarget.Registry(original.entity)
  end
  let env = BreakdownFilter { column: BreakdownColumn.Env,
    predicate: BreakdownPredicate.In([BreakdownValue.TextValue("prod"), BreakdownValue.TextValue("quote'\n")]) }
  let large_amount = BreakdownFilter { column: BreakdownColumn.RegistryField("fld_PaidAmount"),
    predicate: BreakdownPredicate.Compare(BreakdownComparison.Gte, BreakdownValue.IntegerValue(5)) }
  let long_view = BreakdownFilter { column: BreakdownColumn.RegistryField("fld_ViewDuration"),
    predicate: BreakdownPredicate.In([BreakdownValue.FloatValue(2.5), BreakdownValue.FloatValue(8.0)]) }
  let severe = BreakdownFilter { column: BreakdownColumn.Severity,
    predicate: BreakdownPredicate.Compare(BreakdownComparison.Gte, BreakdownValue.IntegerValue(17)) }
  let flag = BreakdownFilter { column: BreakdownColumn.RegistryField("fld_PaidFlag"),
    predicate: BreakdownPredicate.Compare(BreakdownComparison.Eq, BreakdownValue.BoolValue(true)) }
  let timestamp = BreakdownFilter { column: BreakdownColumn.RegistryField("fld_PaidTime"),
    predicate: BreakdownPredicate.Compare(BreakdownComparison.Gte, BreakdownValue.TimestampMillis(1767225600000)) }
  let selected = BreakdownFilter { column: BreakdownColumn.RegistryField("fld_PaidData"),
    predicate: BreakdownPredicate.Contains("selected") }
  let paid = List.head(original.fields)
  let era = List.head(paid.eras)
  let flag_field = ResolvedReadField { field_id: "fld_PaidFlag", event_id: paid.event_id, field_type: ReadFieldType.BoolField,
    eras: [era] }
  let timestamp_field = %{flag_field | field_id: "fld_PaidTime", field_type: ReadFieldType.TimestampField}
  let json_field = %{flag_field | field_id: "fld_PaidData", field_type: ReadFieldType.JsonField,
    eras: [ParserFieldEra { template_id: era.template_id, parser_version: era.parser_version, slot: ReadFieldSlot.ExtraSlot }]}
  let spec = EntitiesSpec {
    entity: entity,
    filters: [env],
    measures: [
      formula("score", [ScalarFormulaTerm.Reference("boosted"), ScalarFormulaTerm.Reference("events"), ScalarFormulaTerm.Divide]),
      measure("revenue", EntitiesAggregation.NumericField(NumericAggregate.Sum, "fld_PaidAmount"), [large_amount]),
      measure("events", EntitiesAggregation.RowCount, []),
      formula("boosted", [ScalarFormulaTerm.Reference("revenue"), ScalarFormulaTerm.Constant(2.0), ScalarFormulaTerm.Add]),
      measure("view_hits", EntitiesAggregation.RowCount, [long_view]),
      measure("errors_per_second", EntitiesAggregation.RowsPerSecond, [severe]),
      measure("kinds", EntitiesAggregation.Distinct(EntitiesDistinctColumn.EventId), []),
      measure("accounts", EntitiesAggregation.Distinct(EntitiesDistinctColumn.Role(EntitySlot.Account)), []),
      measure("p90", EntitiesAggregation.NumericField(NumericAggregate.P90, "fld_ViewDuration"), [long_view]),
      formula("inverse_hits", [ScalarFormulaTerm.Constant(1.0), ScalarFormulaTerm.Reference("view_hits"), ScalarFormulaTerm.Divide]),
      measure("selected_paid", EntitiesAggregation.RowCount, [flag, timestamp, selected])
    ],
    order: order,
    limit: original.limit,
    compare_previous: Env.get("FIXTURE_COMPARE", "") == "yes"
  }
  compile_entities_options(project, window, source, journal, original.fields ++ [flag_field, timestamp_field, json_field], spec)
end
