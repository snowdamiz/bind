from GithubRedelivery import ProviderPause, run_redelivery_page

struct RedeliveryConfig do
  client_id :: String
  origin :: String
  private_key :: Bytes
  database :: String
end

type PageProgress do
  PageAdvanced
  ScanFinished
  ProviderPaused(Int)
end

fn namespace() -> String = "bind-github-redelivery"

fn worker() -> String = "github.redeliver"

fn queue() -> String = "github_redelivery"

fn version() -> Int = 1

fn enabled() -> Bool do
  Env.get("BIND_WORKER_ROLE", "") == "trusted"
    && Env.get("BIND_GITHUB_REDELIVERY_ENABLED", "") == "1"
end

fn credential(name :: String, limit :: Int) -> Bytes!String do
  let directory = Env.get("CREDENTIALS_DIRECTORY", "")
  if directory == "" do
    return Err("GitHub redelivery requires a credentials directory")
  end
  let bytes = File.read_bytes("#{directory}/#{name}", 0, limit + 1)?
  if Bytes.length(bytes) == 0 || Bytes.length(bytes) > limit do
    return Err("invalid GitHub redelivery credential size")
  end
  Ok(bytes)
end

fn database_credential(name :: String) -> String!String do
  let value = String.trim(Bytes.to_utf8(credential(name, 4096)?)?)
  if value == "" do
    return Err("empty GitHub redelivery database credential")
  end
  Ok(value)
end

fn read_config() -> RedeliveryConfig!String do
  let client_id = Env.get("BIND_GITHUB_APP_CLIENT_ID", "")
  let origin = Env.get("BIND_GITHUB_REDELIVERY_ORIGIN", "https://api.github.com")
  if !enabled()
    || !Regex.is_match(~r/\A[A-Za-z0-9_-]{1,128}\z/, client_id)
    || (origin != "https://api.github.com"
      && !Regex.is_match(~r/\Ahttp:\/\/127\.0\.0\.1:[1-9][0-9]{0,4}\z/, origin)) do
    return Err("invalid GitHub redelivery worker configuration")
  end
  Ok(RedeliveryConfig {
    client_id: client_id,
    origin: origin,
    private_key: credential("github_app_private_key_pem", 8192)?,
    database: database_credential("github_redelivery_database_url")?
  })
end

fn worker_authority(pool :: PoolHandle) -> Unit!String do
  let rows = Pool.query(pool,
    """
    SELECT current_user = 'bind_worker'
      AND has_function_privilege('public.reserve_github_redelivery(text,text,bigint)', 'EXECUTE')
      AND has_table_privilege('public.github_redelivery_cursor', 'SELECT')
      AND has_column_privilege('public.github_redelivery_cursor', 'cursor', 'UPDATE')
      AND has_column_privilege('public.github_redelivery_cursor', 'cursor_updated_at', 'UPDATE')
      AND has_column_privilege('public.github_redelivery_cursor', 'resume_at_ms', 'UPDATE')
      AS allowed
    """,
    [])?
  if Map.get(List.head(rows), "allowed") != "t" do
    return Err("GitHub redelivery requires bind_worker database authority")
  end
  Ok(())
end

fn unix_ms() -> Int = DateTime.to_unix_ms(DateTime.utc_now())

fn seconds_header(value :: String) -> Option<Int> do
  if Regex.is_match(~r/\A[0-9]{1,12}\z/, value) do
    String.to_int(value)
  else
    None
  end
end

fn retry_at_ms(header :: String, now :: Int) -> Int do
  let value = String.trim(header)
  case seconds_header(value) do
    Some(seconds) -> return now + seconds * 1000
    None -> ()
  end
  let pattern = ~r/\A(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), ([0-9]{2}) ([A-Z][a-z]{2}) ([0-9]{4}) ([0-9]{2}:[0-9]{2}:[0-9]{2}) GMT\z/
  case Regex.captures(pattern, value) do
    None -> 0
    Some(parts) ->
      let months = %{
        "Jan" => "01",
        "Feb" => "02",
        "Mar" => "03",
        "Apr" => "04",
        "May" => "05",
        "Jun" => "06",
        "Jul" => "07",
        "Aug" => "08",
        "Sep" => "09",
        "Oct" => "10",
        "Nov" => "11",
        "Dec" => "12"
      }
      let name = List.get(parts, 2)
      if !Map.has_key(months, name) do
        return 0
      end
      let month = Map.get(months, name)
      let iso = "#{List.get(parts, 3)}-#{month}-#{List.get(parts, 1)}T#{List.get(parts, 4)}Z"
      case DateTime.from_iso8601(iso) do
        Ok(date) -> DateTime.to_unix_ms(date)
        Err(_) -> 0
      end
  end
end

fn pause_until(pause :: ProviderPause) -> Int do
  let now = unix_ms()
  let retry = retry_at_ms(pause.retry_after, now)
  let reset = case seconds_header(String.trim(pause.rate_limit_reset)) do
    Some(seconds) when seconds * 1000 > now -> seconds * 1000
    _ -> 0
  end
  let until = if retry > reset do
    retry
  else
    reset
  end
  if until == 0 do
    return now + 900_000
  end
  if until > now do
    until
  else
    now + 1000
  end
end

fn advance_page(pool :: PoolHandle, config :: RedeliveryConfig) -> PageProgress!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '5s'", [])?
      let _ = Pg.execute(conn, "SET LOCAL idle_in_transaction_session_timeout = '180s'", [])?
      let rows = Pg.query(conn,
        """
      SELECT CASE WHEN cursor_updated_at > statement_timestamp() - interval '1 day'
                  THEN cursor ELSE '' END AS cursor, resume_at_ms
      FROM public.github_redelivery_cursor WHERE singleton FOR UPDATE NOWAIT
      """,
        [])?
      let state = case rows do
        [row] -> row
        _ -> return Err("GitHub redelivery cursor unavailable")
      end
      let resume_at = Option.unwrap_or(String.to_int(Map.get(state, "resume_at_ms")), 0)
      if resume_at > unix_ms() do
        return Ok(ProviderPaused(resume_at))
      end
      let saved = Map.get(state, "cursor")
      let cursor = if saved == "" do
        None
      else
        Some(saved)
      end
      # The cursor lock serializes the app scan. The reader uses a second pool
      # connection so each delivery reservation commits before its provider POST.
      let page = run_redelivery_page(pool,
        config.origin,
        config.client_id,
        config.private_key,
        cursor)?
      case page.pause do
        Some(pause) ->
          let until = pause_until(pause)
          let _ = Pg.execute(conn,
            """
          UPDATE public.github_redelivery_cursor SET resume_at_ms = $1::bigint WHERE singleton
          """,
            ["#{until}"])?
          Ok(ProviderPaused(until))
        None ->
          let next = Option.unwrap_or(page.next_cursor, "")
          if next != "" && next == saved do
            return Err("GitHub redelivery cursor did not advance")
          end
          let _ = Pg.execute(conn,
            """
          UPDATE public.github_redelivery_cursor
          SET cursor = $1, cursor_updated_at = statement_timestamp(), resume_at_ms = 0 WHERE singleton
          """,
            [next])?
          Ok(if next == "" do
            ScanFinished
          else
            PageAdvanced
          end)
      end
    end)
end

fn scan(pool :: PoolHandle, config :: RedeliveryConfig) -> PageProgress!String do
  worker_authority(pool)?
  for _ in 0..4 do
    case advance_page(pool, config)? do
      PageAdvanced -> ()
      result -> return Ok(result)
    end
  end
  Ok(PageAdvanced)
end

fn run_attempt(config :: RedeliveryConfig) -> PageProgress!String do
  let pool = Pool.open(config.database, 2, 2, 5000)?
  let result = scan(pool, config)
  Pool.close(pool)
  result
end

fn valid_job(context :: String) -> Bool!String do
  let job = Json.parse(context)?
  Ok(Json.as_string(Json.object_get(job, "worker")?)? == worker()
    && Json.as_int(Json.object_get(job, "version")?)? == version()
    && Json.as_string(Json.object_get(job, "queue")?)? == queue()
    && Json.encode(Json.object_get(job, "args")?) == "{}")
end

fn handle_redelivery(context :: String) -> String do
  if valid_job(context) != Ok(true) do
    return Json.encode(json { action: "discard", reason: "invalid GitHub redelivery job context" })
  end
  let outcome = case read_config() do
    Err(_) -> json { action: "fail", reason: "GitHub redelivery configuration unavailable" }
    Ok(config) ->
      case run_attempt(config) do
        Err(_) -> json { action: "fail", reason: "GitHub redelivery page failed" }
        Ok(ProviderPaused(until)) ->
          let remaining = until - unix_ms()
          let max_delay = 31_536_000_000
          let delay = if remaining > max_delay do
            max_delay
          else if remaining > 0 do
            remaining
          else
            1
          end
          json { action: "snooze", delay_ms: delay }
        Ok(_) -> json { action: "complete" }
      end
  end
  Json.encode(outcome)
end

fn start_runner(pool :: PoolHandle) -> Int!String do
  let _ = Jobs.control(pool,
    namespace(),
    json { action: "configure", queue: queue(), concurrency: 1 })?
  let _ = Jobs.control(pool,
    namespace(),
    json {
      action: "schedule",
      name: worker(),
      expression: "*/15 * * * *",
      timezone: "Etc/UTC",
      misfire: "coalesce",
      lookback_minutes: 15,
      job: json {
        worker: worker(),
        version: version(),
        queue: queue(),
        args: json { },
        timeout_ms: 660_000,
        max_attempts: 4,
        backoff_base_ms: 15_000,
        backoff_max_ms: 120_000,
        unique: json { states: "incomplete", period_ms: "infinity" }
      }
    })?
  let workers = Json.parse("""[{"worker":"#{worker()}","version":#{version()}}]""")?
  Jobs.start(pool,
    json {
      namespace: namespace(),
      queues: Map.from_list([(queue(), 1)]),
      workers: workers,
      execution: "fresh_process",
      poll_ms: 250
    },
    handle_redelivery)
end

fn start_configured(config :: RedeliveryConfig) -> List<(PoolHandle, Int)>!String do
  let worker_pool = Pool.open(config.database, 1, 1, 5000)?
  let authority = worker_authority(worker_pool)
  Pool.close(worker_pool)
  authority?
  let database = database_credential("github_redelivery_queue_database_url")?
  let pool = Pool.open(database, 1, 4, 5000)?
  case start_runner(pool) do
    Err(error) ->
      Pool.close(pool)
      Err(error)
    Ok(runner) -> Ok([(pool, runner)])
  end
end

pub fn start_github_redelivery_service() -> List<(PoolHandle, Int)>!String do
  if !enabled() do
    return Ok([])
  end
  let config = Result.map_err(read_config(),
    fn _ -> "GitHub redelivery configuration unavailable" end)?
  Result.map_err(start_configured(config),
    fn _ -> "GitHub redelivery database or Jobs authority unavailable" end)
end
