from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import QueryParameter, ScopedRelation

pub struct QueryScope do
  project_id :: Int
  registry_snapshot :: Int
  deletion_epoch :: Int
end

pub struct QueryBucket do
  start_ms :: Int
  width_ms :: Int
end

pub struct ScopedQuery do
  statement :: ScopedRelation
  from_ns :: Int
  bucket :: Option<QueryBucket>
end

pub struct QueryResult do
  body :: String
  rows :: Int
  cache_hit :: Bool
  queried_at_ms :: Int
  age_ms :: Int
  expires_at_ms :: Option<Int>
end

pub struct QueryExecutor do
  coordinator :: Pid
  hot_reader :: ClickHouseLogReader
  cold_reader :: Option<ClickHouseLogReader>
end

struct QueryReadLimits do
  hot_timeout_ms :: Int
  max_rows_read :: Int
  max_result_rows :: Int
end

pub fn chat_query_rows_per_read() -> Int = 1_000_000_000

pub fn chat_query_result_rows() -> Int = 5_000

struct CacheKey do
  identity :: String
  expires_at_ms :: Int
  expires_at_ns :: Int
end

struct CachedResult do
  key :: CacheKey
  started_ns :: Int
  result :: QueryResult
end

struct ReadPermit do
  project_id :: Int
  deadline_ns :: Int
  key :: Option<CacheKey>
end

struct ExecutionState do
  entries :: List<CachedResult>
  active :: Map<Int, ReadPermit>
  next_id :: Int
end

type ReadAdmission do
  Hit(QueryResult)
  Run(Int)
end

service QueryCoordinator do
  fn init() -> ExecutionState do
    ExecutionState { entries: [], active: Map.new(), next_id: 1 }
  end

  call Admit(permit :: ReadPermit) :: ReadAdmission!String do |state|
    admit(state, permit)
  end

  call Complete(id :: Int, result :: Option<CachedResult>) :: Unit do |state|
    if !Map.has_key(state.active, id) do
      return (state, ())
    end
    let active = Map.delete(state.active, id)
    let entries = case result do
      Some(entry) -> remember(state.entries, entry)
      None -> state.entries
    end
    (%{state | active: active, entries: entries}, ())
  end
end

fn unix_ms() -> Int = DateTime.to_unix_ms(DateTime.utc_now())

fn byte_size(value :: String) -> Int = Bytes.length(Bytes.from_utf8(value))

fn live_entry(entry :: CachedResult, now_ms :: Int, now_ns :: Int) -> Bool do
  now_ms < entry.key.expires_at_ms && now_ns < entry.key.expires_at_ns
end

fn remember(entries :: List<CachedResult>, entry :: CachedResult) -> List<CachedResult> do
  let now_ms = unix_ms()
  let now_ns = Monotonic.now_nanos()
  if !live_entry(entry, now_ms, now_ns)
    || List.any(entries, fn item -> item.key.identity == entry.key.identity
      && item.started_ns > entry.started_ns && live_entry(item, now_ms, now_ns) end) do
    return entries
  end
  let keep = List.filter(entries, fn item -> item.key.identity != entry.key.identity
    && live_entry(item, now_ms, now_ns) end)
  [entry] ++ List.take(keep, 63)
end

fn find_hit(entries :: List<CachedResult>, key :: Option<CacheKey>, now_ms :: Int,
  now_ns :: Int) -> Option<QueryResult> do
  case key do
    None -> None
    Some(requested) ->
      case List.find(entries, fn entry -> entry.key.identity == requested.identity
        && live_entry(entry, now_ms, now_ns) end) do
        None -> None
        Some(entry) ->
          Some(%{entry.result | cache_hit: true, age_ms: (now_ns - entry.started_ns) / 1_000_000})
      end
  end
end

fn admit(state :: ExecutionState, permit :: ReadPermit) -> (ExecutionState, ReadAdmission!String) do
  let now_ns = Monotonic.now_nanos()
  let now_ms = unix_ms()
  if now_ns >= permit.deadline_ns do
    return (state, Err("query request deadline elapsed"))
  end
  case permit.key do
    Some(key) when now_ms >= key.expires_at_ms || now_ns >= key.expires_at_ns ->
      return (state, Err("query cache bucket expired"))
    _ -> ()
  end
  case find_hit(state.entries, permit.key, now_ms, now_ns) do
    Some(hit) -> return (state, Ok(Hit(hit)))
    None -> ()
  end
  # An abandoned call can hold a slot only through its client deadline.
  let active = List.filter(Map.to_list(state.active), fn(entry) do
    let (_, current) = entry
    now_ns < current.deadline_ns
  end)
  let project = List.filter(active, fn(entry) do
    let (_, current) = entry
    current.project_id == permit.project_id
  end)
  let active_map = Map.from_list(active)
  if List.length(project) >= 6 || List.length(active) >= 32 do
    return (%{state | active: active_map}, Err("query concurrency limit reached"))
  end
  let id = state.next_id
  (%{state | active: Map.put(active_map, id, permit), next_id: id + 1}, Ok(Run(id)))
end

## Use one executor per ClickHouse cluster. Pass the dashboard short- and
## long-range logins whose settings profiles enforce scan and memory limits.
## Long-range queries require their own login.
pub fn start_query_executor(hot_reader :: ClickHouseLogReader,
  cold_reader :: Option<ClickHouseLogReader>) -> QueryExecutor!String do
  let readers = case cold_reader do
    Some(reader) when reader.user == hot_reader.user ->
      return Err("queries require separate dashboard short- and long-range logins")
    Some(reader) -> [hot_reader, reader]
    None -> [hot_reader]
  end
  if List.any(readers, fn reader -> reader.endpoint == ""
    || String.contains(reader.endpoint, "?") || String.contains(reader.endpoint, "#") end) do
    return Err("ClickHouse endpoints must have no query string or fragment")
  end
  if List.any(readers, fn reader -> reader.user == "" end) do
    return Err("queries require a valid dashboard reader login")
  end
  Ok(QueryExecutor {
    coordinator: QueryCoordinator.start(),
    hot_reader: hot_reader,
    cold_reader: cold_reader
  })
end

## Resolve relative query windows against start_ms to keep their bound values
## stable until the next UTC bucket starts.
pub fn query_bucket(now_ms :: Int, width_ms :: Int) -> QueryBucket!String do
  if now_ms < 0 || width_ms < 1 do
    return Err("invalid query cache bucket")
  end
  let start = now_ms - now_ms % width_ms
  if start > 9_223_372_036_854_775_807 - width_ms do
    return Err("query cache bucket end is outside Int64")
  end
  Ok(QueryBucket { start_ms: start, width_ms: width_ms })
end

fn parameter_order(a :: QueryParameter, b :: QueryParameter) -> Int do
  if a.name == b.name do 0 else if a.name < b.name do -1 else 1 end
end

fn valid_name(parameter :: QueryParameter) -> Bool do
  String.starts_with(parameter.name, "param_") && byte_size(parameter.name) > 6
    && List.all(Bytes.to_list(Bytes.from_utf8(parameter.name)), fn byte ->
      (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90)
        || (byte >= 97 && byte <= 122) || byte == 95 end)
end

fn encoded_bytes(value :: String) -> Int do
  List.reduce(Bytes.to_list(Bytes.from_utf8(value)), 0, fn size, byte ->
    if (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90)
      || (byte >= 97 && byte <= 122) || List.contains([32, 42, 45, 46, 95], byte) do
      size + 1
    else
      size + 3
    end
  end)
end

fn checked_parameters(statement :: ScopedRelation) -> List<QueryParameter>!String do
  let size = byte_size(statement.sql)
  if size == 0 || size > 196_608 || List.length(statement.parameters) > 512 do
    return Err("query exceeds the statement budget")
  end
  let smallest_size = List.reduce(statement.parameters, 0, fn size, item ->
    size + byte_size(item.name) + byte_size(item.value) + 2 end)
  if smallest_size > 6_000 do
    return Err("query exceeds the HTTP parameter budget")
  end
  let names = List.map(statement.parameters, fn item -> item.name end)
  if !List.all(statement.parameters, valid_name) || Set.size(Set.from_list(names)) != List.length(names) do
    return Err("query requires unique ClickHouse binding names")
  end
  let wire_size = List.reduce(statement.parameters, 0, fn size, item ->
    size + byte_size(item.name) + encoded_bytes(item.value) + 2 end)
  if wire_size > 6_000 do
    return Err("query exceeds the HTTP parameter budget")
  end
  Ok(List.sort(statement.parameters, parameter_order))
end

fn frame(value :: String) -> String = "#{byte_size(value)}:#{value}"

fn query_key(scope :: QueryScope, query :: ScopedQuery, bindings :: List<QueryParameter>,
  now_ms :: Int, now_ns :: Int) -> Option<CacheKey>!String do
  case query.bucket do
    None -> Ok(None)
    Some(bucket) ->
      let current = query_bucket(now_ms, bucket.width_ms)?
      if bucket.start_ms != current.start_ms do
        return Err("query requires the current cache bucket")
      end
      let material = frame(query.statement.sql) <> String.join(List.map(bindings,
        fn item -> frame(item.name) <> frame(item.value) end), "")
      let digest = Crypto.sha256_hex(Bytes.from_utf8(material))
      let expiry = bucket.start_ms + bucket.width_ms
      let remaining = expiry - now_ms
      let max_ns = 9_223_372_036_854_775_807
      let deadline = if remaining > (max_ns - now_ns) / 1_000_000 do
        max_ns
      else
        now_ns + remaining * 1_000_000
      end
      Ok(Some(CacheKey {
        identity: "#{scope.project_id}/#{digest}/#{bucket.start_ms}/#{bucket.width_ms}/#{scope.registry_snapshot}/#{scope.deletion_epoch}",
        expires_at_ms: expiry,
        expires_at_ns: deadline
      }))
  end
end

fn response_rows(body :: String, limits :: QueryReadLimits) -> Int!String do
  let result = Json.parse(body)?
  let rows = Json.as_int(Json.object_get(result, "rows")?)?
  let data = Json.object_get(result, "data")?
  let statistics = Json.object_get(result, "statistics")?
  let read = Json.as_int(Json.object_get(statistics, "rows_read")?)?
  if rows < 0 || rows > limits.max_result_rows || read < 0 || read > limits.max_rows_read
    || rows != Json.array_length(data)? do
    return Err("ClickHouse result exceeds the query budget or has inconsistent counts")
  end
  Ok(rows)
end

fn fetch(reader :: ClickHouseLogReader, project_id :: Int, sql :: String,
  parameters :: List<QueryParameter>, timeout_ms :: Int, limits :: QueryReadLimits) -> (String, Int)!String do
  let request = scoped_log_request(reader, project_id, timeout_ms, 8_388_608)
    |> Http.query("default_format", "JSON")
    |> Http.body(sql)
  let request = List.reduce(parameters, request, fn handle, item ->
    Http.query(handle, item.name, item.value) end)
  let response = Result.map_err(Http.send(request), fn _ -> "ClickHouse query transport failed" end)?
  if response.status != 200 || Map.has_key(response.headers, "x-clickhouse-exception-code") do
    return Err("ClickHouse query failed: HTTP #{response.status}")
  end
  let rows = response_rows(response.body, limits)?
  Ok((response.body, rows))
end

fn run_query(executor :: QueryExecutor, reader :: ClickHouseLogReader, permit :: ReadPermit,
  sql :: String, bindings :: List<QueryParameter>, limits :: QueryReadLimits) -> QueryResult!String do
  case QueryCoordinator.admit(executor.coordinator, permit)? do
    Hit(result) -> Ok(result)
    Run(id) ->
      let started_ns = Monotonic.now_nanos()
      let started_ms = unix_ms()
      let remaining = (permit.deadline_ns - started_ns) / 1_000_000
      let result = if remaining <= 0 do
        Err("query request deadline elapsed")
      else
        case fetch(reader, permit.project_id, sql, bindings, remaining, limits) do
          Ok((body, rows)) ->
            let finished_ns = Monotonic.now_nanos()
            if finished_ns >= permit.deadline_ns do
              Err("query request deadline elapsed")
            else
              let expiry = Option.map(permit.key, fn key -> key.expires_at_ms end)
              Ok(QueryResult { body: body, rows: rows, cache_hit: false, queried_at_ms: started_ms,
                age_ms: (finished_ns - started_ns) / 1_000_000, expires_at_ms: expiry })
            end
          Err(error) -> Err(error)
        end
      end
      let entry = case (permit.key, result) do
        (Some(key), Ok(value)) when byte_size(value.body) <= 262_144 ->
          Some(CachedResult { key: key, started_ns: started_ns, result: value })
        _ -> None
      end
      QueryCoordinator.complete(executor.coordinator, id, entry)
      result
  end
end

fn execute_query(executor :: QueryExecutor, scope :: QueryScope,
  query :: ScopedQuery, deadline_ns :: Option<Int>, limits :: QueryReadLimits) -> QueryResult!String do
  let start_ns = Monotonic.now_nanos()
  let now_ms = unix_ms()
  if scope.project_id < 1 || scope.project_id > 4_294_967_295
    || scope.project_id != query.statement.project_id || scope.registry_snapshot < 1
    || scope.deletion_epoch < 0 do
    return Err("query requires the current scope for the authorized project")
  end
  let bindings = checked_parameters(query.statement)?
  let key = query_key(scope, query, bindings, now_ms, start_ns)?
  let (reader, timeout_ms) = if query.from_ns / 1_000_000 < now_ms - 5_184_000_000 do
    let cold = Option.ok_or(executor.cold_reader, "long-range dashboard reader is unavailable")?
    (cold, 12_000)
  else
    (executor.hot_reader, limits.hot_timeout_ms)
  end
  let reader_deadline = start_ns + timeout_ms * 1_000_000
  let deadline = Math.min(Option.unwrap_or(deadline_ns, reader_deadline), reader_deadline)
  let permit = ReadPermit { project_id: scope.project_id, deadline_ns: deadline, key: key }
  let sql = query.statement.sql
  if Option.is_some(deadline_ns) do
    return run_query(executor, reader, permit, sql, bindings, limits)
  end
  let remaining = (permit.deadline_ns - Monotonic.now_nanos()) / 1_000_000
  if remaining <= 0 do
    return Err("query request deadline elapsed")
  end
  let job = Job.async(fn -> run_query(executor, reader, permit, sql, bindings, limits) end)
  case Job.await_timeout(job, remaining) do
    Ok(result) -> result
    Err(_) -> Err("query execution unavailable or deadline elapsed")
  end
end

## Execute trusted compiler output with the current authorized scope. Capture
## both versions with the visibility and deletion inputs used by the compiler.
## from_ns is the oldest bound of any scan in the compiled statement.
pub fn execute(executor :: QueryExecutor, scope :: QueryScope, query :: ScopedQuery) -> QueryResult!String do
  execute_query(executor, scope, query, None, dashboard_read_limits())
end

## Run in the caller's task and release the read permit before returning.
pub fn execute_before(executor :: QueryExecutor, scope :: QueryScope,
  query :: ScopedQuery, deadline_ns :: Int) -> QueryResult!String do
  execute_query(executor, scope, query, Some(deadline_ns), dashboard_read_limits())
end

fn dashboard_read_limits() -> QueryReadLimits do
  QueryReadLimits { hot_timeout_ms: 5_000, max_rows_read: 500_000_000, max_result_rows: 10_000 }
end

## Use the configured chat logins whose CONST profiles enforce the server limits.
## Chat evidence is a fresh read at the turn's fixed cutoff.
pub fn execute_chat_before(executor :: QueryExecutor, scope :: QueryScope,
  query :: ScopedQuery, deadline_ns :: Int) -> QueryResult!String do
  let valid_cold = case executor.cold_reader do
    None -> true
    Some(reader) -> reader.user == "bind_chat_long"
  end
  if executor.hot_reader.user != "bind_chat" || !valid_cold || Option.is_some(query.bucket) do
    return Err("chat execution requires uncached queries and chat reader logins")
  end
  let limits = QueryReadLimits {
    hot_timeout_ms: 10_000,
    max_rows_read: chat_query_rows_per_read(),
    max_result_rows: chat_query_result_rows()
  }
  execute_query(executor, scope, query, Some(deadline_ns), limits)
end
