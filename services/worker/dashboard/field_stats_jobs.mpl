from FieldStats import FieldStatsProject, FieldStatsRefresh, refresh_scoped_field_stats
from Logs import ClickHouseLogReader

pub fn field_stats_worker_name() -> String = "dashboard.field_stats"

pub fn field_stats_queue() -> String = "dashboard_field_stats"

pub fn field_stats_job_version() -> Int = 1

pub fn field_stats_schedule_name(project_id :: Int) -> String = "#{field_stats_worker_name()}.#{project_id}"

fn valid_project(project :: FieldStatsProject) -> Bool do
  project.project_id >= 1 && project.project_id <= 4294967295 && project.org_id != ""
end

## Register once per authorized project in the namespace that owns its placement.
pub fn schedule_daily_field_stats(queue_pool :: PoolHandle,
  namespace :: String,
  project :: FieldStatsProject) -> String!String do
  if !valid_project(project) do
    return Err("field statistics daily schedule requires a scoped UInt32 project")
  end
  Jobs.control(queue_pool,
    namespace,
    json {
      action: "schedule",
      name: field_stats_schedule_name(project.project_id),
      expression: "@daily",
      timezone: "Etc/UTC",
      misfire: "coalesce",
      lookback_minutes: 1440,
      job: json {
        worker: field_stats_worker_name(),
        version: field_stats_job_version(),
        queue: field_stats_queue(),
        timeout_ms: 120000,
        max_attempts: 5,
        args: json { org_id: project.org_id, project_id: project.project_id }
      }
    })
end

fn daily_cutoff(queue_database_url :: String, namespace :: String, id :: String) -> Int!String do
  let pool = Pool.open(queue_database_url, 1, 1, 5000)?
  let stored = Jobs.control(pool, namespace, json { action: "get", id: id })
  Pool.close(pool)
  # Jobs rewrites scheduled_at_ms on retry. Admission time stays fixed.
  let row = Json.parse(stored?)?
  let admitted_ms = Json.as_int(Json.object_get(row, "inserted_at_ms")?)?
  let midnight_ms = admitted_ms / 86400000 * 86400000
  if midnight_ms <= 0 || midnight_ms > 9223372036854 do
    return Err("invalid field statistics job admission time")
  end
  Ok(midnight_ms * 1000000)
end

fn job_target(context :: String) -> (String, FieldStatsProject)!String do
  let body = Json.parse(context)?
  let worker = Json.as_string(Json.object_get(body, "worker")?)?
  let version = Json.as_int(Json.object_get(body, "version")?)?
  let queue = Json.as_string(Json.object_get(body, "queue")?)?
  let id = Json.as_string(Json.object_get(body, "id")?)?
  let args = Json.object_get(body, "args")?
  let project = FieldStatsProject {
    org_id: Json.as_string(Json.object_get(args, "org_id")?)?,
    project_id: Json.as_int(Json.object_get(args, "project_id")?)?
  }
  if worker != field_stats_worker_name()
    || version != field_stats_job_version()
    || queue != field_stats_queue()
    || id == ""
    || !valid_project(project) do
    return Err("invalid field statistics job context")
  end
  Ok((id, project))
end

fn run_daily(id :: String,
  project :: FieldStatsProject,
  namespace :: String,
  queue_database_url :: String,
  worker_database_url :: String,
  reader :: ClickHouseLogReader) -> Unit!String do
  let cutoff = daily_cutoff(queue_database_url, namespace, id)?
  let pool = Pool.open(worker_database_url, 1, 1, 5000)?
  let result = refresh_scoped_field_stats(pool,
    reader,
    FieldStatsRefresh { project: project, cutoff_ns: cutoff })
  Pool.close(pool)
  let _ = result?
  Ok(())
end

## Route dashboard.field_stats v1 attempts here from a named fresh-process handler.
pub fn handle_daily_field_stats(context :: String,
  namespace :: String,
  queue_database_url :: String,
  worker_database_url :: String,
  resolve_reader :: Fun(FieldStatsProject) -> Option<ClickHouseLogReader>!String) -> String do
  let failure = json { action: "fail", reason: "field statistics refresh failed" }
  let outcome = case job_target(context) do
    Err(_) -> json { action: "discard", reason: "invalid field statistics job context" }
    Ok((id, project)) ->
      case resolve_reader(project) do
        Err(_) -> failure
        Ok(None) -> json {
          action: "discard",
          reason: "project is outside active field statistics placement"
        }
        Ok(Some(reader)) ->
          case run_daily(id, project, namespace, queue_database_url, worker_database_url, reader) do
            Ok(_) -> json { action: "complete" }
            Err(_) -> failure
          end
      end
  end
  Json.encode(outcome)
end
