from GithubWebhook import handle_github_webhook

fn tracked_branch(installation_id :: Int, repository_id :: Int, git_ref :: String) -> Bool!String do
  Ok(List.contains([71, 72], installation_id)
    && repository_id == 901
    && List.contains(["refs/heads/main", "refs/heads/release/1"], git_ref))
end

fn webhook(request :: Request, pool :: PoolHandle) -> Response do
  case Secret.from_bytes(Bytes.from_utf8(Env.get("BIND_WEBHOOK_GATE_SECRET", ""))) do
    Ok(secret) ->
      let response = handle_github_webhook(request,
        pool,
        secret,
        tracked_branch,
        fn -> IO.eprintln("fixture_invalid_signature") end)
      Secret.destroy(secret)
      response
    Err(_) -> HTTP.response(503, "test secret unavailable")
  end
end

fn run() -> Unit!String do
  let pool = Pool.open(Env.get("BIND_WEBHOOK_GATE_DSN", ""), 1, 8, 1000)?
  if Env.get("BIND_WEBHOOK_GATE_ACTION", "") == "migrate-jobs" do
    let _ = Jobs.migrate(pool)?
    Pool.close(pool)
    return Ok(())
  end
  Process.install_shutdown_signals()
  HTTP.router()
    |> HTTP.on_get("/healthz", fn(_request :: Request) -> HTTP.response(200, "ready") end)
    |> HTTP.on_post("/v1/webhooks/github", fn(request :: Request) -> webhook(request, pool) end)
    |> HTTP.serve(Env.get_int("BIND_WEBHOOK_GATE_PORT", 0))
  Pool.close(pool)
  Ok(())
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
