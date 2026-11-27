from ArchetypeInput import ArchetypeInput, FieldKind
from Catalog.QueryCatalog import CatalogEntity
from Catalog.StorageHistory import EntityColumn
from EventVisibility import EventDeletionJournal, EventDeletions, EventVisibilitySnapshot
from Ir.AggregateIr import AggregateKind, decode_dashboard_query, resolve_series_ir
from Ir.BreakdownIr import breakdown_column, resolve_breakdown_ir, resolve_event_filters, resolve_predicates
from Ir.EntitiesIr import resolve_entity_measures
from Ir.ScalarIr import resolve_scalar_ir
from Kinds.Breakdown.Compiler import CompiledBreakdown, compile_breakdown_periods
from Kinds.Distribution.Compile import DistributionQuerySpec, compile_distribution_query
from Kinds.Entities.Entities import EntitiesSpec, EntitiesTarget, EntitySlot, compile_entities_options
from Kinds.Funnel.Compiler import FunnelEntityColumn, FunnelSpec, FunnelStep, FunnelStepSpec, compile_funnel_periods
from Kinds.Logs.ScopedLogs import ScopedLogOrder, compile_logs
from Kinds.Retention.Retention import RetentionEntityRef, RetentionQuerySpec, RetentionReturn, compile_retention_periods
from Kinds.Scalar.Scalar import ScalarScope, compile_scalar_relation
from Kinds.Series.Series import compile_series
from LogsInput import decode_saved_logs_query
from QueryRelation import ParserFieldEra, ReadFieldSlot, ReadFieldType, RelationSource, ResolvedReadField
from QueryTime import QueryTime

pub fn compile_candidate(input :: ArchetypeInput, payload :: Json) -> String!String do
  let now = 1_796_000_000_000_000_000
  let id = 19
  let journal = EventDeletionJournal { project_id: id, deletions: EventDeletions.ExcludeRecords([]) }
  let body = Json.encode(payload)
  if Json.as_string(Json.object_get(payload, "kind")?)? == "logs" do
    let query = decode_saved_logs_query(body, now)?
    let stmt = compile_logs(id, journal, query, ScopedLogOrder.History)?
    return Ok(stmt.sql)
  end
  let ir = decode_dashboard_query(body, now)?
  let timing :: QueryTime = ir.timing
  let window = timing.window
  let refs = ir.catalog_request
  let visibility = EventVisibilitySnapshot { project_id: id, pending: [], published: [], dirty: [] }
  let entries = for (offset, event) in List.enumerate(input.events) do
    (event.id, U64.parse("#{offset + 1}")?)
  end
  let identities = Map.from_list(entries)
  let ids = List.map(refs.events, fn event -> Map.get(identities, event) end)
  let source = if List.length(ids) == 0 do RelationSource.LogRows else RelationSource.EventRows(visibility, ids) end
  let template = U64.parse("123")?
  let fields = List.flat_map(input.events, fn(event) do
    for (offset, field) in List.enumerate(event.fields) when List.contains(refs.fields, field.id) do
      let kind = case field.kind do
        FieldKind.Integer -> ReadFieldType.IntegerField
        FieldKind.Decimal -> ReadFieldType.FloatField
        FieldKind.Text -> ReadFieldType.TextField
        FieldKind.Boolean -> ReadFieldType.BoolField
        FieldKind.Unsupported -> ReadFieldType.JsonField
      end
      ResolvedReadField { field_id: field.id, event_id: Map.get(identities, event.id), field_type: kind,
        eras: [ParserFieldEra { template_id: template, parser_version: 1, slot: ReadFieldSlot.FixedSlot(offset + 1) }] }
    end
  end)
  case ir.kind do
    AggregateKind.Series ->
      let series = resolve_series_ir(ir, fields, timing)?
      let stmt = compile_series(id, source, journal, fields, series)?
      Ok(stmt.sql)
    AggregateKind.Scalar ->
      let scalar = resolve_scalar_ir(ir, fields)?
      let stmt = compile_scalar_relation(ScalarScope { project_id: id, window: window, source: source,
        journal: journal, fields: fields }, scalar)?
      Ok(stmt.sql)
    AggregateKind.Breakdown(options) ->
      let breakdown = resolve_breakdown_ir(ir, options, fields)?
      let stmt :: CompiledBreakdown = compile_breakdown_periods(id, window, timing.compare_previous, source, journal, fields, breakdown)?
      Ok(stmt.statement.sql)
    AggregateKind.Distribution(selection) ->
      let spec = DistributionQuerySpec { field_id: selection.field_id, options: selection.options,
        filters: resolve_event_filters(ir, fields)?, compare_previous: timing.compare_previous }
      let (stmt, _) = compile_distribution_query(id, window, source, journal, fields, spec)?
      Ok(stmt.sql)
    AggregateKind.Entities(ranking) ->
      let spec = EntitiesSpec { entity: EntitiesTarget.Builtin(EntitySlot.Account), limit: ranking.limit,
        order: ranking.order, compare_previous: timing.compare_previous,
        filters: resolve_event_filters(ir, fields)?, measures: resolve_entity_measures(ir, fields)? }
      let stmt = compile_entities_options(id, window, source, journal, fields, spec)?
      Ok(stmt.sql)
    AggregateKind.Funnel(selection) ->
      let steps = for step in selection.steps do
        FunnelStepSpec { binding: FunnelStep { event_id: Map.get(identities, step.event),
          entity_id: "ent_User", entity_column: FunnelEntityColumn.Actor },
          where_filters: resolve_predicates(step.filters, fields)? }
      end
      let spec = FunnelSpec { window: selection.window, steps: steps,
        filters: resolve_event_filters(ir, fields)?, group_by: Option.map(List.find(ir.groups, fn _ -> true end), breakdown_column) }
      let (stmt, _) = compile_funnel_periods(id, window, source, journal, fields, spec, timing.compare_previous)?
      Ok(stmt.sql)
    AggregateKind.Retention(selection) ->
      let returning = case selection.return_events do
        Some(events) -> RetentionReturn.SelectedEvents(List.map(events, fn event -> Map.get(identities, event) end))
        None -> RetentionReturn.AnySourceEvent
      end
      let entity = RetentionEntityRef.Registered(CatalogEntity { id: "ent_User", column: EntityColumn.ActorColumn })
      let spec = RetentionQuerySpec { source_event_ids: ids, read_window: window, cohort_until_ns: window.until_ns,
        cohort_event_id: Map.get(identities, selection.cohort_event),
        cohort_filters: resolve_predicates(selection.cohort_filters, fields)?, return_events: returning,
        return_filters: resolve_predicates(selection.return_filters, fields)?, filters: resolve_event_filters(ir, fields)?,
        entity: entity, period: selection.period, periods_shown: selection.periods }
      let (stmt, _) = compile_retention_periods(id, visibility, journal, fields, spec, timing.compare_previous)?
      Ok(stmt.sql)
    _ -> Err("unexpected generated aggregate kind")
  end
end
