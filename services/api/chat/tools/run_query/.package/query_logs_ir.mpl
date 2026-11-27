from ChatToolScope import ChatToolScope
from EventVisibility import EventDeletionJournal
from Kinds.Logs.ScopedLogs import ScopedLogOrder, compile_logs
from Logs import LogsQuery
from LogsInput import decode_saved_logs_query
from QueryExecution import ScopedQuery
from QueryRelation import ScopedRelation
from RecordJson import JsonValue

fn closed(value :: JsonValue, allowed :: List<String>) -> Map<String, JsonValue>!String do
  case value do
    JsonObject(entries) ->
      let keys = List.map(entries, fn((key, _)) -> key end)
      if List.all(keys, fn key -> List.contains(allowed, key) end) do
        Ok(Map.from_list(entries))
      else
        Err("unsupported logs IR member")
      end
    _ -> Err("logs IR requires an object")
  end
end

pub fn prepare_chat_logs_ir(raw :: String,
  value :: JsonValue,
  scope :: ChatToolScope,
  journal :: EventDeletionJournal) -> (ScopedQuery, Int)!String do
  let fields = closed(value, ["kind", "source", "time", "text", "filters", "limit"])?
  if !Map.has_key(fields, "source") || !Map.has_key(fields, "time") do
    return Err("logs IR requires source and time")
  end
  let source = closed(Map.get(fields, "source"), ["scope"])?
  if !Map.has_key(source, "scope") || Map.get(source, "scope") != JsonString("project") do
    return Err("logs IR requires project scope")
  end
  let _ = closed(Map.get(fields, "time"), ["range", "from", "until", "from_ns", "until_ns"])?
  if Map.has_key(fields, "filters") do
    case Map.get(fields, "filters") do
      JsonArray(filters) ->
        for filter in filters do
          let _ = closed(filter, ["field", "op", "value"])?
          ()
        end
      _ -> return Err("logs IR filters require an array")
    end
  end
  let query :: LogsQuery = decode_saved_logs_query(raw, scope.cutoff_ns)?
  if query.until_ns > scope.cutoff_ns || query.from_ns < 0 do
    return Err("logs IR requires a time range ending by the cutoff")
  end
  let compiled = compile_logs(scope.project_id, journal, query, ScopedLogOrder.History)?
  # run_query returns one result. Use the requested limit without the paging sentinel.
  let bindings = for binding in compiled.parameters do
    if binding.name == "param_page_size" do
      %{binding | value: "#{query.limit}"}
    else
      binding
    end
  end
  let statement = ScopedRelation {
    project_id: compiled.project_id,
    sql: compiled.sql,
    parameters: bindings
  }
  Ok((ScopedQuery { statement: statement, from_ns: query.from_ns, bucket: None }, query.until_ns))
end
