from Alerts.Incidents.Route import register_alert_incident_routes
from Alerts.Route import register_alert_routes
from AuthEmail import register_email_auth
from AuthGithub import register_github_auth
from AuthSession import register_session_auth
from BrowserHttp import browser_response, browser_error
from Chat.ActionRoute import register_chat_action_route
from Chat.Config import chat_execution_from_environment
from Chat.ResultRoute import register_chat_result_route
from Chat.Route import start_chat_live_configured
from Dashboard.ReadRoute import register_dashboard_read_routes
from Dashboard.RunRoute import register_dashboard_run_routes
from Dashboard.SaveRoute import register_dashboard_write_routes
from DashboardQuery.Route import register_dashboard_query_route
from Drift.Route import register_drift_inbox_routes
from Github.ConnectRoute import register_github_connect
from Github.RepositoriesRoute import register_github_repository_routes
from Github.WebhookRoute import register_github_webhook
from GithubProvider import GithubOAuth
from Health import serve_health
from InstallStatus import register_install_status, start_install_live
from Logs import ClickHouseLogReader
from LogsAccess import authorize_logs_live, logs_project_id
from LogsLive import start_logs_live
from LogsRoute import logs_reader_from_environment, register_logs_route
from MagicLink import MagicLinkConfig
from DashboardAnnotations import handle_annotations
from Postmark import Postmark
from ProjectsRoutes import ProjectRoutesConfig, register_project_routes
from QueryExecution import QueryExecutor, start_query_executor
from RegistryRoute import register_registry_routes
from Session import matches_app_origin
from Settings.Autonomy import register_dashboard_autonomy
from Settings.ModelProcessing import register_model_processing

pub type ConfigureGithub = Fun(String, String) -> Result<GithubOAuth, String>

fn health(_request :: Request) -> Response do
  HTTP.response(200, json { status: "ok", name: "api" })
end

fn dashboard_annotations(request :: Request, pool :: PoolHandle, origin :: String) -> Response do
  let raw = Option.unwrap_or(Request.param(request, "project_id"), "")
  let project = Option.unwrap_or(logs_project_id(raw), 0)
  handle_annotations(request,
    pool,
    origin,
    project,
    fn(token, id) do
      let scope = authorize_logs_live(pool, token, id)?
      Ok(scope.org_id)
    end)
end

fn preflight(request :: Request, origin :: String) -> Response do
  if Request.method(request) != "OPTIONS" do
    return browser_error(request,
      origin,
      404,
      "not_found",
      "This route does not exist.",
      "Check the request path and method.")
  end
  if !matches_app_origin(origin, Request.header(request, "Origin")) do
    return browser_error(request,
      origin,
      403,
      "origin_mismatch",
      "This request did not come from the Bind web app.",
      "Send the request from the app origin.")
  end
  browser_response(request,
    origin,
    204,
    "",
    %{
      "Access-Control-Allow-Methods" => "GET, POST, DELETE",
      "Access-Control-Allow-Headers" => "Content-Type, X-CSRF-Token"
    })
end

fn email_config(pool :: PoolHandle, app_origin :: String) -> Result<MagicLinkConfig, String> do
  let template_path = Env.get("BIND_AUTH_EMAIL_TEMPLATE", "templates/email/magic_link.txt")
  let sender = Env.get("BIND_AUTH_EMAIL_SENDER", "")
  let support_email = Env.get("BIND_AUTH_SUPPORT_EMAIL", "")
  let endpoint = Env.get("BIND_AUTH_POSTMARK_ENDPOINT", "")
  let credentials = Env.get("CREDENTIALS_DIRECTORY", "")
  let default_token_file = if credentials == "" do
    ""
  else
    "#{credentials}/email_api_key"
  end
  let token_file = Env.get("BIND_AUTH_POSTMARK_TOKEN_FILE", default_token_file)
  if sender == "" || support_email == "" || endpoint == "" || token_file == "" do
    return Err("email sender, support address, Postmark endpoint, and token file are required")
  end
  let template = File.read(template_path)?
  let token = String.trim(File.read(token_file)?)
  if token == "" do
    return Err("Postmark token file is empty")
  end
  Ok(MagicLinkConfig {
    pool: pool,
    app_origin: app_origin,
    template: template,
    support_email: support_email,
    provider: Postmark { endpoint: endpoint, server_token: token, sender: sender }
  })
end

fn register_browser_auth(router :: Router,
  config :: MagicLinkConfig,
  github :: Option<GithubOAuth>,
  public_daily_byte_cap :: Int) -> Router do
  let origin = config.app_origin
  let ip_header = Env.get("BIND_AUTH_CLIENT_IP_HEADER", "")
  let address = fn(request :: Request) do
    if ip_header == "" do
      None
    else
      Request.header(request, ip_header)
    end
  end
  let respond = fn(request :: Request, status :: Int, body :: String) -> browser_response(request,
    origin,
    status,
    body,
    %{}) end
  let projects = ProjectRoutesConfig {
    app_origin: origin,
    public_daily_byte_cap: public_daily_byte_cap,
    client_address: address,
    respond: respond
  }
  let router = case github do
    Some(oauth) -> register_github_auth(router, config.pool, oauth, ip_header)
    None -> router
  end
  router
    |> register_email_auth(config, ip_header)
    |> register_session_auth(config.pool, origin)
    |> register_project_routes(config.pool, projects)
end

fn valid_ingest_origin(origin :: String) -> Bool do
  if !Regex.is_match(~r/\Ahttps?:\/\/[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*(?::[1-9][0-9]{0,4})?\z/,
    origin) do
    return false
  end
  case String.split(origin, ":") do
    [scheme, _, port] ->
      let number = Option.unwrap_or(String.to_int(port), 0)
      number <= 65535
        && !(scheme == "http" && number == 80)
        && !(scheme == "https" && number == 443)
    _ -> true
  end
end

fn register_install(router :: Router,
  config :: MagicLinkConfig,
  http_port :: Int) -> Router!String do
  let ingest = Env.get("BIND_INGEST_ORIGIN", "")
  let ws = Env.get("BIND_INSTALL_WS_PORT", "")
  if ingest == "" && ws == "" do
    return Ok(router)
  end
  if !valid_ingest_origin(ingest) do
    return Err("BIND_INGEST_ORIGIN must be a bare HTTP(S) origin")
  end
  let port = Option.unwrap_or(String.to_int(ws), 0)
  if port < 1 || port > 65535 || port == http_port do
    return Err("BIND_INSTALL_WS_PORT must be a private listener port distinct from HTTP_PORT")
  end
  start_install_live(config.pool, config.app_origin, port)?
  Ok(register_install_status(router, config.pool, config.app_origin, ingest))
end

fn dashboard_executor(logs :: Option<ClickHouseLogReader>) -> Option<QueryExecutor> do
  let hot = case logs do
    Some(reader) -> reader
    None -> return None
  end
  let directory = Env.get("CREDENTIALS_DIRECTORY", "")
  let default_file = if directory == "" do
    ""
  else
    "#{directory}/clickhouse_dash_long_password"
  end
  let file = Env.get("BIND_DASH_LONG_CLICKHOUSE_PASSWORD_FILE", default_file)
  let cold = if file == "" do
    None
  else
    case File.read(file) do
      Ok(contents) ->
        let password = String.trim(contents)
        if password == "" do
          None
        else
          Some(%{hot | user: "bind_dash_long", password: password})
        end
      Err(_) -> None
    end
  end
  case start_query_executor(hot, cold) do
    Ok(executor) -> Some(executor)
    Err(_) ->
      io_eprintln("api dashboard query: executor configuration is invalid")
      None
  end
end

fn serve_api(config :: MagicLinkConfig,
  github :: Option<GithubOAuth>,
  logs :: Option<ClickHouseLogReader>,
  port :: Int,
  public_daily_byte_cap :: Int,
  database_url :: String) -> Result<Unit, String> do
  Process.install_shutdown_signals()
  let logs_ws = Env.get("BIND_LOGS_WS_PORT", "")
  let install_port = Option.unwrap_or(String.to_int(Env.get("BIND_INSTALL_WS_PORT", "")), 0)
  let logs_port = Option.unwrap_or(String.to_int(logs_ws), 0)
  let chat_ws = Env.get("BIND_CHAT_WS_PORT", "")
  let dashboard_query = dashboard_executor(logs)
  let chat_execution = chat_execution_from_environment(config.pool, database_url, dashboard_query, chat_ws != "")?
  if chat_ws != "" do
    let chat_port = Option.unwrap_or(String.to_int(chat_ws), 0)
    if chat_port < 1
      || chat_port > 65535
      || chat_port == port
      || chat_port == install_port
      || chat_port == logs_port do
      return Err("BIND_CHAT_WS_PORT must be a private port distinct from HTTP, install, and logs ports")
    end
    start_chat_live_configured(config.pool, config.app_origin, chat_port, dashboard_query, chat_execution)?
  end
  if logs_ws != "" do
    if logs_port < 1 || logs_port > 65535 || logs_port == port || logs_port == install_port do
      return Err("BIND_LOGS_WS_PORT must be a private port distinct from HTTP and install WebSocket ports")
    end
    let reader = Option.ok_or(logs, "BIND_LOGS_WS_PORT requires a ClickHouse logs reader")?
    start_logs_live(config.pool, config.app_origin, reader, logs_port)?
  end
  let router = HTTP.router()
    |> HTTP.on_get("/healthz", health)
    |> register_browser_auth(config, github, public_daily_byte_cap)
    |> register_chat_action_route(config.pool, config.app_origin)
    |> register_chat_result_route(config.pool, config.app_origin)
    |> register_logs_route(config.pool, config.app_origin, logs)
    |> register_dashboard_read_routes(config.pool, config.app_origin)
    |> register_dashboard_run_routes(config.pool, config.app_origin)
    |> register_dashboard_write_routes(config.pool, config.app_origin, dashboard_query)
    |> register_dashboard_query_route(config.pool, config.app_origin, dashboard_query)
    |> register_dashboard_autonomy(config.pool, config.app_origin)
    |> register_model_processing(config.pool, config.app_origin)
    |> HTTP.on_get("/v1/projects/:project_id/annotations",
      fn(request :: Request) do dashboard_annotations(request, config.pool, config.app_origin) end)
    |> register_alert_routes(config.pool, config.app_origin, dashboard_query)
    |> register_alert_incident_routes(config.pool, config.app_origin)
    |> register_registry_routes(config.pool, config.app_origin, logs)
    |> register_drift_inbox_routes(config.pool, config.app_origin)
    |> register_github_repository_routes(config.pool, config.app_origin)
  let router = register_github_webhook(router, config.pool)?
  let router = register_github_connect(router, config.pool, config.app_origin)?
  register_install(router, config, port)?
    |> HTTP.route("/v1/*", fn(request :: Request) -> preflight(request, config.app_origin) end)
    |> HTTP.serve(port)
  if !Process.shutdown_requested() do
    return Err("HTTP server stopped unexpectedly")
  end
  Ok(())
end

fn github_config(app_origin :: String,
  configure :: ConfigureGithub) -> Result<Option<GithubOAuth>, String> do
  if Env.get("BIND_GITHUB_OAUTH_CLIENT_ID", "") == "" do
    return Ok(None)
  end
  let host = Env.get("BIND_API_HOST", "")
  let api_origin = Env.get("BIND_API_ORIGIN", "https://#{host}")
  let config = configure(app_origin, api_origin)?
  Ok(Some(config))
end

fn run_auth(database_url :: String, configure :: ConfigureGithub) -> Result<Unit, String> do
  let port = Option.unwrap_or(String.to_int(Env.get("HTTP_PORT", "8082")), 0)
  if port < 1 || port > 65535 do
    return Err("HTTP_PORT must be an integer from 1 to 65535")
  end
  let app_origin = Env.get("BIND_APP_ORIGIN", "")
  if !Regex.is_match(~r/^https:\/\/[a-zA-Z0-9.-]+(:[0-9]+)?$/, app_origin) do
    return Err("BIND_APP_ORIGIN must be a bare HTTPS origin")
  end
  let public_daily_byte_cap = Env.get_int("BIND_PUBLIC_DAILY_BYTE_CAP", 0)
  if public_daily_byte_cap < 1 do
    return Err("BIND_PUBLIC_DAILY_BYTE_CAP must be positive")
  end
  let github = github_config(app_origin, configure)?
  let logs = case logs_reader_from_environment() do
    Ok(reader) -> reader
    Err(error) ->
      io_eprintln("api logs: #{error}")
      None
  end
  # Pool failures may contain connection details. Only log their category.
  let pool = case Pool.open(database_url, 1, 8, 2000) do
    Ok(handle) -> handle
    Err(_) -> return Err("auth database connection failed")
  end
  let result = case email_config(pool, app_origin) do
    Ok(config) -> serve_api(config, github, logs, port, public_daily_byte_cap, database_url)
    Err(error)
  end
  Pool.close(pool)
  result
end

fn database_url() -> Result<String, String> do
  let file = Env.get("BIND_AUTH_DATABASE_URL_FILE", "")
  if file == "" do
    return Ok(Env.get("BIND_AUTH_DATABASE_URL", ""))
  end
  let url = String.trim(File.read(file)?)
  if url == "" do
    return Err("auth database URL file is empty")
  end
  Ok(url)
end

pub fn run_api_server(configure :: ConfigureGithub) -> Result<Unit, String> do
  let url = database_url()?
  if url == "" do
    if Env.get("BIND_CHAT_EXECUTION", "") == "1" do
      return Err("chat execution requires the authenticated API database")
    end
    if Env.get("BIND_GITHUB_WEBHOOK", "") == "1" do
      return Err("GitHub webhook requires the API database")
    end
    if Env.get("BIND_GITHUB_APP_SLUG", "") != "" do
      return Err("GitHub App connection requires the authenticated API database")
    end
    serve_health("api", 8082)
    Ok(())
  else
    run_auth(url, configure)
  end
end
