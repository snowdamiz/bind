from LogsAccess import authorize_logs_live, logs_project_id
from ParserChangeAnnotations import handle_parser_changes

fn serve(pool :: PoolHandle, port :: Int) do
  let origin = "https://app.bind.example"
  HTTP.router()
    |> HTTP.on_get("/v1/projects/:project_id/annotations",
      fn(request :: Request) do
        let raw = Option.unwrap_or(Request.param(request, "project_id"), "")
        let project = Option.unwrap_or(logs_project_id(raw), 0)
        handle_parser_changes(request,
          pool,
          origin,
          project,
          fn(token, id) do
            let scope = authorize_logs_live(pool, token, id)?
            Ok(scope.org_id)
          end)
      end)
    |> HTTP.serve(port)
end

fn main() do
  Process.install_shutdown_signals()
  let port = Option.unwrap_or(String.to_int(Env.get("ANNOTATIONS_TEST_PORT", "")), 0)
  case Pool.open(Env.get("ANNOTATIONS_TEST_PG", ""), 1, 1, 5000) do
    Ok(pool) -> serve(pool, port)
    Err(reason) ->
      println(reason)
      Process.exit(1)
  end
end
