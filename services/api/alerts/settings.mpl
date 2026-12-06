from RecordJson import JsonValue

pub struct QuotaSettings do
  thresholds :: List<Int>
end

pub struct NewErrorTemplateSettings do
  env :: String
  min_count :: Int
end

pub type DriftLevel do
  Info
  Warning
  Breaking
end

pub struct DriftSettings do
  level :: DriftLevel
end

# These functions normalize only type-specific settings. The caller owns the
# common rule envelope and all reference, authorship and save checks.
pub fn quota_settings(entries :: List<(String, JsonValue)>) -> QuotaSettings!String do
  let thresholds = case List.find(entries, fn((key, _)) -> key == "thresholds" end) do
    Some((_, value)) -> value
    None -> JsonArray([JsonNumber("80"), JsonNumber("100")])
  end
  let items = case thresholds do
    JsonArray(items) when List.length(items) <= 100 -> items
    _ -> return Err("Expected a bounded array.")
  end
  let points = for item in items do
    case item do
      JsonNumber(token) ->
        case String.to_int(token) do
          Some(parsed) when parsed >= 1 && parsed <= 100 && "#{parsed}" == token -> parsed
          _ -> return Err("Integer is outside the supported range.")
        end
      _ -> return Err("Expected an integer.")
    end
  end
  if Set.size(Set.from_list(points)) != List.length(points) do
    return Err("Array entries must be unique.")
  end
  if points == [] || points != List.sort(points, fn a, b -> a - b end) do
    return Err("Quota thresholds must be increasing percentages from 1 to 100.")
  end
  Ok(QuotaSettings { thresholds: points })
end

pub fn new_error_template_settings(entries :: List<(String, JsonValue)>) -> NewErrorTemplateSettings!String do
  let env = case List.find(entries, fn((key, _)) -> key == "env" end) do
    Some((_, JsonString(value))) when String.length(value) <= 256 && !String.contains(value, "\0") ->
      String.trim(value)
    _ -> return Err("Expected a bounded string.")
  end
  if env == "" do return Err("A label cannot be empty.") end
  let count = case List.find(entries, fn((key, _)) -> key == "min_count" end) do
    Some((_, JsonNumber(token))) ->
      case String.to_int(token) do
        Some(parsed) when parsed >= 1 && parsed <= 1_000_000 && "#{parsed}" == token -> parsed
        _ -> return Err("Integer is outside the supported range.")
      end
    None -> 5
    _ -> return Err("Expected an integer.")
  end
  Ok(NewErrorTemplateSettings { env: env, min_count: count })
end

pub fn drift_settings(entries :: List<(String, JsonValue)>) -> DriftSettings!String do
  let text = case List.find(entries, fn((key, _)) -> key == "level" end) do
    Some((_, JsonString(value))) when String.length(value) <= 64 && !String.contains(value, "\0") -> value
    _ -> return Err("Expected a bounded string.")
  end
  let level = case text do
    "info" -> DriftLevel.Info
    "warning" -> DriftLevel.Warning
    "breaking" -> DriftLevel.Breaking
    _ -> return Err("Use one of: info, warning, breaking.")
  end
  Ok(DriftSettings { level: level })
end
