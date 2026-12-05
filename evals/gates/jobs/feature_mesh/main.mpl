fn database_url() -> String do
  Env.get("BIND_JOBS_DATABASE_URL", "")
end

fn markers() -> String do
  Env.get("BIND_FEATURE_MARKERS", "")
end

fn stage_enqueue(conn :: borrow PgConn) -> String!String do
  let _ = Pg.execute(conn, "SET LOCAL mesh_jobs.publish_wakeups = on", [])?
  let spec = Env.get("BIND_FEATURE_SPEC", "")
  let args = Json.object_get(Json.parse(spec)?, "args")?
  let label = Json.as_string(Json.object_get(args, "label")?)?
  let _ = Pg.execute(conn, "INSERT INTO bind_features.business VALUES ($1)", [label])?
  let receipt = Jobs.enqueue_in(conn, "bind_features", spec)?
  let _ = File.write(markers() <> "/staged", receipt)?
  while !File.exists(markers() <> "/commit") do
    Timer.sleep(10)
  end
  if Env.get("BIND_FEATURE_COMMAND", "") == "stage_rollback" do
    Err("bind intentional rollback after enqueue")
  else
    Ok(receipt)
  end
end

fn roll_back(pool :: PoolHandle) -> String!String do
  case Repo.transaction(pool, stage_enqueue) do
    Err(error) ->
      if error == "bind intentional rollback after enqueue" do
        Ok("null")
      else
        Err(error)
      end
    Ok(_) -> Err("forced rollback unexpectedly committed")
  end
end

fn record_attempt(context :: String) -> String!String do
  let job = Json.parse(context)?
  let args = Json.object_get(job, "args")?
  let label = Json.as_string(Json.object_get(args, "label")?)?
  let attempt = Json.as_int(Json.object_get(job, "attempt")?)?
  # An administrative retry opens a new run (and effect key). Fail before
  # the business effect on run 1, but retain its actual handler invocation.
  if label == "admin-retry" do
    let id = Json.as_string(Json.object_get(job, "id")?)?
    let key = Json.as_string(Json.object_get(job, "effect_key")?)?
    if key == (id <> "/1") do
      let conn = Pg.connect(database_url())?
      let result = Pg.execute(conn,
        "INSERT INTO bind_features.attempts (job_id, context, recorded_at_ms, applied) VALUES ($1::uuid, $2::jsonb, mesh_jobs.now_ms(), false)",
        [id, context])
      Pg.close(conn)
      let _ = result?
      return Ok(Json.encode(json { action: "fail", reason: "bind admin retry fixture" }))
    end
  end
  let conn = Pg.connect(database_url())?
  let result = Pg.query(conn, "SELECT bind_features.record_attempt($1::jsonb)", [context])
  Pg.close(conn)
  let _ = result?
  println("bind feature handler:" <> label)
  if label == "long-timeout" do
    Timer.sleep(70000)
  end
  if label == "wake-committed" do
    while !File.exists(markers() <> "/release") do
      Timer.sleep(10)
    end
  end
  if label == "retry" && attempt == 1 do
    Ok(Json.encode(json { action: "retry_after", delay_ms: 4000, reason: "bind explicit retry" }))
  else if label == "snooze" do
    let metadata = Json.object_get(job, "metadata")?
    let snoozed = Json.as_int(Json.object_get(metadata, "snoozed")?)?
    if snoozed == 0 do
      Ok(Json.encode(json { action: "snooze", delay_ms: 4000 }))
    else
      Ok(Json.encode(json { action: "complete" }))
    end
  else
    Ok(Json.encode(json { action: "complete" }))
  end
end

fn handle(context :: String) -> String do
  case record_attempt(context) do
    Ok(outcome) -> outcome
    Err(error) -> Json.encode(json { action: "discard", reason: error })
  end
end

fn observe(runner :: Int) -> Unit!String do
  let status = Jobs.status(runner)?
  let _ = File.write(markers() <> "/status.tmp", status)?
  let _ = File.rename(markers() <> "/status.tmp", markers() <> "/status")?
  let batch = Jobs.read_events(runner, 128)?
  File.append(markers() <> "/events.jsonl", batch <> "\n")
end

fn serve(pool :: PoolHandle) -> String!String do
  Process.install_shutdown_signals()
  let runner = Jobs.start(pool, Env.get("BIND_FEATURE_SPEC", ""), handle)?
  while !Process.shutdown_requested() do
    let _ = observe(runner)?
    Timer.sleep(50)
  end
  let _ = Jobs.stop(runner, 5000)?
  let joined = Jobs.join(runner)?
  let _ = observe(runner)?
  Ok(joined)
end

fn run() -> String!String do
  let pool = Pool.open(database_url(), 1, 8, 5000)?
  let spec = Env.get("BIND_FEATURE_SPEC", "")
  let result = case Env.get("BIND_FEATURE_COMMAND", "") do
    "migrate" ->
      let _ = Jobs.migrate(pool)?
      Ok("null")
    "enqueue" -> Jobs.enqueue(pool, "bind_features", spec)
    "control" -> Jobs.control(pool, "bind_features", spec)
    "stage_commit" -> Repo.transaction(pool, stage_enqueue)
    "stage_rollback" -> roll_back(pool)
    "serve" -> serve(pool)
    _ -> Err("unknown Jobs feature command")
  end
  Pool.close(pool)
  result
end

fn main() do
  case run() do
    Ok(result) -> println(result)
    Err(error) ->
      println(error)
      Process.exit(1)
  end
end
