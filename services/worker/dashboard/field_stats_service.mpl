from FieldStats import FieldStatsProject
from FieldStatsJobs import (
  field_stats_job_version,
  field_stats_queue,
  field_stats_schedule_name,
  field_stats_worker_name,
  handle_daily_field_stats,
  schedule_daily_field_stats
)
from Logs import ClickHouseLogReader

struct FieldStatsConfig do
  projects_file :: String
  queue_database :: String
  worker_database :: String
  reader :: ClickHouseLogReader
end

fn namespace() -> String = "bind-dashboard-field-stats"

fn read_config_file(path :: String, max_bytes :: Int) -> String!String do
  let bytes = File.read_bytes(path, 0, max_bytes + 1)?
  if Bytes.length(bytes) > max_bytes do
    return Err("field statistics configuration exceeds its size limit")
  end
  Bytes.to_utf8(bytes)
end

fn credential(name :: String) -> String!String do
  let directory = Env.get("CREDENTIALS_DIRECTORY", "")
  if directory == "" do
    return Err("field statistics credentials directory is required")
  end
  let value = String.trim(read_config_file("#{directory}/#{name}", 4096)?)
  if value == "" do
    Err("empty field statistics credential")
  else
    Ok(value)
  end
end

fn read_config(projects_file :: String) -> FieldStatsConfig!String do
  if Env.get("BIND_WORKER_ROLE", "") != "trusted" || projects_file == "" do
    return Err("field statistics requires a configured trusted worker")
  end
  let endpoint = Env.get("BIND_FIELD_STATS_CLICKHOUSE_URL", "")
  if !Regex.is_match(~r/\A(?:https:\/\/[^\/?#@\s\\]+|http:\/\/(?:127\.0\.0\.1|\[::1\])(?::[0-9]+)?)\/?\z/,
    endpoint) do
    return Err("field statistics requires a bare HTTPS or loopback HTTP ClickHouse URL")
  end
  Ok(FieldStatsConfig {
    projects_file: projects_file,
    queue_database: credential("field_stats_queue_database_url")?,
    worker_database: credential("field_stats_database_url")?,
    reader: ClickHouseLogReader {
      endpoint: endpoint,
      user: "bind_field_stats",
      password: credential("clickhouse_field_stats_password")?
    }
  })
end

fn read_projects(path :: String) -> Map<String, FieldStatsProject>!String do
  let configured = Json.parse(read_config_file(path, 65_535)?)?
  let count = Json.array_length(configured)?
  let placements = for index in 0..count do
    let item = Json.array_get(configured, index)?
    let project_id = Json.as_int(Json.object_get(item, "project_id")?)?
    let org_id = Json.as_string(Json.object_get(item, "org_id")?)?
    if project_id < 1
      || project_id > 4294967295
      || !Regex.is_match(~r/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/, org_id) do
      return Err("invalid field statistics project placement")
    end
    (field_stats_schedule_name(project_id),
      FieldStatsProject { project_id: project_id, org_id: org_id })
  end
  let projects = Map.from_list(placements)
  if Map.size(projects) != count do
    return Err("duplicate field statistics project placement")
  end
  Ok(projects)
end

fn active_project(pool :: PoolHandle, project :: FieldStatsProject) -> Bool!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let rows = Pg.query(conn,
        """
      SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true),
        current_user = 'bind_worker' AND row_security_active('public.projects'::regclass) AS allowed
      """,
        [project.org_id, "#{project.project_id}"])?
      if Map.get(List.head(rows), "allowed") != "t" do
        return Err("field statistics requires the scoped bind_worker role")
      end
      let states = Pg.query(conn,
        """
      SELECT CASE WHEN public.event_visibility_project() IS NULL THEN 'out_of_scope'
        ELSE (SELECT decision FROM public.deletion_read_snapshot($1::bigint)) END AS decision
      """,
        ["#{project.project_id}"])?
      case Map.get(List.head(states), "decision") do
        "exclude_records" | "pending" -> Ok(true)
        "project_deleted" | "out_of_scope" | "" -> Ok(false)
        _ -> Err("field statistics returned an invalid project decision")
      end
    end)
end

fn active_placements(worker_database :: String,
  projects :: Map<String, FieldStatsProject>) -> Map<String, FieldStatsProject>!String do
  let pool = Pool.open(worker_database, 1, 1, 5000)?
  let states = for project in Map.values(projects) do
    Result.map(active_project(pool, project),
      fn active -> if active do
        [(field_stats_schedule_name(project.project_id), project)]
      else
        []
      end end)
  end
  Pool.close(pool)
  let active = for state in states do
    state?
  end
  Ok(Map.from_list(List.flatten(active)))
end

fn unschedule_inactive(queue_pool :: PoolHandle,
  active :: Map<String, FieldStatsProject>,
  cursor :: String) -> Unit!String do
  let stored = Jobs.control(queue_pool,
    namespace(),
    """{"action":"list_schedules","after":#{Json.encode_string(cursor)},"limit":500}""")?
  let schedules = Json.parse(stored)?
  let count = Json.array_length(schedules)?
  let names = for index in 0..count do
    Json.as_string(Json.object_get(Json.array_get(schedules, index)?, "name")?)?
  end
  for name in names do
    if Regex.is_match(~r/\Adashboard\.field_stats\.[1-9][0-9]{0,9}\z/, name)
      && !Map.has_key(active, name) do
      let _ = Jobs.control(queue_pool, namespace(), json { action: "unschedule", name: name })?
    end
  end
  if count == 500 do
    unschedule_inactive(queue_pool, active, List.last(names))
  else
    Ok(())
  end
end

fn reconcile(queue_pool :: PoolHandle, config :: FieldStatsConfig) -> Unit!String do
  let projects = Result.map_err(read_projects(config.projects_file),
    fn _ -> "field statistics placement file is invalid or unavailable" end)?
  let active = Result.map_err(active_placements(config.worker_database, projects),
    fn _ -> "field statistics project authority unavailable" end)?
  Result.map_err(unschedule_inactive(queue_pool, active, ""),
    fn _ -> "field statistics could not reconcile existing schedules" end)?
  for project in Map.values(active) do
    let _ = Result.map_err(schedule_daily_field_stats(queue_pool, namespace(), project),
      fn _ -> "field statistics could not register a daily schedule" end)?
  end
  Ok(())
end

fn reconcile_again(config :: FieldStatsConfig) -> Unit!String do
  let pool = Result.map_err(Pool.open(config.queue_database, 1, 1, 5000),
    fn _ -> "field statistics queue database unavailable" end)?
  let result = reconcile(pool, config)
  Pool.close(pool)
  result
end

actor reconcile_running(config :: FieldStatsConfig) do
  while !Process.shutdown_requested() do
    let next_pass = Monotonic.now_nanos() + 30_000_000_000
    while !Process.shutdown_requested() && Monotonic.now_nanos() < next_pass do
      Timer.sleep(250)
    end
    if !Process.shutdown_requested() do
      case reconcile_again(config) do
        Ok(_) -> ()
        Err(error) -> IO.eprintln("worker: #{error}")
      end
    end
  end
end

fn resolve_project_reader(config :: FieldStatsConfig,
  project :: FieldStatsProject) -> Option<ClickHouseLogReader>!String do
  let projects = read_projects(config.projects_file)?
  let name = field_stats_schedule_name(project.project_id)
  if !Map.has_key(projects, name) || Map.get(projects, name).org_id != project.org_id do
    return Ok(None)
  end
  let pool = Pool.open(config.worker_database, 1, 1, 5000)?
  let active = active_project(pool, project)
  Pool.close(pool)
  Ok(if active? do
    Some(config.reader)
  else
    None
  end)
end

fn handle_field_stats(context :: String) -> String do
  case read_config(Env.get("BIND_FIELD_STATS_PROJECTS_FILE", "")) do
    Err(_) -> Json.encode(json {
      action: "fail",
      reason: "field statistics configuration unavailable"
    })
    Ok(config) ->
      handle_daily_field_stats(context,
        namespace(),
        config.queue_database,
        config.worker_database,
        fn project -> resolve_project_reader(config, project) end)
  end
end

fn start_runner(queue_pool :: PoolHandle, config :: FieldStatsConfig) -> Int!String do
  reconcile(queue_pool, config)?
  let workers = Json.parse("""[{"worker":"#{field_stats_worker_name()}","version":#{field_stats_job_version()}}]""")?
  Result.map_err(Jobs.start(queue_pool,
      json {
        namespace: namespace(),
        queues: Map.from_list([(field_stats_queue(), 1)]),
        workers: workers,
        execution: "fresh_process"
      },
      handle_field_stats),
    fn _ -> "field statistics Jobs runner unavailable" end)
end

pub fn start_field_stats_service() -> List<(PoolHandle, Int)>!String do
  let path = Env.get("BIND_FIELD_STATS_PROJECTS_FILE", "")
  if path == "" do
    return Ok([])
  end
  let config = Result.map_err(read_config(path),
    fn _ -> "field statistics credentials or endpoint unavailable" end)?
  let queue_pool = Result.map_err(Pool.open(config.queue_database, 1, 4, 5000),
    fn _ -> "field statistics queue database unavailable" end)?
  case start_runner(queue_pool, config) do
    Err(error) ->
      Pool.close(queue_pool)
      Err(error)
    Ok(runner) ->
      let _ = spawn(reconcile_running, config)
      Ok([(queue_pool, runner)])
  end
end
