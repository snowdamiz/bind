from EventVisibility import EventDeletionJournal
from Kinds.Breakdown.Compiler import (
  BreakdownColumn, BreakdownComparison, BreakdownFilter, BreakdownPredicate, BreakdownValue
)
from Kinds.Funnel.Compiler import FunnelSpec, FunnelStep, FunnelStepSpec, compile_funnel_options
from QueryRelation import (
  ParserFieldEra, QueryWindow, ReadFieldSlot, ReadFieldType, RelationSource, ResolvedReadField,
  ScopedRelation
)

fn fields_for(steps :: List<FunnelStep>, other :: U64) -> List<ResolvedReadField>!String do
  let era = ParserFieldEra { template_id: U64.parse("15")?, parser_version: 1, slot: ReadFieldSlot.FixedSlot(1) }
  let next = %{era | parser_version: 2, slot: ReadFieldSlot.FixedSlot(2)}
  Ok([
    ResolvedReadField { field_id: "fld_Amount", event_id: List.get(steps, 0).event_id,
      field_type: ReadFieldType.IntegerField, eras: [era, next] },
    ResolvedReadField { field_id: "fld_Context", event_id: List.get(steps, 1).event_id,
      field_type: ReadFieldType.JsonField, eras: [%{era | slot: ReadFieldSlot.ExtraSlot}] },
    ResolvedReadField { field_id: "fld_Success", event_id: List.get(steps, 2).event_id,
      field_type: ReadFieldType.BoolField, eras: [era, next] },
    ResolvedReadField { field_id: "fld_Other", event_id: other,
      field_type: ReadFieldType.TextField, eras: [era] },
    ResolvedReadField { field_id: "fld_Plan", event_id: List.get(steps, 0).event_id,
      field_type: ReadFieldType.TextField, eras: [%{era | slot: ReadFieldSlot.ExtraSlot}, next] },
    ResolvedReadField { field_id: "fld_Score", event_id: List.get(steps, 0).event_id,
      field_type: ReadFieldType.FloatField,
      eras: [%{era | slot: ReadFieldSlot.ExtraSlot}, %{next | slot: ReadFieldSlot.ExtraSlot}] }
  ])
end

fn compare(column :: BreakdownColumn, op :: BreakdownComparison, value :: BreakdownValue) -> BreakdownFilter do
  BreakdownFilter { column: column, predicate: BreakdownPredicate.Compare(op, value) }
end

fn amount(minimum :: Int) -> BreakdownFilter do
  compare(BreakdownColumn.RegistryField("fld_Amount"), BreakdownComparison.Gte,
    BreakdownValue.IntegerValue(minimum))
end

fn fixture_spec(steps :: List<FunnelStep>) -> FunnelSpec do
  let filters = [
    compare(BreakdownColumn.Env, BreakdownComparison.Eq, BreakdownValue.TextValue("production")),
    BreakdownFilter { column: BreakdownColumn.Service, predicate: BreakdownPredicate.In([
      BreakdownValue.TextValue("api"), BreakdownValue.TextValue("api'\\&")]) },
    compare(BreakdownColumn.Severity, BreakdownComparison.Gte, BreakdownValue.IntegerValue(17))
  ]
  let step_filters = [
    [amount(1)],
    [BreakdownFilter { column: BreakdownColumn.RegistryField("fld_Context"),
      predicate: BreakdownPredicate.Contains("\"enabled\":true") }],
    [compare(BreakdownColumn.RegistryField("fld_Success"), BreakdownComparison.Eq,
      BreakdownValue.BoolValue(true))]
  ]
  let configured_steps = for (binding, where_filters) in List.zip(steps, step_filters) do
    FunnelStepSpec { binding: binding, where_filters: where_filters }
  end
  FunnelSpec {
    window: Env.get("FIXTURE_STEP_WINDOW", "1s"),
    steps: configured_steps,
    filters: filters,
    group_by: None
  }
end

pub fn fixture_options(project :: Int,
  window :: QueryWindow,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  steps :: List<FunnelStep>,
  other :: U64,
  variant :: String) -> ScopedRelation!String do
  let fields = fields_for(steps, other)?
  let group_by = case Env.get("FIXTURE_GROUP", "") do
    "" -> None
    "plan" -> Some(BreakdownColumn.RegistryField("fld_Plan"))
    "score" -> Some(BreakdownColumn.RegistryField("fld_Score"))
    "other" -> Some(BreakdownColumn.RegistryField("fld_Other"))
    "event" -> Some(BreakdownColumn.EventId)
    "template" -> Some(BreakdownColumn.TemplateId)
    "env" -> Some(BreakdownColumn.Env)
    "service" -> Some(BreakdownColumn.Service)
    "release" -> Some(BreakdownColumn.Release)
    "severity" -> Some(BreakdownColumn.Severity)
    _ -> return Err("unknown fixture group")
  end
  let selected = case group_by do
    Some(BreakdownColumn.RegistryField(id)) ->
      List.take(fields, 3) ++ List.filter(List.drop(fields, 3), fn field -> field.field_id == id end)
    _ -> List.take(fields, 3)
  end
  let spec = %{fixture_spec(steps) | group_by: group_by}
  case variant do
    "same-event" ->
      let first = List.head(spec.steps)
      let snapshot = case source do
        RelationSource.EventRows(visibility, _) -> visibility
        RelationSource.LogRows -> return Err("fixture requires an event source")
      end
      compile_funnel_options(project, window, RelationSource.EventRows(snapshot, [first.binding.event_id]),
        journal, List.take(fields, 1), %{spec | steps: [first, %{first | where_filters: [amount(2)]}]})
    "other-present" ->
      let condition = BreakdownFilter { column: BreakdownColumn.RegistryField("fld_Other"),
        predicate: BreakdownPredicate.Exists }
      compile_funnel_options(project, window, source, journal, fields, %{spec | filters: spec.filters ++ [condition]})
    "other-missing" ->
      let condition = BreakdownFilter { column: BreakdownColumn.RegistryField("fld_Other"),
        predicate: BreakdownPredicate.Missing }
      compile_funnel_options(project, window, source, journal, fields, %{spec | filters: spec.filters ++ [condition]})
    _ -> compile_funnel_options(project, window, source, journal, selected, spec)
  end
end

fn rejects(result :: ScopedRelation!String, expected :: String) -> Unit!String do
  case result do
    Err(actual) when String.contains(actual, expected) -> Ok(())
    Err(actual) -> Err("expected #{expected}, got #{actual}")
    Ok(_) -> Err("expected #{expected}, query compiled")
  end
end

pub fn check_options(window :: QueryWindow, source :: RelationSource, journal :: EventDeletionJournal,
  steps :: List<FunnelStep>, other :: U64) -> Unit!String do
  let fields = List.take(fields_for(steps, other)?, 3)
  let spec = fixture_spec(steps)
  let first = List.head(spec.steps)
  let compile = fn query -> compile_funnel_options(1, window, source, journal, fields, query) end
  rejects(compile(%{spec | window: "0s"}), "positive duration")?
  rejects(compile(%{spec | window: "9223372037s"}), "nanosecond range")?
  let unresolved = %{spec | group_by: Some(BreakdownColumn.RegistryField("fld_Unresolved"))}
  rejects(compile(unresolved), "funnel breakdown requires an authorized registry field")?
  let many_steps = for _index in 0..11 do first end
  rejects(compile(%{spec | steps: many_steps}), "2 to 10 ordered steps")?
  let boundary = compile(%{spec | steps: List.take(many_steps, 10)})?
  let grouped_boundary = compile(%{spec | steps: List.take(many_steps, 10), group_by: Some(BreakdownColumn.Env)})?
  if List.length(boundary.parameters) != 27 || List.length(grouped_boundary.parameters) != 27 do
    return Err("wrong parameter count for a ten-step funnel")
  end
  let too_many_global = for _index in 0..33 do List.head(spec.filters) end
  rejects(compile(%{spec | filters: too_many_global}), "up to 32 filters")?
  let too_many_step = for _index in 0..17 do amount(1) end
  let tail = List.drop(spec.steps, 1)
  rejects(compile(%{spec | steps: [%{first | where_filters: too_many_step}] ++ tail}), "up to 16 where filters")?
  let middle = List.head(tail)
  let missing = BreakdownFilter { column: BreakdownColumn.RegistryField("fld_Context"),
    predicate: BreakdownPredicate.Missing }
  rejects(compile(%{spec | steps: [%{first | where_filters: [missing]}] ++ tail}), "belongs to a different event")?
  let unknown = %{missing | column: BreakdownColumn.RegistryField("fld_Unresolved")}
  rejects(compile(%{spec | filters: [unknown]}), "authorized registry field")?
  let wrong_type = compare(BreakdownColumn.RegistryField("fld_Amount"), BreakdownComparison.Eq,
    BreakdownValue.TextValue("1"))
  rejects(compile(%{spec | steps: [%{first | where_filters: [wrong_type]}, middle]}), "match the resolved column type")?
  let identity = %{missing | column: BreakdownColumn.EventId}
  rejects(compile(%{spec | filters: [identity]}), "authorized funnel source")?
  let foreign = U64.parse("404")?
  rejects(compile(%{spec | steps: [%{first | binding: %{first.binding | event_id: foreign}}, middle]}),
    "outside the authorized source")?
  let field = List.head(fields)
  rejects(compile_funnel_options(1, window, source, journal, [%{field | event_id: foreign}], spec),
    "field is outside the authorized source")?
  let grouped = %{spec | group_by: Some(BreakdownColumn.RegistryField(field.field_id))}
  rejects(compile_funnel_options(1, window, source, journal, [%{field | event_id: foreign}], grouped),
    "field is outside the authorized source")?
  rejects(compile_funnel_options(1, window, source, %{journal | project_id: 2}, fields, spec),
    "same authorized project")?
  Ok(())
end
