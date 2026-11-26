from Projects import list_session_orgs
from ProjectsRoutes import ProjectRoutesConfig, register_project_routes
from Session import authenticate_session, read_session_cookie

fn session(pool :: PoolHandle, request :: Request) -> Response do
  case read_session_cookie(Request.header(request, "Cookie")) do
    None -> HTTP.response(401, "{}")
    Some(token) ->
      let result = Repo.transaction(pool,
        fn(conn :: borrow PgConn) do
          let found = authenticate_session(conn, token)?
          let session = Option.ok_or(found, "authentication_required")?
          let orgs = list_session_orgs(conn, session)?
          Ok(json {
            user: json { id: session.user_id, name: None, email: "fixture@example.test" },
            orgs: orgs,
            csrf_token: session.csrf_token
          })
        end)
      case result do
        Ok(body) -> HTTP.response(200, Json.encode(body))
        Err("authentication_required") -> HTTP.response(401, "{}")
        Err(error) ->
          io_eprintln(error)
          HTTP.response(503, "{}")
      end
  end
end

fn no_store(_request :: Request, status :: Int, body :: String) -> Response do
  HTTP.response_with_headers(status,
    body,
    %{"Cache-Control" => "no-store", "Referrer-Policy" => "no-referrer"})
end

fn main() do
  let database = Env.get("BIND_PROJECTS_TEST_DATABASE_URL", "")
  let port = Env.get_int("BIND_PROJECTS_TEST_HTTP_PORT", 0)
  case Pool.open(database, 2, 8, 2_000) do
    Err(error) ->
      io_eprintln(error)
      Process.exit(1)
    Ok(pool) ->
      let config = ProjectRoutesConfig {
        app_origin: "https://app.bind.test",
        public_daily_byte_cap: 1048576,
        client_address: fn _ -> Some("198.51.100.9") end,
        respond: no_store
      }
      Process.install_shutdown_signals()
      HTTP.router()
        |> HTTP.on_get("/v1/session", fn request -> session(pool, request) end)
        |> register_project_routes(pool, config)
        |> HTTP.serve(port)
      Pool.close(pool)
  end
end
