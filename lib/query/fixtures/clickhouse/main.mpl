from LogsInput import decode_resolved_logs_query
from Logs import LogComparison, LogCursor, LogDimension, LogFilter, LogsQuery, LogsPage, ClickHouseLogReader, read_fixture_logs, LogQueryError

fn check(condition :: Bool, description :: String) -> Unit!String do
  if condition do
    println("PASS: #{description}")
    Ok(())
  else
    Err(description)
  end
end

fn read(reader :: ClickHouseLogReader, project :: Int, query :: LogsQuery) -> LogsPage!String do
  case read_fixture_logs(reader, project, query) do
    Ok(page) -> Ok(page)
    Err(LogQueryError.InvalidLogQuery(error)) -> Err(error)
    Err(LogQueryError.LogReadUnavailable(error)) -> Err(error)
  end
end

fn identities(page :: LogsPage) -> List<String> do
  List.map(page.rows, fn row -> U64.to_string(row.cursor.rec_seq) end)
end

fn run() -> Unit!String do
  let port = Env.get_int("BIND_LOGS_FIXTURE_PORT", 0)
  let base = Env.get_int("BIND_LOGS_FIXTURE_BASE_NS", 0)
  if port <= 0 || port > 65535 || base <= 0 do
    return Err("disposable fixture coordinates required")
  end
  let reader = ClickHouseLogReader { endpoint: "http://127.0.0.1:#{port}/", user: "logs_fixture", password: "logs_fixture_local" }
  let upper = base + 5
  let query = decode_resolved_logs_query("""
{"kind":"logs","from_ns":"#{base}","until_ns":"#{upper}"}
""")?
  let a = read(reader, 101, query)?
  let b = read(reader, 202, query)?
  check(identities(a) == ["18446744073709551615", "103", "102", "101"], "T1.8.4: project A query returns no row of project B (exact A membership)")?
  check(identities(b) == ["203", "202", "201"], "project B independently returns its exact positive membership")?
  let newest = List.head(a.rows)
  check(newest.body == "restart after timeout" && newest.env == "prod" && newest.service_name == "api" && newest.severity == 18 && U64.to_string(newest.template_id) == "12", "ordinary row fields are decoded")?
  check(Option.is_none(a.next_cursor) && Option.is_none(b.next_cursor), "complete pages have no continuation")?
  let first = read(reader, 101, LogsQuery { from_ns: base, until_ns: base + 5, filters: [], text: None, limit: 2, page_after: None })?
  check(identities(first) == ["18446744073709551615", "103"], "descending nanosecond and UInt64 keyset order")?
  let second = read(reader, 101, LogsQuery { from_ns: base, until_ns: base + 5, filters: [], text: None, limit: 2, page_after: first.next_cursor })?
  check(identities(second) == ["102", "101"] && Option.is_none(second.next_cursor), "exact second page including shared timestamp")?
  let filtered = read(reader, 101, LogsQuery {
    from_ns: base, until_ns: base + 5, limit: 100, page_after: None,
    filters: [LogFilter.TextCompare(LogDimension.Env, LogComparison.Eq, "prod"),
      LogFilter.TextContains(LogDimension.Service, "api"),
      LogFilter.TextIn(LogDimension.Release, ["v1", "v2"]),
      LogFilter.SeverityCompare(LogComparison.Gte, 17), LogFilter.TemplateExists],
    text: Some("TIMEOUT restart") })?
  check(identities(filtered) == ["18446744073709551615", "103"], "ordinary dimension, severity, template and token text filters")?
  let template = U64.parse("12")?
  let selected = read(reader, 101, LogsQuery {
    from_ns: base, until_ns: base + 5, limit: 100, page_after: None,
    filters: [LogFilter.TextExists(LogDimension.Service), LogFilter.SeverityExists,
      LogFilter.TextCompare(LogDimension.Release, LogComparison.Ne, "v2"),
      LogFilter.SeverityIn([9, 18]), LogFilter.TemplateIn([template])], text: None })?
  check(identities(selected) == ["18446744073709551615"], "ordinary existence, inequality and exact IN filters")?
  let expired = read(reader, 101, LogsQuery { from_ns: base + 4, until_ns: base + 5, filters: [], text: None, limit: 100, page_after: None })?
  check(identities(expired) == [], "expired synthetic row is not returned")?
  let window = read(reader, 101, LogsQuery { from_ns: base + 1, until_ns: base + 3, filters: [], text: None, limit: 100, page_after: None })?
  check(identities(window) == ["103", "102"], "inclusive lower and exclusive upper nanosecond boundaries")?
  let empty = read(reader, 202, LogsQuery { from_ns: base, until_ns: base + 5, filters: [LogFilter.TextCompare(LogDimension.Env, LogComparison.Eq, "staging")], text: None, limit: 100, page_after: None })?
  check(identities(empty) == [] && Option.is_none(empty.next_cursor), "ordinary filter returns an empty result")?
  let capped = read(reader, 101, LogsQuery { from_ns: base + 100, until_ns: base + 301, filters: [], text: None, limit: 200, page_after: None })?
  let expected = for index in 0..200 do
    "#{1200 - index}"
  end
  check(identities(capped) == expected && Option.is_some(capped.next_cursor), "page cap returns 200 rows and a cursor for the remaining row")?
  let remainder = read(reader, 101, LogsQuery { from_ns: base + 100, until_ns: base + 301, filters: [], text: None, limit: 200, page_after: capped.next_cursor })?
  check(identities(remainder) == ["1000"] && Option.is_none(remainder.next_cursor), "page cap continuation returns the remaining row exactly once")?
  Ok(())
end

fn main() do
  case run() do
    Ok(_) -> println("PASS: logs v0 fixture complete")
    Err(error) ->
      println("FAIL: #{error}")
      Process.exit(1)
  end
end
