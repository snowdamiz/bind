from ChatToolContract import ChatToolCall, ChatToolKind
from ChatToolScope import ChatToolScope, authorize_chat_tool_read
from RecordJson import JsonValue

struct SchemaEvent do
  prefix :: String
  fields :: Json
  clipped :: Bool
end

type SchemaProjection do
  CachedStatistics
  AnswerCatalog(Int, Int)
end

fn schema_argument(invocation :: ChatToolCall) -> (String, Bool)!String do
  if invocation.tool != GetSchema do
    return Err("invalid_schema_call")
  end
  let by_id = Map.has_key(invocation.arguments, "event_id")
  let key = if by_id do
    "event_id"
  else
    "query"
  end
  if Map.size(invocation.arguments) != 1 || !Map.has_key(invocation.arguments, key) do
    return Err("invalid_schema_call")
  end
  case Map.get(invocation.arguments, key) do
    JsonString(value) -> Ok((value, by_id))
    _ -> Err("invalid_schema_call")
  end
end

fn byte_length(text :: String) -> Int do
  Bytes.length(Bytes.from_utf8(text))
end

fn pack_summaries(rows :: List<Map<String, String>>,
  limit :: Int,
  remaining :: Int) -> (List<SchemaEvent>, Int, Bool)!String do
  if List.length(rows) == 0 do
    return Ok(([], remaining, false))
  end
  if limit == 0 do
    return Ok(([], remaining, true))
  end
  let row = List.head(rows)
  let summary = Json.encode(Json.parse(Map.get(row, "summary"))?)
  let prefix = String.slice(summary, 0, String.length(summary) - 1) <> ",\"fields\":["
  let size = byte_length(prefix) + 3
  if size > remaining do
    return Ok(([], remaining, true))
  end
  let event = SchemaEvent {
    prefix: prefix,
    fields: Json.parse(Map.get(row, "fields"))?,
    clipped: Map.get(row, "text_clipped") == "true" || Map.get(row, "fields_clipped") == "true"
  }
  let (rest, available, clipped) = pack_summaries(List.tail(rows), limit - 1, remaining - size)?
  Ok(([event] ++ rest, available, event.clipped || clipped))
end

fn pack_fields(fields :: Json,
  index :: Int,
  count :: Int,
  remaining :: Int) -> (List<String>, Int, Bool)!String do
  if index == count do
    return Ok(([], remaining, false))
  end
  let field = Json.encode(Json.array_get(fields, index)?)
  let size = byte_length(field) + 1
  if size > remaining do
    return Ok(([], remaining, true))
  end
  let (rest, available, clipped) = pack_fields(fields, index + 1, count, remaining - size)?
  Ok(([field] ++ rest, available, clipped))
end

fn pack_events(events :: List<SchemaEvent>, remaining :: Int) -> (List<String>, Bool)!String do
  if List.length(events) == 0 do
    return Ok(([], false))
  end
  let event = List.head(events)
  let (fields, available, fields_clipped) = pack_fields(event.fields,
    0,
    Json.array_length(event.fields)?,
    remaining)?
  let (rest, clipped) = pack_events(List.tail(events), available)?
  let payload = event.prefix <> String.join(fields, ",") <> "]}"
  Ok(([payload] ++ rest, fields_clipped || clipped))
end

fn schema_json(rows :: List<Map<String, String>>, with_stats :: Bool) -> String!String do
  let mode = if List.length(rows) == 0 do
    "empty"
  else
    Map.get(List.head(rows), "match")
  end
  let limit = if mode == "top_volume" || mode == "catalog" do
    10
  else
    20
  end
  let stat_column = if with_stats do ",\"null_rate\"" else "" end
  let prefix = "{\"match\":\"#{mode}\",\"field_columns\":[\"id\",\"name\",\"type\",\"semantic\",\"unit\"#{stat_column},\"entity\"],\"events\":["
  # Count the JSON envelope and pessimistically reserve a comma per event and field.
  let remaining = 2500 - byte_length(prefix <> "],\"truncated\":false}")
  let (events, available, events_clipped) = pack_summaries(rows, limit, remaining)?
  let (payloads, fields_clipped) = pack_events(events, available)?
  let truncated = events_clipped || fields_clipped
  Ok(prefix <> String.join(payloads, ",") <> "],\"truncated\":#{truncated}}")
end

## Scoped catalog with cached aggregates for callers that can handle their lifetime.
pub fn run_get_schema(pool :: PoolHandle,
  scope :: ChatToolScope,
  invocation :: ChatToolCall) -> String!String do
  read_schema(pool, scope, invocation, CachedStatistics)
end

## Catalog evidence for checked prose under the claimed turn's authority.
pub fn run_get_schema_for_answer(pool :: PoolHandle,
  scope :: ChatToolScope,
  invocation :: ChatToolCall,
  registry_epoch :: Int,
  deletion_epoch :: Int) -> String!String do
  read_schema(pool, scope, invocation, AnswerCatalog(registry_epoch, deletion_epoch))
end

fn read_schema(pool :: PoolHandle,
  scope :: ChatToolScope,
  invocation :: ChatToolCall,
  projection :: SchemaProjection) -> String!String do
  let (needle, by_id) = schema_argument(invocation)?
  let result = Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY", [])?
      let authority = Result.map_err(authorize_chat_tool_read(conn, scope),
        fn _ -> "chat_scope_denied" end)?
      let with_stats = case projection do
        CachedStatistics -> true
        AnswerCatalog(registry_epoch, deletion_epoch) ->
          if deletion_epoch != authority.deletion_epoch do
            return Err("chat_scope_denied")
          end
          let matching = Pg.query(conn, """
            SELECT 1 FROM public.dashboard_save_basis($1::bigint)
            WHERE registry_epoch = $2::bigint AND deletion_epoch = $3::bigint
              AND decision = 'exclude_records'
            """, ["#{scope.project_id}", "#{registry_epoch}", "#{deletion_epoch}"])?
          if List.length(matching) != 1 do
            return Err("chat_scope_denied")
          end
          false
      end
      let rows = read_schema_catalog(conn,
        scope.project_id,
        scope.thread_id,
        authority.deletion_epoch,
        scope.cutoff_ns,
        needle,
        by_id,
        with_stats)?
      schema_json(rows, with_stats)
    end)
  Result.map_err(result,
    fn code -> if code == "chat_scope_denied" do
      code
    else
      "schema_unavailable"
    end end)
end

## Rank within one scoped catalog. Derive view collisions before applying any search or limit.
fn read_schema_catalog(conn :: borrow PgConn,
  project :: Int,
  thread :: String,
  epoch :: Int,
  cutoff_ns :: Int,
  needle :: String,
  by_id :: Bool,
  with_stats :: Bool) -> List<Map<String, String>>!String do
  Pg.query(conn,
    """
    WITH input AS (
      SELECT $5::text COLLATE "C" AS needle,
        lower(btrim($5::text) COLLATE pg_catalog."und-x-icu") COLLATE "C" AS term,
        $6::boolean AS by_id
    ), catalog AS (
      SELECT id, name, description, lower(name COLLATE pg_catalog."und-x-icu") COLLATE "C" AS folded,
        regexp_replace(lower(name COLLATE pg_catalog."und-x-icu") COLLATE "C", '[^a-z0-9_]', '_', 'g') AS base
      FROM public.registry_event_types WHERE project_id = $1::bigint
    ), named AS (
      SELECT *, CASE
        WHEN length(id) > 128 OR length(base) > 123 THEN NULL
        WHEN base IN ('logs', 'events', 'template_counts_1m', 'event_counts_1m', 'system', 'bind', 'default')
          OR count(*) OVER (PARTITION BY base) > 1 THEN base || '_' || right(id, 4)
        ELSE base END AS alias
      FROM catalog
    ), scored AS (
      SELECT named.*, count(*) OVER (PARTITION BY alias) AS alias_count,
        CASE WHEN input.by_id THEN CASE
          WHEN named.id COLLATE "C" = input.needle THEN 3
          WHEN abs(length(id) - length(input.needle)) <= 1 AND least(length(id), length(input.needle)) >= 7
            AND EXISTS (
              SELECT FROM generate_series(5, least(length(id), length(input.needle)) + 1) AS edit(pos)
              WHERE left(id, pos - 1) COLLATE "C" = left(input.needle, pos - 1)
                AND (substr(id, pos + (length(id) >= length(input.needle))::integer) COLLATE "C"
                  = substr(input.needle, pos + (length(input.needle) >= length(id))::integer)
                  OR (length(id) = length(input.needle) AND pos < length(id)
                    AND substr(id, pos, 2) COLLATE "C" = reverse(substr(input.needle, pos, 2))
                    AND substr(id, pos + 2) COLLATE "C" = substr(input.needle, pos + 2)))
            ) THEN 1 ELSE 0 END
        WHEN input.term = '' THEN 0
        WHEN named.folded = input.term OR lower(named.alias) = input.term THEN 3
        WHEN strpos(named.folded, input.term) > 0 OR strpos(lower(named.alias), input.term) > 0 THEN 2
        WHEN EXISTS (
          SELECT FROM public.registry_fields AS field
          LEFT JOIN public.registry_entities AS entity ON (entity.project_id, entity.id) = (field.project_id, field.entity_id)
          WHERE (field.project_id, field.event_type_id) = ($1::bigint, named.id) AND field.retired_at IS NULL
            AND (strpos(lower(field.name COLLATE pg_catalog."und-x-icu"), input.term) > 0
              OR strpos(lower(entity.name COLLATE pg_catalog."und-x-icu"), input.term) > 0)
        ) THEN 1 ELSE 0 END AS score
      FROM named CROSS JOIN input
    ), ranked AS (
      SELECT *, max(score) OVER () AS best FROM scored
    ), chosen AS (
      SELECT ranked.*, stats.event_count, CASE
        WHEN best = 0 THEN CASE WHEN $7::boolean THEN 'top_volume' ELSE 'catalog' END
        WHEN NOT input.by_id THEN 'query'
        WHEN best = 3 THEN 'event_id'
        ELSE 'nearest' END AS match
      FROM ranked CROSS JOIN input
      LEFT JOIN public.read_chat_schema_stats($1::bigint, $2::uuid, $3::bigint, $4::bigint) AS stats
        ON $7::boolean AND stats.event_type_id = ranked.id
      WHERE best = 0 OR (score > 0 AND (NOT input.by_id OR score = best))
      ORDER BY score DESC, event_count DESC NULLS LAST, ranked.id COLLATE "C"
      LIMIT 21
    )
    SELECT chosen.match,
      (jsonb_build_object('id', chosen.id, 'name', left(chosen.name, 96),
        'description', left(chosen.description, 160),
        'view_name', CASE WHEN chosen.alias_count = 1 THEN chosen.alias END)
        || CASE WHEN $7::boolean THEN jsonb_build_object('volume_7d', chosen.event_count)
          ELSE '{}'::jsonb END)::text AS summary,
      (length(chosen.name) > 96 OR coalesce(length(chosen.description) > 160, false))::text AS text_clipped,
      coalesce(details.fields, '[]'::jsonb)::text AS fields,
      coalesce(details.clipped, false)::text AS fields_clipped
    FROM chosen
    LEFT JOIN LATERAL (
      WITH live AS MATERIALIZED (
        SELECT id, name, field_type, semantic, unit, entity_id,
          row_number() OVER (ORDER BY id COLLATE "C") AS position
        FROM public.registry_fields
        WHERE (project_id, event_type_id) = ($1::bigint, chosen.id) AND retired_at IS NULL
        ORDER BY id COLLATE "C" LIMIT 41
      )
      SELECT jsonb_agg((jsonb_build_array(live.id, left(live.name, 96), live.field_type,
        left(live.semantic, 96), left(live.unit, 96))
        || CASE WHEN $7::boolean THEN jsonb_build_array(stats.null_rates -> live.id) ELSE '[]'::jsonb END
        || jsonb_build_array(CASE WHEN entity.id IS NOT NULL
          THEN jsonb_build_object('id', entity.id, 'name', left(entity.name, 96)) END)
      ) ORDER BY live.position) FILTER (WHERE live.position <= 40) AS fields,
        bool_or(live.position > 40 OR length(live.name) > 96 OR length(live.semantic) > 96
          OR length(live.unit) > 96 OR length(entity.name) > 96) AS clipped
      FROM live
      LEFT JOIN public.registry_entities AS entity ON (entity.project_id, entity.id) = ($1::bigint, live.entity_id)
      LEFT JOIN public.read_chat_schema_stats($1::bigint, $2::uuid, $3::bigint, $4::bigint, chosen.id,
        ARRAY(SELECT id FROM live WHERE position <= 40)) AS stats ON $7::boolean
    ) AS details ON true
    ORDER BY chosen.score DESC, chosen.event_count DESC NULLS LAST, chosen.id COLLATE "C"
    """,
    ["#{project}", thread, "#{epoch}", "#{cutoff_ns}", needle, "#{by_id}", "#{with_stats}"])
end
