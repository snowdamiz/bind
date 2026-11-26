from Brain import BrainConfig, BrainObservation, brain_window_elapsed, mine_brain_window
from Miner import Cluster, Miner, new_miner, observe_with_masking
from MinerTokens import max_body_bytes, render
from RecordJson import JsonValue, encode_json_value, parse_json_value

struct Message do
  body :: String
  prefix :: String
  suffix :: String
  json_escape :: Bool
end

struct BatchLine do
  observation :: BrainObservation
  envelope :: Message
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

fn read_record(line :: String, line_id :: Int, profile :: String) -> BatchLine!String do
  let record = Json.parse(line)?
  let body = Json.as_string(Json.object_get(record, "body")?)?
  let seen_ns = case Json.object_get(record, "observed_ts") do
    Ok(value) -> Json.as_int(value)?
    Err(_) -> 0
  end
  let message = unwrap(body, profile)?
  let scope = Json.encode_string(message.prefix) <> Json.encode_string(message.suffix)
  Ok(BatchLine {
    observation: BrainObservation {
      line_id: line_id,
      scope: scope,
      body: message.body,
      seen_ns: seen_ns
    },
    envelope: message
  })
end

fn emit_prediction(line :: BatchLine, cluster :: Cluster) do
  let message = line.envelope
  let template = render(cluster.tokens)
  let prediction = if message.json_escape do
    let escaped = Json.encode_string(template)
    message.prefix <> String.slice(escaped, 1, String.length(escaped) - 1) <> message.suffix
  else
    message.prefix <> template <> message.suffix
  end
  let encoded = json {
    line_id: line.observation.line_id,
    cluster_id: cluster.id,
    template: prediction
  }
  println(Json.encode(encoded))
end

fn fail(reason :: String) do
  IO.eprintln(reason)
  Process.exit(1)
end

actor evaluate_drain(miner :: Miner, line_id :: Int, profile :: String, mask :: Bool) do
  case IO.read_line() do
    Ok(line) ->
      case read_record(line, line_id, profile) do
        Ok(parsed) ->
          let row = parsed.observation
          let (next, cluster) = observe_with_masking(miner, row.scope, row.body, row.seen_ns, mask)
          emit_prediction(parsed, cluster)
          evaluate_drain(next, line_id + 1, profile, mask)
        Err(reason) -> fail("Drain input line #{line_id + 1}: #{reason}")
      end
    Err("end of input") -> ()
    Err(reason) -> fail("Drain stdin: #{reason}")
  end
end

fn flush_brain(window :: List<BatchLine>, config :: BrainConfig) do
  if List.length(window) > 0 do
    let first_id = (List.head(window)).observation.line_id
    let rows = List.map(window, fn line -> line.observation end)
    for group in mine_brain_window(rows, config) do
      for line_id in group.line_ids do
        emit_prediction(List.get(window, line_id - first_id), group.cluster)
      end
    end
  end
end

fn append_brain(window :: List<BatchLine>,
  line :: BatchLine,
  config :: BrainConfig) -> List<BatchLine>!String do
  let seen = line.observation.seen_ns
  if seen < 0 do
    return Err("observed_ts must be non-negative")
  end
  if List.length(window) == 0 do
    return Ok([line])
  end
  if seen < (List.last(window)).observation.seen_ns do
    return Err("observed_ts must be in arrival order")
  end
  if brain_window_elapsed((List.head(window)).observation.seen_ns, seen) do
    flush_brain(window, config)
    return Ok([line])
  end
  Ok(List.append(window, line))
end

fn buffer_brain(window :: List<BatchLine>,
  line :: String,
  line_id :: Int,
  profile :: String,
  config :: BrainConfig) -> List<BatchLine>!String do
  let row = read_record(line, line_id, profile)?
  append_brain(window, row, config)
end

actor evaluate_brain(window :: List<BatchLine>,
  line_id :: Int,
  profile :: String,
  config :: BrainConfig) do
  case IO.read_line() do
    Ok(line) ->
      case buffer_brain(window, line, line_id, profile, config) do
        Ok(next) -> evaluate_brain(next, line_id + 1, profile, config)
        Err(reason) -> fail("Brain input line #{line_id + 1}: #{reason}")
      end
    Err("end of input") -> flush_brain(window, config)
    Err(reason) -> fail("Brain stdin: #{reason}")
  end
end

fn brain_config(mask :: Bool) -> BrainConfig!String do
  let weight = Option.ok_or(String.to_int(Env.get("BIND_BRAIN_WEIGHT", "75")),
    "invalid BIND_BRAIN_WEIGHT")?
  let branches = Option.ok_or(String.to_int(Env.get("BIND_BRAIN_BRANCHES", "2")),
    "invalid BIND_BRAIN_BRANCHES")?
  if weight < 0 || weight > 100 || branches < 2 do
    return Err("expected BIND_BRAIN_WEIGHT in 0..100 and BIND_BRAIN_BRANCHES >= 2")
  end
  Ok(BrainConfig { weight_percent: weight, branch_threshold: branches, mask: mask })
end

fn main() do
  let profile = Env.get("BIND_PROFILE", "bare")
  let masking = Env.get("BIND_MASKING", "on")
  if masking != "on" && masking != "off" do
    fail("expected BIND_MASKING=on or off")
    return ()
  end
  let mask = masking == "on"
  case Env.get("BIND_MINER", "drain") do
    "drain" ->
      let _ = spawn(evaluate_drain, new_miner(), 0, profile, mask)
      ()
    "brain" ->
      case brain_config(mask) do
        Ok(config) ->
          let _ = spawn(evaluate_brain, [], 0, profile, config)
          ()
        Err(reason) -> fail(reason)
      end
    _ -> fail("unknown BIND_MINER")
  end
end
