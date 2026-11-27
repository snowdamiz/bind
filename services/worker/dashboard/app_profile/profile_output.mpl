from RecordJson import JsonValue, parse_json_value

pub struct ProfileOutput do
  summary :: String
  app_kind :: String
  business_model :: String
  primary_entities :: List<String>
end deriving(Json)

fn app_kinds() -> List<String> do
  ["saas_web", "ecommerce", "marketplace", "mobile_app", "api_service",
    "developer_tool", "game", "internal_tool", "other"]
end

fn business_models() -> List<String> do
  ["subscription", "transactional", "ads", "free", "unknown"]
end

pub fn profile_schema() -> Json!String do
  let kinds = Json.encode(app_kinds())
  let models = Json.encode(business_models())
  Json.parse("""
    {"type":"object","additionalProperties":false,
     "required":["summary","app_kind","business_model","primary_entities"],
     "properties":{"summary":{"type":"string"},"app_kind":{"type":"string","enum":#{kinds}},
       "business_model":{"type":"string","enum":#{models}},
       "primary_entities":{"type":"array","items":{"type":"string"}}}}
    """)
end

fn string_member(members :: Map<String, JsonValue>, key :: String) -> String!Unit do
  case Map.get(members, key) do
    JsonString(value) -> Ok(value)
    _ -> Err(())
  end
end

pub fn decode_profile(value :: Json) -> ProfileOutput!Unit do
  let fields = case parse_json_value(Json.encode(value)) do
    Ok(JsonObject(members)) when List.length(members) == 4 -> Map.from_list(members)
    _ -> return Err(())
  end
  let required = ["summary", "app_kind", "business_model", "primary_entities"]
  if !List.all(required, fn key -> Map.has_key(fields, key) end) do
    return Err(())
  end
  let summary = String.join(List.filter(Regex.split(~r/\s+/, string_member(fields, "summary")?),
    fn word -> word != "" end), " ")
  let kind = string_member(fields, "app_kind")?
  let model = string_member(fields, "business_model")?
  let entries = case Map.get(fields, "primary_entities") do
    JsonArray(items) when List.length(items) <= 20 -> items
    _ -> return Err(())
  end
  if summary == "" || String.length(summary) > 2_000 || List.length(String.split(summary, " ")) > 80
    || Regex.is_match(~r/[\x00-\x1f\x7f]/, summary)
    || !List.contains(app_kinds(), kind) || !List.contains(business_models(), model) do
    return Err(())
  end
  let entities = for entry in entries do
    case entry do
      JsonString(name) when Regex.is_match(~r/\A[a-z][a-z0-9_]{0,63}\z/, name) -> name
      _ -> return Err(())
    end
  end
  if Set.size(Set.from_list(entities)) != List.length(entities) do
    return Err(())
  end
  Ok(ProfileOutput { summary: summary, app_kind: kind, business_model: model, primary_entities: entities })
end
