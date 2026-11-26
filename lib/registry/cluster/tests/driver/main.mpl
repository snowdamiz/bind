from RegistryCluster import Observation, enqueue_due, record_unknown

fn run(pool :: PoolHandle) -> String!String do
  let project_id = case String.to_int(Env.get("BIND_CLUSTER_PROJECT", "1")) do
    Some(id) -> id
    None -> return Err("expected a project id")
  end
  case Env.get("BIND_CLUSTER_ACTION", "") do
    "migrate-jobs" ->
      let _ = Jobs.migrate(pool)?
      Ok("migrated")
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
  case Pool.open(Env.get("BIND_CLUSTER_DATABASE_URL", ""), 1, 1, 5000) do
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
    Ok(pool) ->
      case run(pool) do
        Err(error) ->
          IO.eprintln(error)
          Process.exit(1)
        Ok(result) -> println(result)
      end
  end
end
