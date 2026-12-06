from RecordJson import JsonValue

pub type BuiltinRollupName do
  LogCount
  ErrorCount
  ErrorRate
  EventCount
  ActiveActors
end

pub type BuiltinGroupDimension do
  Event
  Template
  Env
  Service
  Release
  Severity
end

pub struct BuiltinRollupScope do
  env :: Option<String>
  service_scope :: Option<String>
  release :: Option<String>
end

pub struct BuiltinRollupQuery do
  name :: BuiltinRollupName
  scope :: BuiltinRollupScope
  group_by :: List<BuiltinGroupDimension>
end

fn closed_members(value :: JsonValue, allowed :: List<String>) -> List<(String, JsonValue)>!String do
  case value do
    JsonObject(members) ->
      let keys = for (key, _) in members do key end
      if List.all(keys, fn key ->
        List.contains(allowed, key) && List.length(List.filter(keys, fn other -> other == key end)) == 1
      end) do
        Ok(members)
      else
        Err("invalid built-in rollup object")
      end
    _ -> Err("invalid built-in rollup object")
  end
end

fn member(members :: List<(String, JsonValue)>, key :: String) -> Option<JsonValue> do
  case List.find(members, fn pair do
    case pair do
      (name, _) -> name == key
    end
  end) do
    Some((_, value)) -> Some(value)
    None -> None
  end
end

fn decode_name(value :: Option<JsonValue>) -> BuiltinRollupName!String do
  case value do
    Some(JsonString("log_count")) -> Ok(LogCount)
    Some(JsonString("error_count")) -> Ok(ErrorCount)
    Some(JsonString("error_rate")) -> Ok(ErrorRate)
    Some(JsonString("event_count")) -> Ok(EventCount)
    Some(JsonString("active_actors")) -> Ok(ActiveActors)
    _ -> Err("invalid built-in rollup name")
  end
end

fn scope_text(value :: Option<JsonValue>) -> Option<String>!String do
  case value do
    None -> Ok(None)
    Some(JsonString(text)) ->
      if String.length(text) <= 256 do
        Ok(Some(text))
      else
        Err("invalid built-in rollup scope text")
      end
    _ -> Err("invalid built-in rollup scope text")
  end
end

fn decode_scope(value :: Option<JsonValue>) -> BuiltinRollupScope!String do
  let members = case value do
    None -> []
    Some(object) -> closed_members(object, ["env", "service", "release"])?
  end
  let env = scope_text(member(members, "env"))?
  let service_scope = scope_text(member(members, "service"))?
  let release = scope_text(member(members, "release"))?
  Ok(BuiltinRollupScope { env: env, service_scope: service_scope, release: release })
end

fn decode_dimension(value :: JsonValue) -> BuiltinGroupDimension!String do
  case value do
    JsonString("event") -> Ok(Event)
    JsonString("template") -> Ok(Template)
    JsonString("env") -> Ok(Env)
    JsonString("service") -> Ok(Service)
    JsonString("release") -> Ok(Release)
    JsonString("severity") -> Ok(Severity)
    _ -> Err("invalid built-in group dimension")
  end
end

fn decode_groups(value :: Option<JsonValue>) -> List<BuiltinGroupDimension>!String do
  case value do
    None -> Ok([])
    Some(JsonArray([])) -> Ok([])
    Some(JsonArray([first])) -> Ok([decode_dimension(first)?])
    Some(JsonArray([JsonString(first), JsonString(second)])) ->
      if first == second do
        Err("invalid built-in group list")
      else
        let a = decode_dimension(JsonString(first))?
        let b = decode_dimension(JsonString(second))?
        Ok([a, b])
      end
    _ -> Err("invalid built-in group list")
  end
end

# The separate BuiltinRollupQuery schema definition; not an executable query.
pub fn decode_builtin_rollup_query(value :: JsonValue) -> BuiltinRollupQuery!String do
  let members = closed_members(value, ["builtin", "scope", "group_by"])?
  let name = decode_name(member(members, "builtin"))?
  let scope = decode_scope(member(members, "scope"))?
  let group_by = decode_groups(member(members, "group_by"))?
  Ok(BuiltinRollupQuery { name: name, scope: scope, group_by: group_by })
end

pub fn builtin_rollup_measure_name(name :: BuiltinRollupName) -> String do
  case name do
    LogCount -> "log_count"
    ErrorCount -> "error_count"
    ErrorRate -> "error_rate"
    EventCount -> "event_count"
    ActiveActors -> "active_actors"
  end
end
