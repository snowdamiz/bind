from EventVisibility import (
  EventDeletionJournal,
  EventDeletions,
  EventIdentity,
  EventVisibilitySnapshot,
  PublishedEventMember
)
from Kinds.Logs.ScopedLogs import ScopedLogOrder, compile_logs, read_scoped_logs, read_scoped_logs_after
from Logs import (
  ClickHouseLogReader,
  LogComparison,
  LogCursor,
  LogDimension,
  LogFilter,
  LogQueryError,
  LogRow,
  LogsPage,
  LogsQuery,
  query_logs,
  read_logs_after,
  scoped_log_request
)
from QueryRelation import QueryWindow, RelationSource, compile_relation

fn expect(condition :: Bool, message :: String) do
  if !condition do
    panic(message)
  end
end

fn reader(user :: String) -> ClickHouseLogReader do
  ClickHouseLogReader { endpoint: Env.get("FIXTURE_CLICKHOUSE", ""), user: user, password: "" }
end

fn journal(project :: Int, deletions :: EventDeletions) -> EventDeletionJournal do
  EventDeletionJournal { project_id: project, deletions: deletions }
end

fn criteria(base :: Int) -> LogsQuery do
  LogsQuery {
    from_ns: base + 1, until_ns: base + 5, filters: [], text: None, limit: 2, page_after: None
  }
end

fn read_result<T>(result :: Result<T, LogQueryError>) -> T!String do
  Result.map_err(result, fn error ->
    case error do
      LogQueryError.InvalidLogQuery(message) -> message
      LogQueryError.LogReadUnavailable(message) -> message
    end
  end)
end

fn sequence(row :: LogRow) -> String do
  U64.to_string(row.cursor.rec_seq)
end

fn row_json(row :: LogRow) -> String do
  Json.encode(json {
    time: row.cursor.ts_ns, seq: sequence(row), env: row.env, service_name: row.service_name,
    release: row.release, severity: row.severity, template: U64.to_string(row.template_id),
    event: U64.to_string(row.event_id), body: row.body
  })
end

fn next_cursor(page :: LogsPage) -> LogCursor!String do
  Option.ok_or(page.next_cursor, "expected a next page")
end

fn golden() -> Unit!String do
  let before = U64.parse("18446744073709551614")?
  let after_seq = U64.parse("18446744073709551615")?
  let scope = journal(101, EventDeletions.ExcludeRecords([before]))
  let directory = Env.get("FIXTURE_GOLDEN", "")
  let query = criteria(100)
  let filtered = %{query |
    filters: [
      LogFilter.TextCompare(LogDimension.Env, LogComparison.Eq, "' OR 1=1"),
      LogFilter.SeverityIn([17, 255]),
      LogFilter.TemplateCompare(LogComparison.Eq, after_seq)
    ],
    text: Some("TIMEOUT restart"),
    page_after: Some(LogCursor { ts_ns: 102, rec_seq: after_seq })
  }
  let history = compile_logs(101, scope, filtered, ScopedLogOrder.History)?
  let history_sql = File.read(directory <> "/history.sql")?
  expect(String.trim(history.sql) == String.trim(history_sql), "history SQL changed:\n#{history.sql}")
  expect(history.project_id == 101, "compiled project")
  expect(List.map(history.parameters, fn p -> (p.name, p.value) end) == [
    ("param_read_from", "101"), ("param_read_until", "105"), ("param_page_size", "3"),
    ("param_filter0", "27204f5220313d31"), ("param_filter1_0", "17"), ("param_filter1_1", "255"),
    ("param_filter2", "18446744073709551615"), ("param_search", "54494d454f55542072657374617274"),
    ("param_cursor_ns", "102"), ("param_cursor_seq", "18446744073709551615")
  ], "history parameter values or order changed")
  let append = compile_logs(101, scope, query, ScopedLogOrder.Append(Some(after_seq)))?
  let append_sql = File.read(directory <> "/append.sql")?
  expect(String.trim(append.sql) == String.trim(append_sql), "append SQL changed:\n#{append.sql}")
  expect(List.map(append.parameters, fn p -> (p.name, p.value) end) == [
    ("param_read_from", "101"), ("param_read_until", "105"), ("param_page_size", "3"),
    ("param_append_after", "18446744073709551615")
  ], "append parameter values or order changed")
  println("PASS golden SQL and typed HTTP bindings for history and append")
  Ok(())
end

fn event_controls(config :: ClickHouseLogReader, base :: Int, scope :: EventDeletionJournal,
  pending_seq :: U64, superseded_seq :: U64) -> Unit!String do
  let template = U64.parse("18446744073709551615")?
  let old = EventIdentity {
    template_id: template, parser_version: 1, generation: 0, rec_seq: superseded_seq
  }
  let current = %{old | parser_version: 2, generation: 10}
  let snapshot = EventVisibilitySnapshot {
    project_id: 101,
    pending: [20],
    published: [PublishedEventMember { current: current, prior: Some(old) }],
    dirty: []
  }
  let event = U64.parse("18446744073709551614")?
  let window = QueryWindow { from_ns: base, until_ns: base + 1000000 }
  let relation = compile_relation(101, window, RelationSource.EventRows(snapshot, [event]), scope, [])?
  let labels = "SELECT env FROM (#{relation.sql}) FORMAT TabSeparatedRaw"
  let request = scoped_log_request(config, relation.project_id, 12000, 4096) |> Http.body(labels)
  let bound = List.reduce(relation.parameters, request, fn req, p -> Http.query(req, p.name, p.value) end)
  let response = Http.send(bound)?
  expect(response.status == 200 && response.body == "published\n", "event visibility control: #{response.body}")
  let page = read_result(read_scoped_logs(config, 101, scope, %{criteria(base) | limit: 200}))?
  let retained = List.filter(page.rows, fn row ->
    row.cursor.rec_seq == pending_seq || row.cursor.rec_seq == superseded_seq
  end)
  expect(List.length(retained) == 2, "pending and superseded parses must retain their original logs")
  println("PASS pending and superseded event visibility leaves original logs intact")
  Ok(())
end

fn exercise(base :: Int) -> Unit!String do
  let config = reader("fixture_dash")
  let no_deletions = EventDeletions.ExcludeRecords([])
  let scope = journal(101, no_deletions)
  let query = criteria(base)
  let first = read_result(read_scoped_logs(config, 101, scope, query))?
  let legacy = query_logs(config, 101, query)?
  let cursor = next_cursor(first)?
  let old_cursor = next_cursor(legacy)?
  expect(List.map(first.rows, row_json) == List.map(legacy.rows, row_json), "history first page parity")
  expect(cursor.ts_ns == old_cursor.ts_ns && cursor.rec_seq == old_cursor.rec_seq, "history cursor parity")
  expect(cursor.ts_ns == base + 2 && U64.to_string(cursor.rec_seq) == "18446744073709551615",
    "exact nanosecond and UInt64 history cursor")
  expect(List.map(first.rows, sequence) == ["19", "18446744073709551615"], "history first page order")
  let second_query = %{query | page_after: Some(cursor)}
  let second = read_result(read_scoped_logs(config, 101, scope, second_query))?
  let old_second = query_logs(config, 101, second_query)?
  expect(List.map(second.rows, row_json) == List.map(old_second.rows, row_json), "history second page parity")
  expect(List.map(second.rows, sequence) == ["18446744073709551614", "9"], "history second page and bounds")
  expect(List.last(second.rows).cursor.ts_ns == base + 1 && second.next_cursor == None, "inclusive start and end of pages")

  let other = journal(202, no_deletions)
  let tenant = read_result(read_scoped_logs(config, 202, other, query))?
  expect(List.map(tenant.rows, fn row -> row.body end) == ["other tenant RESTART timeout"], "tenant isolation")
  expect(tenant.next_cursor == None, "other tenant has one row")
  println("PASS canonical history parity, exact bounds, tied UInt64 cursors and two tenants")

  let bulk = %{query | from_ns: base + 6, until_ns: base + 7, limit: 200}
  let cap = read_result(read_scoped_logs(config, 101, scope, bulk))?
  let cap_cursor = next_cursor(cap)?
  let rest = read_result(read_scoped_logs(config, 101, scope, %{bulk | page_after: Some(cap_cursor)}))?
  expect(List.length(cap.rows) == 200 && sequence(List.head(cap.rows)) == "1200", "history page cap")
  expect(List.map(rest.rows, sequence) == ["1000"] && rest.next_cursor == None, "exact lookahead")

  let full = %{query | limit: 200}
  let after_seq = Some(U64.parse("9")?)
  let old_append = read_result(read_logs_after(config, 101, full, after_seq))?
  let append = read_result(read_scoped_logs_after(config, 101, scope, full, after_seq))?
  expect(List.map(append, row_json) == List.map(old_append, row_json), "append parity")
  expect(List.map(append, sequence) == ["19", "18446744073709551614", "18446744073709551615"],
    "append sequence order independent of event time")
  let initial = read_result(read_scoped_logs_after(config, 101, scope, full, None))?
  expect(List.map(initial, sequence) == ["9", "19", "18446744073709551614", "18446744073709551615"],
    "initial live batch")
  println("PASS 200-row lookahead and canonical live append parity")

  let excluded = List.head(second.rows).cursor.rec_seq
  event_controls(config, base, scope, cursor.rec_seq, excluded)?
  let deleted = journal(101, EventDeletions.ExcludeRecords([excluded]))
  let filtered = read_result(read_scoped_logs(config, 101, deleted, query))?
  expect(List.map(filtered.rows, sequence) == ["19", "18446744073709551615"], "deleted history first page")
  let next = next_cursor(filtered)?
  let last = read_result(read_scoped_logs(config, 101, deleted, %{query | page_after: Some(next)}))?
  expect(List.map(last.rows, sequence) == ["9"] && last.next_cursor == None, "deletion before page limit")
  let live = read_result(read_scoped_logs_after(config, 101, deleted, full, after_seq))?
  expect(List.map(live, sequence) == ["19", "18446744073709551615"], "deletion before append")
  let drop_project = journal(101, EventDeletions.ProjectDeleted)
  let empty = read_result(read_scoped_logs(config, 101, drop_project, query))?
  expect(List.length(empty.rows) == 0 && empty.next_cursor == None, "project-deleted history")
  let no_live = read_result(read_scoped_logs_after(config, 101, drop_project, full, None))?
  expect(List.length(no_live) == 0, "project-deleted live")
  let unaffected = read_result(read_scoped_logs(config, 202, other, query))?
  expect(List.map(unaffected.rows, sequence) == [U64.to_string(excluded)], "deletion stays within its tenant")
  let bad_scope = read_scoped_logs(config, 202, deleted, query)
  case bad_scope do
    Err(LogQueryError.InvalidLogQuery(_)) -> ()
    _ -> panic("foreign project journal accepted")
  end
  let over_limit = for _index in 0..1025 do excluded end
  case compile_logs(101, journal(101, EventDeletions.ExcludeRecords(over_limit)), query, ScopedLogOrder.History) do
    Err(error) -> expect(error == "log deletion journal exceeds 1024 record identities", error)
    Ok(_) -> panic("incomplete deletion scope accepted")
  end
  println("PASS record and whole-project deletion in history and live, with bounded matching journal")

  let needle = Some("tImEout RESTART")
  let template_id = U64.parse("18446744073709551615")?
  let typed = [
    LogFilter.TextCompare(LogDimension.Env, LogComparison.Eq, "prod"),
    LogFilter.TextIn(LogDimension.Service, ["api", "worker"]),
    LogFilter.TextContains(LogDimension.Release, "2"),
    LogFilter.SeverityCompare(LogComparison.Gte, 17),
    LogFilter.SeverityIn([17, 18]),
    LogFilter.TextExists(LogDimension.Release),
    LogFilter.SeverityExists,
    LogFilter.TemplateIn([template_id]),
    LogFilter.TemplateExists
  ]
  let index_reader = reader("fixture_index")
  let search = %{full | filters: typed, text: needle}
  let matches = read_result(read_scoped_logs(index_reader, 101, scope, search))?
  let old_matches = query_logs(index_reader, 101, search)?
  expect(List.map(matches.rows, row_json) == List.map(old_matches.rows, row_json), "typed indexed search parity")
  expect(List.map(matches.rows, sequence) == ["18446744073709551615", "18446744073709551614"], "typed search rows")
  let indexed = read_result(read_scoped_logs(index_reader, 101, deleted, %{full | text: needle}))?
  expect(List.map(indexed.rows, sequence) == ["19", "18446744073709551615"], "index with journal exclusions")
  let no_tokens = read_result(read_scoped_logs(config, 101, scope, %{full | text: Some("' -- ;")}))?
  expect(List.length(no_tokens.rows) == 0, "punctuation-only search")
  let nul = Json.as_string(Json.parse("\"\\u0000\"")?)?
  let literal = "' OR 1=1 -- \\N\t\n&SQL_bind_project=202# café" <> nul
  let literal_query = %{full | text: needle, filters: [
    LogFilter.TextCompare(LogDimension.Env, LogComparison.Eq, literal),
    LogFilter.TextCompare(LogDimension.Release, LogComparison.Eq, ""),
    LogFilter.TemplateCompare(LogComparison.Eq, template_id),
    LogFilter.SeverityCompare(LogComparison.Eq, 255)
  ]}
  let exact = read_result(read_scoped_logs(config, 101, scope, literal_query))?
  expect(List.map(exact.rows, sequence) == ["19"] && List.head(exact.rows).env == literal, "literal filter encoding")
  println("PASS typed filters, arbitrary text bytes and required idx_body_text on the scoped query")
  Ok(())
end

fn main() do
  let result = if Env.get("FIXTURE_CLICKHOUSE", "") == "" do
    golden()
  else
    exercise(Env.get_int("FIXTURE_BASE_NS", 0))
  end
  case result do
    Ok(()) -> ()
    Err(error) -> panic(error)
  end
end
