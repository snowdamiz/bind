from GithubUninstall import UninstallReceipt, record_verified_terminal_uninstall_in
from RecordJson import JsonValue, parse_json_value

pub type LifecycleOutcome do
  OutsideInstallationLifecycle
  Held(String)
  ActiveOrUnclaimed
  Suspended
  AlreadyRevoked
  TerminalUninstall(UninstallReceipt)
end

type InstallationState do
  Available
  Paused
  Removed
end

type AppJwtGet = Fun(String, Int) -> HttpResponse!String

fn field(value :: JsonValue, name :: String) -> JsonValue!String do
  case value do
    JsonObject(entries) ->
      case List.filter(entries, fn entry -> Tuple.first(entry) == name end) do
        [(_, member)] -> Ok(member)
        _ -> Err("missing or duplicate JSON field")
      end
    _ -> Err("expected JSON object")
  end
end

fn integer(value :: JsonValue) -> Int!String do
  case value do
    JsonNumber(token) ->
      case String.to_int(token) do
        Some(id) when "#{id}" == token -> Ok(id)
        _ -> Err("expected an exact integer")
      end
    _ -> Err("expected an integer")
  end
end

fn positive_id(value :: JsonValue, name :: String) -> Int!String do
  let id = integer(field(value, name)?)?
  if id <= 0 do
    return Err("expected a positive GitHub ID")
  end
  Ok(id)
end

fn string_field(value :: JsonValue, name :: String) -> String!String do
  case field(value, name)? do
    JsonString(text) -> Ok(text)
    _ -> Err("expected a string field")
  end
end

fn decode(context :: String) -> (Int, Bool)!String do
  if Bytes.length(Bytes.from_utf8(context)) > 4096 do
    return Err("oversized GitHub lifecycle job")
  end
  let job = parse_json_value(context)?
  if string_field(job, "worker")? != "github.lifecycle"
    || string_field(job, "queue")? != "github"
    || integer(field(job, "version")?)? != 1 do
    return Err("unexpected GitHub lifecycle job")
  end
  let args = field(job, "args")?
  case args do
    JsonObject(entries) when List.length(entries) == 3 -> ()
    _ -> return Err("unexpected installation lifecycle arguments")
  end
  if string_field(args, "event")? != "installation" do
    return Err("expected an installation event")
  end
  let id = positive_id(args, "installation_id")?
  case field(args, "action")? do
    JsonString("deleted") -> Ok((id, true))
    JsonString("created") -> Ok((id, false))
    JsonString("suspend") -> Ok((id, false))
    JsonString("unsuspend") -> Ok((id, false))
    _ -> Err("unexpected installation action")
  end
end

fn app_get(origin :: String, jwt :: String, path :: String, limit :: Int) -> HttpResponse!String do
  let request = Http.build(:get, origin <> path)
    |> Http.header("Accept", "application/vnd.github+json")
    |> Http.header("Authorization", "Bearer #{jwt}")
    |> Http.header("User-Agent", "Bind")
    |> Http.header("X-GitHub-Api-Version", "2026-03-10")
    |> Http.header("Cache-Control", "no-cache")
    |> Http.timeout(5000)
    |> Http.max_redirects(0)
    |> Http.max_response_bytes(limit)
  let response = Result.map_err(Http.send(request), fn _ -> "GitHub lifecycle transport failed" end)?
  if List.contains([401, 403, 429], response.status)
    || Map.has_key(response.headers, "retry-after")
    || (Map.has_key(response.headers, "x-ratelimit-remaining")
      && Map.get(response.headers, "x-ratelimit-remaining") == "0") do
    return Err("GitHub lifecycle authorization or rate limit")
  end
  if Map.has_key(response.headers, "content-range") do
    return Err("GitHub lifecycle response is partial")
  end
  Ok(response)
end

fn response_json(response :: HttpResponse) -> JsonValue!String do
  Result.map_err(parse_json_value(response.body), fn _ -> "invalid GitHub lifecycle JSON" end)
end

fn installation(value :: JsonValue, app_id :: Int) -> (Int, InstallationState)!String do
  let id = positive_id(value, "id")?
  if positive_id(value, "app_id")? != app_id do
    return Err("GitHub installation app mismatch")
  end
  case field(value, "suspended_at")? do
    JsonNull -> Ok((id, Available))
    JsonString(timestamp) ->
      let _ = Result.map_err(DateTime.from_iso8601(timestamp), fn _ -> "invalid GitHub suspension timestamp" end)?
      Ok((id, Paused))
    _ -> Err("invalid GitHub suspension state")
  end
end

fn app_installation_count(response :: HttpResponse, app_id :: Int) -> Int!String do
  if response.status != 200 do
    return Err("GitHub app identity unavailable")
  end
  let app = response_json(response)?
  if positive_id(app, "id")? != app_id do
    return Err("GitHub app identity mismatch")
  end
  let count = integer(field(app, "installations_count")?)?
  if count < 0 || count >= 100 do
    return Err("GitHub installation enumeration exceeds the single-page bound")
  end
  Ok(count)
end

fn absent_from_complete_list(response :: HttpResponse, count :: Int,
  app_id :: Int, target :: Int) -> InstallationState!String do
  if response.status != 200 || Map.has_key(response.headers, "link") do
    return Err("GitHub installation enumeration is incomplete")
  end
  let rows = case response_json(response)? do
    JsonArray(rows) when List.length(rows) == count -> rows
    _ -> return Err("GitHub installation enumeration does not match the app count")
  end
  let ids = for row in rows do
    let (id, _) = installation(row, app_id)?
    id
  end
  if Set.size(Set.from_list(ids)) != count do
    return Err("GitHub installation enumeration contains duplicate IDs")
  end
  if List.contains(ids, target) do
    return Err("GitHub installation is present in the app enumeration")
  end
  Ok(Removed)
end

fn read_state(get :: AppJwtGet, app_id :: Int, target :: Int,
  signed_delete :: Bool) -> InstallationState!String do
  let current = get("/app/installations/#{target}", 65536)?
  case current.status do
    200 ->
      let (id, state) = installation(response_json(current)?, app_id)?
      if id != target do
        return Err("GitHub returned a different installation")
      end
      if signed_delete do
        return Err("GitHub installation still exists after signed delete")
      end
      Ok(state)
    404 when signed_delete ->
      # GitHub's page-number list offers no snapshot across pages.
      let app = get("/app", 65536)?
      let count = app_installation_count(app, app_id)?
      let page = get("/app/installations?per_page=100&page=1", 524288)?
      absent_from_complete_list(page, count, app_id, target)
    404 -> Err("GitHub installation missing without signed delete")
    _ -> Err("GitHub installation lookup unavailable")
  end
end

fn observe(conn :: borrow PgConn, target :: Int, status :: String) -> Bool!String do
  let rows = Pg.query(conn, "SELECT public.github_observe_installation($1::bigint, $2) AS accepted",
    ["#{target}", status])?
  case rows do
    [row] -> Ok(Map.get(row, "accepted") == "t")
    _ -> Err("expected one GitHub lifecycle observation result")
  end
end

fn apply_state(conn :: borrow PgConn, target :: Int, state :: InstallationState) -> LifecycleOutcome!String do
  case state do
    Available ->
      if !observe(conn, target, "unclaimed")? || !observe(conn, target, "active")? do
        return Ok(AlreadyRevoked)
      end
      Ok(ActiveOrUnclaimed)
    Paused ->
      if observe(conn, target, "suspended")? do
        Ok(Suspended)
      else
        Ok(AlreadyRevoked)
      end
    Removed ->
      let receipt = record_verified_terminal_uninstall_in(conn, target)?
      Ok(TerminalUninstall(receipt))
  end
end

fn dispatch(pool :: PoolHandle, context :: String, origin :: String, app_id :: Int,
  app_jwt :: Fun() -> String!String) -> LifecycleOutcome!String do
  let (target, signed_delete) = case decode(context) do
    Ok(event) -> event
    Err(_) -> return Ok(OutsideInstallationLifecycle)
  end
  if app_id <= 0 do
    return Ok(Held("GitHub app identity unavailable"))
  end
  let jwt = case app_jwt() do
    Ok(value) when String.length(value) <= 8192
      && Regex.is_match(~r/\A[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\z/, value) -> value
    _ -> return Ok(Held("GitHub app JWT unavailable"))
  end
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", [])?
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '5s'", [])?
    let _ = Pg.execute(conn, "SET LOCAL idle_in_transaction_session_timeout = '20s'", [])?
    # Serialize the current read and write for this installation across dispatchers.
    let rows = Pg.query(conn,
      "SELECT current_user AS db_role, pg_try_advisory_xact_lock(hashtextextended('bind.github.lifecycle:' || $1, 0)) AS locked",
      ["#{target}"])?
    case rows do
      [row] when Map.get(row, "db_role") == "bind_worker" ->
        if Map.get(row, "locked") != "t" do
          return Ok(Held("GitHub installation observation already in progress"))
        end
      _ -> return Err("GitHub lifecycle requires bind_worker authority")
    end
    let get = fn path, limit -> app_get(origin, jwt, path, limit) end
    case read_state(get, app_id, target, signed_delete) do
      Ok(state) -> apply_state(conn, target, state)
      Err(reason) -> Ok(Held(reason))
    end
  end)
end

## Call only from the authenticated bind-github Jobs consumer. The context omits
## the namespace. The numeric app ID and per-attempt JWT come from trusted config.
pub fn dispatch_installation_lifecycle(pool :: PoolHandle, context :: String, app_id :: Int,
  app_jwt :: Fun() -> String!String) -> LifecycleOutcome!String do
  dispatch(pool, context, "https://api.github.com", app_id, app_jwt)
end

pub fn dispatch_installation_lifecycle_loopback(pool :: PoolHandle, context :: String, app_id :: Int,
  app_jwt :: Fun() -> String!String, port :: Int) -> LifecycleOutcome!String do
  if port <= 0 || port > 65535 do
    return Err("invalid GitHub lifecycle fixture port")
  end
  dispatch(pool, context, "http://127.0.0.1:#{port}", app_id, app_jwt)
end
