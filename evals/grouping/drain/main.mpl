from Miner import Cluster, Miner, new_miner, observe_traced
from MinerTokens import TokenKind, TokenSpan

# The transport id is an opaque string (the original JSON ID serialized by the
# adapter). Neither it nor any truth/index data participates in clustering.
struct Record do
  id :: String
  scope :: String
  body :: String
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

fn read_record(line :: String) -> Record!String do
  let record = Json.parse(line)?
  let id = Json.as_string(Json.object_get(record, "id")?)?
  let scope = Json.as_string(Json.object_get(record, "scope")?)?
  let body = Json.as_string(Json.object_get(record, "body")?)?
  Ok(Record { id: id, scope: scope, body: body })
end

# Emit every pattern revision before another record can evict it. The evaluator
# retains the latest revision per ID, including IDs no longer in Miner, and
# projects it onto every assigned member using that member's byte spans.
fn emit_assignment(record :: Record, cluster :: Cluster, trace :: Option<List<TokenSpan>>) do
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
    count: cluster.count,
    tracked: tracked,
    pattern: pattern,
    spans: spans
  }))
end

fn fail(reason :: String) do
  IO.eprintln(reason)
  Process.exit(1)
end

actor evaluate(miner :: Miner, mask :: Bool) do
  case IO.read_line() do
    Ok(line) ->
      case read_record(line) do
        Ok(record) ->
          let (next, cluster, spans) = observe_traced(miner, record.scope, record.body, 0, mask)
          emit_assignment(record, cluster, spans)
          evaluate(next, mask)
        Err(reason) -> fail("Drain input: #{reason}")
      end
    Err("end of input") -> ()
    Err(reason) -> fail("Drain stdin: #{reason}")
  end
end

fn main() do
  case Env.get("BIND_MASKING", "on") do
    "on" ->
      let _ = spawn(evaluate, new_miner(), true)
      ()
    "off" ->
      let _ = spawn(evaluate, new_miner(), false)
      ()
    _ -> fail("expected BIND_MASKING=on or off")
  end
end
