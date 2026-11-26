from EventVisibility import EventVisibilitySnapshot, EventDeletionJournal, compile_event_predicate

pub struct ClickHouseEventReader do
  endpoint :: String
  user :: String
  password :: String
end

pub struct EventCountQuery do
  event_id :: U64
  from_ms :: Int
  until_ms :: Int
  env :: Option<String>
end

## Count visible base events for a half-open interval, including dirty minutes.
## Rollup recomputes can use the same snapshot and compile_event_predicate.
pub fn count_visible_events(reader :: ClickHouseEventReader,
  snapshot :: EventVisibilitySnapshot,
  journal :: EventDeletionJournal,
  query :: EventCountQuery) -> U64!String do
  if query.from_ms >= query.until_ms do
    return Err("event count requires a nonempty time range")
  end
  if String.contains(reader.endpoint, "?") || String.contains(reader.endpoint, "#") do
    return Err("ClickHouse endpoint must have no query string or fragment")
  end
  let predicate = compile_event_predicate(snapshot, journal)?
  let project = "#{predicate.project_id}"
  let request = Http.build(:post, reader.endpoint)
    |> Http.header("X-ClickHouse-User", reader.user)
    |> Http.header("X-ClickHouse-Key", reader.password)
    |> Http.query("SQL_bind_project", project)
    |> Http.query("readonly", "1")
    |> Http.query("quota_key", project)
    |> Http.query("wait_end_of_query", "1")
    |> Http.query("param_event_id", U64.to_string(query.event_id))
    |> Http.query("param_event_from_ms", "#{query.from_ms}")
    |> Http.query("param_event_until_ms", "#{query.until_ms}")
    |> Http.timeout(12000)
    |> Http.max_redirects(0)
    |> Http.max_response_bytes(4096)
  let (request, env_sql) = case query.env do
    None -> (request, "")
    Some(env) ->
      let bytes = Bytes.from_utf8(env)
      if Bytes.length(bytes) > 1024 do
        return Err("event count environment exceeds 1024 bytes")
      end
      (Http.query(request, "param_event_env", Bytes.to_hex(bytes)), "AND env = unhex({event_env:String})")
  end
  let sql = """
SELECT count()
FROM bind.events
WHERE #{predicate.sql}
  AND event_id = {event_id:UInt64}
  AND ts >= fromUnixTimestamp64Milli({event_from_ms:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({event_until_ms:Int64}, 'UTC')
  #{env_sql}
FORMAT TabSeparatedRaw
"""
  if Bytes.length(Bytes.from_utf8(sql)) > 196608 do
    return Err("event count exceeds the ClickHouse SQL body budget")
  end
  case Http.send(Http.body(request, sql)) do
    Ok(response) ->
      if response.status == 200 do
        U64.parse(String.trim(response.body))
      else
        Err("ClickHouse event count failed: HTTP #{response.status}")
      end
    Err(_) -> Err("ClickHouse event count transport failed")
  end
end
