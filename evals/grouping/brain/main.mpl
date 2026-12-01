from Brain import BrainConfig, BrainObservation, brain_window_elapsed, mine_brain_window
from Miner import Cluster
from MinerTokens import TokenKind, TokenSpan

struct Record do
  id :: String
  observation :: BrainObservation
end

struct WireToken do
  kind :: String
  text :: String
  space_before :: Bool
end deriving(Json)

struct WireSpan do
  start :: Int
  stop :: Int
end deriving(Json)

fn kind_name(kind :: TokenKind) -> String do
  case kind do
    Literal -> "literal"
    Number -> "number"
    Uuid -> "uuid"
    Hex -> "hex"
    Identifier -> "identifier"
    Ip -> "ip"
    Time -> "time"
    Quoted -> "quoted"
    JsonValue -> "json"
    Wildcard -> "wildcard"
    Span -> "span"
  end
end

fn read_record(line :: String, line_id :: Int) -> Record!String do
  let record = Json.parse(line)?
  let id = Json.as_string(Json.object_get(record, "id")?)?
  let scope = Json.as_string(Json.object_get(record, "scope")?)?
  let body = Json.as_string(Json.object_get(record, "body")?)?
  let seen_ns = Json.as_int(Json.object_get(record, "seen_ns")?)?
  Ok(Record {
    id: id,
    observation: BrainObservation { line_id: line_id, scope: scope, body: body, seen_ns: seen_ns }
  })
end

# Brain knows the final template at flush. Emit that pattern for each member
# with contiguous per-group counts so native_drain.finish can validate all
# assignments and project the original lexer spans without a second tokenizer.
fn emit_assignment(record :: Record, cluster :: Cluster, count :: Int, trace :: Option<List<TokenSpan>>) do
  let pattern = for item in cluster.tokens do
    WireToken { kind: kind_name(item.kind), text: item.text, space_before: item.space_before }
  end
  let (tracked, spans) = case trace do
    Some(items) ->
      let offsets = for item in items do
        WireSpan { start: item.start, stop: item.stop }
      end
      (true, offsets)
    None -> (false, [])
  end
  println(Json.encode(json {
    id: record.id,
    group: cluster.id,
    count: count,
    tracked: tracked,
    pattern: pattern,
    spans: spans
  }))
end

fn fail(reason :: String) do
  IO.eprintln(reason)
  Process.exit(1)
end

fn flush(window :: List<Record>, config :: BrainConfig) do
  if List.length(window) > 0 do
    let first_id = (List.head(window)).observation.line_id
    let observations = List.map(window, fn record -> record.observation end)
    for group in mine_brain_window(observations, config) do
      for index in 0..List.length(group.line_ids) do
        let id = List.get(group.line_ids, index)
        emit_assignment(List.get(window, id - first_id), group.cluster, index + 1, List.get(group.traces, index))
      end
    end
  end
end

fn append_record(window :: List<Record>, record :: Record, config :: BrainConfig) -> List<Record>!String do
  let seen = record.observation.seen_ns
  if seen < 0 do
    return Err("seen_ns must be non-negative")
  end
  if List.length(window) == 0 do
    return Ok([record])
  end
  if seen < (List.last(window)).observation.seen_ns do
    return Err("seen_ns must be in arrival order")
  end
  # Half-open [first, first + 60s): flush before accepting the boundary
  # record, which becomes the first arrival of the next window.
  if brain_window_elapsed((List.head(window)).observation.seen_ns, seen) do
    flush(window, config)
    return Ok([record])
  end
  Ok(List.append(window, record))
end

fn buffer_record(window :: List<Record>, line :: String, line_id :: Int, config :: BrainConfig) -> List<Record>!String do
  let record = read_record(line, line_id)?
  append_record(window, record, config)
end

actor evaluate(window :: List<Record>, line_id :: Int, config :: BrainConfig) do
  case IO.read_line() do
    Ok(line) ->
      case buffer_record(window, line, line_id, config) do
        Ok(next) -> evaluate(next, line_id + 1, config)
        Err(reason) -> fail("Brain input line #{line_id + 1}: #{reason}")
      end
    Err("end of input") -> flush(window, config)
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
  let masking = Env.get("BIND_MASKING", "on")
  if masking != "on" && masking != "off" do
    fail("expected BIND_MASKING=on or off")
    return ()
  end
  case brain_config(masking == "on") do
    Ok(config) ->
      let _ = spawn(evaluate, [], 0, config)
      ()
    Err(reason) -> fail(reason)
  end
end
