from Logs import LogComparison, LogCursor, LogDimension, LogFilter, LogsQuery
from LogBounds import valid_filter_count, valid_in_count, valid_window, valid_page_size, valid_cursor

from QueryTime import decode_timestamp_ns, resolve_time_range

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
  if !valid_in_count(size) do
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
      if !valid_filter_count(count) do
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

fn decode_query(body :: Json, from_ns :: Int, until_ns :: Int) -> LogsQuery!String do
  if Json.as_string(Json.object_get(body, "kind")?)? != "logs" do
    return Err("Use kind logs.")
  end
  if !valid_window(from_ns, until_ns) do
    return Err("Use a nonempty time range of at most 30 days.")
  end
  let limit = case Json.object_get(body, "limit") do
    Err(_) -> 100
    Ok(value) -> Json.as_int(value)?
  end
  if !valid_page_size(limit) do
    return Err("Use a page size of 1 to 200.")
  end
  let text = case Json.object_get(body, "text") do
    Err(_) -> None
    Ok(value) -> Some(Json.as_string(value)?)
  end
  let cursor = decode_cursor(body)?
  case cursor do
    Some(position) ->
      if !valid_cursor(from_ns, until_ns, position.ts_ns) do
        return Err("Cursor must be within the resolved range.")
      end
    None -> ()
  end
  Ok(LogsQuery { from_ns: from_ns, until_ns: until_ns, limit: limit,
    text: text, filters: decode_filters(body)?, page_after: cursor })
end

# These conversions consume the already schema-validated shapes. Neither
# admits project authority; that is a separate argument to the reader.
pub fn decode_resolved_logs_query(raw :: String) -> LogsQuery!String do
  let body = Json.parse(raw)?
  let from_ns = decode_timestamp_ns(Json.object_get(body, "from_ns")?)?
  let until_ns = decode_timestamp_ns(Json.object_get(body, "until_ns")?)?
  decode_query(body, from_ns, until_ns)
end

pub fn resolve_logs_ir_query(raw :: String, now_ns :: Int) -> LogsQuery!String do
  let body = Json.parse(raw)?
  let time = Json.object_get(body, "time")?
  let window = resolve_time_range(time, now_ns)?
  decode_query(body, window.from_ns, window.until_ns)
end
