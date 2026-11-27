from EventVisibility import (
  EventDeletions,
  EventDeletionJournal,
  EventIdentity,
  EventVisibilitySnapshot,
  PublishedEventMember
)
from Kinds.EntityTimeline.Compiler import (
  TimelineEntity,
  EntityTimeline,
  TimelineColumn,
  TimelineComparison,
  TimelineCursor,
  TimelineFilter,
  TimelineValue,
  compile_entity_timeline
)
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import (
  ParserFieldEra,
  QueryWindow,
  ReadFieldSlot,
  ReadFieldType,
  ResolvedReadField,
  ScopedRelation
)

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(error) ->
      panic(error)
      require(result)
  end
end

fn expect_error(result :: ScopedRelation!String, expected :: String) do
  case result do
    Ok(_) -> panic("expected compiler error: #{expected}")
    Err(error) ->
      if !String.contains(error, expected) do
        panic("expected #{expected}, got #{error}")
      end
  end
end

fn seq(offset :: Int) -> U64 do
  let digits = if offset < 10 do
    "0#{offset}"
  else
    "#{offset}"
  end
  require(U64.parse("184467440737095516#{digits}"))
end

fn event_a() -> U64 do
  require(U64.parse("9007199254740993"))
end

fn template() -> U64 do
  require(U64.parse("9223372036854775807"))
end

fn field(id :: String, kind :: ReadFieldType, slot :: ReadFieldSlot) -> ResolvedReadField do
  ResolvedReadField {
    field_id: id,
    event_id: event_a(),
    field_type: kind,
    eras: [ParserFieldEra { template_id: template(), parser_version: 1, slot: slot }]
  }
end

fn base_timeline() -> EntityTimeline do
  let amount = field("fld_amount", ReadFieldType.IntegerField, ReadFieldSlot.FixedSlot(1))
  let overflow = ParserFieldEra {
    template_id: template(),
    parser_version: 2,
    slot: ReadFieldSlot.ExtraSlot
  }
  EntityTimeline {
    entity: TimelineEntity.Actor("user'\\\t\n雪--"),
    fields: [%{amount | eras: amount.eras ++ [overflow]}],
    filters: [],
    page_after: None,
    page_before: None,
    limit: 10
  }
end

fn compile(project :: Int,
  start :: Int,
  timeline :: EntityTimeline,
  deletions :: EventDeletions) -> ScopedRelation!String do
  let previous = EventIdentity {
    template_id: template(),
    parser_version: 1,
    generation: 0,
    rec_seq: seq(11)
  }
  let published = if project == 1 do
    [
      PublishedEventMember {
        current: %{previous | parser_version: 2, generation: 7},
        prior: Some(previous)
      }
    ]
  else
    []
  end
  let snapshot = EventVisibilitySnapshot {
    project_id: project,
    pending: [8],
    published: published,
    dirty: []
  }
  let journal = EventDeletionJournal { project_id: project, deletions: deletions }
  let window = QueryWindow { from_ns: start * 1000000 + 1, until_ns: (start + 3) * 1000000 }
  compile_entity_timeline(project,
    window,
    snapshot,
    [event_a(), require(U64.parse("9007199254740995"))],
    journal,
    timeline)
end

fn cursor(start :: Int, offset :: Int) -> Option<TimelineCursor> do
  Some(TimelineCursor { ts_ms: start, rec_seq: seq(offset) })
end

fn golden(timeline :: EntityTimeline, deletions :: EventDeletions) do
  let filters = [
    TimelineFilter.Contains(TimelineColumn.Service, "api\\"),
    TimelineFilter.In(TimelineColumn.Severity,
      [TimelineValue.Integer(9), TimelineValue.Integer(17)]),
    TimelineFilter.Compare(TimelineColumn.RegistryField("fld_amount"),
      TimelineComparison.Gte,
      TimelineValue.Integer(-19))
  ]
  let statement = require(compile(1,
    1000,
    %{timeline |
      filters: filters,
      page_after: cursor(1001, 10),
      page_before: cursor(1002, 3),
      limit: 2
    },
    deletions))
  println(String.trim(statement.sql))
  println("---")
  for parameter in statement.parameters do
    println("#{parameter.name}=#{parameter.value}")
  end
  ()
end

fn execute(reader :: ClickHouseLogReader, label :: String, statement :: ScopedRelation) do
  let request = List.reduce(statement.parameters,
    scoped_log_request(reader, statement.project_id, 10000, 65536),
    fn request, parameter -> Http.query(request, parameter.name, parameter.value) end)
  let response = require(Http.send(Http.body(request, statement.sql <> "\nFORMAT JSONEachRow")))
  if response.status != 200 do
    panic("timeline #{label} failed: #{response.body}")
  end
  println(label)
  print(response.body)
end

fn exercise(timeline :: EntityTimeline, deletions :: EventDeletions) do
  let reader = ClickHouseLogReader {
    endpoint: Env.get("FIXTURE_CLICKHOUSE", ""),
    user: "fixture_timeline",
    password: ""
  }
  let start = Env.get_int("FIXTURE_START_MS", 0)
  execute(reader, "all", require(compile(1, start, timeline, deletions)))
  execute(reader, "first", require(compile(1, start, %{timeline | limit: 1}, deletions)))
  execute(reader,
    "next",
    require(compile(1,
      start,
      %{timeline | page_after: cursor(start + 1, 10), page_before: cursor(start + 2, 3)},
      deletions)))
  execute(reader,
    "last",
    require(compile(1, start, %{timeline | page_after: cursor(start + 1, 12)}, deletions)))
  execute(reader, "second_tenant", require(compile(2, start, timeline, deletions)))
  execute(reader,
    "deleted_project",
    require(compile(1, start, timeline, EventDeletions.ProjectDeleted)))
  execute(reader,
    "account",
    require(compile(1,
      start,
      %{timeline | entity: TimelineEntity.Account("user'\\\t\n雪--")},
      deletions)))
  let amount = TimelineColumn.RegistryField("fld_amount")
  let filters = [
    TimelineFilter.Exists(amount),
    TimelineFilter.In(amount, [TimelineValue.Integer(9), TimelineValue.Integer(-19)]),
    TimelineFilter.Contains(TimelineColumn.Service, "api\\"),
    TimelineFilter.Compare(TimelineColumn.Release,
      TimelineComparison.Ne,
      TimelineValue.Text("prior"))
  ]
  execute(reader, "filters", require(compile(1, start, %{timeline | filters: filters}, deletions)))
  let blank_release = TimelineFilter.Compare(TimelineColumn.Release,
    TimelineComparison.Eq,
    TimelineValue.Text(""))
  execute(reader,
    "empty_text",
    require(compile(1, start, %{timeline | filters: [blank_release]}, deletions)))
  let fields = timeline.fields
    ++ [
      field("fld_ratio", ReadFieldType.FloatField, ReadFieldSlot.FixedSlot(1)),
      field("fld_confirmed", ReadFieldType.BoolField, ReadFieldSlot.FixedSlot(1)),
      field("fld_recorded_at", ReadFieldType.TimestampField, ReadFieldSlot.FixedSlot(1)),
      field("fld_payload", ReadFieldType.JsonField, ReadFieldSlot.ExtraSlot)
    ]
  let typed = [
    TimelineFilter.Compare(TimelineColumn.Severity,
      TimelineComparison.Gte,
      TimelineValue.Integer(17)),
    TimelineFilter.Compare(TimelineColumn.RegistryField("fld_ratio"),
      TimelineComparison.Lt,
      TimelineValue.Number(2.75)),
    TimelineFilter.Compare(TimelineColumn.RegistryField("fld_confirmed"),
      TimelineComparison.Eq,
      TimelineValue.Boolean(true)),
    TimelineFilter.Compare(TimelineColumn.RegistryField("fld_recorded_at"),
      TimelineComparison.Lte,
      TimelineValue.TimestampMillis(start + 1)),
    TimelineFilter.Compare(TimelineColumn.RegistryField("fld_payload"),
      TimelineComparison.Eq,
      TimelineValue.Text("{\"ok\":true}"))
  ]
  execute(reader,
    "typed_filters",
    require(compile(1, start, %{timeline | fields: fields, filters: typed}, deletions)))
end

fn reject_invalid(timeline :: EntityTimeline, deletions :: EventDeletions) do
  let invalid_field = TimelineFilter.Exists(TimelineColumn.RegistryField("actor) OR 1=1 --"))
  let wrong_type = TimelineFilter.Compare(TimelineColumn.RegistryField("fld_amount"),
    TimelineComparison.Eq,
    TimelineValue.Text("9"))
  let invalid_severity = TimelineFilter.Compare(TimelineColumn.Severity,
    TimelineComparison.Gt,
    TimelineValue.Integer(256))
  let invalid_contains = TimelineFilter.Contains(TimelineColumn.Severity, "2")
  let empty_in = TimelineFilter.In(TimelineColumn.Env, [])
  expect_error(compile(1, 1000, %{timeline | entity: TimelineEntity.Actor("")}, deletions),
    "entity value is required")
  expect_error(compile(1, 1000, %{timeline | limit: 10001}, deletions), "timeline limit")
  expect_error(compile(1,
      1000,
      %{timeline | fields: timeline.fields ++ timeline.fields},
      deletions),
    "field IDs must be unique")
  expect_error(compile(1, 1000, %{timeline | filters: [invalid_field]}, deletions),
    "resolved registry projection")
  expect_error(compile(1, 1000, %{timeline | filters: [wrong_type]}, deletions), "does not match")
  expect_error(compile(1, 1000, %{timeline | filters: [invalid_severity]}, deletions),
    "severity is outside UInt8")
  expect_error(compile(1, 1000, %{timeline | filters: [invalid_contains]}, deletions),
    "contains requires a text column")
  expect_error(compile(1, 1000, %{timeline | filters: [empty_in]}, deletions), "1 to 16 values")
  let snapshot = EventVisibilitySnapshot { project_id: 1, pending: [], published: [], dirty: [] }
  let journal = EventDeletionJournal { project_id: 2, deletions: deletions }
  let window = QueryWindow { from_ns: 1, until_ns: 2000000 }
  expect_error(compile_entity_timeline(1, window, snapshot, [event_a()], journal, timeline),
    "same authorized project")
  expect_error(compile_entity_timeline(2, window, snapshot, [event_a()], journal, timeline),
    "authorized project")
  expect_error(compile_entity_timeline(1,
      window,
      snapshot,
      [seq(0)],
      %{journal | project_id: 1},
      timeline),
    "outside the selected event source")
  println("PASS compiler rejection cases")
end

fn main() do
  let timeline = base_timeline()
  let deletions = EventDeletions.ExcludeRecords([seq(6)])
  case Env.get("FIXTURE_MODE", "") do
    "golden" -> golden(timeline, deletions)
    "reject" -> reject_invalid(timeline, deletions)
    _ -> exercise(timeline, deletions)
  end
end
