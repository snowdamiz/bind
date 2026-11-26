from Record import (
  RawRecord,
  decode_ingest_record
)
from RecordJson import (
  JsonValue,
  parse_json_value,
  encode_json_value
)
from Redact import ingest_policy
from ScrubRecord import (
  checked_identity,
  scrub_record
)

pub type BatchError do
  InvalidBatch
  ScopeDenied
  UnsupportedEdge
  RecordTooLarge
  BatchTooLarge
  ScrubFailed
end

pub struct SdkBatch do
  batch_id :: String
  records :: List<RawRecord>
  dropped :: Int
end

struct BatchIdentity do
  project_id :: Int
  received_at_ns :: Int
  service_name :: String
  env :: String
  release :: String
end

pub fn decode_sdk_batch(text :: String,
  project_id :: Int,
  received_at_ns :: Int,
  allowed_env :: Option<String>,
  allowed_service :: Option<String>) -> SdkBatch!BatchError do
  let envelope = valid(parse_json_value(text))?
  let fields = object_fields(envelope)?
  let env = required_string(fields, "env")?
  let service_name = required_string(fields, "service")?
  if !scope_matches(allowed_env, env) || !scope_matches(allowed_service, service_name) do
    return Err(ScopeDenied)
  end
  let id = required_string(fields, "batch_id")?
  if !Regex.is_match(~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i, id) do
    return Err(InvalidBatch)
  end
  let release = required_string(fields, "release")?
  let raw_records = record_array(fields)?
  if List.length(raw_records) > 500 do
    return Err(BatchTooLarge)
  end
  let dropped = dropped_count(fields)?
  let policy = ingest_policy()
  let _ = scrub_result(checked_identity(env, policy))?
  let _ = scrub_result(checked_identity(service_name, policy))?
  let _ = scrub_result(checked_identity(release, policy))?
  let identity = BatchIdentity {
    project_id: project_id,
    received_at_ns: received_at_ns,
    service_name: service_name,
    env: env,
    release: release
  }
  let records = for value in raw_records do
    let record = normalize_record(value, identity)?
    scrub_result(scrub_record(record, policy))?
  end
  Ok(SdkBatch { batch_id: String.to_lower(id), records: records, dropped: dropped })
end

fn scope_matches(restriction :: Option<String>, value :: String) -> Bool do
  case restriction do
    None -> true
    Some(allowed) -> allowed == value
  end
end

fn valid<T>(result :: T!String) -> T!BatchError do
  case result do
    Ok(value)
    Err(_) -> Err(InvalidBatch)
  end
end

fn scrub_result<T>(result :: T!String) -> T!BatchError do
  case result do
    Ok(value)
    Err(_) -> Err(ScrubFailed)
  end
end

fn object_fields(value :: JsonValue) -> Map<String, JsonValue>!BatchError do
  case value do
    JsonObject(members) -> collect_fields(members, Map.new())
    _ -> Err(InvalidBatch)
  end
end

fn collect_fields(members :: List<(String, JsonValue)>,
  fields :: Map<String, JsonValue>) -> Map<String, JsonValue>!BatchError do
  if List.length(members) == 0 do
    return Ok(fields)
  end
  let (key, value) = List.head(members)
  if Map.has_key(fields, key) do
    return Err(InvalidBatch)
  end
  collect_fields(List.tail(members), Map.put(fields, key, value))
end

fn field(fields :: Map<String, JsonValue>, key :: String) -> Option<JsonValue> do
  if Map.has_key(fields, key) do
    Some(Map.get(fields, key))
  else
    None
  end
end

fn required_string(fields :: Map<String, JsonValue>, key :: String) -> String!BatchError do
  case field(fields, key) do
    Some(JsonString(value)) -> Ok(value)
    _ -> Err(InvalidBatch)
  end
end

fn record_array(fields :: Map<String, JsonValue>) -> List<JsonValue>!BatchError do
  case field(fields, "records") do
    Some(JsonArray(records)) -> Ok(records)
    _ -> Err(InvalidBatch)
  end
end

fn dropped_count(fields :: Map<String, JsonValue>) -> Int!BatchError do
  case field(fields, "dropped") do
    None -> Ok(0)
    Some(JsonNumber(token)) ->
      case String.to_int(token) do
        Some(count) ->
          if count >= 0 do
            Ok(count)
          else
            Err(InvalidBatch)
          end
        None -> Err(InvalidBatch)
      end
    _ -> Err(InvalidBatch)
  end
end

fn default_attrs(fields :: Map<String, JsonValue>) -> JsonValue do
  case field(fields, "attrs") do
    None -> JsonObject([])
    Some(value) -> value
  end
end

fn forward_optional(fields :: Map<String, JsonValue>, key :: String) -> List<(String, JsonValue)> do
  case field(fields, key) do
    None -> []
    Some(value) -> [(key, value)]
  end
end

fn body_value(fields :: Map<String, JsonValue>) -> JsonValue!BatchError do
  case field(fields, "body") do
    None -> Err(InvalidBatch)
    Some(value) -> Ok(value)
  end
end

fn sdk_timestamp(fields :: Map<String, JsonValue>) -> JsonValue!BatchError do
  let text = required_string(fields, "ts")?
  if !Regex.is_match(~r/\A-?[0-9]+\z/, text) do
    return Err(InvalidBatch)
  end
  case String.to_int(text) do
    None -> Err(InvalidBatch)
    Some(value) -> Ok(JsonNumber(String.from(value)))
  end
end

fn normalize_record(value :: JsonValue, identity :: BatchIdentity) -> RawRecord!BatchError do
  let fields = object_fields(value)?
  case field(fields, "edge") do
    None -> ()
    Some(JsonNull) -> ()
    Some(_) -> return Err(UnsupportedEdge)
  end
  let wire_record = valid(encode_json_value(value))?
  if Bytes.length(Bytes.from_utf8(wire_record)) > 65_536 do
    return Err(RecordTooLarge)
  end
  let ts = sdk_timestamp(fields)?
  let body = body_value(fields)?
  let members = [
    ("env", JsonString(identity.env)),
    ("service", JsonString(identity.service_name)),
    ("release", JsonString(identity.release)),
    ("ts", ts),
    ("body", body),
    ("attrs", default_attrs(fields))
  ]
    ++ forward_optional(fields, "severity")
    ++ forward_optional(fields, "tpl")
    ++ forward_optional(fields, "callsite")
    ++ forward_optional(fields, "trace_id")
    ++ forward_optional(fields, "span_id")
  let normalized = valid(encode_json_value(JsonObject(members)))?
  valid(decode_ingest_record(normalized, identity.project_id, identity.received_at_ns))
end
