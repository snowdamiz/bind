fn database_url() -> String do
  Env.get("BIND_JOBS_DATABASE_URL", "")
end

fn seed(pool :: PoolHandle) -> String!String do
  let _ = Jobs.control(pool, "bind_soak", Env.get("BIND_JOBS_QUEUE_CONFIG", ""))?
  let batches = File.read(Env.get("BIND_JOBS_BATCHES", ""))?
  for batch in String.split(batches, "\n") do
    if batch != "" do
      let _ = Jobs.enqueue(pool, "bind_soak", batch)?
      ()
    end
  end
  Ok("seeded")
end

fn apply_effect(context :: String) -> String!String do
  let job = Json.parse(context)?
  let args = Json.object_get(job, "args")?
  let counter = Json.as_int(Json.object_get(args, "counter_id")?)?
  let attempt = Json.as_int(Json.object_get(job, "attempt")?)?
  let job_id = Json.as_string(Json.object_get(job, "id")?)?
  let effect_key = Json.as_string(Json.object_get(job, "effect_key")?)?
  let conn = Pg.connect(database_url())?
  let result = Pg.query(conn,
    "SELECT bind_soak.apply_attempt($1::integer, $2::integer, $3::uuid, $4) AS fault",
    ["#{counter}", "#{attempt}", job_id, effect_key])
  Pg.close(conn)
  let rows = result?
  if List.length(rows) == 1 do
    Ok(Map.get(List.get(rows, 0), "fault"))
  else
    Err("effect returned an unexpected row count")
  end
end

fn handle(context :: String) -> String do
  let outcome = case apply_effect(context) do
    Ok("none") -> json { action: "complete" }
    Ok("fail") -> json { action: "fail", reason: "bind injected failure after effect commit" }
    Ok("hold") ->
      Timer.sleep(90000)
      json { action: "discard", reason: "kill barrier elapsed" }
    Ok(fault) -> json { action: "discard", reason: "unexpected fault mode #{fault}" }
    Err(error) -> json { action: "discard", reason: error }
  end
  Json.encode(outcome)
end

fn serve(pool :: PoolHandle) -> String!String do
  Process.install_shutdown_signals()
  let runner = Jobs.start(pool, Env.get("BIND_JOBS_CONFIG", ""), handle)?
  while !Process.shutdown_requested() do
    Timer.sleep(50)
  end
  let _ = Jobs.stop(runner, 5000)?
  Jobs.join(runner)
end

fn run() -> String!String do
  let pool = Pool.open(database_url(), 1, 8, 5000)?
  let result = case Env.get("BIND_JOBS_COMMAND", "") do
    "migrate" ->
      let _ = Jobs.migrate(pool)?
      Ok("migrated")
    "seed" -> seed(pool)
    "serve" -> serve(pool)
    _ -> Err("unknown Jobs soak command")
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
