from Ir.AggregateIr import decode_aggregate_ir, measure_names
from QueryTime import duration_ns
from RecordJson import JsonValue, encode_json_value

pub struct Builtin do
  name :: String
  scope :: List<(String, String)>
  groups :: List<String>
end

pub type AlertQuery do
  Ir(List<(String, JsonValue)>)
  Rollup(Builtin)
  NoQuery
end

pub type AlertComparison do
  PreviousWindow
  Offset(Int)
end

pub struct RuleSpec do
  document :: String
  query :: AlertQuery
  window_ns :: Int
  delay_ns :: Int
  comparison :: Option<AlertComparison>
  cadence :: String
end

pub fn rule_id(value :: String) -> Bool do
  Regex.is_match(~r/\Aalr_[A-Za-z0-9]{4,64}\z/, value)
end

pub fn object(value :: JsonValue, allowed :: List<String>) -> List<(String, JsonValue)>!String do
  let entries = case value do
    JsonObject(entries) -> entries
    _ -> return Err("Expected an object.")
  end
  let keys = List.map(entries, fn((key, _)) -> key end)
  if Set.size(Set.from_list(keys)) != List.length(keys) do
    return Err("Object keys must be unique.")
  end
  if !List.all(keys, fn key -> List.contains(allowed, key) end) do
    return Err("An object contains an unsupported field.")
  end
  Ok(entries)
end

pub fn lookup(fields :: List<(String, JsonValue)>, key :: String) -> Option<JsonValue> do
  case List.find(fields, fn((name, _)) -> name == key end) do
    Some((_, value)) -> Some(value)
    None -> None
  end
end

fn field(fields :: List<(String, JsonValue)>, key :: String) -> JsonValue do
  Option.unwrap_or(lookup(fields, key), JsonNull)
end

fn with_default(fields :: List<(String, JsonValue)>, key :: String, fallback :: JsonValue) -> JsonValue do
  Option.unwrap_or(lookup(fields, key), fallback)
end

fn text(value :: JsonValue, max :: Int) -> String!String do
  case value do
    JsonString(value) when String.length(value) <= max && !String.contains(value, "\0") ->
      Ok(value)
    _ -> Err("Expected a bounded string.")
  end
end

fn label(value :: JsonValue, max :: Int) -> String!String do
  let label = String.trim(text(value, max)?)
  if label == "" do Err("A label cannot be empty.") else Ok(label) end
end

fn choice(value :: JsonValue, allowed :: List<String>) -> String!String do
  let selected = text(value, 64)?
  if List.contains(allowed, selected) do
    Ok(selected)
  else
    Err("Use one of: #{String.join(allowed, ", ")}.")
  end
end

fn pick(fields :: List<(String, JsonValue)>, name :: String, fallback :: String,
  allowed :: List<String>) -> String!String do
  choice(with_default(fields, name, JsonString(fallback)), allowed)
end

fn boolean(value :: JsonValue) -> Bool!String do
  case value do
    JsonBool(flag) -> Ok(flag)
    _ -> Err("Expected true or false.")
  end
end

fn number(value :: JsonValue, lower :: Float, upper :: Float) -> Float!String do
  case value do
    JsonNumber(token) ->
      case String.to_float(token) do
        Some(parsed) when parsed >= lower && parsed <= upper -> Ok(parsed)
        _ -> Err("Number is outside the supported range.")
      end
    _ -> Err("Expected a number.")
  end
end

fn integer(value :: JsonValue, lower :: Int, upper :: Int) -> Int!String do
  case value do
    JsonNumber(token) ->
      case String.to_int(token) do
        Some(parsed) when parsed >= lower && parsed <= upper && "#{parsed}" == token -> Ok(parsed)
        _ -> Err("Integer is outside the supported range.")
      end
    _ -> Err("Expected an integer.")
  end
end

fn array(value :: JsonValue, maximum :: Int) -> List<JsonValue>!String do
  case value do
    JsonArray(items) when List.length(items) <= maximum -> Ok(items)
    _ -> Err("Expected a bounded array.")
  end
end

fn unique<T>(items :: List<T>) -> Unit!String do
  if Set.size(Set.from_list(items)) == List.length(items) do
    Ok(())
  else
    Err("Array entries must be unique.")
  end
end

fn interval(value :: JsonValue, max_ns :: Int, allow_zero :: Bool) -> Int!String do
  let duration = text(value, 20)?
  if allow_zero && duration == "0s" do
    return Ok(0)
  end
  let ns = duration_ns(duration)?
  if ns > max_ns do Err("Duration exceeds the save limit.") else Ok(ns) end
end

fn check_storage(value :: JsonValue) -> Bool do
  case value do
    JsonString(text) -> !String.contains(text, "\0")
    JsonNumber(token) -> String.length(token) <= 128
      && Regex.is_match(~r/\A-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]{1,3})?\z/, token)
    JsonArray(items) -> List.all(items, check_storage)
    JsonObject(entries) -> List.all(entries, fn((key, child)) ->
      !String.contains(key, "\0") && check_storage(child) end)
    _ -> true
  end
end

fn ownership(value :: JsonValue, expected_origin :: String) -> JsonValue!String do
  let entries = object(value, ["origin", "pinned", "user_modified"])?
  let origin = pick(entries, "origin", expected_origin, [expected_origin])?
  let pinned = boolean(with_default(entries, "pinned", JsonBool(false)))?
  let paths = for item in array(with_default(entries, "user_modified", JsonArray([])), 64)? do
    let path = text(item, 128)?
    if !Regex.is_match(~r/\A[a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)*\z/, path) do
      return Err("Ownership paths must be dot-separated field names.")
    end
    path
  end
  unique(paths)?
  Ok(JsonObject([
    ("origin", JsonString(origin)),
    ("pinned", JsonBool(pinned)),
    ("user_modified", JsonArray(List.map(paths, fn path -> JsonString(path) end)))
  ]))
end

fn validate_provenance(value :: JsonValue) -> Unit!String do
  let entries = object(value, ["created_by", "run", "thread", "reason", "archetype"])?
  let _ = choice(field(entries, "created_by"), ["user", "chat"])?
  for (name, value) in entries do
    let content = text(value, 500)?
    if String.trim(content) == "" do
      return Err("Provenance fields cannot be empty.")
    end
    let valid = case name do
      "run" -> Regex.is_match(~r/\Arun_[A-Za-z0-9]{4,64}\z/, content)
      "thread" -> Regex.is_match(~r/\Athr_[A-Za-z0-9]{4,64}\z/, content)
      "archetype" -> Regex.is_match(~r/\A[a-z][a-z0-9_]{0,63}\z/, content)
      _ -> true
    end
    if !valid do
      return Err("Invalid provenance identifier.")
    end
  end
  Ok(())
end

fn builtin(value :: JsonValue) -> Builtin!String do
  let fields = object(value, ["builtin", "scope", "group_by"])?
  let name = choice(field(fields, "builtin"),
    ["log_count", "error_count", "error_rate", "event_count", "active_actors"])?
  let dimensions = if name == "active_actors" do ["env", "event"] else
    ["env", "service", "template", "event", "severity"]
  end
  let accepted_scope = if name == "active_actors" do ["env"] else ["env", "service"] end
  let scope = for (key, value) in object(with_default(fields, "scope", JsonObject([])), accepted_scope)? do
    (key, text(value, 256)?)
  end
  let groups = for group in array(with_default(fields, "group_by", JsonArray([])), 2)? do
    choice(group, dimensions)?
  end
  unique(groups)?
  Ok(Builtin { name: name, scope: scope, groups: groups })
end

fn decode_query(value :: JsonValue, kind :: String, now_ns :: Int) -> (AlertQuery, List<String>)!String do
  let fields = case value do
    JsonObject(fields) -> fields
    _ -> return Err("This metric rule requires a query.")
  end
  if lookup(fields, "builtin") != None do
    let rollup = builtin(value)?
    if kind == "absence" && !List.contains(["log_count", "error_count", "event_count"], rollup.name) do
      return Err("An absence rule requires a count.")
    end
    return Ok((AlertQuery.Rollup(rollup), [rollup.name]))
  end
  if kind == "anomaly" do
    return Err("Anomaly rules require a built-in rollup.")
  end
  let shape = choice(field(fields, "kind"), ["scalar", "breakdown"])?
  if lookup(fields, "time") != None do
    return Err("Alert queries take their time from the rule window.")
  end
  if shape == "breakdown" do
    case field(fields, "group_by") do
      JsonArray([_]) -> ()
      _ -> return Err("Breakdown alerts require one group field.")
    end
    let _ = integer(with_default(fields, "limit", JsonNumber("50")), 1, 50)?
    if boolean(with_default(fields, "other_bucket", JsonBool(false)))? do
      return Err("Alert instances must correspond to real groups.")
    end
  end
  let ir = decode_aggregate_ir(encode_json_value(value)?, now_ns)?
  let measures = measure_names(ir)
  if kind == "absence" do
    case field(fields, "measures") do
      JsonArray([JsonObject(count)]) ->
        if field(count, "agg") != JsonString("count") do
          return Err("An absence rule requires one count measure.")
        end
      _ -> return Err("An absence rule requires one count measure.")
    end
  end
  Ok((AlertQuery.Ir(fields), measures))
end

fn condition(value :: JsonValue, kind :: String, measures :: List<String>) -> JsonValue!String do
  let accepted = if kind == "threshold" do ["measure", "op", "value", "resolve_value"] else ["measure"] end
  let fields = object(value, accepted)?
  let measure = case (lookup(fields, "measure"), measures) do
    (None, [only]) -> only
    (_, _) -> choice(field(fields, "measure"), measures)?
  end
  let target = [("measure", JsonString(measure))]
  if kind != "threshold" do
    return Ok(JsonObject(target))
  end
  let op = choice(field(fields, "op"), ["gt", "gte", "lt", "lte"])?
  let value = field(fields, "value")
  let resolve = with_default(fields, "resolve_value", value)
  let limit = 1.7976931348623157e308
  let firing = number(value, -limit, limit)?
  let recovery = number(resolve, -limit, limit)?
  if (String.starts_with(op, "g") && recovery > firing)
    || (String.starts_with(op, "l") && recovery < firing) do
    return Err("The recovery threshold must be on the non-firing side.")
  end
  Ok(JsonObject(target ++ [("op", JsonString(op)), ("value", value), ("resolve_value", resolve)]))
end

fn extras(kind :: String) -> List<String> do
  case kind do
    "threshold" -> ["query", "condition"]
    "change" -> ["query", "condition", "offset", "pct", "direction", "min_delta"]
    "anomaly" -> ["query", "condition", "k", "direction", "min_delta"]
    "absence" -> ["query", "condition", "lookback"]
    "ingestion_stopped" -> ["query"]
    "quota" -> ["thresholds"]
    "new_error_template" -> ["env", "min_count"]
    _ -> ["level"]
  end
end

fn extra_values(entries :: List<(String, JsonValue)>, kind :: String,
  window_ns :: Int) -> (List<(String, JsonValue)>, Option<AlertComparison>)!String do
  let limit = 1.7976931348623157e308
  case kind do
    "change" ->
      let offset = pick(entries, "offset", "window", ["window", "1d", "7d"])?
      let comparison = if offset == "window" do
        AlertComparison.PreviousWindow
      else
        AlertComparison.Offset(duration_ns(offset)?)
      end
      let pct = field(entries, "pct")
      let percent = number(pct, 0.0, limit)?
      if percent == 0.0 do return Err("Change percent must be positive.") end
      let direction = pick(entries, "direction", "either", ["up", "down", "either"])?
      let floor = field(entries, "min_delta")
      let _ = number(floor, 0.0, limit)?
      Ok(([("offset", JsonString(offset)), ("pct", pct), ("direction", JsonString(direction)),
        ("min_delta", floor)], Some(comparison)))
    "anomaly" ->
      let k = with_default(entries, "k", JsonNumber("3"))
      let factor = number(k, 0.0, limit)?
      if factor == 0.0 do return Err("Anomaly k must be positive.") end
      let direction = pick(entries, "direction", "either", ["up", "down", "either"])?
      let floor = field(entries, "min_delta")
      let _ = number(floor, 0.0, limit)?
      Ok(([("k", k), ("direction", JsonString(direction)), ("min_delta", floor)], None))
    "absence" ->
      let lookback = with_default(entries, "lookback", JsonString("24h"))
      let span = interval(lookback, 2_592_000_000_000_000, false)?
      if span < window_ns do return Err("Absence lookback must cover the rule window.") end
      Ok(([("lookback", lookback)], None))
    "quota" ->
      let thresholds = with_default(entries, "thresholds", JsonArray([JsonNumber("80"), JsonNumber("100")]))
      let points = for item in array(thresholds, 100)? do integer(item, 1, 100)? end
      unique(points)?
      if points == [] || points != List.sort(points, fn a, b -> a - b end) do
        return Err("Quota thresholds must be increasing percentages from 1 to 100.")
      end
      Ok(([("thresholds", thresholds)], None))
    "new_error_template" ->
      let env = label(field(entries, "env"), 256)?
      let count = integer(with_default(entries, "min_count", JsonNumber("5")), 1, 1_000_000)?
      Ok(([("env", JsonString(env)), ("min_count", JsonNumber("#{count}"))], None))
    "drift" ->
      let level = choice(field(entries, "level"), ["info", "warning", "breaking"])?
      Ok(([("level", JsonString(level))], None))
    _ -> Ok(([], None))
  end
end

pub fn decode_rule(value :: JsonValue, id :: String, now_ns :: Int, expected_origin :: String) -> RuleSpec!String do
  let fields = case value do
    JsonObject(fields) -> fields
    _ -> return Err("Expected a rule spec object.")
  end
  let kind = choice(field(fields, "type"), ["threshold", "change", "anomaly", "absence",
    "ingestion_stopped", "quota", "new_error_template", "drift"])?
  let common = ["id", "spec_version", "name", "type", "severity", "enabled", "window", "every",
    "for", "resolve_after", "delay", "no_data", "incident_per", "channels", "renotify", "ownership",
    "provenance"]
  let fields = object(value, common ++ extras(kind))?
  if field(fields, "id") != JsonString(id) || !rule_id(id) || !check_storage(value) do
    return Err("Use a matching alert ID and representable JSON values.")
  end
  let _ = integer(field(fields, "spec_version"), 1, 1)?
  let name = label(field(fields, "name"), 160)?
  let severity = pick(fields, "severity", "warning", ["info", "warning", "critical"])?
  let enabled = boolean(with_default(fields, "enabled", JsonBool(true)))?
  let channels = with_default(fields, "channels", JsonArray([]))
  if channels != JsonArray([]) do
    return Err("Channel references are unavailable. Use an empty list for the project defaults.")
  end
  let owner = ownership(with_default(fields, "ownership", JsonObject([])), expected_origin)?
  let provenance = case lookup(fields, "provenance") do
    Some(value) ->
      validate_provenance(value)?
      [("provenance", value)]
    None -> []
  end
  let fixed_ingestion = JsonObject([("builtin", JsonString("log_count")),
    ("scope", JsonObject([("env", JsonString("production"))])),
    ("group_by", JsonArray([JsonString("env"), JsonString("service")]))])
  let (query, settings) = case kind do
    "quota" -> (AlertQuery.NoQuery, [])
    "new_error_template" -> (AlertQuery.NoQuery, [])
    "drift" -> (AlertQuery.NoQuery, [])
    "ingestion_stopped" ->
      let query = builtin(with_default(fields, "query", fixed_ingestion))?
      if query.name != "log_count" || query.scope != [("env", "production")]
        || query.groups != ["env", "service"] do
        return Err("Ingestion stopped requires production log_count grouped by env and service.")
      end
      (AlertQuery.Rollup(query), [("query", fixed_ingestion)])
    _ ->
      let input = field(fields, "query")
      let (query, measures) = decode_query(input, kind, now_ns)?
      let cond = condition(with_default(fields, "condition", JsonObject([])), kind, measures)?
      (query, [("query", input), ("condition", cond)])
  end
  let (cadence_default, active_actors) = case query do
    AlertQuery.Rollup(query) -> ("1m", query.name == "active_actors")
    _ -> ("5m", false)
  end
  let window = with_default(fields, "window", JsonString(if kind == "ingestion_stopped" do "15m" else "5m" end))
  let day30 = 2_592_000_000_000_000
  let window_ns = interval(window, day30, false)?
  let period = with_default(fields, "for", JsonString(if kind == "ingestion_stopped" do "15m" else "5m" end))
  let hold_ns = interval(period, day30, true)?
  if kind == "ingestion_stopped" && (window_ns != 900_000_000_000 || hold_ns != 900_000_000_000) do
    return Err("Ingestion stopped uses a 15-minute window and hold.")
  end
  case query do
    AlertQuery.Rollup(_) when window_ns % 60_000_000_000 != 0 ->
      return Err("Rollup windows must be whole minutes.")
    _ -> ()
  end
  let delay = with_default(fields, "delay", JsonString(if active_actors do "5m" else "60s" end))
  let delay_ns = interval(delay, 3_600_000_000_000, true)?
  if active_actors && delay_ns < 300_000_000_000 do
    return Err("Active actors require at least five minutes of delay.")
  end
  let cadence = pick(fields, "every", cadence_default, ["1m", "5m", "15m", "1h"])?
  if kind == "quota" && cadence != "5m" do return Err("Quota cadence is five minutes.") end
  let recover = with_default(fields, "resolve_after", JsonString("5m"))
  let _ = interval(recover, day30, true)?
  let renotify = with_default(fields, "renotify", if severity == "critical" do
    JsonString("4h") else JsonNull end)
  if renotify != JsonNull do
    let _ = interval(renotify, day30, false)?
    ()
  end
  let no_data = pick(fields, "no_data", "keep", ["keep", "ok"])?
  let incident_per = pick(fields, "incident_per", "rule", ["rule", "instance"])?
  let (additional, comparison) = extra_values(fields, kind, window_ns)?
  let document = JsonObject([
    ("id", JsonString(id)), ("spec_version", JsonNumber("1")), ("name", JsonString(name)),
    ("type", JsonString(kind)), ("severity", JsonString(severity)), ("enabled", JsonBool(enabled)),
    ("window", window), ("every", JsonString(cadence)), ("for", period), ("resolve_after", recover),
    ("delay", delay), ("no_data", JsonString(no_data)), ("incident_per", JsonString(incident_per)),
    ("channels", channels), ("renotify", renotify), ("ownership", owner)
  ] ++ provenance ++ settings ++ additional)
  Ok(RuleSpec { document: encode_json_value(document)?, query: query,
    window_ns: window_ns, delay_ns: delay_ns, comparison: comparison, cadence: cadence })
end
