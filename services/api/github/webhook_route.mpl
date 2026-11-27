from GithubWebhook import handle_github_webhook

fn read_webhook_credential(path :: String) -> Bytes!String do
  let key = Result.map_err(File.read_bytes(path, 0, 4097),
    fn _ -> "GitHub webhook credential unavailable" end)?
  if Bytes.length(key) == 0 || Bytes.length(key) > 4096 do
    return Err("invalid GitHub webhook credential size")
  end
  Ok(key)
end

fn verify_webhook_database(pool :: PoolHandle) -> Unit!String do
  let rows = Result.map_err(Pool.query(pool,
      """
    SELECT has_function_privilege('public.github_webhook_tracks_branch(bigint,bigint,text)', 'EXECUTE')
      AND has_column_privilege('public.github_deliveries', 'delivery_id', 'INSERT')
      AND has_column_privilege('public.github_deliveries', 'event_name', 'INSERT')
      AND has_column_privilege('public.github_deliveries', 'delivery_id', 'SELECT')
      AND has_function_privilege('mesh_jobs.enqueue(text,jsonb,text,text)', 'EXECUTE') AS allowed
    """,
      []),
    fn _ -> "GitHub webhook database setup is unavailable" end)?
  case rows do
    [row] when Map.get(row, "allowed") == "t" -> Ok(())
    _ -> Err("GitHub webhook database grants are missing")
  end
end

fn tracks_branch(pool :: PoolHandle,
  installation :: Int,
  repository :: Int,
  git_ref :: String) -> Bool!String do
  let rows = Pool.query(pool,
    """
    SELECT public.github_webhook_tracks_branch($1::bigint, $2::bigint, $3) AS tracked
    """,
    ["#{installation}", "#{repository}", git_ref])?
  case rows do
    [row] when Map.get(row, "tracked") == "t" -> Ok(true)
    [row] when Map.get(row, "tracked") == "f" -> Ok(false)
    _ -> Err("GitHub tracked branch lookup unavailable")
  end
end

fn receive_webhook(request :: Request, pool :: PoolHandle, path :: String) -> Response do
  case read_webhook_credential(path) do
    Ok(key) ->
      case Secret.from_bytes(key) do
        Ok(secret) ->
          let response = handle_github_webhook(request,
            pool,
            secret,
            fn(installation, repo, git_ref) -> tracks_branch(pool, installation, repo, git_ref) end,
            fn -> io_eprintln("api github webhook: invalid_signature") end)
          Secret.destroy(secret)
          response
        Err(_) -> HTTP.response(503, json { error: "webhook_unavailable" })
      end
    Err(_) -> HTTP.response(503, json { error: "webhook_unavailable" })
  end
end

pub fn register_github_webhook(router :: Router, pool :: PoolHandle) -> Router!String do
  case Env.get("BIND_GITHUB_WEBHOOK", "") do
    "" | "0" -> return Ok(router)
    "1" -> ()
    _ -> return Err("BIND_GITHUB_WEBHOOK must be 0 or 1")
  end
  let directory = Env.get("CREDENTIALS_DIRECTORY", "")
  if !String.starts_with(directory, "/") do
    return Err("GitHub webhook requires an absolute CREDENTIALS_DIRECTORY")
  end
  let path = "#{directory}/github_webhook_secret"
  let _ = read_webhook_credential(path)?
  verify_webhook_database(pool)?
  Ok(HTTP.on_post(router,
    "/v1/webhooks/github",
    fn(request :: Request) -> receive_webhook(request, pool, path) end))
end
