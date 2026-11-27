from EventVisibility import (
  EventDeletionJournal,
  EventDeletions,
  EventIdentity,
  EventVisibilitySnapshot,
  PublishedEventMember
)
from Events import ClickHouseEventReader
from Kinds.Breakdown.Compiler import BreakdownColumn, BreakdownComparison, BreakdownFilter, BreakdownPredicate, BreakdownValue
from QueryRelation import QueryWindow, ParserFieldEra, ReadFieldSlot, ReadFieldType, RelationSource, ResolvedReadField
from Kinds.Rows.Rows import (
  EventRow,
  RowsColumn,
  RowsColumnValue,
  RowsCursor,
  RowsDirection,
  RowsPage,
  RowsQuery,
  RowsScope,
  RowsSelection,
  RowsSelectionColumn,
  RowsSelectionScope,
  RowsValue,
  compile_rows,
  compile_rows_selection,
  read_rows
)

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(error) ->
      panic(error)
      require(result)
  end
end

fn check(condition :: Bool, message :: String) do
  if !condition do
    panic(message)
  end
end

fn id(value :: String) -> U64 do
  require(U64.parse(value))
end

fn event_id() -> U64 do
  id("18446744073709551614")
end

fn template_id() -> U64 do
  id("18446744073709551615")
end

fn scope(project :: Int, base :: Int, cutover :: Bool) -> RowsScope do
  let old = EventIdentity {
    template_id: template_id(), parser_version: 1, generation: 0, rec_seq: id("11")
  }
  let member = PublishedEventMember {
    current: %{old | parser_version: 2, generation: 7}, prior: Some(old)
  }
  let pending = if cutover do [8] else [7, 8] end
  let published = if cutover do [member] else [] end
  RowsScope {
    project_id: project,
    window: QueryWindow { from_ns: base + 1, until_ns: base + 5000000 },
    visibility: EventVisibilitySnapshot {
      project_id: project, pending: pending, published: published, dirty: []
    },
    event_ids: [event_id(), id("9007199254740993")],
    journal: EventDeletionJournal {
      project_id: project, deletions: EventDeletions.ExcludeRecords([id("99")])
    }
  }
end

fn field(name :: String, kind :: ReadFieldType, slot :: ReadFieldSlot) -> ResolvedReadField do
  ResolvedReadField {
    field_id: name, event_id: event_id(), field_type: kind,
    eras: [
      ParserFieldEra { template_id: template_id(), parser_version: 1, slot: slot },
      ParserFieldEra { template_id: template_id(), parser_version: 2, slot: ReadFieldSlot.ExtraSlot }
    ]
  }
end

fn query() -> RowsQuery do
  let fixed = ReadFieldSlot.FixedSlot(1)
  RowsQuery {
    columns: [RowsColumn.Env, RowsColumn.Template, RowsColumn.Severity],
    fields: [
      field("fld_amount", ReadFieldType.IntegerField, fixed),
      field("fld_text", ReadFieldType.TextField, fixed),
      field("fld_ratio", ReadFieldType.FloatField, fixed),
      field("fld_active", ReadFieldType.BoolField, fixed),
      field("fld_when", ReadFieldType.TimestampField, fixed),
      field("fld_meta", ReadFieldType.JsonField, ReadFieldSlot.ExtraSlot)
    ],
    limit: 2,
    page_after: None
  }
end

fn rejected(scope :: RowsScope, query :: RowsQuery, expected :: String) do
  case compile_rows(scope, query) do
    Err(error) -> check(error == expected, "unexpected compiler error: #{error}")
    Ok(_) -> panic("invalid rows query compiled")
  end
end

fn golden(fixture :: String) do
  let base = 1735689600000000000
  let source = scope(101, base, true)
  let query = %{query() | fields: List.take(query().fields, 1)}
  let first = require(compile_rows(source, query))
  let anchor = RowsCursor { ts_ns: base + 3000000, rec_seq: template_id() }
  let second = require(compile_rows(source, %{query | page_after: Some(anchor)}))
  check(first.project_id == 101 && second.project_id == 101, "wrong scoped project")
  check(String.trim(first.sql) == String.trim(require(File.read("#{fixture}/first.sql"))),
    "first-page SQL changed:\n#{first.sql}")
  check(String.trim(second.sql) == String.trim(require(File.read("#{fixture}/next.sql"))),
    "next-page SQL changed:\n#{second.sql}")
  let read_bounds = ["param_read_from=1735689600001", "param_read_until=1735689600005"]
  let first_params = List.map(first.parameters, fn p -> "#{p.name}=#{p.value}" end)
  let second_params = List.map(second.parameters, fn p -> "#{p.name}=#{p.value}" end)
  check(first_params == read_bounds ++ ["param_rows_fetch_limit=3"], "wrong first-page bindings")
  check(second_params == read_bounds ++ [
    "param_rows_after_ms=1735689600003",
    "param_rows_after_seq=18446744073709551615",
    "param_rows_fetch_limit=3"
  ], "wrong next-page bindings")
  let selection_scope = RowsSelectionScope {
    project_id: source.project_id, window: source.window,
    source: RelationSource.EventRows(source.visibility, source.event_ids),
    journal: source.journal, fields: query.fields,
    event_refs: [("evt_Test", event_id()), ("evt_Other", id("9007199254740993"))]
  }
  let amount = RowsSelectionColumn.Registry("fld_amount")
  let selection = RowsSelection {
    columns: [RowsSelectionColumn.Time, RowsSelectionColumn.Event, amount],
    sort: amount, direction: RowsDirection.Ascending, limit: 10000
  }
  let filter = BreakdownFilter {
    column: BreakdownColumn.Severity,
    predicate: BreakdownPredicate.Compare(BreakdownComparison.Gte, BreakdownValue.IntegerValue(17))
  }
  let dashboard = require(compile_rows_selection(selection_scope, selection, [filter]))
  check(String.trim(dashboard.sql) == String.trim(require(File.read("#{fixture}/selection.sql"))),
    "dashboard selection SQL changed:\n#{dashboard.sql}")
  check(List.map(dashboard.parameters, fn p -> "#{p.name}=#{p.value}" end) == read_bounds ++ [
    "param_rows_filter_0=17", "param_rows_event_0=evt_Test", "param_rows_event_1=evt_Other", "param_rows_limit=10000"
  ], "wrong dashboard rows bindings")
  let narrow = require(compile_rows(source, %{query | columns: [], fields: []}))
  check(List.head(String.split(narrow.sql, "\n")) ==
    "SELECT toString(toUnixTimestamp64Nano(r.ts)) AS ts_ns, toString(r.rec_seq) AS rec_seq, toString(r.event_id) AS event_id",
    "unrequested column was projected")
  rejected(source, %{query | limit: 0}, "rows page limit must be between 1 and 200")
  rejected(source, %{query | limit: 201}, "rows page limit must be between 1 and 200")
  rejected(source, %{query | columns: [RowsColumn.Env, RowsColumn.Env]}, "rows columns must be distinct")
  let cursor_error = "rows cursor requires a millisecond-aligned timestamp in the query window"
  rejected(source, %{query | page_after: Some(%{anchor | ts_ns: anchor.ts_ns + 1})}, cursor_error)
  rejected(source, %{query | page_after: Some(%{anchor | ts_ns: source.window.until_ns})}, cursor_error)
  rejected(%{source | project_id: 202}, query,
    "query and deletion journal require the same authorized project")
  rejected(%{source | event_ids: [id("9007199254740993")]}, query,
    "registry field is outside the selected event source")
  println("PASS: first, next, and dashboard golden SQL, typed bindings, narrow projection, compiler rejections")
end

fn sequences(page :: RowsPage) -> List<String> do
  List.map(page.rows, fn row -> U64.to_string(row.cursor.rec_seq) end)
end

fn cursor(page :: RowsPage) -> RowsCursor do
  require(Option.ok_or(page.next_cursor, "expected a continuation cursor"))
end

fn at_end(page :: RowsPage) -> Bool do
  case page.next_cursor do
    None -> true
    Some(_) -> false
  end
end

fn environment(row :: EventRow) -> String do
  case List.head(row.columns) do
    RowsColumnValue.EnvValue(value) -> value
    _ -> panic("expected selected environment")
  end
end

fn integer_text(row :: EventRow) -> String do
  case List.head(row.fields).value do
    Some(RowsValue.IntegerValue(value)) -> "#{value}"
    _ -> panic("expected selected Int64")
  end
end

fn check_fixed_values(row :: EventRow) do
  let columns = row.columns
  let fields = row.fields
  check(U64.to_string(row.event_id) == "18446744073709551614", "lost the event ID")
  case (List.get(columns, 1), List.get(columns, 2)) do
    (RowsColumnValue.TemplateValue(template), RowsColumnValue.SeverityValue(severity)) ->
      check(U64.to_string(template) == "18446744073709551615" && severity == 255, "wrong built-in values")
    _ -> panic("wrong built-in types")
  end
  check(List.map(fields, fn item -> item.alias_name end) == ["f0", "f1", "f2", "f3", "f4", "f5"],
    "wrong registry aliases or unexpected registry fields")
  check(List.head(fields).field_id == "fld_amount" && integer_text(row) == "9223372036854775807",
    "lost the fixed-slot Int64")
  case (List.get(fields, 1).value, List.get(fields, 2).value, List.get(fields, 3).value) do
    (Some(RowsValue.TextValue(text)), Some(RowsValue.FloatValue(ratio)), Some(RowsValue.BoolValue(active))) ->
      check(text == "quotes ' and \\ and café" && ratio == 1.25 && !active, "wrong fixed-slot values")
    _ -> panic("wrong fixed-slot types")
  end
  case (List.get(fields, 4).value, List.get(fields, 5).value) do
    (Some(RowsValue.TimestampMillis(stamp)), Some(RowsValue.JsonText(meta))) ->
      check(stamp == -1 && meta == "{\"number\":18446744073709551615}", "lost timestamp or JSON precision")
    _ -> panic("wrong timestamp or JSON type")
  end
end

fn check_nulls(row :: EventRow) do
  let present = List.filter(row.fields, fn field ->
    case field.value do
      Some(_) -> true
      None -> false
    end
  end)
  check(List.length(row.fields) == 6 && List.length(present) == 0, "unexpected registry slot value")
end

fn live(reader :: ClickHouseEventReader, base :: Int) do
  let before = scope(101, base, false)
  let source = scope(101, base, true)
  let query = query()
  let old = require(read_rows(reader, before, query))
  check(sequences(old) == ["11", "18446744073709551615"]
    && environment(List.head(old.rows)) == "superseded", "pending replacement was visible")
  let first = require(read_rows(reader, source, query))
  check(sequences(first) == ["11", "18446744073709551615"]
    && environment(List.head(first.rows)) == "published", "superseded or removed event was visible")
  check(integer_text(List.head(first.rows)) == "-9223372036854775808", "lost the overflow Int64")
  let first_after = cursor(first)
  check(first_after.ts_ns == base + 3000000
    && U64.to_string(first_after.rec_seq) == "18446744073709551615", "lost exact cursor precision")
  check_fixed_values(List.last(first.rows))
  let second = require(read_rows(reader, source, %{query | page_after: Some(first_after)}))
  check(sequences(second) == ["18446744073709551614", "19"], "second page skipped or repeated a row")
  check(U64.to_string(List.head(second.rows).event_id) == "9007199254740993", "wrong second event type")
  check_nulls(List.head(second.rows))
  check_nulls(List.last(second.rows))
  let last = require(read_rows(reader, source, %{query | page_after: Some(cursor(second))}))
  check(sequences(last) == ["9"] && at_end(last), "wrong final page")
  case List.get(List.head(last.rows).fields, 1).value do
    Some(RowsValue.TextValue(text)) -> check(text == "", "wrong empty fixed slot")
    _ -> panic("lost the stored empty fixed slot")
  end
  println("PASS: cutover, pending/orphan/superseded visibility, typed aliases, exact 64-bit values, and tied keysets")

  let foreign = require(read_rows(reader, scope(202, base, false), query))
  check(sequences(foreign) == ["71"] && environment(List.head(foreign.rows)) == "tenant-202"
    && at_end(foreign), "wrong second tenant page")
  let journal_clear = %{source.journal | deletions: EventDeletions.ExcludeRecords([])}
  let clear = require(read_rows(reader, %{source | journal: journal_clear}, query))
  check(sequences(clear) == ["99", "11"], "record deletion control did not expose the removed row")
  let journal_deleted = %{source.journal | deletions: EventDeletions.ProjectDeleted}
  let deleted = require(read_rows(reader, %{source | journal: journal_deleted}, query))
  check(sequences(deleted) == [] && at_end(deleted), "deleted project returned records")
  let narrow = require(read_rows(reader, source, %{query | columns: [], fields: [], limit: 5}))
  check(List.length(narrow.rows) == 5 && at_end(narrow)
    && List.head(narrow.rows).columns == [] && List.head(narrow.rows).fields == [], "unexpected narrow page")
  println("PASS: both tenants, record and whole-project deletion, half-open range, and unrequested fields absent")

  let cap_window = QueryWindow { from_ns: base + 6000000, until_ns: base + 7000000 }
  let cap_source = %{source | window: cap_window}
  let cap_query = %{query | columns: [], fields: [], limit: 200}
  let cap = require(read_rows(reader, cap_source, cap_query))
  check(List.length(cap.rows) == 200 && U64.to_string(List.head(cap.rows).cursor.rec_seq) == "1200",
    "page cap did not return the newest 200 rows")
  let rest = require(read_rows(reader, cap_source, %{cap_query | page_after: Some(cursor(cap))}))
  check(sequences(rest) == ["1000"] && at_end(rest), "page cap lost the final row")
  println("PASS: maximum page has 200 rows and continues to the final row")
end

fn main() do
  let endpoint = Env.get("FIXTURE_CLICKHOUSE", "")
  if endpoint == "" do
    golden(Env.get("FIXTURE_GOLDEN_PATH", ""))
  else
    let reader = ClickHouseEventReader { endpoint: endpoint, user: "fixture_rows", password: "" }
    live(reader, Env.get_int("FIXTURE_BASE_NS", 0))
  end
end
