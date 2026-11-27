from Logs import LogComparison, LogCursor, LogDimension, LogFilter, LogsQuery
from QueryRelation import QueryWindow
from QueryTime import decode_query_time, decode_timestamp_ns

fn decimal_u64(value :: Json) -> U64!String do
  let text = Json.as_string(value)?
  let number = U64.parse(text)?
  if U64.to_string(number) != text do
    return Err("Expected an unsigned 64-bit decimal string.")
  end
  Ok(number)
end

fn comparison(op :: String) -> LogComparison!String do
  case op do
    "eq" -> Ok(LogComparison.Eq)
    "ne" -> Ok(LogComparison.Ne)
    "gt" -> Ok(LogComparison.Gt)
    "gte" -> Ok(LogComparison.Gte)
    "lt" -> Ok(LogComparison.Lt)
    "lte" -> Ok(LogComparison.Lte)
    _ -> Err("Unsupported filter operator.")
  end
end

fn values<T>(value :: Json, decode :: Fun(Json) -> Result<T, String>) -> List<T>!String do
  let size = Json.array_length(value)?
  if size < 1 || size > 16 do
    return Err("An in filter requires 1 to 16 values.")
  end
  let decoded = for index in 0..size do
    decode(Json.array_get(value, index)?)?
  end
  Ok(decoded)
end

fn text_filter(dimension :: LogDimension, op :: String, value :: Json) -> LogFilter!String do
  case op do
    "exists" -> Ok(LogFilter.TextExists(dimension))
    "in" -> Ok(LogFilter.TextIn(dimension, values(value, fn item -> Json.as_string(item) end)?))
    "contains" -> Ok(LogFilter.TextContains(dimension, Json.as_string(value)?))
    _ -> Ok(LogFilter.TextCompare(dimension, comparison(op)?, Json.as_string(value)?))
  end
end

fn filter_value(filter :: Json, op :: String) -> Json!String do
  if op != "exists" do
    return Json.object_get(filter, "value")
  end
  case Json.object_get(filter, "value") do
    Err(_) -> Json.parse("null")
    Ok(value) ->
      if Json.is_null(value) || Json.as_bool(value) == Ok(true) do
        Ok(value)
      else
        Err("An exists filter accepts an omitted, null, or true value.")
      end
  end
end

fn decode_filter(filter :: Json) -> LogFilter!String do
  let field = Json.as_string(Json.object_get(filter, "field")?)?
  let op = Json.as_string(Json.object_get(filter, "op")?)?
  let value = filter_value(filter, op)?
  case field do
    "env" -> text_filter(LogDimension.Env, op, value)
    "service" -> text_filter(LogDimension.Service, op, value)
    "release" -> text_filter(LogDimension.Release, op, value)
    "severity" ->
      case op do
        "exists" -> Ok(LogFilter.SeverityExists)
        "in" -> Ok(LogFilter.SeverityIn(values(value, fn item -> Json.as_int(item) end)?))
        _ -> Ok(LogFilter.SeverityCompare(comparison(op)?, Json.as_int(value)?))
      end
    "template_id" ->
      case op do
        "exists" -> Ok(LogFilter.TemplateExists)
        "in" -> Ok(LogFilter.TemplateIn(values(value, decimal_u64)?))
        _ -> Ok(LogFilter.TemplateCompare(comparison(op)?, decimal_u64(value)?))
      end
    _ -> Err("Unsupported log filter field.")
  end
end

fn decode_filters(body :: Json) -> List<LogFilter>!String do
  case Json.object_get(body, "filters") do
    Err(_) -> Ok([])
    Ok(filters) ->
      let count = Json.array_length(filters)?
      if count > 16 do
        return Err("Send at most 16 filters.")
      end
      let decoded = for index in 0..count do
        decode_filter(Json.array_get(filters, index)?)?
      end
      Ok(decoded)
  end
end

fn decode_cursor(body :: Json) -> Option<LogCursor>!String do
  case Json.object_get(body, "page_after") do
    Err(_) -> Ok(None)
    Ok(cursor) ->
      if Json.is_null(cursor) do
        return Ok(None)
      end
      Ok(Some(LogCursor {
        ts_ns: decode_timestamp_ns(Json.object_get(cursor, "ts_ns")?)?,
        rec_seq: decimal_u64(Json.object_get(cursor, "rec_seq")?)?
      }))
  end
end

fn has_any_key(value :: Json, keys :: List<String>) -> Bool do
  List.any(keys,
    fn key -> case Json.object_get(value, key) do
      Ok(_) -> true
      Err(_) -> false
    end end)
end

fn decode_window(body :: Json, history :: Bool, now_ns :: Int) -> QueryWindow!String do
  case Json.object_get(body, "time") do
    Err(_) ->
      Ok(QueryWindow {
        from_ns: decode_timestamp_ns(Json.object_get(body, "from_ns")?)?,
        until_ns: decode_timestamp_ns(Json.object_get(body, "until_ns")?)?
      })
    Ok(time) ->
      if !history || has_any_key(body, ["from_ns", "until_ns", "page_after"]) do
        return Err("Use resolved nanosecond bounds for a subscription or page cursor.")
      end
      case Json.object_get(body, "source") do
        Err(_) -> ()
        Ok(source) ->
          if Json.as_string(Json.object_get(source, "scope")?)? != "project"
            || has_any_key(source, ["event", "events"]) do
            return Err("Use project scope for a logs query.")
          end
      end
      if has_any_key(time, ["interval", "compare"]) do
        return Err("Logs time ranges do not accept grouping or comparison.")
      end
      let decoded = decode_query_time(time, now_ns)?
      Ok(decoded.window)
  end
end

fn decode_query(body :: Json, history :: Bool, now_ns :: Int) -> LogsQuery!String do
  if Json.as_string(Json.object_get(body, "kind")?)? != "logs" do
    return Err("Use kind logs.")
  end
  let window = decode_window(body, history, now_ns)?
  let from_ns = window.from_ns
  let until_ns = window.until_ns
  let max_span = 2_592_000_000_000_000
  if history
    && (from_ns >= until_ns
      || (from_ns <= 9_223_372_036_854_775_807 - max_span && until_ns > from_ns + max_span)) do
    return Err("Use a nonempty time range of at most 30 days.")
  end
  let text = case Json.object_get(body, "text") do
    Err(_) -> None
    Ok(value) -> Some(Json.as_string(value)?)
  end
  let limit = case Json.object_get(body, "limit") do
    Err(_) -> 100
    Ok(value) -> Json.as_int(value)?
  end
  Ok(LogsQuery {
    from_ns: from_ns,
    until_ns: until_ns,
    filters: decode_filters(body)?,
    text: text,
    limit: limit,
    page_after: decode_cursor(body)?
  })
end

pub fn decode_logs_query(raw :: String) -> LogsQuery!String do
  decode_query(Json.parse(raw)?, true, DateTime.to_unix_ms(DateTime.utc_now()) * 1_000_000)
end

## The saved ItemSpec has passed the closed query schema before compilation.
pub fn decode_saved_logs_query(raw :: String, now_ns :: Int) -> LogsQuery!String do
  let body = Json.parse(raw)?
  let _ = Json.object_get(body, "time")?
  decode_query(body, true, now_ns)
end

pub fn decode_logs_subscription(raw :: String) -> LogsQuery!String do
  let body = Json.parse(raw)?
  case (Json.object_get(body, "project_id"), Json.object_get(body, "scope")) do
    (Err(_), Err(_)) -> decode_query(body, false, 0)
    _ -> Err("The live scope is the project in the socket path.")
  end
end
