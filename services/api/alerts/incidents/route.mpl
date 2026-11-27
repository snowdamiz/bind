from Alerts.Spec import lookup, object, rule_id
from BrowserHttp import browser_error, browser_post_rejection, browser_response
from LogsAccess import logs_project_id, visible_project_scope
from OauthForm import decode_query
from QueryTime import parse_rfc3339_ns
from RecordJson import JsonValue, encode_json_value, parse_json_value
from Session import (
  allow_session_mutation,
  authenticate_session,
  matches_app_origin,
  read_session_cookie
)

type IncidentOperation do
  ListIncidents
  GetIncident
  ListEvents
  Acknowledge
  TestFire
  ListWindows(String)
  CreateWindow(String)
  DeleteWindow(String)
end

fn is_write(operation :: IncidentOperation) -> Bool do
  case operation do
    Acknowledge -> true
    TestFire -> true
    CreateWindow(_) -> true
    DeleteWindow(_) -> true
    _ -> false
  end
end

fn uuid(raw :: String) -> Bool do
  Regex.is_match(~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/, raw)
end

fn decimal(raw :: String) -> Bool do
  case String.to_int(raw) do
    Some(n) -> n >= 0 && "#{n}" == raw
    None -> false
  end
end

fn identifiable(operation :: IncidentOperation) -> Bool do
  case operation do
    GetIncident -> true
    ListEvents -> true
    Acknowledge -> true
    DeleteWindow(_) -> true
    _ -> false
  end
end

fn failure(request :: Request, origin :: String, code :: String) -> Response do
  let (status, reason, message, fix) = case code do
    "unauthenticated" -> (401, code, "You are not signed in.", "Sign in and retry.")
    "origin_mismatch" -> (403,
      code,
      "The origin differs from the Bind web app.",
      "Use the app origin.")
    "csrf_mismatch" -> (403,
      code,
      "The browser request could not be verified.",
      "Refresh and retry.")
    "project_not_found" -> (404,
      code,
      "The project was not found.",
      "Open a project listed in your session.")
    "incident_not_found" -> (404, code, "The incident was not found.", "Check the incident ID.")
    "alert_not_found" -> (404, code, "The alert rule was not found.", "Reload the rule list.")
    "window_not_found" -> (404,
      code,
      "The suppression window was not found.",
      "Check the window ID.")
    "alert_edit_denied" -> (403,
      code,
      "You cannot edit alerts for this project.",
      "Ask a project editor.")
    "incident_changed" -> (409,
      code,
      "The incident reopened.",
      "Reload the incident before acknowledging it.")
    "incident_resolved" -> (409, code, "The incident has already resolved.", "Reload the incident.")
    "alert_head_conflict" -> (409,
      code,
      "The alert rule changed.",
      "Reload the rule before testing it.")
    "test_request_conflict" -> (409,
      code,
      "This test request ID is already in use.",
      "Use a fresh request ID.")
    "invalid_test_incident" -> (400,
      code,
      "The test request is invalid.",
      "Send an expected rule version and a request ID.")
    "invalid_acknowledgement" -> (400,
      code,
      "The acknowledgement is invalid.",
      "Send the incident's flaps value as expected_flaps.")
    "invalid_suppression_window" -> (400,
      code,
      "The suppression window is invalid.",
      "Check its matcher and time fields.")
    "invalid_alert_cursor" -> (400,
      code,
      "The page cursor is invalid.",
      "Use the cursor from the previous response.")
    "invalid_incident_filters" -> (400,
      code,
      "The incident filters are invalid.",
      "Check the rule, state, severity, service, or time range.")
    "alert_request_too_large" -> (413,
      code,
      "The alert request exceeds the size limit.",
      "Send at most 16384 bytes.")
    _ -> (503,
      "alert_incidents_unavailable",
      "The alert incident service is temporarily unavailable.",
      "Try again.")
  end
  browser_error(request, origin, status, reason, message, fix)
end

fn cursor(request :: Request, operation :: IncidentOperation) -> String!String do
  case operation do
    ListIncidents ->
      case Request.query(request, "before") do
        None -> Ok("")
        Some(raw) when uuid(raw) -> Ok(raw)
        _ -> Err("invalid_alert_cursor")
      end
    ListEvents ->
      let raw = Option.unwrap_or(Request.query(request, "after"), "0")
      if decimal(raw) do
        Ok(raw)
      else
        Err("invalid_alert_cursor")
      end
    _ -> Ok("")
  end
end

fn read_body(rows :: List<Map<String, String>>, missing :: String) -> String!String do
  case rows do
    [row] -> Ok(Map.get(row, "body"))
    _ -> Err(missing)
  end
end

fn history_filter(request :: Request, name :: String) -> String!String do
  case Request.query(request, name) do
    None -> Ok("")
    Some(raw) ->
      if String.length(raw) > 1536 do
        return Err("invalid_incident_filters")
      end
      let value = decode_query(raw)?
      if value == ""
        || String.contains(value, "\0")
        || Bytes.length(Bytes.from_utf8(value)) > 512 do
        return Err("invalid_incident_filters")
      end
      Ok(value)
  end
end

fn history_time(raw :: String) -> Option<Int>!String do
  if raw == "" do
    Ok(None)
  else
    Ok(Some(parse_rfc3339_ns(raw)?))
  end
end

fn microseconds(value :: Option<Int>) -> String do
  case value do
    Some(nanos) -> "#{nanos / 1000
      + if nanos % 1000 > 0 do
        1
      else
        0
      end}"
    None -> ""
  end
end

fn history_filters(request :: Request) -> List<String>!String do
  let rule = history_filter(request, "rule_id")?
  let state = history_filter(request, "state")?
  let severity = history_filter(request, "severity")?
  let service_name = history_filter(request, "service")?
  let from = history_time(history_filter(request, "from")?)?
  let until = history_time(history_filter(request, "until")?)?
  if (rule != "" && !rule_id(rule))
    || !List.contains(["", "open", "resolved"], state)
    || !List.contains(["", "info", "warning", "critical"], severity) do
    return Err("invalid_incident_filters")
  end
  case (from, until) do
    (Some(first), Some(last)) when first >= last -> Err("invalid_incident_filters")
    _ -> Ok([rule, state, severity, service_name, microseconds(from), microseconds(until)])
  end
end

fn read(conn :: borrow PgConn,
  project :: String,
  id :: String,
  page :: String,
  filters :: List<String>,
  operation :: IncidentOperation) -> String!String do
  case operation do
    ListIncidents ->
      read_body(Pg.query(conn,
          """
        WITH bounds AS (
          SELECT timestamptz 'epoch' + (value.from_us / 1000000) * interval '1 second'
              + (value.from_us % 1000000) * interval '1 microsecond' AS from_time,
            timestamptz 'epoch' + (value.until_us / 1000000) * interval '1 second'
              + (value.until_us % 1000000) * interval '1 microsecond' AS until_time
          FROM (SELECT nullif($7, '')::bigint AS from_us, nullif($8, '')::bigint AS until_us) AS value
        ), boundary AS (
          SELECT opened_at, id FROM public.alert_incident_history
          WHERE (project_id, id) = ($1::bigint, nullif($2, '')::uuid)
        ), page AS (
          SELECT i.id, i.opened_at, i.resolved_at, i.rule_id, i.rule_version::text, i.severity, version.spec->>'name' AS rule_name,
            i.opening_value, i.peak_value, i.acknowledged_at, i.acknowledged_by, i.was_silenced, i.flaps, i.is_test,
            row_number() OVER (ORDER BY i.opened_at DESC, i.id DESC) AS position
          FROM public.alert_incident_history AS i
          JOIN public.alert_rule_versions AS version ON (version.project_id, version.rule_id, version.version)
            = (i.project_id, i.rule_id, i.rule_version)
          CROSS JOIN bounds
          WHERE i.project_id = $1::bigint
            AND ($2 = '' OR (i.opened_at, i.id) < (SELECT opened_at, id FROM boundary))
            AND ($3 = '' OR i.rule_id = $3)
            AND ($4 = '' OR ($4 = 'open' AND i.resolved_at IS NULL) OR ($4 = 'resolved' AND i.resolved_at IS NOT NULL))
            AND ($5 = '' OR i.severity = $5)
            AND ($6 = '' OR EXISTS (
              SELECT FROM public.incident_instances AS instance
              WHERE (instance.project_id, instance.incident_id) = (i.project_id, i.id)
                AND instance.labels->>'service' = $6
            ))
            AND (bounds.from_time IS NULL OR i.opened_at >= bounds.from_time)
            AND (bounds.until_time IS NULL OR i.opened_at < bounds.until_time)
          ORDER BY i.opened_at DESC, i.id DESC LIMIT 101
        )
        SELECT jsonb_build_object('incidents', coalesce(
          jsonb_agg(to_jsonb(page) - 'position' ORDER BY position) FILTER (WHERE position <= 100), '[]'::jsonb),
          'next_before', CASE WHEN count(*) > 100 THEN (array_agg(id ORDER BY position))[100] END)::text AS body
        FROM page HAVING $2 = '' OR EXISTS (SELECT FROM boundary)
        """,
          [project, page] ++ filters)?,
        "invalid_alert_cursor")
    GetIncident ->
      read_body(Pg.query(conn,
          """
        SELECT ((to_jsonb(i) - ARRAY['project_id', 'event_count', 'last_notice_at', 'last_firing_notice_at'])
          || jsonb_build_object('rule_version', i.rule_version::text, 'rule_name', v.spec->>'name',
            'instances', (SELECT coalesce(jsonb_agg(
              jsonb_build_object('key', instance_key, 'labels', labels, 'firing', firing) ORDER BY instance_key), '[]'::jsonb)
              FROM public.incident_instances WHERE (project_id, incident_id) = (i.project_id, i.id))))::text AS body
        FROM public.alert_incident_history AS i
        JOIN public.alert_rule_versions AS v ON (i.project_id, i.rule_id, i.rule_version)
          = (v.project_id, v.rule_id, v.version)
        WHERE (i.project_id, i.id) = ($1::bigint, $2::uuid)
        """,
          [project, id])?,
        "incident_not_found")
    ListEvents ->
      read_body(Pg.query(conn,
          """
        WITH page AS (
          SELECT sequence, kind, occurred_at, rule_version, instance_key, labels, value, actor_user_id, window_id,
            disposition, row_number() OVER (ORDER BY sequence) AS position
          FROM public.alert_incident_event_history WHERE (project_id, incident_id) = ($1::bigint, $2::uuid)
            AND sequence > $3::bigint ORDER BY sequence LIMIT 101
        )
        SELECT jsonb_build_object('events', coalesce(jsonb_agg(
          (to_jsonb(page) - 'position') || jsonb_build_object('sequence', sequence::text, 'rule_version', rule_version::text)
            ORDER BY sequence) FILTER (WHERE position <= 100), '[]'::jsonb),
          'next_after', CASE WHEN count(*) > 100 THEN (array_agg(sequence ORDER BY sequence))[100]::text END)::text AS body
        FROM page HAVING EXISTS (SELECT FROM public.alert_incident_history WHERE (project_id, id) = ($1::bigint, $2::uuid))
        """,
          [project, id, page])?,
        "incident_not_found")
    ListWindows(kind) ->
      read_body(Pg.query(conn,
          """
        SELECT jsonb_build_object('windows', coalesce(jsonb_agg(to_jsonb(w) - 'project_id'
          ORDER BY w.created_at DESC, w.id DESC), '[]'::jsonb))::text AS body
        FROM public.alert_suppression_windows AS w WHERE (w.project_id, w.kind) = ($1::bigint, $2)
        """,
          [project, kind])?,
        "window_not_found")
    _ -> Err("alert_incidents_unavailable")
  end
end

fn json_storage_safe(value :: JsonValue) -> Bool do
  case value do
    JsonString(text) -> !String.contains(text, "\0")
    JsonNumber(token) -> Regex.is_match(~r/\A-?[0-9]{1,10}\z/, token)
    JsonArray(items) -> List.all(items, json_storage_safe)
    JsonObject(fields) ->
      let keys = List.map(fields, fn((key, _)) -> key end)
      Set.size(Set.from_list(keys)) == List.length(keys)
        && List.all(fields,
          fn((key, child)) -> !String.contains(key, "\0") && json_storage_safe(child) end)
    _ -> true
  end
end

fn acknowledgement(raw :: String) -> String!String do
  let fields = object(parse_json_value(raw)?, ["expected_flaps"])?
  case lookup(fields, "expected_flaps") do
    Some(JsonNumber(value)) when decimal(value) && String.length(value) <= 10 ->
      case String.to_int(value) do
        Some(flaps) when flaps <= 2_147_483_647 -> Ok(value)
        _ -> Err("invalid_acknowledgement")
      end
    _ -> Err("invalid_acknowledgement")
  end
end

fn test_fire_input(raw :: String) -> (String, String)!String do
  let fields = object(parse_json_value(raw)?, ["expected_version", "request_id"])?
  case (lookup(fields, "expected_version"), lookup(fields, "request_id")) do
    (Some(JsonString(version)), Some(JsonString(request))) when version != "0"
      && decimal(version)
      && uuid(request)
      && request != "00000000-0000-0000-0000-000000000000" ->
      Ok((version, request))
    _ -> Err("invalid_test_incident")
  end
end

fn window_document(raw :: String) -> String!String do
  let doc = parse_json_value(raw)?
  case doc do
    JsonObject(_) when json_storage_safe(doc) -> encode_json_value(doc)
    _ -> Err("invalid_suppression_window")
  end
end

fn write_reply(rows :: List<Map<String, String>>) -> String!String do
  case rows do
    [row] ->
      let code = Map.get(row, "status")
      if code == "ok" do
        Ok(Map.get(row, "body"))
      else
        Err(code)
      end
    _ -> Err("alert_incidents_unavailable")
  end
end

fn write(conn :: borrow PgConn,
  user :: String,
  project :: String,
  id :: String,
  raw :: String,
  operation :: IncidentOperation) -> String!String do
  case operation do
    Acknowledge ->
      let flaps = Result.map_err(acknowledgement(raw), fn _ -> "invalid_acknowledgement" end)?
      write_reply(Pg.query(conn,
        """
        SELECT result->>'status' AS status, (result - 'status')::text AS body
        FROM public.alert_acknowledge_incident($1::bigint, $2::uuid, $3::uuid, $4::integer) AS result
        """,
        [project, id, user, flaps])?)
    TestFire ->
      let (version, request) = Result.map_err(test_fire_input(raw),
        fn _ -> "invalid_test_incident" end)?
      write_reply(Pg.query(conn,
        """
        SELECT result->>'status' AS status, (result - 'status')::text AS body
        FROM public.alert_fire_test_incident($1::bigint, $2, $3::bigint, $4::uuid, $5::uuid) AS result
        """,
        [project, id, version, request, user])?)
    _ ->
      let (kind, doc) = case operation do
        CreateWindow(kind) ->
          let doc = Result.map_err(window_document(raw), fn _ -> "invalid_suppression_window" end)?
          (kind, doc)
        DeleteWindow(kind) -> (kind, "")
        _ -> return Err("alert_incidents_unavailable")
      end
      write_reply(Pg.query(conn,
        """
        SELECT result->>'status' AS status, (result - 'status')::text AS body
        FROM public.alert_write_suppression_window($1::bigint, $2::uuid, $3,
          nullif($4, '')::uuid, nullif($5, '')::jsonb) AS result
        """,
        [project, user, kind, id, doc])?)
  end
end

fn respond(request :: Request,
  pool :: PoolHandle,
  origin :: String,
  operation :: IncidentOperation) -> Response do
  let mutation = is_write(operation)
  if mutation do
    case browser_post_rejection(request, origin) do
      Some(rejection) -> return rejection
      None -> ()
    end
  else
    let request_origin = Request.header(request, "Origin")
    if request_origin != None && !matches_app_origin(origin, request_origin) do
      return failure(request, origin, "origin_mismatch")
    end
  end
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(token) -> token
    _ -> return failure(request, origin, "unauthenticated")
  end
  let project = Option.unwrap_or(Request.param(request, "project_id"), "")
  if logs_project_id(project) == None do
    return failure(request, origin, "project_not_found")
  end
  let id = Option.unwrap_or(Request.param(request, "id"), "")
  case operation do
    TestFire when !rule_id(id) -> return failure(request, origin, "alert_not_found")
    _ -> ()
  end
  if identifiable(operation) && !uuid(id) do
    let code = case operation do
      DeleteWindow(_) -> "window_not_found"
      _ -> "incident_not_found"
    end
    return failure(request, origin, code)
  end
  let page = case cursor(request, operation) do
    Ok(value) -> value
    Err(code) -> return failure(request, origin, code)
  end
  let filters = case operation do
    ListIncidents ->
      case history_filters(request) do
        Ok(values) -> values
        Err(_) -> return failure(request, origin, "invalid_incident_filters")
      end
    _ -> []
  end
  let raw = if mutation do
    Request.body(request)
  else
    ""
  end
  if Bytes.length(Bytes.from_utf8(raw)) > 16_384 do
    return failure(request, origin, "alert_request_too_large")
  end
  case Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
      let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
      if mutation
        && !allow_session_mutation(session,
          origin,
          Request.header(request, "Origin"),
          Request.header(request, "Content-Type"),
          Request.header(request, "X-CSRF-Token")) do
        return Err("csrf_mismatch")
      end
      let _ = visible_project_scope(conn, session, project)?
      let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", [project])?
      let scope = Pg.query(conn,
        "SELECT decision FROM public.deletion_read_snapshot($1::bigint)",
        [project])?
      case scope do
        [row] when Map.get(row, "decision") != "project_deleted" -> ()
        _ -> return Err("project_not_found")
      end
      if mutation do
        write(conn, session.user_id, project, id, raw, operation)
      else
        read(conn, project, id, page, filters, operation)
      end
    end) do
    Ok(body) ->
      let status = case operation do
        CreateWindow(_) -> 201
        TestFire -> 201
        _ -> 200
      end
      browser_response(request, origin, status, body, %{"Content-Type" => "application/json"})
    Err(code) -> failure(request, origin, code)
  end
end

fn register_windows(router :: Router,
  pool :: PoolHandle,
  origin :: String,
  path :: String,
  kind :: String) -> Router do
  router
    |> HTTP.on_get(path,
      fn request -> respond(request, pool, origin, IncidentOperation.ListWindows(kind)) end)
    |> HTTP.on_post(path,
      fn request -> respond(request, pool, origin, IncidentOperation.CreateWindow(kind)) end)
    |> HTTP.on_delete(path <> "/:id",
      fn request -> respond(request, pool, origin, IncidentOperation.DeleteWindow(kind)) end)
end

pub fn register_alert_incident_routes(router :: Router,
  pool :: PoolHandle,
  origin :: String) -> Router do
  let base = "/v1/projects/:project_id/alerts"
  let path = base <> "/incidents"
  let item = path <> "/:id"
  router
    |> HTTP.on_get(path,
      fn request -> respond(request, pool, origin, IncidentOperation.ListIncidents) end)
    |> HTTP.on_get(item,
      fn request -> respond(request, pool, origin, IncidentOperation.GetIncident) end)
    |> HTTP.on_get(item <> "/events",
      fn request -> respond(request, pool, origin, IncidentOperation.ListEvents) end)
    |> HTTP.on_post(item <> "/acknowledge",
      fn request -> respond(request, pool, origin, IncidentOperation.Acknowledge) end)
    |> HTTP.on_post(base <> "/rules/:id/test-fire",
      fn request -> respond(request, pool, origin, IncidentOperation.TestFire) end)
    |> register_windows(pool, origin, base <> "/silences", "silence")
    |> register_windows(pool, origin, base <> "/maintenance-windows", "maintenance")
end
