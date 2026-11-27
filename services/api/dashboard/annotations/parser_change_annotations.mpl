from BrowserHttp import browser_error, browser_response
from OauthForm import decode_query
from QueryTime import parse_rfc3339_ns
from Session import matches_app_origin, read_session_cookie

struct ParserChangeScope do
  from_us :: Int
  until_us :: Int
  event_types :: String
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

fn parse_scope(request :: Request) -> ParserChangeScope!String do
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
  Ok(ParserChangeScope {
    from_us: ceil_microseconds(from),
    until_us: ceil_microseconds(until),
    event_types: event_types
  })
end

fn read_changes(conn :: borrow PgConn,
  project :: Int,
  scope :: ParserChangeScope) -> String!String do
  let rows = Pg.query(conn,
    """
    WITH authority AS MATERIALIZED (
      SELECT decision FROM public.deletion_read_snapshot($1::bigint)
    ), matching AS (
      SELECT template_id COLLATE "C" AS template_id, version, published_at, event_type_id
      FROM public.registry_parser_specs
      WHERE project_id = $1::bigint
        AND (SELECT decision FROM authority) = 'exclude_records'
        AND published_at >= timestamptz 'epoch' + ($2::bigint / 1000000) * interval '1 second'
          + ($2::bigint % 1000000) * interval '1 microsecond'
        AND published_at < timestamptz 'epoch' + ($3::bigint / 1000000) * interval '1 second'
          + ($3::bigint % 1000000) * interval '1 microsecond'
        AND ($4 = '' OR event_type_id = ANY(string_to_array($4, ',')))
      ORDER BY published_at, template_id, version
      LIMIT ($5::integer + 1)
    ), page AS (
      SELECT *, row_number() OVER (ORDER BY published_at, template_id, version) AS position
      FROM matching
    )
    SELECT (SELECT decision FROM authority) AS decision, json_build_object(
      'annotations', coalesce(json_agg(json_build_object(
        'id', concat('parser_changes:', $1::bigint, ':', template_id, ':', version),
        'kind', 'parser_changes',
        'timestamp', to_char(published_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
        'specVersion', version,
        'templateId', template_id,
        'eventTypes', json_build_array(event_type_id),
        'summary', 'Parser published'
      ) ORDER BY position) FILTER (WHERE position <= $5::integer), '[]'::json),
      'truncated', count(*) > $5::integer
    )::text AS body
    FROM page
    """,
    ["#{project}", "#{scope.from_us}", "#{scope.until_us}", scope.event_types, "250"])?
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

pub fn handle_parser_changes(request :: Request,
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
      read_changes(conn, project_id, scope)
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
