from BrowserHttp import browser_error, browser_response
from Projects import list_session_orgs
from Session import authenticate_session, matches_app_origin, read_session_cookie

type ProjectAccess do
  SignedOut
  NoProject
  Authorized(Int)
end

fn authorize_project(conn :: borrow PgConn,
  cookie :: Option<String>,
  project_id :: Option<String>) -> ProjectAccess!String do
  let token = case read_session_cookie(cookie) do
    Some(token) -> token
    None -> return Ok(SignedOut)
  end
  let session = case authenticate_session(conn, token)? do
    Some(session) -> session
    None -> return Ok(SignedOut)
  end
  let id = Option.unwrap_or(project_id, "")
  let project = case String.to_int(id) do
    Some(value) when value > 0 && value <= 4_294_967_295 && "#{value}" == id -> value
    _ -> return Ok(NoProject)
  end
  let orgs = list_session_orgs(conn, session)?
  let visible = List.any(orgs, fn org -> List.any(org.projects, fn entry -> entry.id == id end) end)
  if visible do
    Ok(Authorized(project))
  else
    Ok(NoProject)
  end
end

fn read_first_record(conn :: borrow PgConn, project :: Int) -> String!String do
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{project}"])?
  let rows = Pg.query(conn,
    """
    SELECT jsonb_build_object(
      'received_at', to_char(received_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
      'service', service, 'env', env, 'release', release, 'severity', severity, 'body', body,
      'shape', CASE WHEN shape = 'matched' THEN jsonb_build_object('kind', shape, 'file', file, 'line', line)
        ELSE jsonb_build_object('kind', shape) END
    )::text AS first_record
    FROM public.project_install_progress WHERE project_id = $1::bigint
    """,
    ["#{project}"])?
  case rows do
    [] -> Ok("null")
    [row] -> Ok(Map.get(row, "first_record"))
    _ -> Err("multiple first records")
  end
end

fn install_response(request :: Request,
  pool :: PoolHandle,
  app_origin :: String,
  ingest_origin :: String) -> Response do
  let result = Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let access = authorize_project(conn,
        Request.header(request, "Cookie"),
        Request.param(request, "project_id"))?
      case access do
        Authorized(project) -> Ok((access, read_first_record(conn, project)?))
        _ -> Ok((access, "null"))
      end
    end)
  case result do
    Ok((Authorized(_), record)) ->
      browser_response(request,
        app_origin,
        200,
        "{\"ingest_origin\":#{Json.encode(ingest_origin)},\"first_record\":#{record}}",
        %{"Content-Type" => "application/json"})
    Ok((SignedOut, _)) -> browser_error(request,
      app_origin,
      401,
      "authentication_required",
      "Sign in to continue.",
      "Sign in and retry the request.")
    Ok((NoProject, _)) -> browser_error(request,
      app_origin,
      404,
      "resource_not_found",
      "The requested project was not found.",
      "Check the project ID.")
    Err(_) -> browser_error(request,
      app_origin,
      503,
      "install_progress_unavailable",
      "Install progress is temporarily unavailable.",
      "Try again.")
  end
end

pub fn register_install_status(router :: Router,
  pool :: PoolHandle,
  app_origin :: String,
  ingest_origin :: String) -> Router do
  HTTP.on_get(router,
    "/v1/projects/:project_id/onboarding/install",
    fn(request :: Request) -> install_response(request, pool, app_origin, ingest_origin) end)
end

struct Watch do
  subscribers :: Int
  record :: String
end

struct WatchState do
  pool :: PoolHandle
  room_prefix :: String
  projects :: Map<Int, Watch>
  sockets :: Map<Int, Int>
end

fn poll_record(pool :: PoolHandle, project :: Int) -> String!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) -> read_first_record(conn, project) end)
end

fn install_frame(record :: String) -> String do
  "{\"type\":\"install\",\"first_record\":#{record}}"
end

service InstallWatch do
  fn init(pool :: PoolHandle, room_prefix :: String) -> WatchState do
    WatchState { pool: pool, room_prefix: room_prefix, projects: Map.new(), sockets: Map.new() }
  end

  call WatchProject(project :: Int, socket :: Int) :: Bool do |state|
    let watch = if Map.has_key(state.projects, project) do
      Ok(Map.get(state.projects, project))
    else
      case poll_record(state.pool, project) do
        Ok(record) -> Ok(Watch { subscribers: 0, record: record })
        Err(error)
      end
    end
    case watch do
      Ok(current) ->
        if Ws.send(socket, install_frame(current.record)) == 0
          && Ws.join(socket, "#{state.room_prefix}#{project}") == 0 do
          let next = Watch { subscribers: current.subscribers + 1, record: current.record }
          (%{state |
              projects: Map.put(state.projects, project, next),
              sockets: Map.put(state.sockets, socket, project)
            },
            true)
        else
          (state, false)
        end
      Err(_) -> (state, false)
    end
  end

  cast Unwatch(socket :: Int) do |state|
    if Map.has_key(state.sockets, socket) do
      let project = Map.get(state.sockets, socket)
      let current = Map.get(state.projects, project)
      let projects = if current.subscribers == 1 do
        Map.delete(state.projects, project)
      else
        Map.put(state.projects, project, %{current | subscribers: current.subscribers - 1})
      end
      %{state | projects: projects, sockets: Map.delete(state.sockets, socket)}
    else
      state
    end
  end

  cast Poll(ticker :: Pid<String>) do |state|
    let projects = for (project, current) in Map.to_list(state.projects) do
      let watch = case poll_record(state.pool, project) do
        Ok(record) when record != current.record ->
          let _ = Ws.broadcast("#{state.room_prefix}#{project}", install_frame(record))
          %{current | record: record}
        _ -> current
      end
      (project, watch)
    end
    let _ = send(ticker, "polled")
    %{state | projects: Map.from_list(projects)}
  end
end

actor tick(watch) do
  Timer.sleep(1000)
  while !Process.shutdown_requested() do
    let start = Monotonic.now_nanos()
    InstallWatch.poll(watch, self())
    receive do
      _ ->
        let remaining = 1000 - (Monotonic.now_nanos() - start) / 1_000_000
        if remaining > 0 do
          Timer.sleep(remaining)
        end
    end
  end
end

fn handshake_header(headers :: Map<String, String>, name :: String) -> Option<String> do
  let keys = List.filter(Map.keys(headers), fn key -> String.to_lower(key) == name end)
  case keys do
    [key] -> Some(Map.get(headers, key))
    _ -> None
  end
end

fn websocket_project(path :: String) -> Option<String> do
  case String.split(path, "/") do
    ["", "v1", "projects", project, "onboarding", "install", "live"] -> Some(project)
    _ -> None
  end
end

pub fn start_install_live(pool :: PoolHandle, app_origin :: String, port :: Int) -> Unit!String do
  let id = case Crypto.random_bytes(16) do
    Ok(bytes) -> Bytes.to_hex(bytes)
    Err(_) -> return Err("could not initialize install progress rooms")
  end
  let watch = InstallWatch.start(pool, "install:#{id}:")
  let _ = spawn(tick, watch)
  let connect = fn(socket :: Int, path :: String, headers :: Map<String, String>) do
    let project = websocket_project(path)
    if Process.shutdown_requested()
      || project == None
      || !matches_app_origin(app_origin, handshake_header(headers, "origin")) do
      return 0
    end
    let cookie = handshake_header(headers, "cookie")
    let access = Repo.transaction(pool,
      fn(conn :: borrow PgConn) -> authorize_project(conn, cookie, project) end)
    case access do
      Ok(Authorized(id)) ->
        if InstallWatch.watch_project(watch, id, socket) do
          1
        else
          0
        end
      _ -> 0
    end
  end
  let disconnect = fn(socket :: Int, _code :: Int, _reason :: String) -> InstallWatch.unwatch(watch,
    socket) end
  Ws.serve(connect, fn(_socket, _message) -> () end, disconnect, port)
  Ok(())
end
