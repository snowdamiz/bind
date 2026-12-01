from Miner import Miner, first_route, new_miner, observe_restored, restore_cluster, sample_prefix
from MinerTokens import Token, TokenKind, classify_identifier, render, tokenize
from Redact import guard_policy, scrub_scalar

pub struct Observation do
  project_id :: Int
  service_name :: String
  rec_seq :: String
  body :: String
end

struct ClusterKey do
  service_name :: String
  signature :: String
end deriving(Row)

struct AdmissionRow do
  record_count :: Int
  old_enough :: Bool
  hourly :: Int
  daily :: Int
end deriving(Row)

## Validate the exact canonical positive UInt64 decimal form without parsing
## into Mesh's signed Int or accepting aliases for a durable observation key.
pub fn valid_rec_seq(rec_seq :: String) -> Bool do
  Regex.is_match(~r/\A[1-9][0-9]{0,19}\z/, rec_seq)
    && (String.length(rec_seq) < 20 || rec_seq <= "18446744073709551615")
end

## Successful tokenization can be empty for Unicode White_Space-only inputs.
pub fn has_shape(token_count :: Int) -> Bool do
  token_count > 0
end

## An unresolved, unadmitted cluster can buy one job within both project caps.
## The database supplies the rolling-window counts and the age predicate.
pub fn admission_allowed(record_count :: Int, old_enough :: Bool, hourly :: Int, daily :: Int) -> Bool do
  (record_count >= 5 || (record_count >= 2 && old_enough))
    && hourly >= 0 && hourly < 60 && daily >= 0 && daily < 500
end

## The stable request key binds exactly the cluster identity, not its changing
## pattern, observations or capped samples. Jobs uniqueness independently
## protects the incomplete job; the durable marker survives Jobs pruning.
pub fn shape_job_spec(project_id :: Int, service_name :: String, signature :: String) -> String do
  let args = json {
    project_id: project_id,
    service_name: service_name,
    signature: signature
  }
  # Compact JSON object in the historical argument-key order. Fix the byte
  # encoding explicitly rather than depend on a runtime map's iteration order.
  let identity = "{\"project_id\":#{project_id},\"service_name\":"
    <> Json.encode_string(service_name) <> ",\"signature\":"
    <> Json.encode_string(signature) <> "}"
  let digest = Crypto.sha256_hex(Bytes.from_utf8(identity))
  Json.encode(json {
    worker: "structure.new-shape",
    queue: "structure",
    args: args,
    request_key: "shape:" <> digest,
    unique: json {
      fields: ["worker", "args"],
      keys: ["project_id", "service_name", "signature"],
      states: "incomplete",
      period_ms: "infinity"
    },
    timeout_ms: 150000,
    max_attempts: 4
  })
end

struct StoredToken do
  kind :: String
  text :: String
  space_before :: Bool
end deriving(Json)

fn encode_kind(kind :: TokenKind) -> String do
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

fn decode_kind(name :: String) -> TokenKind!String do
  case name do
    "literal" -> Ok(TokenKind.Literal)
    "number" -> Ok(TokenKind.Number)
    "uuid" -> Ok(TokenKind.Uuid)
    "hex" -> Ok(TokenKind.Hex)
    "identifier" -> Ok(TokenKind.Identifier)
    "ip" -> Ok(TokenKind.Ip)
    "time" -> Ok(TokenKind.Time)
    "quoted" -> Ok(TokenKind.Quoted)
    "json" -> Ok(TokenKind.JsonValue)
    "wildcard" -> Ok(TokenKind.Wildcard)
    "span" -> Ok(TokenKind.Span)
    _ -> Err("unknown registry Drain token")
  end
end

fn decode_token(value) -> Token!String do
  let kind = decode_kind(Json.as_string(Json.object_get(value, "kind")?)?)?
  let text = Json.as_string(Json.object_get(value, "text")?)?
  let space_before = Json.as_bool(Json.object_get(value, "space_before")?)?
  Ok(classify_identifier(Token { kind: kind, text: text, space_before: space_before }))
end

## Restore the stored token sequence, including the legacy identifier upgrade.
pub fn decode_pattern(pattern :: String) -> List<Token>!String do
  let tokens = Json.object_get(Json.parse(pattern)?, "tokens")?
  let count = Json.array_length(tokens)?
  let restored = for index in 0..count do
    decode_token(Json.array_get(tokens, index)?)?
  end
  Ok(restored)
end

## Keep the historical pattern codec used by the generated route indexes.
pub fn encode_pattern(tokens :: List<Token>) -> String do
  let persisted = for token in tokens do
    StoredToken {
      kind: encode_kind(token.kind),
      text: token.text,
      space_before: token.space_before
    }
  end
  Json.encode(json { kind: "text", template: render(tokens), tokens: persisted })
end

fn lock_project(conn :: borrow PgConn, project_id :: Int) -> Unit!String do
  let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", [])?
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{project_id}"])?
  # The next statement gets a fresh snapshot after a concurrent observer or sweep commits.
  let _ = Pg.query(conn,
    "SELECT pg_advisory_xact_lock(hashtextextended('bind.registry.shape:' || $1, 0))",
    ["#{project_id}"])?
  Ok(())
end

fn admit(conn :: borrow PgConn, project_id :: Int, key :: ClusterKey) -> Bool!String do
  let sql = "WITH usage AS (SELECT count(*) AS daily, "
    <> "count(*) FILTER (WHERE enqueued_at > statement_timestamp() - interval '1 hour') AS hourly "
    <> "FROM public.registry_shape_clusters WHERE project_id = $1::bigint "
    <> "AND enqueued_at > statement_timestamp() - interval '24 hours') "
    <> "SELECT c.record_count, c.first_seen_at <= statement_timestamp() - interval '60 seconds' AS old_enough, "
    <> "usage.hourly, usage.daily FROM public.registry_shape_clusters AS c CROSS JOIN usage "
    <> "WHERE c.project_id = $1::bigint AND c.service = $2 AND c.signature = $3 "
    <> "AND c.enqueued_at IS NULL AND c.template_id IS NULL "
    <> "FOR UPDATE OF c"
  let params = ["#{project_id}", key.service_name, key.signature]
  let rows = Pg.query(conn, sql, params)?
  if List.length(rows) == 0 do
    return Ok(false)
  end
  let candidate = AdmissionRow.from_row(List.head(rows))?
  if !admission_allowed(candidate.record_count, candidate.old_enough, candidate.hourly, candidate.daily) do
    return Ok(false)
  end
  # The caller holds the project advisory lock across the quota read, marker
  # update and enqueue. The row lock also excludes a concurrent resolution.
  let marked = Pg.query(conn,
    "UPDATE public.registry_shape_clusters SET enqueued_at = statement_timestamp() "
      <> "WHERE project_id = $1::bigint AND service = $2 AND signature = $3 "
      <> "AND enqueued_at IS NULL AND template_id IS NULL RETURNING signature",
    params)?
  if List.length(marked) == 0 do
    return Ok(false)
  end
  let _ = Jobs.enqueue_in(conn, "bind-project-#{project_id}",
    shape_job_spec(project_id, key.service_name, key.signature))?
  Ok(true)
end

fn enqueue_project_due(conn :: borrow PgConn, project_id :: Int) -> Int!String do
  lock_project(conn, project_id)?
  let sql = "SELECT service AS service_name, signature FROM public.registry_shape_clusters "
    <> "WHERE project_id = $1::bigint AND template_id IS NULL AND enqueued_at IS NULL "
    <> "AND record_count >= 2 AND (record_count >= 5 "
    <> "OR first_seen_at <= statement_timestamp() - interval '60 seconds') "
    <> "ORDER BY first_seen_at, service, signature LIMIT 60"
  let rows = Pg.query(conn, sql, ["#{project_id}"])?
  let admitted = for row in rows do
    admit(conn, project_id, ClusterKey.from_row(row)?)?
  end
  Ok(List.length(List.filter(admitted, fn queued -> queued end)))
end

## Poll for an authorized project so a quiet cluster can qualify without another record.
pub fn enqueue_due(pool :: PoolHandle, project_id :: Int) -> Int!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) -> enqueue_project_due(conn, project_id) end)
end

fn restore_patterns(rows, index :: Int, miner :: Miner) -> Miner!String do
  if index == List.length(rows) do
    return Ok(miner)
  end
  let row = List.get(rows, index)
  let tokens = decode_pattern(Map.get(row, "pattern"))?
  let restored = restore_cluster(miner, "", tokens)
  restore_patterns(rows, index + 1, restored)
end

fn write_observation(conn :: borrow PgConn,
  observation :: Observation,
  scrubbed :: String,
  tokens :: List<Token>) -> String!String do
  let project = "#{observation.project_id}"
  let service_name = observation.service_name
  let sample = sample_prefix(scrubbed)
  let sql = "SELECT signature, pattern::text FROM public.registry_shape_clusters "
    <> "WHERE project_id = $1::bigint AND service = $2 AND drain_branch IS NOT NULL "
    <> "AND (drain_head_key = md5(public.registry_drain_head($3::jsonb -> 'tokens' -> 0)) "
    <> "OR drain_tail_key = md5(public.registry_drain_tail($3::jsonb -> 'tokens'))) "
    <> "ORDER BY first_seen_at, signature"
  let rows = Pg.query(conn, sql, [project, service_name, encode_pattern(tokens)])?
  let miner = restore_patterns(rows, 0, new_miner())?
  let (_, cluster) = observe_restored(miner, "", tokens)
  let pattern = encode_pattern(cluster.tokens)
  let size = "#{List.length(cluster.tokens)}"
  let signature = if cluster.id > List.length(rows) do
    let seed = "drain-v1:" <> observation.rec_seq
    let _ = Pg.execute(conn,
      "INSERT INTO public.registry_shape_clusters "
        <> "(project_id, service, signature, pattern, samples, drain_branch, drain_token_count) "
        <> "VALUES ($1::bigint, $2, $3, $4::jsonb, jsonb_build_array($5::text), $6, $7::integer)",
      [project, service_name, seed, pattern, sample, first_route(tokens), size])?
    seed
  else
    let stored = Map.get(List.get(rows, cluster.id - 1), "signature")
    let _ = Pg.execute(conn,
      "UPDATE public.registry_shape_clusters SET record_count = record_count + 1, "
        <> "last_seen_at = greatest(last_seen_at, statement_timestamp()), pattern = $4::jsonb, "
        <> "drain_token_count = $6::integer, "
        <> "samples = CASE WHEN jsonb_array_length(samples) < 20 THEN samples || to_jsonb($5::text) "
        <> "ELSE samples END WHERE project_id = $1::bigint AND service = $2 AND signature = $3",
      [project, service_name, stored, pattern, sample, size])?
    stored
  end
  let _ = Pg.execute(conn,
    "INSERT INTO public.registry_shape_observations (project_id, rec_seq, service, signature) "
      <> "VALUES ($1::bigint, $2::numeric, $3, $4)",
    [project, observation.rec_seq, service_name, signature])?
  let _ = admit(conn,
    observation.project_id,
    ClusterKey { service_name: service_name, signature: signature })?
  Ok(signature)
end

fn record_in(conn :: borrow PgConn, observation :: Observation) -> Option<String>!String do
  lock_project(conn, observation.project_id)?
  let receipts = Pg.query(conn,
    "SELECT service AS service_name, signature FROM public.registry_shape_observations "
      <> "WHERE project_id = $1::bigint AND rec_seq = $2::numeric",
    ["#{observation.project_id}", observation.rec_seq])?
  case receipts do
    row :: [] ->
      let key = ClusterKey.from_row(row)?
      if key.service_name != observation.service_name do
        return Err("registry observation replay changed service")
      end
      Ok(Some(key.signature))
    _ ->
      let scrubbed = scrub_scalar(observation.body, "", false, guard_policy())?
      case tokenize(scrubbed) do
        Some(tokens) ->
          if has_shape(List.length(tokens)) do
            Ok(Some(write_observation(conn, observation, scrubbed, tokens)?))
          else
            Ok(None)
          end
        None -> Ok(None)
      end
  end
end

## Persist a text miss from an authorized loader. Pass its original loader rec_seq on each replay.
## Drain leaves unclusterable input without a retained shape.
pub fn record_unknown(pool :: PoolHandle, observation :: Observation) -> Option<String>!String do
  if !valid_rec_seq(observation.rec_seq) do
    return Err("expected an unsigned loader rec_seq")
  end
  Repo.transaction(pool, fn(conn :: borrow PgConn) -> record_in(conn, observation) end)
end
