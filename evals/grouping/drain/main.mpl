from Miner import Miner, new_miner, observe
from MinerTokens import max_body_bytes, render
from RecordJson import JsonValue, encode_json_value, parse_json_value

struct Message do
  body :: String
  prefix :: String
  suffix :: String
  json_escape :: Bool
end

fn bare(body :: String) -> Message do
  Message { body: body, prefix: "", suffix: "", json_escape: false }
end

fn timestamp_level(body :: String) -> Message do
  case Regex.captures(~r/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z (TRACE|DEBUG|INFO|WARN|ERROR|FATAL) (.*)\z/s,
    body) do
    Some(parts) -> Message {
      body: List.get(parts, 2),
      prefix: "<*> " <> List.get(parts, 1) <> " ",
      suffix: "",
      json_escape: false
    }
    None -> bare(body)
  end
end

fn pino_member(key :: String, value :: JsonValue) -> String!String do
  let formatted = case key do
    "level" | "pid" | "hostname" | "service" -> encode_json_value(value)?
    _ -> "<*>"
  end
  Ok(Json.encode_string(key) <> ":" <> formatted)
end

fn pino_object(members :: List<(String, JsonValue)>) -> Message!String do
  let message_positions = for i in 0..List.length(members) when Tuple.first(List.get(members,
    i)) == "msg" do
    i
  end
  if List.length(message_positions) != 1 do
    return Err("expected one pino message")
  end
  let index = List.head(message_positions)
  let message = case Tuple.second(List.get(members, index)) do
    JsonString(message) -> message
    _ -> return Err("expected a pino message string")
  end
  let prefix = for pair in List.take(members, index) do
    pino_member(Tuple.first(pair), Tuple.second(pair))?
  end
  let suffix = for pair in List.drop(members, index + 1) do
    pino_member(Tuple.first(pair), Tuple.second(pair))?
  end
  let header = String.join(prefix ++ ["\"msg\":\""], ",")
  let footer = String.join(["\""] ++ suffix, ",")
  Ok(Message { body: message, prefix: "{" <> header, suffix: footer <> "}", json_escape: true })
end

fn unwrap(body :: String, profile :: String) -> Message!String do
  if Bytes.length(Bytes.from_utf8(body)) > max_body_bytes() do
    return Ok(bare(body))
  end
  case profile do
    "bare" -> Ok(bare(body))
    "timestamp_level" -> Ok(timestamp_level(body))
    "pino_json" ->
      case parse_json_value(body)? do
        JsonObject(members) -> pino_object(members)
        _ -> Err("expected a pino JSON object")
      end
    _ -> Err("unknown BIND_PROFILE")
  end
end

fn evaluate_line(miner :: Miner,
  line :: String,
  line_id :: Int,
  profile :: String) -> Miner!String do
  let record = Json.parse(line)?
  let body = Json.as_string(Json.object_get(record, "body")?)?
  let seen_ns = case Json.object_get(record, "observed_ts") do
    Ok(value) -> Json.as_int(value)?
    Err(_) -> 0
  end
  let message = unwrap(body, profile)?
  let scope = Json.encode_string(message.prefix) <> Json.encode_string(message.suffix)
  let (next, cluster) = observe(miner, scope, message.body, seen_ns)
  let template = render(cluster.tokens)
  let prediction = if message.json_escape do
    let escaped = Json.encode_string(template)
    message.prefix <> String.slice(escaped, 1, String.length(escaped) - 1) <> message.suffix
  else
    message.prefix <> template <> message.suffix
  end
  let encoded = json { line_id: line_id, cluster_id: cluster.id, template: prediction }
  println(Json.encode(encoded))
  Ok(next)
end

actor evaluate(miner :: Miner, line_id :: Int, profile :: String) do
  case IO.read_line() do
    Ok(line) ->
      case evaluate_line(miner, line, line_id, profile) do
        Ok(next) -> evaluate(next, line_id + 1, profile)
        Err(reason) ->
          IO.eprintln("Drain input line #{line_id + 1}: #{reason}")
          Process.exit(1)
      end
    Err("end of input") -> ()
    Err(reason) ->
      IO.eprintln("Drain stdin: #{reason}")
      Process.exit(1)
  end
end

fn main() do
  let profile = Env.get("BIND_PROFILE", "bare")
  let _ = spawn(evaluate, new_miner(), 0, profile)
end
