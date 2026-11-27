from CandidatePayload import compare_ids
from RecordJson import JsonValue, encode_json_value, parse_json_value

fn members(value :: JsonValue) -> List<(String, JsonValue)> do
  case value do
    JsonObject(entries) -> entries
    _ -> []
  end
end

pub fn query_members(query :: Json) -> List<(String, JsonValue)>!String do
  case parse_json_value(Json.encode(query))? do
    JsonObject(entries) -> Ok(entries)
    _ -> Err("query identity requires a Query IR object")
  end
end

pub fn member(entries :: List<(String, JsonValue)>, key :: String) -> JsonValue do
  case List.find(entries, fn ((name, _)) -> name == key end) do
    Some((_, value)) -> value
    None -> JsonNull
  end
end

pub fn ranking_value_text(value :: JsonValue) -> Option<String> do
  case value do
    JsonString(value) -> Some(value)
    _ -> None
  end
end

pub fn array_items(value :: JsonValue) -> List<JsonValue> do
  case value do
    JsonArray(items) -> items
    _ -> []
  end
end

pub fn read_query_value(value :: JsonValue, key :: String) -> JsonValue do
  member(members(value), key)
end

fn without(entries :: List<(String, JsonValue)>, excluded :: List<String>) -> List<(String, JsonValue)> do
  List.filter(entries, fn ((key, _)) -> !List.contains(excluded, key) end)
end

fn put(entries :: List<(String, JsonValue)>, key :: String, value :: JsonValue) -> List<(String, JsonValue)> do
  without(entries, [key]) ++ [(key, value)]
end

fn with_defaults(entries :: List<(String, JsonValue)>,
  defaults :: List<(String, JsonValue)>) -> List<(String, JsonValue)> do
  entries ++ List.filter(defaults, fn ((key, _)) ->
    !List.any(entries, fn ((existing, _)) -> key == existing end)
  end)
end

fn canonical(value :: JsonValue) -> JsonValue do
  case value do
    JsonObject(entries) ->
      let sorted = List.sort(entries, fn ((a, _), (b, _)) -> compare_ids(a, b) end)
      JsonObject(List.map(sorted, fn ((key, child)) -> (key, canonical(child)) end))
    JsonArray(items) -> JsonArray(List.map(items, canonical))
    JsonNumber(token) ->
      let integral = Regex.replace(~r/\A(-?[0-9]+)\.0+\z/, token, "\${1}")
      JsonNumber(if integral == "-0" do "0" else integral end)
    _ -> value
  end
end

fn fingerprint(entries :: List<(String, JsonValue)>) -> String!String do
  let encoded = encode_json_value(canonical(JsonObject(entries)))?
  Ok(Crypto.sha256_hex(Bytes.from_utf8(encoded)))
end

pub fn source_events(value :: JsonValue) -> List<String> do
  case ranking_value_text(read_query_value(value, "event")) do
    Some(event) -> [event]
    None -> List.flat_map(array_items(read_query_value(value, "events")), fn value ->
      case ranking_value_text(value) do
        Some(event) -> [event]
        None -> []
      end
    end)
  end
end

fn source_identity(source :: JsonValue) -> JsonValue do
  let events = source_events(source)
  if List.length(events) == 0 do
    source
  else
    JsonObject([("events", JsonArray(List.map(List.sort(events, compare_ids), fn id -> JsonString(id) end)))])
  end
end

fn aliases(measures :: List<JsonValue>) -> Map<String, String> do
  let pairs = for (index, measure) in List.enumerate(measures) do
    case ranking_value_text(read_query_value(measure, "name")) do
      Some(name) -> [(name, "m#{index}")]
      None -> []
    end
  end
  Map.from_list(List.flatten(pairs))
end

fn measure_identity(measure :: JsonValue, names :: Map<String, String>) -> JsonValue do
  let entries = without(members(measure), ["name"])
  case ranking_value_text(member(entries, "formula")) do
    Some(formula) ->
      # Rewrite whole references to positional aliases before removing whitespace.
      let marked = Regex.replace(~r/[a-z][a-z0-9_]*/, formula, "\0\${0}\0")
      let tokens = String.split(marked, "\0")
      let renamed = List.map(tokens, fn token ->
        if Map.has_key(names, token) do Map.get(names, token) else token end
      end)
      let expression = Regex.replace(~r/\s+/, String.join(renamed, ""), "")
      JsonObject(put(entries, "formula", JsonString(expression)))
    None -> JsonObject(with_defaults(entries, [("where", JsonArray([]))]))
  end
end

fn descending(by :: String) -> JsonValue do
  JsonObject([("by", JsonString(by)), ("direction", JsonString("desc"))])
end

fn normalize_sort(entries :: List<(String, JsonValue)>,
  names :: Map<String, String>) -> List<(String, JsonValue)> do
  let sort = members(member(entries, "sort"))
  case ranking_value_text(member(sort, "by")) do
    Some(name) when Map.has_key(names, name) ->
      put(entries, "sort", JsonObject(put(sort, "by", JsonString(Map.get(names, name)))))
    _ -> entries
  end
end

fn where_selector(value :: JsonValue) -> JsonValue do
  JsonObject(with_defaults(without(members(value), ["label"]), [("where", JsonArray([]))]))
end

fn normalize_kind(entries :: List<(String, JsonValue)>, kind :: String) -> List<(String, JsonValue)> do
  let empty = JsonArray([])
  case kind do
    "series" -> with_defaults(entries, [("group_by", empty)])
    "breakdown" -> with_defaults(entries,
      [("limit", JsonNumber("50")), ("other_bucket", JsonBool(false)), ("sort", descending("m0"))])
    "entities" -> with_defaults(entries, [("limit", JsonNumber("50")), ("sort", descending("m0"))])
    "funnel" ->
      let steps = List.map(array_items(member(entries, "steps")), where_selector)
      with_defaults(put(entries, "steps", JsonArray(steps)), [("entity", JsonString("actor")), ("group_by", empty)])
    "retention" ->
      let cohort = where_selector(member(entries, "cohort"))
      let returning = member(entries, "return")
      let return_options = where_selector(returning)
      let events = source_events(returning)
      let normalized = if List.length(events) == 0 do
        return_options
      else
        let source = members(source_identity(returning))
        JsonObject(put(source, "where", read_query_value(return_options, "where")))
      end
      with_defaults(put(put(entries, "cohort", cohort), "return", normalized), [("entity", JsonString("actor"))])
    "distribution" -> with_defaults(entries, [("buckets", JsonNumber("12")), ("percentiles", empty)])
    "rows" ->
      let sort = JsonObject([("field", JsonString("ts")), ("direction", JsonString("desc"))])
      with_defaults(entries, [("limit", JsonNumber("100")), ("sort", sort)])
    "logs" -> with_defaults(entries,
      [("limit", JsonNumber("100")), ("source", JsonObject([("scope", JsonString("project"))]))])
    "entity_timeline" -> with_defaults(entries, [("limit", JsonNumber("100")), ("order", JsonString("asc"))])
    _ -> entries
  end
end

pub struct QueryIdentity do
  query_hash :: String
  measure_hash :: Option<String>
end

pub fn query_identity(raw :: List<(String, JsonValue)>) -> QueryIdentity!String do
  let kind = Option.ok_or(ranking_value_text(member(raw, "kind")), "query identity requires a Query IR kind")?
  let measures = array_items(member(raw, "measures"))
  let names = aliases(measures)
  let time = without(members(member(raw, "time")), ["range", "from", "until", "from_ns", "until_ns"])
  let timing = if kind == "series" do with_defaults(time, [("interval", JsonString("auto"))]) else time end
  let base = without(raw, ["time", "from_ns", "until_ns"])
  let timed = if List.length(timing) > 0 do put(base, "time", JsonObject(timing)) else base end
  let defaults = with_defaults(timed, [("filters", JsonArray([]))])
  let scoped = case member(defaults, "source") do
    JsonNull -> defaults
    source -> put(defaults, "source", source_identity(source))
  end
  let named = if List.length(measures) == 0 do
    scoped
  else
    put(scoped, "measures", JsonArray(List.map(measures, fn measure -> measure_identity(measure, names) end)))
  end
  let normalized = normalize_kind(normalize_sort(named, names), kind)
  let query_hash = fingerprint(normalized)?
  let measure_hash = if (kind == "scalar" || kind == "series") && List.length(measures) > 0 do
    Some(fingerprint([
      ("source", member(normalized, "source")), ("filters", member(normalized, "filters")),
      ("measures", member(normalized, "measures"))
    ])?)
  else
    None
  end
  Ok(QueryIdentity { query_hash: query_hash, measure_hash: measure_hash })
end
