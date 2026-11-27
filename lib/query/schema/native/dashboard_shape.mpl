from DashboardShapeData import dashboard_shape_data
from RecordJson import JsonValue, parse_json_value

struct ShapeRules do
  nodes :: List<JsonValue>
  patterns :: Map<String, Regex>
end

fn as_object(value :: JsonValue) -> List<(String, JsonValue)> do
  case value do
    JsonObject(entries) -> entries
    _ -> []
  end
end

fn as_array(value :: JsonValue) -> List<JsonValue> do
  case value do
    JsonArray(entries) -> entries
    _ -> []
  end
end

fn as_text(value :: JsonValue) -> String do
  case value do
    JsonString(text) -> text
    _ -> ""
  end
end

fn integer(value :: JsonValue, default :: Int) -> Int do
  case value do
    JsonNumber(text) -> Option.unwrap_or(String.to_int(text), default)
    _ -> default
  end
end

fn number(value :: JsonValue) -> Option<Float> do
  case value do
    JsonNumber(text) -> String.to_float(text)
    _ -> None
  end
end

fn find_member(fields :: List<(String, JsonValue)>, key :: String) -> Option<JsonValue> do
  case List.find(fields, fn((name, _)) -> name == key end) do
    Some((_, value)) -> Some(value)
    _ -> None
  end
end

fn get(fields :: List<(String, JsonValue)>, key :: String) -> JsonValue do
  Option.unwrap_or(find_member(fields, key), JsonNull)
end

fn equal(left :: JsonValue, right :: JsonValue) -> Bool do
  case (left, right) do
    (JsonNull, JsonNull) -> true
    (JsonBool(a), JsonBool(b)) -> a == b
    (JsonString(a), JsonString(b)) -> a == b
    (JsonNumber(a), JsonNumber(b)) -> String.to_float(a) == String.to_float(b)
    (JsonArray(a), JsonArray(b)) ->
      List.length(a) == List.length(b) && List.all(List.zip(a, b), fn((x, y)) -> equal(x, y) end)
    (JsonObject(a), JsonObject(b)) ->
      List.length(a) == List.length(b)
        && List.all(a,
          fn((name, value)) do
            case find_member(b, name) do
              Some(other) -> equal(value, other)
              None -> false
            end
          end)
    _ -> false
  end
end

fn has_type(value :: JsonValue, name :: String) -> Bool do
  case (value, name) do
    (JsonObject(_), "object") -> true
    (JsonArray(_), "array") -> true
    (JsonString(_), "string") -> true
    (JsonBool(_), "boolean") -> true
    (JsonNull, "null") -> true
    (JsonNumber(raw), "number") -> finite_number(raw) != None
    (JsonNumber(raw), "integer") ->
      case finite_number(raw) do
        Some(n) -> n >= 9007199254740992.0
          || n <= -9007199254740992.0
          || String.to_float("#{Float.to_int(n)}") == Some(n)
        None -> false
      end
    _ -> false
  end
end

fn finite_number(raw :: String) -> Option<Float> do
  let parsed = String.to_float(raw)
  case parsed do
    Some(n) when n >= -1.7976931348623157e308 && n <= 1.7976931348623157e308 -> parsed
    _ -> None
  end
end

fn type_matches(value :: JsonValue, allowed :: JsonValue) -> Bool do
  case allowed do
    JsonString(name) -> has_type(value, name)
    JsonArray(names) -> List.any(names, fn name -> has_type(value, as_text(name)) end)
    _ -> true
  end
end

fn part(parts :: List<String>, index :: Int) -> Int do
  Option.unwrap_or(String.to_int(List.get(parts, index)), 0)
end

fn valid_datetime(value :: String) -> Bool do
  let parts = case Regex.captures(~r/\A([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.[0-9]{1,9})?(?:Z|([+-])([0-9]{2}):([0-9]{2}))\z/,
    value) do
    Some(captures) -> captures
    None -> return false
  end
  let year = part(parts, 1)
  let month = part(parts, 2)
  let day = part(parts, 3)
  let hour = part(parts, 4)
  let minute = part(parts, 5)
  let second = part(parts, 6)
  let local_hours = part(parts, 8)
  let local_minutes = part(parts, 9)
  if month < 1 || month > 12 || day < 1 || local_hours > 23 || local_minutes > 59 do
    return false
  end
  let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
  let days = if month == 2 && leap do
    29
  else
    List.get([31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31], month - 1)
  end
  if day > days do
    return false
  end
  if hour <= 23 && minute <= 59 && second < 60 do
    return true
  end
  let sign = if List.get(parts, 7) == "-" do
    -1
  else
    1
  end
  let utc_minute = minute - local_minutes * sign
  let carry = if utc_minute < 0 do
    1
  else
    0
  end
  let utc_hour = hour - local_hours * sign - carry
  (utc_hour == 23 || utc_hour == -1) && (utc_minute == 59 || utc_minute == -1) && second < 61
end

fn distinct(values :: List<JsonValue>) -> Bool do
  case values do
    first :: rest -> !List.any(rest, fn value -> equal(first, value) end) && distinct(rest)
    [] -> true
  end
end

fn child_path(path :: String, key :: String) -> String do
  path <> "/" <> String.replace(String.replace(String.slice(key, 0, 128), "~", "~0"), "/", "~1")
end

fn check_object(rules :: ShapeRules,
  fields :: List<(String, JsonValue)>,
  entries :: List<(String, JsonValue)>,
  path :: String) -> Unit!String do
  let required = as_array(get(fields, "required"))
  let props = as_object(get(fields, "properties"))
  let additional = get(fields, "additionalProperties")
  let property_names = integer(get(fields, "propertyNames"), -1)
  if List.length(entries) > integer(get(fields, "maxProperties"), 9223372036854775807) do
    return Err("#{path}: too many properties")
  end
  for key in required do
    let name = as_text(key)
    case find_member(entries, name) do
      None -> return Err("#{path}: missing required property #{name}")
      Some(_) -> ()
    end
  end
  for (name, value) in entries do
    let location = child_path(path, name)
    if property_names >= 0 do
      validate_rule(rules, property_names, JsonString(name), location)?
    end
    case find_member(props, name) do
      Some(rule) -> validate_rule(rules, integer(rule, -1), value, location)?
      None ->
        case additional do
          JsonBool(false) -> return Err("#{location}: unknown property")
          JsonNumber(_) -> validate_rule(rules, integer(additional, -1), value, location)?
          _ -> ()
        end
    end
  end
  Ok(())
end

fn check_value(rules :: ShapeRules,
  fields :: List<(String, JsonValue)>,
  value :: JsonValue,
  path :: String) -> Unit!String do
  case value do
    JsonObject(entries) -> check_object(rules, fields, entries, path)
    JsonArray(values) ->
      let count = List.length(values)
      if count < integer(get(fields, "minItems"), 0)
        || count > integer(get(fields, "maxItems"), 9223372036854775807) do
        return Err("#{path}: array length is out of range")
      end
      let element = integer(get(fields, "items"), -1)
      if element >= 0 do
        for (index, entry) in List.enumerate(values) do
          validate_rule(rules, element, entry, "#{path}/#{index}")?
        end
      end
      case get(fields, "uniqueItems") do
        JsonBool(true) when !distinct(values) -> Err("#{path}: duplicate array item")
        _ -> Ok(())
      end
    JsonString(text) ->
      let size = String.length(text)
      if size < integer(get(fields, "minLength"), 0)
        || size > integer(get(fields, "maxLength"), 9223372036854775807) do
        return Err("#{path}: string length is out of range")
      end
      let pattern = as_text(get(fields, "pattern"))
      if pattern != "" && !Regex.is_match(Map.get(rules.patterns, pattern), text) do
        return Err("#{path}: string does not match the required pattern")
      end
      if as_text(get(fields, "format")) == "date-time" && !valid_datetime(text) do
        return Err("#{path}: invalid date-time")
      end
      Ok(())
    JsonNumber(raw) ->
      let min = Option.unwrap_or(number(get(fields, "minimum")), -1.7976931348623157e308)
      let max = Option.unwrap_or(number(get(fields, "maximum")), 1.7976931348623157e308)
      case finite_number(raw) do
        Some(value) when value >= min && value <= max -> Ok(())
        _ -> Err("#{path}: number is out of range")
      end
    _ -> Ok(())
  end
end

fn validate_rule(rules :: ShapeRules,
  id :: Int,
  value :: JsonValue,
  path :: String) -> Unit!String do
  let fields = case List.get(rules.nodes, id) do
    JsonObject(entries) -> entries
    JsonBool(true) -> return Ok(())
    JsonBool(false) -> return Err("#{path}: value is not allowed")
    _ -> return Err("invalid compiled ItemSpec schema")
  end
  let reference = integer(get(fields, "ref"), -1)
  if reference >= 0 do
    validate_rule(rules, reference, value, path)?
  end
  if !type_matches(value, get(fields, "type")) do
    return Err("#{path}: unexpected value type")
  end
  case find_member(fields, "const") do
    Some(expected) when !equal(expected, value) -> return Err("#{path}: invalid constant")
    _ -> ()
  end
  let choices = as_array(get(fields, "enum"))
  if List.length(choices) > 0 && !List.any(choices, fn choice -> equal(choice, value) end) do
    return Err("#{path}: value is outside the allowed set")
  end
  check_value(rules, fields, value, path)?
  for nested in as_array(get(fields, "allOf")) do
    validate_rule(rules, integer(nested, -1), value, path)?
  end
  let alternatives = as_array(get(fields, "anyOf"))
  if List.length(alternatives) > 0
    && !List.any(alternatives, fn entry -> matches_rule(rules, entry, value, path) end) do
    return Err("#{path}: no allowed shape matched")
  end
  let exclusive = as_array(get(fields, "oneOf"))
  if List.length(exclusive) > 0
    && List.length(List.filter(exclusive,
      fn entry -> matches_rule(rules, entry, value, path) end)) != 1 do
    return Err("#{path}: expected exactly one allowed shape")
  end
  let condition = get(fields, "if")
  if integer(condition, -1) >= 0 do
    let branch = if matches_rule(rules, condition, value, path) do
      "then"
    else
      "else"
    end
    let selected = integer(get(fields, branch), -1)
    if selected >= 0 do
      validate_rule(rules, selected, value, path)?
    end
  end
  Ok(())
end

fn matches_rule(rules :: ShapeRules,
  child :: JsonValue,
  value :: JsonValue,
  path :: String) -> Bool do
  case validate_rule(rules, integer(child, -1), value, path) do
    Ok(_) -> true
    Err(_) -> false
  end
end

fn check_items(rules :: ShapeRules, items :: List<JsonValue>) -> Unit!String do
  for (index, item) in List.enumerate(items) do
    validate_rule(rules, 0, item, "items[#{index}]")?
  end
  Ok(())
end

pub fn create_dashboard_shape_check() -> Result<Fun(List<JsonValue>) -> Result<Unit, String>, String> do
  let nodes = as_array(parse_json_value(dashboard_shape_data())?)
  if List.length(nodes) == 0 do
    return Err("compiled ItemSpec schema is unavailable")
  end
  let bindings = for node in nodes when as_text(get(as_object(node), "pattern")) != "" do
    let text = as_text(get(as_object(node), "pattern"))
    (text, Regex.compile(text)?)
  end
  let rules = ShapeRules { nodes: nodes, patterns: Map.from_list(bindings) }
  Ok(fn(items :: List<JsonValue>) -> check_items(rules, items) end)
end
