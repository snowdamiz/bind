from RecordJson import JsonValue, encode_json_value
from Redact import (
  Policy,
  guard_policy,
  secrets_policy,
  scrub_scalar,
  scan_scalar,
  with_vendor_prefixes
)
from Redact.Context import key_detector
from Guard.Text import denied_path, untag, escaped_secret_mask

pub type PiiClass do
  NoPii
  PseudonymousId
  Email
  Phone
  Ip
  Name
  Address
  SecretField
  FreeText
end

## All strings are decoded. Classify each known sample field before assembly.
pub type GuardValue do
  TextValue(String)
  CodeSnippet(path :: String, source :: String)
  Classified(PiiClass, GuardValue)
  JsonText(GuardValue)
  NumberValue(String)
  IntValue(Int)
  FloatValue(Float)
  BoolValue(Bool)
  NullValue
  ArrayValue(List<GuardValue>)
  ObjectValue(List<(String, GuardValue)>)
end

pub type ContextLimit do
  Enrich
  Investigate(previous_input_tokens :: Int)
end

pub struct GuardPolicy do
  model_processing :: Bool
  target_host :: String
  context :: ContextLimit
  time_budget_ms :: Int
  extra_vendor_prefixes :: List<String>
end

pub type GuardBlock do
  ProjectOptedOut
  InvalidTarget
  InvalidEndpointList
  ContextExceeded
  GuardTimedOut
  DetectorFailed
  DeniedSourcePath
  InvalidRequest
  ResidualSecret(String)
end

type SealedModelRequest<n :: Nat> do
  CheckedModelBody(String) -> SealedModelRequest<1>
end

struct ModelRequestEnvelope do
  checked :: SealedModelRequest<1>
end

pub type GuardedInput = ModelRequestEnvelope

pub fn request_body(input :: GuardedInput) -> String do
  case input.checked do
    CheckedModelBody(body) -> body
  end
end

pub fn model_host() -> String do
  "us.openrouter.ai"
end

fn placeholder(pii :: PiiClass) -> String do
  case pii do
    NoPii -> ""
    PseudonymousId -> "<pseudonymous_id>"
    Email -> "<email>"
    Phone -> "<phone>"
    Ip -> "<ip>"
    Name -> "<name>"
    Address -> "<address>"
    SecretField -> "<secret:field>"
    FreeText -> "<free_text>"
  end
end

fn byte_limit(context :: ContextLimit) -> Int!GuardBlock do
  case context do
    Enrich -> Ok(48_000)
    Investigate(previous) ->
      if previous < 0 || previous >= 120_000 do
        return Err(ContextExceeded)
      end
      let remaining = 120_000 - previous
      if remaining < 32_000 do
        Ok(remaining * 3)
      else
        Ok(96_000)
      end
  end
end

fn byte_count(text :: String) -> Int do
  Bytes.length(Bytes.from_utf8(text))
end

fn within_time(deadline :: Int) -> Unit!GuardBlock do
  if Monotonic.now_nanos() >= deadline do
    Err(GuardTimedOut)
  else
    Ok(())
  end
end

fn check_scalar_size(text :: String) -> Unit!GuardBlock do
  if byte_count(text) > 96_000 do
    Err(ContextExceeded)
  else
    Ok(())
  end
end

fn clean_text(raw :: String,
  number :: Bool,
  detectors :: Policy,
  deadline :: Int) -> String!GuardBlock do
  check_scalar_size(raw)?
  let text = Result.map_err(untag(raw), fn _ -> DetectorFailed end)?
  let escaped = Result.map_err(escaped_secret_mask(text, detectors), fn _ -> DetectorFailed end)?
  within_time(deadline)?
  case escaped do
    Some(mask) -> Ok(mask)
    None ->
      let clean = Result.map_err(scrub_scalar(text, "", number, detectors),
        fn _ -> DetectorFailed end)?
      within_time(deadline)?
      Ok(clean)
  end
end

fn clean_number(number :: String, detectors :: Policy, deadline :: Int) -> JsonValue!GuardBlock do
  let clean = clean_text(number, true, detectors, deadline)?
  if clean == number do
    Ok(JsonNumber(number))
  else
    Ok(JsonString(clean))
  end
end

fn clean_session_id(value :: GuardValue) -> JsonValue!GuardBlock do
  let uuid = ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
  case value do
    TextValue(id) when Regex.is_match(uuid, id) -> Ok(JsonString(id))
    _ -> Err(InvalidRequest)
  end
end

fn clean_members(entries :: List<(String, GuardValue)>,
  detectors :: Policy,
  deadline :: Int,
  depth :: Int) -> List<(String, JsonValue)>!GuardBlock do
  let members = for (key, value) in entries do
    within_time(deadline)?
    let clean_key = clean_text(key, false, detectors, deadline)?
    if clean_key != key do
      return Err(InvalidRequest)
    end
    let clean = if depth == 1 && key == "session_id" do
      # The server-generated routing UUID is public metadata. The final scan still covers it.
      clean_session_id(value)?
    else
      case key_detector(key) do
        "auth_header" -> JsonString("<secret:auth_header>")
        "kv_secret" -> JsonString("<secret:kv_secret>")
        _ -> clean_value(value, detectors, deadline, depth)?
      end
    end
    (key, clean)
  end
  let names = Set.from_list(List.map(members, fn((key, _)) -> key end))
  if Set.size(names) != List.length(members) do
    return Err(InvalidRequest)
  end
  Ok(members)
end

fn clean_value(value :: GuardValue,
  detectors :: Policy,
  deadline :: Int,
  depth :: Int) -> JsonValue!GuardBlock do
  within_time(deadline)?
  if depth > 128 do
    return Err(InvalidRequest)
  end
  case value do
    TextValue(text) -> Ok(JsonString(clean_text(text, false, detectors, deadline)?))
    CodeSnippet(path, source) ->
      check_scalar_size(path)?
      if denied_path(path) do
        return Err(DeniedSourcePath)
      end
      Ok(JsonString(clean_text(source, false, detectors, deadline)?))
    Classified(NoPii, inner) -> clean_value(inner, detectors, deadline, depth + 1)
    Classified(pii, _) -> Ok(JsonString(placeholder(pii)))
    JsonText(inner) ->
      let clean = clean_value(inner, detectors, deadline, depth + 1)?
      let rendered = Result.map_err(encode_json_value(clean), fn _ -> InvalidRequest end)?
      Ok(JsonString(rendered))
    NumberValue(number) -> clean_number(number, detectors, deadline)
    IntValue(number) -> clean_number("#{number}", detectors, deadline)
    FloatValue(number) -> clean_number("#{number}", detectors, deadline)
    BoolValue(flag) -> Ok(JsonBool(flag))
    NullValue -> Ok(JsonNull)
    ArrayValue(items) ->
      let clean = for item in items do
        clean_value(item, detectors, deadline, depth + 1)?
      end
      Ok(JsonArray(clean))
    ObjectValue(entries) -> Ok(JsonObject(clean_members(entries, detectors, deadline, depth + 1)?))
  end
end

fn valid_endpoint_list(body :: String) -> Unit!String do
  let request = Json.parse(body)?
  let provider = Json.object_get(request, "provider")?
  let only = Json.object_get(provider, "only")?
  let count = Json.array_length(only)?
  if count == 0 do
    return Err("empty endpoint allow list")
  end
  for index in 0..count do
    let endpoint = Json.as_string(Json.array_get(only, index)?)?
    if String.trim(endpoint) == "" || String.contains(endpoint, "<") do
      return Err("invalid endpoint")
    end
  end
  Ok(())
end

## Seal the exact JSON body the model client will send, including provider.only.
pub fn guard_request(policy :: GuardPolicy, request :: GuardValue) -> GuardedInput!GuardBlock do
  if !policy.model_processing do
    return Err(ProjectOptedOut)
  end
  if policy.target_host != model_host() do
    return Err(InvalidTarget)
  end
  let limit = byte_limit(policy.context)?
  let started = Monotonic.now_nanos()
  let max_budget_ms = (9_223_372_036_854_775_807 - started) / 1_000_000
  if policy.time_budget_ms <= 0 || policy.time_budget_ms > max_budget_ms do
    return Err(GuardTimedOut)
  end
  let deadline = started + policy.time_budget_ms * 1_000_000
  let detectors = Result.map_err(with_vendor_prefixes(guard_policy(), policy.extra_vendor_prefixes),
    fn _ -> DetectorFailed end)?
  let always_on = %{secrets_policy() | extra_vendor_prefixes: detectors.extra_vendor_prefixes}
  let clean = clean_value(request, detectors, deadline, 0)?
  let body = Result.map_err(encode_json_value(clean), fn _ -> InvalidRequest end)?
  if byte_count(body) > limit do
    return Err(ContextExceeded)
  end
  within_time(deadline)?
  let hits = scan_scalar(body, "", false, always_on)
  within_time(deadline)?
  if List.length(hits) != 0 do
    return Err(ResidualSecret(List.head(hits).detector))
  end
  Result.map_err(valid_endpoint_list(body), fn _ -> InvalidEndpointList end)?
  within_time(deadline)?
  Ok(ModelRequestEnvelope { checked: CheckedModelBody(body) })
end
