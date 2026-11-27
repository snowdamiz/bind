from QueryRelation import QueryWindow

pub struct QueryTime do
  window :: QueryWindow
  interval_seconds :: Option<Int>
  compare_previous :: Bool
end

pub fn decode_timestamp_ns(value :: Json) -> Int!String do
  let text = Json.as_string(value)?
  case String.to_int(text) do
    Some(number) when "#{number}" == text -> Ok(number)
    _ -> Err("Expected a signed 64-bit decimal string.")
  end
end

pub fn duration_ns(text :: String) -> Int!String do
  let size = String.length(text)
  if size < 2 || size > 20 do
    return Err("Use a positive duration such as 5m or 7d.")
  end
  let magnitude = String.slice(text, 0, size - 1)
  let amount = case String.to_int(magnitude) do
    Some(value) when value > 0 && "#{value}" == magnitude -> value
    _ -> return Err("Use a positive duration such as 5m or 7d.")
  end
  let unit = case String.slice(text, size - 1, size) do
    "s" -> 1_000_000_000
    "m" -> 60_000_000_000
    "h" -> 3_600_000_000_000
    "d" -> 86_400_000_000_000
    "w" -> 604_800_000_000_000
    _ -> return Err("Use a duration unit of s, m, h, d, or w.")
  end
  if amount > 9_223_372_036_854_775_807 / unit do
    return Err("The duration exceeds the nanosecond range.")
  end
  Ok(amount * unit)
end

pub fn parse_rfc3339_ns(text :: String) -> Int!String do
  let size = String.length(text)
  if size < 20
    || size > 35
    || !Regex.is_match(~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|[+-][0-9]{2}:[0-9]{2})\z/,
      text) do
    return Err("Use an RFC 3339 timestamp with a zone and at most nine fractional digits.")
  end
  let zone = if String.ends_with(text, "Z") do
    size - 1
  else
    size - 6
  end
  let whole = String.slice(text, 0, 19) <> String.slice(text, zone, size)
  let seconds = DateTime.to_unix_secs(DateTime.from_iso8601(whole)?)
  let fraction = if zone == 19 do
    0
  else
    let digits = String.slice(text, 20, zone)
    let nanos = String.slice(digits <> "000000000", 0, 9)
    Option.unwrap_or(String.to_int(nanos), 0)
  end
  if seconds < -9_223_372_037
    || seconds > 9_223_372_036
    || (seconds == -9_223_372_037 && fraction < 145_224_192)
    || (seconds == 9_223_372_036 && fraction > 854_775_807) do
    return Err("The timestamp exceeds the signed 64-bit nanosecond range.")
  end
  if seconds == -9_223_372_037 do
    # Multiplying this floor second overflows before adding the fraction.
    return Ok(-9_223_372_036_854_775_808 + (fraction - 145_224_192))
  end
  Ok(seconds * 1_000_000_000 + fraction)
end

fn bounds(value :: Json, now_ns :: Int) -> QueryWindow!String do
  case (Json.object_get(value, "range"),
    Json.object_get(value, "from"),
    Json.object_get(value, "until"),
    Json.object_get(value, "from_ns"),
    Json.object_get(value, "until_ns")) do
    (Ok(range), Err(_), Err(_), Err(_), Err(_)) ->
      let span = duration_ns(Json.as_string(range)?)?
      if now_ns < -9_223_372_036_854_775_808 + span do
        return Err("The relative time range exceeds the nanosecond range.")
      end
      Ok(QueryWindow { from_ns: now_ns - span, until_ns: now_ns })
    (Err(_), Ok(from), Ok(until), Err(_), Err(_)) ->
      Ok(QueryWindow {
        from_ns: parse_rfc3339_ns(Json.as_string(from)?)?,
        until_ns: parse_rfc3339_ns(Json.as_string(until)?)?
      })
    (Err(_), Err(_), Err(_), Ok(from), Ok(until)) ->
      Ok(QueryWindow { from_ns: decode_timestamp_ns(from)?, until_ns: decode_timestamp_ns(until)? })
    _ -> Err("Send one time range as range, from and until, or from_ns and until_ns.")
  end
end

pub fn decode_query_time(value :: Json, now_ns :: Int) -> QueryTime!String do
  let window = bounds(value, now_ns)?
  if window.from_ns >= window.until_ns do
    return Err("The time range must start before it ends.")
  end
  let interval_seconds = case Json.object_get(value, "interval") do
    Err(_) -> None
    Ok(interval) ->
      let text = Json.as_string(interval)?
      if text == "auto" do
        None
      else
        Some(duration_ns(text)? / 1_000_000_000)
      end
  end
  let compare_previous = case Json.object_get(value, "compare") do
    Err(_) -> false
    Ok(mode) ->
      if Json.as_string(mode)? != "previous_period" do
        return Err("Use previous_period for time comparison.")
      end
      true
  end
  Ok(QueryTime {
    window: window,
    interval_seconds: interval_seconds,
    compare_previous: compare_previous
  })
end
