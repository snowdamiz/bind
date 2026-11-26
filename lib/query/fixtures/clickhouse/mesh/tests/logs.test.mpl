from Logs import (
  ClickHouseLogReader,
  LogComparison,
  LogCursor,
  LogDimension,
  LogFilter,
  LogRow,
  LogsPage,
  LogsQuery,
  query_logs
)

fn read_config() -> ClickHouseLogReader do
  ClickHouseLogReader {
    endpoint: Env.get("BIND_QUERY_TEST_ENDPOINT", ""),
    user: "bind_logs_query_fixture",
    password: ""
  }
end

fn criteria(filters :: List<LogFilter>,
  text :: Option<String>,
  limit :: Int,
  cursor :: Option<LogCursor>) -> LogsQuery do
  let base = Env.get_int("BIND_QUERY_TEST_BASE_NS", 0)
  LogsQuery {
    from_ns: base + 1,
    until_ns: base + 4,
    filters: filters,
    text: text,
    limit: limit,
    page_after: cursor
  }
end

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(error) ->
      panic(error)
      require(result)
  end
end

fn read_page(project :: Int, query :: LogsQuery) -> LogsPage do
  require(query_logs(read_config(), project, query))
end

fn sequences(rows :: List<LogRow>) -> List<String> do
  List.map(rows, fn row -> U64.to_string(row.cursor.rec_seq) end)
end

fn cursor_of(page :: LogsPage) -> LogCursor do
  case page.next_cursor do
    Some(cursor) -> cursor
    None -> panic("expected a next page")
  end
end

fn assert_end(page :: LogsPage) do
  case page.next_cursor do
    None -> assert(true)
    Some(_) -> panic("unexpected next page")
  end
end

fn assert_rejected(project :: Int, query :: LogsQuery, message :: String) do
  case query_logs(read_config(), project, query) do
    Err(error) -> assert_eq(error, message)
    Ok(_) -> panic("invalid log query succeeded")
  end
end

test("logs query scopes each project and keeps half-open nanosecond bounds") do
  let query = criteria([], None, 200, None)
  let a = read_page(101, query)
  assert_eq(sequences(a.rows), ["9", "18446744073709551615", "18446744073709551614", "4"])
  assert_end(a)
  let b = read_page(202, query)
  assert_eq(sequences(b.rows), ["19"])
  assert_eq(List.head(b.rows).body, "B restart timeout")
  assert_end(b)
  let max_project = read_page(4294967295, query)
  assert_eq(sequences(max_project.rows), ["20"])
  let empty = read_page(303, query)
  assert_eq(List.length(empty.rows), 0)
  assert_end(empty)
end

test("keyset pages use exact timestamps and full UInt64 sequences") do
  let first = read_page(101, criteria([], None, 2, None))
  let cursor = cursor_of(first)
  assert_eq(sequences(first.rows), ["9", "18446744073709551615"])
  assert_eq(cursor.ts_ns, Env.get_int("BIND_QUERY_TEST_BASE_NS", 0) + 2)
  assert_eq(U64.to_string(cursor.rec_seq), "18446744073709551615")
  let newest_tie = List.last(first.rows)
  assert_eq(U64.to_string(newest_tie.template_id), "18446744073709551615")
  assert_eq(U64.to_string(newest_tie.event_id), "18446744073709551614")
  let last = read_page(101, criteria([], None, 2, Some(cursor)))
  assert_eq(sequences(last.rows), ["18446744073709551614", "4"])
  assert_end(last)
end

test("page cap returns 200 rows and a cursor for the remaining row") do
  let base = Env.get_int("BIND_QUERY_TEST_BASE_NS", 0)
  let first = read_page(101,
    LogsQuery {
      from_ns: base + 5,
      until_ns: base + 6,
      filters: [],
      text: None,
      limit: 200,
      page_after: None
    })
  assert_eq(List.length(first.rows), 200)
  assert_eq(U64.to_string(List.head(first.rows).cursor.rec_seq), "1200")
  let last = read_page(101,
    LogsQuery {
      from_ns: base + 5,
      until_ns: base + 6,
      filters: [],
      text: None,
      limit: 200,
      page_after: Some(cursor_of(first))
    })
  assert_eq(sequences(last.rows), ["1000"])
  assert_end(last)
end

test("logs query binds typed comparisons, membership, and token search") do
  let filters = [
    LogFilter.TextCompare(LogDimension.Env, LogComparison.Eq, "prod"),
    LogFilter.TextIn(LogDimension.Service, ["api", "worker"]),
    LogFilter.TextContains(LogDimension.Release, "2"),
    LogFilter.SeverityCompare(LogComparison.Gte, 17),
    LogFilter.SeverityIn([17, 18]),
    LogFilter.TextExists(LogDimension.Release),
    LogFilter.SeverityExists
  ]
  let page = read_page(101, criteria(filters, Some("ReSTART timeout"), 200, None))
  assert_eq(sequences(page.rows), ["18446744073709551615", "18446744073709551614"])
  assert_eq(List.head(page.rows).service_name, "api")
  let no_match = read_page(101, criteria([], Some("' -- ;"), 200, None))
  assert_eq(List.length(no_match.rows), 0)
end

test("compiled token search uses the logs text index") do
  let reader = ClickHouseLogReader {
    endpoint: Env.get("BIND_QUERY_TEST_ENDPOINT", ""),
    user: "bind_logs_index_fixture",
    password: ""
  }
  let page = require(query_logs(reader, 101, criteria([], Some("ReSTART timeout"), 200, None)))
  assert_eq(sequences(page.rows), ["9", "18446744073709551615", "18446744073709551614"])
end

test("SQL-shaped Unicode and control characters remain literal filter values") do
  let nul = require(Json.as_string(require(Json.parse("\"\\u0000\""))))
  let literal = "' OR 1=1 -- \\N\t\n&SQL_bind_project=202# café" <> nul
  let filters = [
    LogFilter.TextCompare(LogDimension.Env, LogComparison.Eq, literal),
    LogFilter.TextCompare(LogDimension.Release, LogComparison.Eq, ""),
    LogFilter.SeverityCompare(LogComparison.Eq, 255)
  ]
  let page = read_page(101, criteria(filters, Some("restart timeout"), 200, None))
  assert_eq(sequences(page.rows), ["9"])
  assert_eq(List.head(page.rows).env, literal)
  let absent = read_page(101,
    criteria([LogFilter.TextCompare(LogDimension.Env, LogComparison.Eq, "' OR 1=1 --")],
      None,
      200,
      None))
  assert_eq(List.length(absent.rows), 0)
end

test("invalid tenant, limit, filters and time are rejected before a read") do
  let query = criteria([], None, 200, None)
  assert_rejected(0, query, "authenticated project must be a positive UInt32")
  assert_rejected(-1, query, "authenticated project must be a positive UInt32")
  assert_rejected(4294967397, query, "authenticated project must be a positive UInt32")
  assert_rejected(101, criteria([], None, 0, None), "log page limit must be between 1 and 200")
  assert_rejected(101, criteria([], None, 201, None), "log page limit must be between 1 and 200")
  assert_rejected(101,
    criteria([LogFilter.SeverityIn([256])], None, 200, None),
    "log severity is outside UInt8")
  assert_rejected(101,
    criteria([LogFilter.TextIn(LogDimension.Env, [])], None, 200, None),
    "log IN filter requires 1 to 16 values")
  assert_rejected(101,
    LogsQuery {
      from_ns: query.until_ns,
      until_ns: query.from_ns,
      filters: [],
      text: None,
      limit: 200,
      page_after: None
    },
    "log query requires a nonempty time range")
  let outside = LogCursor { ts_ns: query.until_ns, rec_seq: require(U64.parse("1")) }
  assert_rejected(101,
    criteria([], None, 200, Some(outside)),
    "log cursor is outside the time range")
end
