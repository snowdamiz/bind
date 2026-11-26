from LoadPlan import LoadTable, PartRow, SequenceSpan, table_text
from RecordJson import JsonValue, parse_json_value, encode_json_value

pub struct DirectReplica do
  incarnation :: String
  endpoint :: String
  server_uuid :: String
  database_name :: String
  replica_name :: String
  logs_path :: String
  events_path :: String
  reader_user :: String
  writer_user :: String
  ingress_generation :: Int
end deriving(Row)

pub struct ReplicaCredentials do
  reader_password :: String
  writer_password :: String
end

pub fn require_direct_transport() -> Unit!String do
  let proxy_names = [
    "ALL_PROXY",
    "all_proxy",
    "HTTPS_PROXY",
    "https_proxy",
    "HTTP_PROXY",
    "http_proxy"
  ]
  if List.any(proxy_names, fn name -> Env.get(name, "") != "" end) do
    return Err("loader dispatcher requires a direct connection without an HTTP proxy")
  end
  Ok(())
end

fn endpoint_ok(endpoint :: String) -> Bool do
  case String.split(endpoint, "://") do
    [scheme, authority] ->
      case String.split(authority, ":") do
        [host, port] ->
          let plain_loopback = scheme == "http" && host == "127.0.0.1"
          let valid_host = host != ""
            && List.all(String.split(host, ""),
              fn ch -> ch == ""
                || String.contains("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-",
                  ch) end)
          case String.to_int(port) do
            Some(value) -> (scheme == "https" || plain_loopback)
              && valid_host
              && "#{value}" == port
              && value > 0
              && value <= 65535
            None -> false
          end
        _ -> false
      end
    _ -> false
  end
end

fn response_lines(body :: String) -> List<String> do
  let text = String.trim(body)
  if text == "" do
    []
  else
    String.split(text, "\n")
  end
end

fn clickhouse_post(replica :: DirectReplica,
  user :: String,
  password :: String,
  query :: String,
  body :: String,
  query_id :: String) -> String!String do
  let request = Http.build(:post, replica.endpoint <> "/")
    |> Http.header("X-ClickHouse-User", user)
    |> Http.header("X-ClickHouse-Key", password)
    |> Http.header("Connection", "close")
    |> Http.query("async_insert", "0")
    |> Http.query("wait_end_of_query", "1")
    |> Http.query("log_queries", "1")
    |> Http.query("log_queries_probability", "1")
    |> Http.query("log_queries_min_query_duration_ms", "0")
    |> Http.max_redirects(0)
    |> Http.timeout(8000)
    |> Http.max_response_bytes(4000000)
  let request = if query_id == "" do
    request
      |> Http.query("max_query_size", "8388608")
      |> Http.query("max_ast_elements", "1000000")
      |> Http.body(query)
  else
    request
      |> Http.query("query_id", query_id)
      |> Http.query("query", query)
      |> Http.body(body)
  end
  case Http.send(request) do
    Ok(response) ->
      if response.status != 200 || Map.has_key(response.headers, "x-clickhouse-exception-code") do
        return Err("ClickHouse refused the request (HTTP #{response.status})")
      end
      if response.body == "" && Bytes.length(response.body_bytes) != 0 do
        return Err("ClickHouse returned invalid UTF-8")
      end
      Ok(response.body)
    Err(_) -> Err("direct ClickHouse request failed")
  end
end

fn read(replica :: DirectReplica, creds :: ReplicaCredentials, query :: String) -> String!String do
  clickhouse_post(replica, replica.reader_user, creds.reader_password, query, "", "")
end

pub fn check_replica(replica :: DirectReplica, creds :: ReplicaCredentials) -> Unit!String do
  if !endpoint_ok(replica.endpoint) do
    return Err("invalid direct ClickHouse endpoint")
  end
  let result = read(replica,
    creds,
    "SELECT toString(serverUUID()), currentUser(), table, replica_name, zookeeper_path "
      <> "FROM system.replicas WHERE database = '#{replica.database_name}' AND table IN ('logs', 'events') "
      <> "AND is_readonly = 0 AND is_session_expired = 0 ORDER BY table FORMAT TabSeparated")?
  let prefix = "#{replica.server_uuid}\t#{replica.reader_user}\t"
  let suffix = "\t#{replica.replica_name}\t"
  if response_lines(result) != [
      prefix <> "events" <> suffix <> replica.events_path,
      prefix <> "logs" <> suffix <> replica.logs_path
    ] do
    return Err("ClickHouse endpoint did not prove the recorded server and write replica")
  end
  Ok(())
end

pub fn check_writer(replica :: DirectReplica,
  creds :: ReplicaCredentials,
  table_name :: LoadTable) -> Unit!String do
  let result = clickhouse_post(replica,
    replica.writer_user,
    creds.writer_password,
    "SELECT toString(serverUUID()), currentUser() FORMAT TabSeparated",
    "",
    "")?
  if String.trim(result) != "#{replica.server_uuid}\t#{replica.writer_user}" do
    return Err("ClickHouse writer credential did not prove the recorded server and identity")
  end
  let table = table_text(table_name)
  let grant = clickhouse_post(replica,
    replica.writer_user,
    creds.writer_password,
    "CHECK GRANT INSERT ON `#{replica.database_name}`.#{table}",
    "",
    "")?
  if String.trim(grant) != "1" do
    return Err("ClickHouse writer credential lacks the recorded table's INSERT grant")
  end
  Ok(())
end

fn append_observation(observations :: Map<Int, List<String>>,
  line :: String) -> Map<Int, List<String>>!String do
  case String.split(line, "\t") do
    [day, ids] ->
      case String.to_int(day) do
        Some(partition_day) ->
          if partition_day < 0
            || partition_day > 65535
            || ids == ""
            || Map.has_key(observations, partition_day) do
            return Err("invalid partition day or identities from ClickHouse")
          end
          let identities = String.split(ids, ",")
          Ok(Map.put(observations, partition_day, identities))
        None -> Err("invalid partition day from ClickHouse")
      end
    _ -> Err("invalid partition identity row from ClickHouse")
  end
end

pub fn observe_chunk(replica :: DirectReplica,
  creds :: ReplicaCredentials,
  table_name :: LoadTable,
  spans :: List<SequenceSpan>) -> Map<Int, List<String>>!String do
  if List.length(spans) == 0 do
    return Err("prepared chunk has no original record spans")
  end
  let conditions = for span in spans do
    let _ = U64.parse(span.first_rec_seq)?
    let _ = U64.parse(span.last_rec_seq)?
    "rec_seq BETWEEN #{span.first_rec_seq} AND #{span.last_rec_seq}"
  end
  let (partition, generation) = case table_name do
    Logs -> ("toDate(ts)", "")
    Events -> ("toMonday(ts)", "gen = 0 AND ")
  end
  let table = table_text(table_name)
  let result = read(replica,
    creds,
    "SELECT '-1', toString(serverUUID()) UNION ALL "
      <> "SELECT toString(day), arrayStringConcat(arrayMap(id -> toString(id), groupArray(rec_seq)), ',') "
      <> "FROM (SELECT toUInt32(#{partition}) AS day, rec_seq FROM `#{replica.database_name}`.#{table} "
      <> "WHERE #{generation}("
      <> String.join(conditions, " OR ")
      <> ") LIMIT 50001) GROUP BY day FORMAT TabSeparated")?
  let marker = "-1\t#{replica.server_uuid}"
  let lines = response_lines(result)
  if List.length(List.filter(lines, fn line -> line == marker end)) != 1 do
    return Err("ClickHouse membership result did not come from the recorded server")
  end
  let partitions = List.filter(lines, fn line -> line != marker end)
  let observed = List.reduce(partitions,
    Ok(Map.new()),
    fn accumulated, line -> append_observation(accumulated?, line) end)?
  let count = List.reduce(Map.to_list(observed),
    0,
    fn total, group -> total + List.length(Tuple.second(group)) end)
  if count > 50000 do
    return Err("ClickHouse chunk membership exceeds 50000 original positions")
  end
  Ok(observed)
end

pub fn terminal_event(replica :: DirectReplica,
  creds :: ReplicaCredentials,
  query_id :: String,
  table :: String) -> Option<String>!String do
  let _ = read(replica, creds, "SYSTEM FLUSH LOGS query_log")?
  let result = read(replica,
    creds,
    "SELECT concat(toString(type), ':', toString(toUnixTimestamp64Micro(event_time_microseconds)), ':', "
      <> "toString(exception_code)) FROM system.query_log "
      <> "WHERE serverUUID() = toUUID('#{replica.server_uuid}') AND query_id = '#{query_id}' AND is_initial_query = 1 AND user = '#{replica.writer_user}' "
      <> "AND query_kind = 'Insert' AND has(tables, '#{replica.database_name}.#{table}') "
      <> "AND type IN ('QueryFinish', 'ExceptionBeforeStart', 'ExceptionWhileProcessing') LIMIT 2 FORMAT TabSeparated")?
  case response_lines(result) do
    [] -> Ok(None)
    [evidence] -> Ok(Some(evidence))
    _ -> Err("ClickHouse returned multiple terminal events for a single write attempt")
  end
end

fn projected_row(table_name :: LoadTable, retention :: Int, row :: PartRow) -> String!String do
  let fields = case parse_json_value(row.payload)? do
    JsonObject(values) -> values
    _ -> return Err("frozen ClickHouse projection must be a JSON object")
  end
  let names = List.map(fields, fn field -> Tuple.first(field) end)
  let reserved = ["rec_seq", "project_id", "ts", "retention_days", "gen"]
  if Set.size(Set.from_list(names)) != List.length(names)
    || List.any(names, fn name -> List.contains(reserved, name) end) do
    return Err("frozen ClickHouse projection repeats a field or overrides writer-owned columns")
  end
  if row.project_id < 1 || row.project_id > 4294967295 || retention < 1 || retention > 65535 do
    return Err("frozen ClickHouse projection has an invalid project or retention")
  end
  let _ = U64.parse(row.rec_seq)?
  let date = DateTime.from_unix_secs(row.ts_ns / 1000000000)?
  let fraction = "000000000#{row.ts_ns % 1000000000}"
  let nanoseconds = String.slice(fraction, String.length(fraction) - 9, String.length(fraction))
  let seconds = String.replace(String.slice(DateTime.to_iso8601(date), 0, 19), "T", " ")
  let columns = [
    ("rec_seq", JsonNumber(row.rec_seq)),
    ("project_id", JsonNumber("#{row.project_id}")),
    ("ts", JsonString("#{seconds}.#{nanoseconds}")),
    ("retention_days", JsonNumber("#{retention}"))
  ]
  let columns = case table_name do
    Logs -> columns
    Events -> [("gen", JsonNumber("0"))] ++ columns
  end
  encode_json_value(JsonObject(columns ++ fields))
end

pub fn insert_body(table_name :: LoadTable,
  retention :: Map<Int, Int>,
  missing :: List<PartRow>) -> String!String do
  let rows = for row in missing do
    if !Map.has_key(retention, row.project_id) do
      return Err("prepared ClickHouse part is missing pinned project retention")
    end
    projected_row(table_name, Map.get(retention, row.project_id), row)?
  end
  Ok(String.join(rows, "\n") <> "\n")
end

## The request handle is consumed by one POST. The caller holds a newly
## committed send permit. Its response is never used as drain evidence.
pub fn send_insert(replica :: DirectReplica,
  creds :: ReplicaCredentials,
  query_id :: String,
  table_name :: LoadTable,
  token :: String,
  body :: String) -> Unit!String do
  let table = table_text(table_name)
  let query = "INSERT INTO `#{replica.database_name}`.#{table} "
    <> "SETTINGS insert_deduplicate = 1, insert_deduplication_token = '#{token}', "
    <> "input_format_skip_unknown_fields = 0, input_format_allow_errors_num = 0 FORMAT JSONEachRow"
  let _ = clickhouse_post(replica,
    replica.writer_user,
    creds.writer_password,
    query,
    body,
    query_id)?
  Ok(())
end
