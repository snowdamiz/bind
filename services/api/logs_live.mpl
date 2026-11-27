from DeletionJournal import read_project_deletions
from Kinds.Logs.ScopedLogs import read_scoped_logs_after
from Live import live_bounds
from Logs import ClickHouseLogReader, LogQueryError, LogRow, LogsQuery
from LogsAccess import VisibleProject, authorize_logs_live, logs_project_id
from LogsInput import decode_logs_subscription
from Kinds.Logs.Wire import log_row_json
from Session import matches_app_origin, read_session_cookie

type LiveCommand do
  Subscribe(String)
  Stop
end

struct LiveConnection do
  room :: String
  project :: Int
  worker :: Pid<LiveCommand>
  subscribed :: Bool
  closing :: Bool
end

type ReadPermission do
  Read
  Wait
  Closed
end

struct LiveStream do
  item :: Option<String>
  query :: LogsQuery
  after_seq :: Option<U64>
end

struct LiveSubscription do
  streams :: List<LiveStream>
  deadline :: Int
end

struct LiveState do
  connections :: Map<Int, LiveConnection>
  upgrade_window :: Int
  upgrade_count :: Int
  read_window :: Int
  read_count :: Int
  project_reads :: Map<Int, Int>
end

fn close_room(room :: String, reason :: String) -> Unit!String do
  # The strict listener adapter consumes the NUL prefix as a Close command.
  let _ = Ws.broadcast(room, Bytes.to_utf8(Bytes.from_hex("00")?)? <> reason)
  Ok(())
end

fn current_connection(state :: LiveState, socket :: Int, room :: String) -> Bool do
  Map.has_key(state.connections, socket) && Map.get(state.connections, socket).room == room
end

fn active_connection(state :: LiveState, socket :: Int, room :: String) -> Bool do
  current_connection(state, socket, room) && !Map.get(state.connections, socket).closing
end

fn mark_closed(state :: LiveState, socket :: Int, reason :: String) -> LiveState do
  if !Map.has_key(state.connections, socket) do
    return state
  end
  let entry = Map.get(state.connections, socket)
  if entry.closing do
    return state
  end
  let _ = close_room(entry.room, reason)
  let _ = send(entry.worker, LiveCommand.Stop)
  %{state | connections: Map.put(state.connections, socket, %{entry | closing: true})}
end

service LiveSessions do
  fn init() -> LiveState do
    LiveState {
      connections: Map.new(), upgrade_window: 0, upgrade_count: 0,
      read_window: 0, read_count: 0, project_reads: Map.new()
    }
  end

  call AllowUpgrade() :: Bool do |state|
    let now = Monotonic.now_nanos()
    let window = if now - state.upgrade_window >= 1_000_000_000 do
      %{state | upgrade_window: now, upgrade_count: 0}
    else
      state
    end
    if window.upgrade_count >= 32 || Map.size(window.connections) >= 32 do
      (window, false)
    else
      (%{window | upgrade_count: window.upgrade_count + 1}, true)
    end
  end

  call Open(socket :: Int, project :: Int, room :: String, worker :: Pid<LiveCommand>) :: Bool do |state|
    let project_count = List.length(List.filter(Map.values(state.connections),
      fn entry -> entry.project == project end))
    if Map.has_key(state.connections, socket) || Map.size(state.connections) >= 32 || project_count >= 2
      || Ws.join(socket, room) != 0 do
      (state, false)
    else
      let entry = LiveConnection {
        room: room, project: project, worker: worker, subscribed: false, closing: false
      }
      (%{state | connections: Map.put(state.connections, socket, entry)}, true)
    end
  end

  call Submit(socket :: Int, raw :: String) :: Unit do |state|
    if !Map.has_key(state.connections, socket) do
      (state, ())
    else
      let entry = Map.get(state.connections, socket)
      if entry.closing do
        (state, ())
      else if entry.subscribed do
        (mark_closed(state, socket, "Send one subscription per connection."), ())
      else if Bytes.length(Bytes.from_utf8(raw)) > 65_536 do
        (mark_closed(state, socket, "Use a subscription of at most 64 KiB."), ())
      else
        let _ = send(entry.worker, LiveCommand.Subscribe(raw))
        (%{state | connections: Map.put(state.connections, socket, %{entry | subscribed: true})}, ())
      end
    end
  end

  call BeginRead(socket :: Int, room :: String) :: ReadPermission do |state|
    if !active_connection(state, socket, room) do
      (state, Closed)
    else
      let now = Monotonic.now_nanos()
      let window = if now - state.read_window >= 5_000_000_000 do
        %{state | read_window: now, read_count: 0, project_reads: Map.new()}
      else
        state
      end
      let project = Map.get(state.connections, socket).project
      let count = if Map.has_key(window.project_reads, project) do
        Map.get(window.project_reads, project)
      else
        0
      end
      if window.read_count >= 32 || count >= 2 do
        (window, Wait)
      else
        (%{window | read_count: window.read_count + 1, project_reads: Map.put(window.project_reads, project, count + 1)}, Read)
      end
    end
  end

  call Publish(socket :: Int, room :: String, msg :: String) :: Bool do |state|
    if active_connection(state, socket, room) do
      (state, Ws.broadcast(room, msg) == 0)
    else
      (state, false)
    end
  end

  call Active(socket :: Int, room :: String) :: Bool do |state|
    (state, active_connection(state, socket, room))
  end

  cast Finish(socket :: Int, room :: String, reason :: String) do |state|
    if current_connection(state, socket, room) do
      let _ = close_room(room, reason)
      %{state | connections: Map.delete(state.connections, socket)}
    else
      state
    end
  end

  cast Disconnect(socket :: Int) do |state|
    mark_closed(state, socket, "Live delivery stopped.")
  end
end

fn pack_rows(rows :: List<LogRow>,
  encoded :: List<String>,
  remaining :: Int,
  last :: Option<U64>) -> (List<String>, Option<U64>) do
  case rows do
    [] -> (List.reverse(encoded), last)
    row :: rest ->
      let entry = log_row_json(row)
      let size = Bytes.length(Bytes.from_utf8(entry)) + 1
      if size <= remaining do
        pack_rows(rest, [entry] ++ encoded, remaining - size, Some(row.cursor.rec_seq))
      else
        (List.reverse(encoded), last)
      end
  end
end

fn emit_rows(watch,
  socket :: Int,
  room :: String,
  rows :: List<LogRow>,
  stream :: LiveStream) -> Option<U64>!String do
  if List.length(rows) == 0 do
    return Ok(stream.after_seq)
  end
  let item = case stream.item do
    Some(item) -> "\"item\":#{Json.encode_string(item)},"
    None -> ""
  end
  let (encoded, last) = pack_rows(rows, [], 262_100 - Bytes.length(Bytes.from_utf8(item)), None)
  if last == None do
    return Err("A log row exceeds the live frame limit. Read history.")
  end
  let msg = "{\"type\":\"logs\",#{item}\"rows\":[#{String.join(encoded, ",")}]}"
  if !LiveSessions.publish(watch, socket, room, msg) do
    return Err("Live delivery stopped.")
  end
  Ok(last)
end

fn log_access(pool :: PoolHandle, token :: String, project :: Int) -> VisibleProject!String do
  case authorize_logs_live(pool, token, project) do
    Ok(scope) -> Ok(scope)
    Err("unauthenticated") -> Err("Your session ended. Sign in again.")
    Err("project_not_found") -> Err("You no longer have access to this project.")
    Err(_) -> Err("Live authorization is temporarily unavailable.")
  end
end

fn poll_once(watch,
  socket :: Int,
  room :: String,
  pool :: PoolHandle,
  reader :: ClickHouseLogReader,
  token :: String,
  project :: Int,
  stream :: LiveStream) -> Option<U64>!String do
  let scope = log_access(pool, token, project)?
  let deletion = case read_project_deletions(pool, scope.org_id, scope.id) do
    Ok(value) -> value
    Err(_) -> return Err("Live logs are temporarily unavailable.")
  end
  # This connection advances through rows it sent. Loader claims precede settlement.
  let rows = case read_scoped_logs_after(reader,
    project,
    deletion.journal,
    stream.query,
    stream.after_seq) do
    Ok(value) -> value
    Err(LogQueryError.InvalidLogQuery(error)) -> return Err(error)
    Err(LogQueryError.LogReadUnavailable(_)) -> return Err("Live logs are temporarily unavailable.")
  end
  if List.length(rows) > 0 do
    if !LiveSessions.active(watch, socket, room) do
      return Err("Live delivery stopped.")
    end
    let current_scope = log_access(pool, token, project)?
    case read_project_deletions(pool, current_scope.org_id, current_scope.id) do
      Ok(current) when current.epoch == deletion.epoch -> ()
      _ -> return Err("Live results changed. Refresh history and reconnect.")
    end
  end
  emit_rows(watch, socket, room, rows, stream)
end

fn prepare_stream(raw :: String, item :: Option<String>, now_ns :: Int) -> LiveStream!String do
  let query = case decode_logs_subscription(raw) do
    Ok(value) -> value
    Err(_) -> return Err("Send a valid logs query for this project.")
  end
  let bounded = live_bounds(query, now_ns)?
  Ok(LiveStream { item: item, query: bounded, after_seq: None })
end

fn prepare(raw :: String) -> LiveSubscription!String do
  let now_ns = DateTime.to_unix_ms(DateTime.utc_now()) * 1_000_000
  let body = Json.parse(raw)?
  let kind = case Json.object_get(body, "type") do
    Ok(value) -> Json.as_string(value)?
    Err(_) -> ""
  end
  let streams = if kind == "dashboard_logs" do
    let entries = Json.object_get(body, "streams")?
    let count = Json.array_length(entries)?
    if count < 1 || count > 6 do
      return Err("Send one to six dashboard log streams.")
    end
    let values = for index in 0..count do
      let entry = Json.array_get(entries, index)?
      let item = Json.as_string(Json.object_get(entry, "id")?)?
      if !Regex.is_match(~r/\Aitm_[A-Za-z0-9]{4,64}\z/, item) do
        return Err("Use valid dashboard item IDs for live streams.")
      end
      let query = Json.object_get(entry, "query")?
      prepare_stream(Json.encode(query), Some(item), now_ns)?
    end
    if Set.size(Set.from_list(List.map(values,
      fn stream -> Option.unwrap_or(stream.item, "") end))) != count do
      return Err("Dashboard log stream IDs must be distinct.")
    end
    values
  else
    [prepare_stream(raw, None, now_ns)?]
  end
  Ok(LiveSubscription { streams: streams, deadline: Monotonic.now_nanos() + 1_800_000_000_000 })
end

actor watch_logs(watch,
  socket :: Int,
  room :: String,
  pool :: PoolHandle,
  reader :: ClickHouseLogReader,
  token :: String,
  project :: Int,
  subscription :: Option<LiveSubscription>) do
  case subscription do
    None ->
      receive do
        LiveCommand.Subscribe(raw) ->
          case prepare(raw) do
            Ok(value) -> watch_logs(watch, socket, room, pool, reader, token, project, Some(value))
            Err(reason) -> LiveSessions.finish(watch, socket, room, reason)
          end
        LiveCommand.Stop -> LiveSessions.finish(watch, socket, room, "Live delivery stopped.")
        after 5000 -> LiveSessions.finish(watch,
          socket,
          room,
          "Send a logs query after opening the socket.")
      end
    Some(current) ->
      let stream = List.head(current.streams)
      let next = if Process.shutdown_requested() || Monotonic.now_nanos() >= current.deadline do
        Err("Live session ended. Reconnect to continue.")
      else
        case LiveSessions.begin_read(watch, socket, room) do
          Closed -> Err("Live delivery stopped.")
          Wait -> Result.map(log_access(pool, token, project), fn _ -> current.streams end)
          Read ->
            Result.map(poll_once(watch, socket, room, pool, reader, token, project, stream),
              fn after_seq -> List.drop(current.streams, 1)
                ++ [%{stream | after_seq: after_seq}] end)
        end
      end
      case next do
        Ok(streams) ->
          receive do
            _ -> LiveSessions.finish(watch, socket, room, "Live delivery stopped.")
            after 5000 -> watch_logs(watch,
              socket,
              room,
              pool,
              reader,
              token,
              project,
              Some(%{current | streams: streams}))
          end
        Err(reason) -> LiveSessions.finish(watch, socket, room, reason)
      end
  end
end

actor reap_live(watch, worker :: Pid<LiveCommand>, socket :: Int, room :: String) do
  let _ = Process.monitor(worker, "ended")
  receive do
    _ -> LiveSessions.finish(watch, socket, room, "Live session stopped. Reconnect to continue.")
  end
end

fn socket_project(path :: String) -> Option<Int> do
  case String.split(path, "/") do
    ["", "v1", "projects", project, "logs", "live"] -> logs_project_id(project)
    _ -> None
  end
end

fn handshake_header(headers :: Map<String, String>, name :: String) -> Option<String> do
  case List.filter(Map.keys(headers), fn key -> String.to_lower(key) == name end) do
    [key] -> Some(Map.get(headers, key))
    _ -> None
  end
end

pub fn start_logs_live(pool :: PoolHandle,
  app_origin :: String,
  reader :: ClickHouseLogReader,
  port :: Int) -> Unit!String do
  let watch = LiveSessions.start()
  let connect = fn(socket :: Int, path :: String, headers :: Map<String, String>) do
    if Process.shutdown_requested() || !matches_app_origin(app_origin, handshake_header(headers, "origin")) do
      return 0
    end
    case (socket_project(path), read_session_cookie(handshake_header(headers, "cookie"))) do
      (Some(project), Some(token)) ->
        if !LiveSessions.allow_upgrade(watch) do
          return 0
        end
        case log_access(pool, token, project) do
          Ok(_) ->
            let room = case Crypto.random_bytes(16) do
              Ok(bytes) -> "logs:#{Bytes.to_hex(bytes)}"
              Err(_) -> return 0
            end
            let worker = spawn(watch_logs, watch, socket, room, pool, reader, token, project, None)
            if LiveSessions.open(watch, socket, project, room, worker) do
              let _ = spawn(reap_live, watch, worker, socket, room)
              1
            else
              let _ = send(worker, LiveCommand.Stop)
              0
            end
          Err(_) -> 0
        end
      _ -> 0
    end
  end
  let on_message = fn(socket :: Int, raw :: String) -> LiveSessions.submit(watch, socket, raw) end
  let on_close = fn(socket :: Int, _code :: Int, _reason :: String) -> LiveSessions.disconnect(watch, socket) end
  # Positive ports keep Mesh's existing listener behavior. A negative port
  # selects the strict loopback listener and cannot bind on the stock runtime.
  Ws.serve(connect, on_message, on_close, 0 - port)
  let options = WsClient.options() |> WsClient.connect_timeout(1000)
  let client = case WsClient.connect("ws://127.0.0.1:#{port}/healthz", options) do
    Ok(value) -> value
    Err(_) -> return Err("logs live requires the strict Mesh WebSocket runtime and a free loopback port")
  end
  let reply = WsClient.recv(client, 1000)
  let _ = WsClient.close(client, 1000, "")
  case reply do
    Ok(message) when message.kind == "close" && message.close_code == 1008
      && message.close_reason == "expected one Origin and Cookie header" -> Ok(())
    _ -> Err("logs live listener did not confirm strict WebSocket support")
  end
end
