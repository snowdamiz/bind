from Catalog.QueryCatalog import CatalogEntity
from Catalog.StorageHistory import EntityColumn
from EventVisibility import (
  EventDeletionJournal,
  EventDeletions,
  EventIdentity,
  EventVisibilitySnapshot,
  PublishedEventMember
)
from Kinds.Breakdown.Compiler import (
  BreakdownColumn,
  BreakdownComparison,
  BreakdownFilter,
  BreakdownPredicate,
  BreakdownValue
)
from Kinds.Retention.Retention import (
  RetentionEntity,
  RetentionEntityRef,
  RetentionPeriod,
  RetentionQuery,
  RetentionQuerySpec,
  RetentionReturn,
  compile_retention,
  compile_retention_query
)
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import ParserFieldEra, QueryWindow, ReadFieldSlot, ReadFieldType, ResolvedReadField, ScopedRelation

fn identity(version :: Int, generation :: Int, seq :: String) -> EventIdentity!String do
  let template = U64.parse("998")?
  let record = U64.parse(seq)?
  Ok(EventIdentity {
    template_id: template,
    parser_version: version,
    generation: generation,
    rec_seq: record
  })
end

fn compile_options(project :: Int,
  visibility :: EventVisibilitySnapshot,
  journal :: EventDeletionJournal,
  base :: RetentionQuery,
  mode :: String) -> ScopedRelation!String do
  let anchor = U64.parse("101")?
  let returning = U64.parse("102")?
  let other = U64.parse("103")?
  let outside = U64.parse("104")?
  let template = U64.parse("998")?
  let score = ResolvedReadField {
    field_id: "fld_RetentionScore",
    event_id: anchor,
    field_type: ReadFieldType.IntegerField,
    eras: [
      ParserFieldEra { template_id: template, parser_version: 1, slot: ReadFieldSlot.FixedSlot(1) },
      ParserFieldEra { template_id: template, parser_version: 2, slot: ReadFieldSlot.FixedSlot(2) }
    ]
  }
  let metadata = ResolvedReadField {
    field_id: "fld_ReturnMetadata",
    event_id: returning,
    field_type: ReadFieldType.JsonField,
    eras: [ParserFieldEra { template_id: template, parser_version: 1, slot: ReadFieldSlot.ExtraSlot }]
  }
  let environment = BreakdownFilter {
    column: BreakdownColumn.Env,
    predicate: BreakdownPredicate.In([BreakdownValue.TextValue("production")])
  }
  let qualification = BreakdownFilter {
    column: BreakdownColumn.RegistryField(score.field_id),
    predicate: BreakdownPredicate.Compare(BreakdownComparison.Gte, BreakdownValue.IntegerValue(10))
  }
  let service_filter = BreakdownFilter {
    column: BreakdownColumn.Service,
    predicate: BreakdownPredicate.Contains("core")
  }
  let completion = BreakdownFilter {
    column: BreakdownColumn.RegistryField(metadata.field_id),
    predicate: BreakdownPredicate.Contains("\"ok\":true")
  }
  let spec = RetentionQuerySpec {
    source_event_ids: [anchor, returning, other],
    read_window: base.read_window,
    cohort_until_ns: base.cohort_until_ns,
    cohort_event_id: anchor,
    cohort_filters: [qualification],
    return_events: RetentionReturn.SelectedEvents([returning, other]),
    return_filters: [service_filter],
    filters: [environment],
    entity: RetentionEntityRef.Builtin(base.entity),
    period: base.period,
    periods_shown: base.periods_shown
  }
  let query = case mode do
    "any" -> %{spec | return_events: RetentionReturn.AnySourceEvent}
    "where-only" -> %{spec | return_events: RetentionReturn.AnySourceEvent,
      return_filters: [service_filter, completion]}
    "single" -> %{spec | return_events: RetentionReturn.SelectedEvents([returning])}
    "registered" -> %{spec | entity: RetentionEntityRef.Registered(CatalogEntity {
      id: "ent_Workspace",
      column: EntityColumn.AccountColumn
    })}
    "cohort-outside" -> %{spec | cohort_event_id: outside}
    "return-outside" -> %{spec | return_events: RetentionReturn.SelectedEvents([returning, outside])}
    "duplicate-return" -> %{spec | return_events: RetentionReturn.SelectedEvents([returning, returning])}
    "empty-return" -> %{spec | return_events: RetentionReturn.SelectedEvents([])}
    "wrong-cohort-field" -> %{spec | cohort_filters: [completion]}
    "wrong-return-field" -> %{spec | return_filters: [qualification]}
    "wrong-filter-type" -> %{spec | cohort_filters: [%{qualification |
      predicate: BreakdownPredicate.Compare(BreakdownComparison.Eq, BreakdownValue.TextValue("ten"))
    }]}
    _ -> spec
  end
  compile_retention_query(project, visibility, journal, [score, metadata], query)
end

fn check() -> Unit!String do
  let project = Env.get_int("RET_PROJECT", 1)
  let published = [
    PublishedEventMember { current: identity(2, 7, "47")?, prior: Some(identity(1, 0, "47")?) },
    PublishedEventMember { current: identity(2, 7, "48")?, prior: Some(identity(1, 0, "48")?) }
  ]
  let mode = Env.get("RET_OPTIONS", "")
  let published_members = if mode == "" do
    published
  else
    published ++ [
      PublishedEventMember { current: identity(2, 7, "58")?, prior: Some(identity(1, 0, "58")?) },
      PublishedEventMember { current: identity(2, 7, "59")?, prior: Some(identity(1, 0, "59")?) }
    ]
  end
  let pending_members = if mode == "" do
    ["50", "51"]
  else
    ["60", "61"]
  end
  let (pending, members) = case Env.get("RET_VISIBILITY", "pending") do
    "published" -> ([],
      published_members ++ (for seq in pending_members do
        PublishedEventMember { current: identity(2, 9, seq)?, prior: None }
      end))
    "other" -> ([], [])
    _ -> ([9], published_members)
  end
  let visibility = EventVisibilitySnapshot {
    project_id: Env.get_int("RET_VISIBILITY_PROJECT", project),
    pending: pending,
    published: members,
    dirty: []
  }
  let deletions = case Env.get("RET_DELETION", "journal") do
    "project" -> EventDeletions.ProjectDeleted
    "none" -> EventDeletions.ExcludeRecords([])
    _ ->
      let ids = if mode == "" do ["42", "43"] else ["62", "63"] end
      let records = for id in ids do U64.parse(id)? end
      EventDeletions.ExcludeRecords(records)
  end
  let journal = EventDeletionJournal {
    project_id: Env.get_int("RET_JOURNAL_PROJECT", project),
    deletions: deletions
  }
  let period = case Env.get("RET_PERIOD", "day") do
    "hour" -> RetentionPeriod.Hour
    "month" -> RetentionPeriod.Month
    "week" -> RetentionPeriod.Week
    _ -> RetentionPeriod.Day
  end
  let entity = case Env.get("RET_ENTITY", "actor") do
    "account" -> RetentionEntity.Account
    _ -> RetentionEntity.Actor
  end
  let query = RetentionQuery {
    read_window: QueryWindow {
      from_ns: Env.get_int("RET_FROM_NS", 0),
      until_ns: Env.get_int("RET_UNTIL_NS", 0)
    },
    cohort_until_ns: Env.get_int("RET_COHORT_UNTIL_NS", 0),
    anchor_event_id: U64.parse("9007199254740995")?,
    return_event_id: U64.parse(Env.get("RET_RETURN_EVENT", "18446744073709551615"))?,
    entity: entity,
    period: period,
    periods_shown: Env.get_int("RET_PERIODS", 7)
  }
  let compiled = if mode == "" do
    compile_retention(project, visibility, journal, query)?
  else
    compile_options(project, visibility, journal, query, mode)?
  end
  if Env.get("RET_EMIT_SQL", "") == "1" do
    println(String.trim(compiled.sql))
    println("-- parameters")
    for parameter in compiled.parameters do
      println("#{parameter.name}=#{parameter.value}")
    end
    return Ok(())
  end
  let reader = ClickHouseLogReader {
    endpoint: Env.get("RET_ENDPOINT", ""),
    user: "bind_retention_fixture",
    password: ""
  }
  let request = List.reduce(compiled.parameters,
    scoped_log_request(reader, compiled.project_id, 10000, 8192),
    fn request, parameter -> Http.query(request, parameter.name, parameter.value) end)
  let response = Http.send(Http.body(request, compiled.sql <> " FORMAT TabSeparatedRaw"))?
  if response.status != 200 do
    return Err("ClickHouse rejected compiled retention: #{response.body}")
  end
  print(response.body)
  Ok(())
end

fn main() do
  case check() do
    Ok(()) -> ()
    Err(message) -> panic(message)
  end
end
