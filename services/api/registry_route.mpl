from BrowserHttp import browser_error, browser_response
from DeletionJournal import read_project_deletions
from EventVisibility import EventDeletions
from Logs import ClickHouseLogReader
from LogsAccess import VisibleProject, logs_project_id, visible_project_scope
from RegistryLogs import RegistryObservation, read_registry_observations
from Session import authenticate_session, matches_app_origin, read_session_cookie

struct CatalogTemplate do
  storage_id :: Int
  id :: String
  status :: String
  event_type :: Option<Json>
  source :: Json
  match_kind :: String
  skeleton :: List<Json>
end

fn text_property(value :: Json, key :: String) -> String!String do
  let text = Json.as_string(Json.object_get(value, key)?)?
  if text == "" do
    return Err("empty registry property")
  end
  Ok(text)
end

fn array_property(value :: Json, key :: String) -> List<Json>!String do
  let array = Json.object_get(value, key)?
  let size = Json.array_length(array)?
  let entries = for index in 0..size do
    Json.array_get(array, index)?
  end
  Ok(entries)
end

fn source_json(source :: Json) -> Json!String do
  let kind = text_property(source, "kind")?
  if kind == "callsite" do
    let path = text_property(source, "path")?
    let line = Json.as_int(Json.object_get(source, "line")?)?
    if line < 1 || line > 9_007_199_254_740_991 do
      return Err("invalid registry callsite line")
    end
    return Ok(json { kind: kind, path: path, line: line })
  end
  if kind == "sdk_template" || kind == "mined" do
    return Ok(json { kind: kind })
  end
  Err("invalid registry source")
end

fn hole_json(name :: String, kind :: String) -> Json do
  json { hole: name, class: kind }
end

fn text_skeleton(pattern :: Json) -> List<Json>!String do
  let segments = array_property(pattern, "segments")?
  let parts = for part in segments do
    case Json.object_get(part, "lit") do
      Ok(_) -> json { lit: text_property(part, "lit")? }
      Err(_) ->
        let name = text_property(part, "hole")?
        let kind = case Json.object_get(part, "class") do
          Ok(value) -> Json.as_string(value)?
          Err(_) -> "word"
        end
        if !List.contains(["word", "int", "float", "uuid", "hex", "ip", "time",
          "quoted", "json", "until", "rest"], kind) do
          return Err("invalid registry hole class")
        end
        hole_json(name, kind)
    end
  end
  Ok(parts)
end

fn args_skeleton(pattern :: Json) -> List<Json>!String do
  let strings = array_property(pattern, "strings")?
  let parts = for (index, value) in List.enumerate(strings) do
    let lit = Json.as_string(value)?
    let literal = if lit == "" do [] else [json { lit: lit }] end
    if index == 0 do literal else [hole_json("arg_#{index}", "json")] ++ literal end
  end
  Ok(List.flat_map(parts, fn part -> part end))
end

fn object_skeleton(pattern :: Json) -> List<Json>!String do
  let paths = array_property(pattern, "shape")?
  let message = case Json.object_get(pattern, "message") do
    Ok(value) -> Some(value)
    Err(_) -> None
  end
  let message_path = case message do
    Some(value) -> text_property(value, "path")?
    None -> ""
  end
  # Object matches identify key paths. Show a placeholder for each value.
  let names = for value in paths do
    Json.as_string(value)?
  end
  let names = if message_path != "" && !List.contains(names, message_path) do
    names ++ [message_path]
  else
    names
  end
  let entries = for (index, path) in List.enumerate(names) do
    let separator = if index == 0 do " " else ", " end
    let label = separator <> Json.encode_string(path) <> ": "
    let value = case message do
      Some(nested) when path == message_path ->
        [json { lit: "\"" }] ++ text_skeleton(nested)? ++ [json { lit: "\"" }]
      _ -> [hole_json(path, "json")]
    end
    [json { lit: label }] ++ value
  end
  Ok([json { lit: "{" }] ++ List.flat_map(entries, fn entry -> entry end) ++ [json { lit: " }" }])
end

fn decode_template(row :: Map<String, String>) -> CatalogTemplate!String do
  let storage = Map.get(row, "storage_id")
  let storage_id = Option.ok_or(String.to_int(storage), "invalid template storage ID")?
  if storage_id < 1 || "#{storage_id}" != storage do
    return Err("invalid template storage ID")
  end
  let pattern = Json.parse(Map.get(row, "match_pattern"))?
  let kind = text_property(pattern, "kind")?
  let skeleton = case kind do
    "text" -> text_skeleton(pattern)?
    "args" -> args_skeleton(pattern)?
    "object" -> object_skeleton(pattern)?
    _ -> return Err("invalid registry match kind")
  end
  if List.length(skeleton) == 0 do
    return Err("empty registry skeleton")
  end
  let status = Map.get(row, "status")
  let event = if status == "dormant" do
    None
  else
    let id = Map.get(row, "event_type_id")
    let name = Map.get(row, "event_name")
    if id == "" || name == "" do
      return Err("missing registry event type")
    end
    Some(json { id: id, name: name })
  end
  Ok(CatalogTemplate {
    storage_id: storage_id, id: Map.get(row, "id"), status: status, event_type: event,
    source: source_json(Json.parse(Map.get(row, "source"))?)?, match_kind: kind, skeleton: skeleton
  })
end

fn load_catalog(pool :: PoolHandle, token :: String,
  project_id :: String, requested_id :: Option<String>) -> (VisibleProject, List<CatalogTemplate>)!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.query(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
      let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
      let project = visible_project_scope(conn, session, project_id)?
      let template = Option.unwrap_or(requested_id, "")
      if Option.is_some(requested_id) && !Regex.is_match(~r/\Atpl_[A-Za-z0-9]+\z/, template) do
        return Err("template_not_found")
      end
      let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{project.id}"])?
      let rows = Pg.query(conn,
        """
        SELECT t.storage_id::text, t.id, t.status, t.event_type_id,
               CASE WHEN octet_length(e.name) <= 8192 THEN e.name END AS event_name,
               CASE WHEN octet_length(t.source::text) <= 8192 THEN t.source::text END AS source,
               CASE WHEN octet_length(t.match_pattern::text) <= 8192 THEN t.match_pattern::text END AS match_pattern
        FROM public.registry_templates t
        LEFT JOIN public.registry_event_types e ON (e.project_id, e.id) = (t.project_id, t.event_type_id)
        WHERE t.project_id = $1::bigint AND ($2 = '' OR t.id = $2)
        ORDER BY t.id
        LIMIT 1001
        """, ["#{project.id}", template])?
      if List.length(rows) > 1000 do
        return Err("registry_catalog_limit")
      end
      let templates = for row in rows do
        decode_template(row)?
      end
      Ok((project, templates))
    end)
end

fn template_json(template :: CatalogTemplate,
  observation :: Option<RegistryObservation>, detail :: Bool) -> String do
  let event = case template.event_type do
    Some(value) -> Json.encode(value)
    None -> "null"
  end
  let (count, first, last, samples) = case observation do
    Some(value) -> (U64.to_string(value.count), Json.encode_string(value.first_seen),
      Json.encode_string(value.last_seen), value.samples)
    None -> ("0", "null", "null", [])
  end
  let skeleton = String.join(List.map(template.skeleton, Json.encode), ",")
  let sample_field = if detail do
    let lines = String.join(List.map(samples, Json.encode_string), ",")
    ",\"samples\":[#{lines}]"
  else
    ""
  end
  """
  {"id":#{Json.encode_string(template.id)},"status":#{Json.encode_string(template.status)},"event_type":#{event},
   "source":#{Json.encode(template.source)},"match_kind":#{Json.encode_string(template.match_kind)},
   "skeleton":[#{skeleton}],"record_count":"#{count}","first_seen_at":#{first},"last_seen_at":#{last}#{sample_field}}
  """
end

fn registry_json(pool :: PoolHandle, reader :: Option<ClickHouseLogReader>, token :: String,
  project_id :: String, requested_id :: Option<String>) -> String!String do
  let (project, templates) = load_catalog(pool, token, project_id, requested_id)?
  let deletion = read_project_deletions(pool, project.org_id, project.id)?
  case deletion.journal.deletions do
    EventDeletions.ProjectDeleted -> return Err("project_not_found")
    _ -> ()
  end
  let detail = Option.is_some(requested_id)
  if List.length(templates) == 0 do
    if detail do return Err("template_not_found") end
    return Ok("{\"templates\":[]}")
  end
  let client = Option.ok_or(reader, "registry_reader_unavailable")?
  let ids = List.map(templates, fn template -> template.storage_id end)
  let observations = read_registry_observations(client, project.id, deletion.journal, ids, detail)?
  let current = read_project_deletions(pool, project.org_id, project.id)?
  if current.epoch != deletion.epoch do
    return Err("registry observations changed during the read")
  end
  let encoded = for template in templates do
    let id = template.storage_id
    let observation = if Map.has_key(observations, id) do Some(Map.get(observations, id)) else None end
    template_json(template, observation, detail)
  end
  if detail do
    Ok("{\"template\":#{List.head(encoded)}}")
  else
    Ok("{\"templates\":[#{String.join(encoded, ",")}]}")
  end
end

fn registry_error(request :: Request, origin :: String, error :: String) -> Response do
  case error do
    "unauthenticated" -> browser_error(request, origin, 401, error, "You are not signed in.", "Sign in at /login.")
    "project_not_found" -> browser_error(request, origin, 404, error, "The project was not found.",
      "Open a project listed in your session.")
    "template_not_found" -> browser_error(request, origin, 404, error, "The template was not found.",
      "Pick a template from the Registry.")
    _ -> browser_error(request, origin, 503, "registry_unavailable", "The Registry is temporarily unavailable.",
      "Try again.")
  end
end

fn respond(request :: Request, origin :: String, pool :: PoolHandle,
  reader :: Option<ClickHouseLogReader>, requested_id :: Option<String>) -> Response do
  let request_origin = Request.header(request, "Origin")
  if Option.is_some(request_origin) && !matches_app_origin(origin, request_origin) do
    return browser_error(request, origin, 403, "origin_mismatch", "This request did not come from the Bind web app.",
      "Send the request from the app origin.")
  end
  let token = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(value) -> value
    None -> return registry_error(request, origin, "unauthenticated")
  end
  let project_id = Option.unwrap_or(Request.param(request, "project_id"), "")
  if logs_project_id(project_id) == None do
    return registry_error(request, origin, "project_not_found")
  end
  case registry_json(pool, reader, token, project_id, requested_id) do
    Ok(body) -> browser_response(request, origin, 200, body, %{})
    Err(error) -> registry_error(request, origin, error)
  end
end

pub fn register_registry_routes(router :: Router, pool :: PoolHandle, origin :: String,
  reader :: Option<ClickHouseLogReader>) -> Router do
  router
    |> HTTP.on_get("/v1/projects/:project_id/registry/templates",
      fn(request :: Request) do respond(request, origin, pool, reader, None) end)
    |> HTTP.on_get("/v1/projects/:project_id/registry/templates/:template_id",
      fn(request :: Request) do
        let template = Some(Option.unwrap_or(Request.param(request, "template_id"), ""))
        respond(request, origin, pool, reader, template)
      end)
end
