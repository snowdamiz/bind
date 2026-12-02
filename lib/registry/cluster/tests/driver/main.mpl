from RegistryCluster import Observation, enqueue_due, record_unknown, shape_job_spec

fn retry_handler(context :: String) -> String do
  # No model call or external service: this fixture only observes the real
  # Jobs invocation and asks the pinned runner for an explicit retry.
  println("cluster attempt " <> context)
  case Json.parse(context) do
    Ok(job) ->
      case Json.object_get(job, "attempt") do
        Ok(number) ->
          case Json.as_int(number) do
            Ok(1) -> Json.encode(json { action: "retry_after", delay_ms: 4000, reason: "cluster gate retry" })
            Ok(2) -> Json.encode(json { action: "complete" })
            _ -> Json.encode(json { action: "discard", reason: "unexpected cluster attempt number" })
          end
        Err(_) -> Json.encode(json { action: "discard", reason: "missing attempt field" })
      end
    Err(_) -> Json.encode(json { action: "discard", reason: "invalid attempt context" })
  end
end

fn serve(pool :: PoolHandle) -> String!String do
  Process.install_shutdown_signals()
  let runner = Jobs.start(pool, Env.get("BIND_CLUSTER_SPEC", ""), retry_handler)?
  while !Process.shutdown_requested() do
    Timer.sleep(50)
  end
  let _ = Jobs.stop(runner, 5000)?
  Jobs.join(runner)
end

fn run(pool :: PoolHandle) -> String!String do
  let project_id = case String.to_int(Env.get("BIND_CLUSTER_PROJECT", "1")) do
    Some(id) -> id
    None -> return Err("expected a project id")
  end
  case Env.get("BIND_CLUSTER_ACTION", "") do
    "migrate-jobs" ->
      let _ = Jobs.migrate(pool)?
      Ok("migrated")
    "enqueue-spec" ->
      Jobs.enqueue(pool, "bind-project-#{project_id}", Env.get("BIND_CLUSTER_SPEC", ""))
    "job-spec" ->
      Ok(shape_job_spec(project_id, Env.get("BIND_CLUSTER_SERVICE", "loader-proof"),
        Env.get("BIND_CLUSTER_SIGNATURE", "")))
    "serve" -> serve(pool)
    "due" ->
      let count = enqueue_due(pool, project_id)?
      Ok("#{count}")
    "record" ->
      let result = record_unknown(pool,
        Observation {
          project_id: project_id,
          service_name: Env.get("BIND_CLUSTER_SERVICE", "loader-proof"),
          rec_seq: Env.get("BIND_CLUSTER_REC_SEQ", ""),
          body: Env.get("BIND_CLUSTER_BODY", "")
        })?
      case result do
        Some(signature) -> Ok(signature)
        None -> Ok("none")
      end
    _ -> Err("unknown cluster gate action")
  end
end

fn main() do
  case Pool.open(Env.get("BIND_CLUSTER_DATABASE_URL", ""), 1, 8, 5000) do
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
    Ok(pool) ->
      let result = run(pool)
      Pool.close(pool)
      case result do
        Err(error) ->
          IO.eprintln(error)
          Process.exit(1)
        Ok(result) -> println(result)
      end
  end
end
