from AlertEmailDrain import AlertEmailConfig, drain_alert_email, validate_alert_email_config
from NotificationOutbox import NotificationProject, email_notification_due
from Postmark import Postmark

struct NotifyConfig do
  projects :: Map<Int, NotificationProject>
  worker_database :: String
  email :: AlertEmailConfig
end

fn namespace() -> String = "bind-notify"
fn worker() -> String = "notify.drain"
fn queue() -> String = "notify_email"
fn version() -> Int = 1
fn schedule_name(project_id :: Int) -> String = "#{worker()}.#{project_id}"

fn read_file(path :: String, limit :: Int) -> String!String do
  let bytes = File.read_bytes(path, 0, limit + 1)?
  if Bytes.length(bytes) > limit do
    return Err("notification configuration exceeds its size limit")
  end
  Bytes.to_utf8(bytes)
end

fn credential(name :: String) -> String!String do
  let directory = Env.get("CREDENTIALS_DIRECTORY", "")
  if directory == "" do
    return Err("notification credentials directory is required")
  end
  let value = String.trim(read_file("#{directory}/#{name}", 4096)?)
  if value == "" do
    return Err("notification credential is empty")
  end
  Ok(value)
end

fn decode_project(value :: Json) -> NotificationProject!String do
  let project_id = Json.as_int(Json.object_get(value, "project_id")?)?
  let org_id = Json.as_string(Json.object_get(value, "org_id")?)?
  if project_id < 1 || project_id > 4294967295
    || !Regex.is_match(~r/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/, org_id) do
    return Err("invalid notification project assignment")
  end
  Ok(NotificationProject { project_id: project_id, org_id: org_id })
end

fn read_projects(path :: String) -> Map<Int, NotificationProject>!String do
  let configured = Json.parse(read_file(path, 65535)?)?
  let count = Json.array_length(configured)?
  let assignments = for index in 0..count do
    let project = decode_project(Json.array_get(configured, index)?)?
    (project.project_id, project)
  end
  let projects = Map.from_list(assignments)
  if Map.size(projects) != count do
    return Err("duplicate notification project assignment")
  end
  Ok(projects)
end

fn read_config() -> NotifyConfig!String do
  if Env.get("BIND_WORKER_ROLE", "") != "trusted" do
    return Err("notification drain requires a trusted worker")
  end
  let projects = read_projects(Env.get("BIND_NOTIFY_PROJECTS_FILE", ""))?
  let email = AlertEmailConfig {
    app_origin: Env.get("BIND_APP_ORIGIN", ""),
    provider: Postmark {
      endpoint: Env.get("BIND_NOTIFY_POSTMARK_ENDPOINT", ""),
      sender: Env.get("BIND_NOTIFY_EMAIL_SENDER", ""),
      server_token: credential("email_api_key")?
    }
  }
  validate_alert_email_config(email)?
  Ok(NotifyConfig { projects: projects, worker_database: credential("notify_database_url")?, email: email })
end

fn worker_pool(database :: String) -> PoolHandle!String do
  let pool = Pool.open(database, 1, 1, 5000)?
  let check = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let rows = Pg.query(conn, """
      SELECT current_user = 'bind_worker' AND row_security_active('public.notification_outbox'::regclass)
        AND has_function_privilege('public.notification_outbox_claim_email(bigint)', 'EXECUTE') AS allowed
      """, [])?
    if Map.get(List.head(rows), "allowed") != "t" do
      return Err("notification drain requires scoped bind_worker")
    end
    Ok(())
  end)
  case check do
    Ok(_) -> Ok(pool)
    Err(error) ->
      Pool.close(pool)
      Err(error)
  end
end

fn drain_due(pool :: PoolHandle, project :: NotificationProject, email :: AlertEmailConfig) -> Unit!String do
  let deadline = Monotonic.now_nanos() + 35_000_000_000
  for _ in 0..8 do
    if Monotonic.now_nanos() >= deadline do
      return Ok(())
    end
    let attempt = drain_alert_email(pool, project, email)?
    case Json.object_get(attempt, "status") do
      Ok(status) ->
        case Json.as_string(status)? do
          "empty" | "scope_denied" | "project_authority_changed" -> return Ok(())
          "stale_lease" | "already_authorized" -> ()
          _ -> return Err("unexpected notification claim status")
        end
      Err(_) -> ()
    end
  end
  Ok(())
end

fn job_project(context :: String) -> NotificationProject!String do
  let job = Json.parse(context)?
  if Json.as_string(Json.object_get(job, "worker")?)? != worker()
    || Json.as_int(Json.object_get(job, "version")?)? != version()
    || Json.as_string(Json.object_get(job, "queue")?)? != queue() do
    return Err("invalid notification job context")
  end
  decode_project(Json.object_get(job, "args")?)
end

fn run_attempt(config :: NotifyConfig, project :: NotificationProject) -> Unit!String do
  let pool = worker_pool(config.worker_database)?
  let result = drain_due(pool, project, config.email)
  Pool.close(pool)
  result
end

fn handle_notify(context :: String) -> String do
  let outcome = case job_project(context) do
    Err(_) -> json { action: "discard", reason: "invalid notification job context" }
    Ok(project) ->
      case read_config() do
        Err(_) -> json { action: "fail", reason: "notification configuration unavailable" }
        Ok(config) ->
          if !Map.has_key(config.projects, project.project_id)
            || Map.get(config.projects, project.project_id).org_id != project.org_id do
            json { action: "discard", reason: "project is outside notification assignments" }
          else
            case run_attempt(config, project) do
              Ok(_) -> json { action: "complete" }
              Err(_) -> json { action: "fail", reason: "notification drain failed" }
            end
          end
      end
  end
  Json.encode(outcome)
end

fn job_spec(project :: NotificationProject, max_attempts :: Int) -> Json do
  json {
    worker: worker(), version: version(), queue: queue(),
    args: json { org_id: project.org_id, project_id: project.project_id },
    timeout_ms: 60_000, max_attempts: max_attempts,
    backoff_base_ms: 1_000, backoff_max_ms: 5_000,
    unique: json { states: "incomplete", period_ms: "infinity" }
  }
end

fn remove_retired_schedules(queue_pool :: PoolHandle,
  names :: List<String>, cursor :: String) -> Unit!String do
  let response = Jobs.control(queue_pool, namespace(),
    """{"action":"list_schedules","after":#{Json.encode_string(cursor)},"limit":500}""")?
  let schedules = Json.parse(response)?
  let count = Json.array_length(schedules)?
  let existing = for index in 0..count do
    Json.as_string(Json.object_get(Json.array_get(schedules, index)?, "name")?)?
  end
  for name in existing do
    if Regex.is_match(~r/\Anotify\.drain\.[1-9][0-9]{0,9}\z/, name) && !List.contains(names, name) do
      let _ = Jobs.control(queue_pool, namespace(), json { action: "unschedule", name: name })?
    end
  end
  if count == 500 do
    remove_retired_schedules(queue_pool, names, List.last(existing))
  else
    Ok(())
  end
end

fn start_runner(queue_pool :: PoolHandle, projects :: List<NotificationProject>, max_attempts :: Int) -> Int!String do
  let slots = 2
  let _ = Jobs.control(queue_pool, namespace(), json { action: "configure", queue: queue(), concurrency: slots })?
  let names = for project in projects do
    let name = schedule_name(project.project_id)
    let _ = Jobs.control(queue_pool, namespace(), json {
      action: "schedule", name: name, expression: "* * * * *",
      timezone: "Etc/UTC", misfire: "coalesce", lookback_minutes: 1,
      job: job_spec(project, max_attempts)
    })?
    name
  end
  remove_retired_schedules(queue_pool, names, "")?
  let workers = Json.parse("""[{"worker":"#{worker()}","version":#{version()}}]""")?
  Jobs.start(queue_pool, json {
    namespace: namespace(), queues: Map.from_list([(queue(), slots)]),
    workers: workers, execution: "fresh_process", poll_ms: 250
  }, handle_notify)
end

fn wake_project(queue_pool :: PoolHandle, outbox :: PoolHandle,
  project :: NotificationProject, max_attempts :: Int) -> Unit!String do
  if email_notification_due(outbox, project)? do
    let _ = Jobs.enqueue(queue_pool, namespace(), Json.encode(job_spec(project, max_attempts)))?
  end
  Ok(())
end

actor wake_due_email(queue_pool :: PoolHandle, outbox :: PoolHandle,
  projects :: List<NotificationProject>, max_attempts :: Int) do
  while !Process.shutdown_requested() do
    for project in projects do
      if !Process.shutdown_requested() do
        case wake_project(queue_pool, outbox, project, max_attempts) do
          Ok(_) -> ()
          Err(_) -> IO.eprintln("worker: notification wake failed")
        end
      end
    end
    let next_pass = Monotonic.now_nanos() + 5_000_000_000
    while !Process.shutdown_requested() && Monotonic.now_nanos() < next_pass do
      Timer.sleep(250)
    end
  end
  Pool.close(outbox)
end

fn start_configured(config :: NotifyConfig, max_attempts :: Int) -> List<(PoolHandle, Int)>!String do
  let queue_database = credential("notify_queue_database_url")?
  let queue_pool = Pool.open(queue_database, 1, 4, 5000)?
  case worker_pool(config.worker_database) do
    Err(error) ->
      Pool.close(queue_pool)
      Err(error)
    Ok(outbox) ->
      let projects = Map.values(config.projects)
      case start_runner(queue_pool, projects, max_attempts) do
        Err(error) ->
          Pool.close(outbox)
          Pool.close(queue_pool)
          Err(error)
        Ok(runner) ->
          let _ = spawn(wake_due_email, queue_pool, outbox, projects, max_attempts)
          Ok([(queue_pool, runner)])
      end
  end
end

pub fn start_alert_email_service() -> List<(PoolHandle, Int)>!String do
  if Env.get("BIND_NOTIFY_PROJECTS_FILE", "") == "" do
    return Ok([])
  end
  let max_attempts = case String.to_int(Env.get("BIND_NOTIFY_DRAIN_MAX_ATTEMPTS", "3")) do
    Some(value) when value >= 1 && value <= 10 -> value
    _ -> return Err("notification Jobs attempts must be between 1 and 10")
  end
  let config = Result.map_err(read_config(), fn _ -> "notification configuration unavailable" end)?
  Result.map_err(start_configured(config, max_attempts), fn _ -> "notification Jobs runner unavailable" end)
end
