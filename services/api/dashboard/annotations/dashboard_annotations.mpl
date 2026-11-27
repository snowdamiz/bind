from BrowserHttp import browser_error, browser_response
from OauthForm import decode_query
from QueryTime import parse_rfc3339_ns
from Session import matches_app_origin, read_session_cookie

struct AnnotationScope do
  from_us :: Int
  until_us :: Int
  event_types :: String
  parser_changes :: Bool
  deploys :: Bool
end

fn timestamp(request :: Request, name :: String) -> Int!String do
  let raw = Option.ok_or(Request.query(request, name), "Send both from and until.")?
  if String.length(raw) > 105 do
    return Err("Use an RFC 3339 timestamp.")
  end
  parse_rfc3339_ns(decode_query(raw)?)
end

fn ceil_microseconds(nanos :: Int) -> Int do
  nanos / 1000
    + if nanos % 1000 > 0 do
      1
    else
      0
    end
end

fn parse_scope(request :: Request) -> AnnotationScope!String do
  let from = timestamp(request, "from")?
  let until = timestamp(request, "until")?
  if from >= until do
    return Err("The range must start before it ends.")
  end
  let event_types = case Request.query(request, "event_types") do
    None -> ""
    Some(raw) ->
      if String.length(raw) > 6600 do
        return Err("Send at most 32 comma-separated event type IDs.")
      end
      let ids = decode_query(raw)?
      if !Regex.is_match(~r/\Aevt_[A-Za-z0-9]{1,64}(?:,evt_[A-Za-z0-9]{1,64}){0,31}\z/, ids) do
        return Err("Send at most 32 comma-separated event type IDs.")
      end
      ids
  end
  let (parser_changes, deploys) = case Request.query(request, "sources") do
    None -> (true, false)
    Some(raw) ->
      if String.length(raw) > 60 do
        return Err("Use deploys or parser_changes as annotation sources.")
      end
      case decode_query(raw)? do
        "parser_changes" -> (true, false)
        "deploys" -> (false, true)
        "deploys,parser_changes" -> (true, true)
        "parser_changes,deploys" -> (true, true)
        _ -> return Err("Use deploys or parser_changes as annotation sources.")
      end
  end
  Ok(AnnotationScope {
    from_us: ceil_microseconds(from),
    until_us: ceil_microseconds(until),
    event_types: event_types,
    parser_changes: parser_changes,
    deploys: deploys
  })
end

fn read_annotations(conn :: borrow PgConn,
  project :: Int,
  scope :: AnnotationScope) -> String!String do
  let rows = Pg.query(conn,
    """
    WITH authority AS MATERIALIZED (
      SELECT decision FROM public.deletion_read_snapshot($1::bigint)
    ), bounds AS (
      SELECT timestamptz 'epoch' + ($2::bigint / 1000000) * interval '1 second'
          + ($2::bigint % 1000000) * interval '1 microsecond' AS start_at,
        timestamptz 'epoch' + ($3::bigint / 1000000) * interval '1 second'
          + ($3::bigint % 1000000) * interval '1 microsecond' AS end_at
    ), parser_changes AS (
      SELECT published_at AS happened_at, 'parser_changes' AS kind,
        template_id COLLATE "C" AS object_key, version AS sequence,
        json_build_object(
          'id', concat('parser_changes:', $1::bigint, ':', template_id, ':', version),
          'kind', 'parser_changes',
          'timestamp', to_char(published_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
          'specVersion', version,
          'templateId', template_id,
          'eventTypes', json_build_array(event_type_id),
          'summary', 'Parser published'
        ) AS annotation
      FROM public.registry_parser_specs
      WHERE project_id = $1::bigint
        AND $6::boolean
        AND (SELECT decision FROM authority) = 'exclude_records'
        AND published_at >= (SELECT start_at FROM bounds)
        AND published_at < (SELECT end_at FROM bounds)
        AND ($4 = '' OR event_type_id = ANY(string_to_array($4, ',')))
      ORDER BY happened_at, object_key, sequence
      LIMIT ($5::integer + 1)
    ), deploys AS (
      SELECT occurred_at AS happened_at, 'deploys' AS kind, '' COLLATE "C" AS object_key, id AS sequence,
        json_strip_nulls(json_build_object(
          'id', concat('deploys:', id),
          'kind', 'deploys',
          'timestamp', to_char(occurred_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
          'service', service,
          'release', release,
          'commitSha', commit_sha,
          'commitUrl', commit_url,
          'origin', origin
        )) AS annotation
      FROM public.deploys
      WHERE project_id = $1::bigint
        AND $7::boolean
        AND (SELECT decision FROM authority) = 'exclude_records'
        AND occurred_at >= (SELECT start_at FROM bounds)
        AND occurred_at < (SELECT end_at FROM bounds)
      ORDER BY happened_at, sequence
      LIMIT ($5::integer + 1)
    ), combined AS (
      SELECT * FROM parser_changes
      UNION ALL
      SELECT * FROM deploys
    ), page AS (
      SELECT *, row_number() OVER (ORDER BY happened_at, kind, object_key, sequence) AS position
      FROM combined
      ORDER BY happened_at, kind, object_key, sequence
      LIMIT ($5::integer + 1)
    )
    SELECT (SELECT decision FROM authority) AS decision, json_build_object(
      'annotations', coalesce(json_agg(annotation ORDER BY position)
        FILTER (WHERE position <= $5::integer), '[]'::json),
      'truncated', count(*) > $5::integer
    )::text AS body
    FROM page
    """,
    [
      "#{project}",
      "#{scope.from_us}",
      "#{scope.until_us}",
      scope.event_types,
      "250",
      "#{scope.parser_changes}",
      "#{scope.deploys}"
    ])?
  case rows do
    [row] ->
      case Map.get(row, "decision") do
        "exclude_records" -> Ok(Map.get(row, "body"))
        "project_deleted" -> Err("project_not_found")
        _ -> Err("annotations_unavailable")
      end
    _ -> Err("annotations_unavailable")
  end
end

fn read_error(request :: Request, origin :: String, reason :: String) -> Response do
  case reason do
    "unauthenticated" -> browser_error(request,
      origin,
      401,
      reason,
      "You are not signed in.",
      "Sign in at /login.")
    "project_not_found" -> browser_error(request,
      origin,
      404,
      reason,
      "The project was not found.",
      "Open a project listed in your session.")
    _ -> browser_error(request,
      origin,
      503,
      "annotations_unavailable",
      "Annotations are temporarily unavailable.",
      "Try again.")
  end
end

pub fn handle_annotations(request :: Request,
  pool :: PoolHandle,
  origin :: String,
  project_id :: Int,
  authorize_project :: Fun(String, Int) -> String!String) -> Response do
  let request_origin = Request.header(request, "Origin")
  if Option.is_some(request_origin) && !matches_app_origin(origin, request_origin) do
    return browser_error(request,
      origin,
      403,
      "origin_mismatch",
      "This request did not come from the Bind web app.",
      "Send the request from the app origin.")
  end
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(value) -> value
    None -> return read_error(request, origin, "unauthenticated")
  end
  let org = case authorize_project(token, project_id) do
    Ok(value) -> value
    Err(reason) -> return read_error(request, origin, reason)
  end
  let scope = case parse_scope(request) do
    Ok(value) -> value
    Err(reason) -> return browser_error(request,
      origin,
      400,
      "invalid_annotation_scope",
      "The annotation scope is invalid.",
      reason)
  end
  let body = Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
      let _ = Pg.query(conn,
        "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
        [org, "#{project_id}"])?
      read_annotations(conn, project_id, scope)
    end)
  case body do
    Ok(value) -> browser_response(request,
      origin,
      200,
      value,
      %{"Content-Type" => "application/json"})
    Err(reason) -> read_error(request, origin, reason)
  end
end
