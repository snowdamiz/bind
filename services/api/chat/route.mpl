from Chat.Config import ChatExecutionConfig, configure_chat_turn
from Chat.Confirmation.Adapter import confirm_chat_action
from Chat.Protocol import (
  ChatCommand,
  chat_applied_action_frame,
  chat_command_seq,
  chat_error_frame,
  chat_uuid,
  decode_chat_command,
  stored_chat_frame_kind,
  stored_chat_frame_sequence
)
from Chat.Turn import ChatTurnOptions
from Chat.TurnExecution import ChatTurnExecution, execute_chat_turn
from Chat.Storage import (
  ChatMessage,
  ChatScope,
  append_chat_message,
  recent_chat_context,
  require_chat_thread
)
from ChatFrames import (
  ChatFrameAsk, ChatFramePage, ChatFrameReceipt, ChatFrameScope, chat_frame_ask_receipt, chat_frame_replay_control,
  prepare_chat_frame_ask, replay_chat_frame_page
)
from ChatActions import ThreadActionReceipt
from LogsAccess import logs_project_id, visible_project_scope
from QueryExecution import QueryExecutor
from ResultAuthority import ResultThread
from Session import authenticate_session, matches_app_origin, read_session_cookie

struct ChatConnection do
  token :: String
  project :: Int
  room :: String
end

struct ChatTurnWork do
  access :: ChatConnection
  thread :: ResultThread
  request_id :: String
  reply_to :: Int
  after_seq :: Int
  deadline_ns :: Int
end

struct ChatTurnQueue do
  work :: Channel<ChatTurnWork>
  slots :: Channel<Unit>
end

type ChatCommandEffect do
  SendFrames(List<String>)
  StoredAsk(List<String>, ResultThread, String, Int, Int)
  ConfirmAction(Int, ResultThread, String)
end

service ChatConnections do
  fn init() -> Map<Int, ChatConnection> do
    Map.new()
  end

  call Get(socket :: Int) :: Option<ChatConnection> do |state|
    let connection = if Map.has_key(state, socket) do
      Some(Map.get(state, socket))
    else
      None
    end
    (state, connection)
  end

  call Open(socket :: Int, connection :: ChatConnection) :: Unit do |state|
    (Map.put(state, socket, connection), ())
  end

  cast Close(socket :: Int) do |state|
    Map.delete(state, socket)
  end
end

fn authorize_chat(conn :: borrow PgConn, access :: ChatConnection) -> (ChatScope, String)!String do
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
  let session = Option.ok_or(authenticate_session(conn, access.token)?, "unauthenticated")?
  let project = visible_project_scope(conn, session, "#{access.project}")?
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{project.id}"])?
  let authority = Pg.query(conn,
    "SELECT decision FROM public.deletion_read_snapshot($1::bigint)",
    ["#{project.id}"])?
  case authority do
    [row] when Map.get(row, "decision") == "exclude_records" ->
      Ok((ChatScope { project: project.id, user: session.user_id }, project.org_id))
    _ -> Err("project_not_found")
  end
end

pub fn load_chat_context(pool :: PoolHandle,
  cookie :: Option<String>,
  project :: Int,
  thread :: String) -> List<ChatMessage>!String do
  let token = Option.ok_or(read_session_cookie(cookie), "unauthenticated")?
  if !chat_uuid(thread) do
    return Err("thread_not_found")
  end
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let (scope, _) = authorize_chat(conn, ChatConnection { token: token, project: project, room: "" })?
      recent_chat_context(conn, scope, thread)
    end)
end

fn apply_command(conn :: borrow PgConn,
  scope :: ChatScope,
  org_id :: String,
  command :: ChatCommand,
  start_turn :: Bool) -> ChatCommandEffect!String do
  let frame_scope = ChatFrameScope { project_id: scope.project, user_id: scope.user }
  case command do
    Ask(seq, thread, request, content) ->
      prepare_chat_frame_ask(conn, frame_scope, start_turn)?
      let (thread_id, message) = append_chat_message(conn, scope, thread, request, content)?
      let ask = ChatFrameAsk { scope: frame_scope, thread_id: thread_id, request_id: message.request_id }
      let target = ResultThread { project_id: scope.project, org_id: org_id, user_id: scope.user,
        thread_id: thread_id }
      let frames = chat_frame_ask_receipt(conn, ask, seq)?
      let cursor = case frames do
        [_, done] -> stored_chat_frame_sequence(done)?
        _ -> return Err("storage_unavailable")
      end
      Ok(StoredAsk(frames, target, message.request_id, seq, cursor))
    Resume(seq, thread, cursor) ->
      let page = replay_chat_frame_page(conn, frame_scope, thread, cursor, seq)?
      Ok(SendFrames(page.frames ++ [chat_frame_replay_control(page, thread, seq)]))
    Confirm(seq, thread, action) ->
      require_chat_thread(conn, scope, thread)?
      let target = ResultThread { project_id: scope.project, org_id: org_id, user_id: scope.user,
        thread_id: thread }
      Ok(ConfirmAction(seq, target, action))
    Cancel(_, thread, _) ->
      require_chat_thread(conn, scope, thread)?
      Err("no_active_turn")
  end
end

fn public_error(error :: String) -> String do
  case error do
    "thread_not_found" -> error
    "invalid_cursor" -> error
    "request_conflict" -> error
    "rate_limited" -> error
    "thread_limit" -> error
    "action_scope_denied" | "action_rejected" | "action_expired" -> "no_pending_action"
    "action_authority_changed" | "action_base_changed" | "action_channel_changed" -> error
    "action_invalid" | "action_preparation_changed" | "action_validation_rule" -> "action_validation_failed"
    "action_validation_shape" | "action_validation_references" | "action_validation_compilation" -> "action_validation_failed"
    "action_validation_execution" | "action_validation_health" | "action_validation_budget" -> "action_validation_failed"
    "action_validation_unavailable" -> error
    "no_active_turn" | "turn_busy" -> error
    "unauthenticated" | "project_not_found" | "access_revoked" -> "access_revoked"
    _ -> "storage_unavailable"
  end
end

fn send_frames(room :: String, frames :: List<String>) -> Bool do
  for frame in frames do
    if Ws.broadcast(room, frame) != 0 do return false end
  end
  true
end

fn send_error(room :: String, reply_to :: Int, error :: String) do
  let code = public_error(error)
  if code == "access_revoked" do
    let _ = send_frames(room, ["\0chat access revoked"])
    ()
  else
    let _ = send_frames(room, [chat_error_frame(reply_to, code)])
    ()
  end
end

fn answer_page(pool :: PoolHandle, work :: ChatTurnWork, cursor :: Int) -> ChatFramePage!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let (scope, org_id) = authorize_chat(conn, work.access)?
    if scope.user != work.thread.user_id || org_id != work.thread.org_id do return Err("access_revoked") end
    let frame_scope = ChatFrameScope { project_id: scope.project, user_id: scope.user }
    replay_chat_frame_page(conn, frame_scope, work.thread.thread_id, cursor, work.reply_to)
  end)
end

fn replay_answer(pool :: PoolHandle, work :: ChatTurnWork, receipt :: ChatFrameReceipt,
  cursor :: Int) -> Unit!String do
  let page = answer_page(pool, work, cursor)?
  if page.next_seq <= cursor do return Err("storage_unavailable") end
  let sent = send_frames(work.access.room, List.take(page.frames, receipt.last_seq - cursor))
  if sent && page.next_seq < receipt.last_seq do
    return replay_answer(pool, work, receipt, page.next_seq)
  end
  Ok(())
end

# A duplicate can recover a nearby committed batch without replaying other asks.
# An explicit resume still pages through older or interleaved history.
fn replay_closed_ask(pool :: PoolHandle, work :: ChatTurnWork, cursor :: Int, pages :: Int) -> Unit!String do
  let page = answer_page(pool, work, cursor)?
  let selected = for frame in page.frames do
    case stored_chat_frame_kind(frame, work.request_id) do
      Some(kind) -> (frame, kind)
      None -> continue
    end
  end
  let sent = send_frames(work.access.room, List.map(selected, fn((frame, _)) -> frame end))
  if sent && pages > 1 && page.next_seq < page.head_seq
    && !List.any(selected, fn((_, kind)) -> kind == "done" end) do
    return replay_closed_ask(pool, work, page.next_seq, pages - 1)
  end
  Ok(())
end

fn run_work(pool :: PoolHandle, config :: ChatExecutionConfig, work :: ChatTurnWork) -> Unit!String do
  let result = execute_chat_turn(pool, config.database_url, work.access.token, work.thread,
    work.request_id, fn turn -> configure_chat_turn(config, turn) end,
    ChatTurnOptions { try_harder: false, deadline_ns: Some(work.deadline_ns) })?
  case result do
    TurnPublished(receipt) | TurnFailed(receipt, _) ->
      replay_answer(pool, work, receipt, receipt.first_seq - 1)
    TurnClosed -> replay_closed_ask(pool, work, work.after_seq, 6)
    TurnInFlight -> Ok(())
  end
end

actor chat_turn_worker(pool :: PoolHandle, config :: ChatExecutionConfig, queue :: ChatTurnQueue) do
  if Process.shutdown_requested() do return () end
  case Channel.recv(queue.work, 1000) do
    Ok(work) ->
      let outcome = run_work(pool, config, work)
      let _ = Channel.try_send(queue.slots, ())
      case outcome do
        Ok(_) -> ()
        Err(error) -> send_error(work.access.room, work.reply_to, error)
      end
    Err(_) -> ()
  end
  chat_turn_worker(pool, config, queue)
end

fn start_turn_workers(pool :: PoolHandle,
  config :: Option<ChatExecutionConfig>) -> Option<ChatTurnQueue>!String do
  case config do
    None -> Ok(None)
    Some(execution) ->
      let work :: Channel<ChatTurnWork> = Channel.bounded(28, :reject_newest)?
      let slots :: Channel<Unit> = Channel.bounded(28, :reject_newest)?
      for _ in 0..28 do
        Channel.try_send(slots, ())?
      end
      let queue = ChatTurnQueue { work: work, slots: slots }
      for _ in [1, 2, 3, 4] do
        let _ = spawn(chat_turn_worker, pool, execution, queue)
        ()
      end
      Ok(Some(queue))
  end
end

fn handle_command(pool :: PoolHandle, executor :: Option<QueryExecutor>, queue :: Option<ChatTurnQueue>,
  access :: ChatConnection, command :: ChatCommand) -> Unit!String do
  let deadline = Monotonic.now_nanos() + 90_000_000_000
  let (ask_queue, busy) = case (command, queue) do
    (Ask(_, _, _, _), Some(work)) ->
      case Channel.recv(work.slots, 0) do
        Ok(_) -> (Some(work), false)
        Err(_) -> (None, true)
      end
    _ -> (None, false)
  end
  let committed = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let (scope, org_id) = authorize_chat(conn, access)?
    if busy do return Err("turn_busy") end
    apply_command(conn, scope, org_id, command, Option.is_some(ask_queue))
  end)
  let effect = case committed do
    Ok(value) -> value
    Err(error) ->
      case ask_queue do
        Some(work) ->
          let _ = Channel.try_send(work.slots, ())
          ()
        None -> ()
      end
      return Err(error)
  end
  case effect do
    SendFrames(frames) ->
      let _ = send_frames(access.room, frames)
      ()
    StoredAsk(frames, thread, request, reply_to, cursor) ->
      let _ = send_frames(access.room, frames)
      case ask_queue do
        Some(work) ->
          let turn = ChatTurnWork { access: access, thread: thread, request_id: request,
            reply_to: reply_to, after_seq: cursor, deadline_ns: deadline }
          case Channel.try_send(work.work, turn) do
            Ok(_) -> ()
            Err(_) ->
              let _ = Channel.try_send(work.slots, ())
              return Err("storage_unavailable")
          end
        None -> ()
      end
    ConfirmAction(seq, target, action) ->
      let applied = confirm_chat_action(pool, access.token, target, action, executor)?
      let _ = send_frames(access.room, [chat_applied_action_frame(seq, target.thread_id, applied.receipt)])
      ()
  end
  Ok(())
end

fn on_command(pool :: PoolHandle, executor :: Option<QueryExecutor>, queue :: Option<ChatTurnQueue>,
  access :: ChatConnection, raw :: String) do
  case decode_chat_command(raw) do
    Err(code) ->
      let _ = send_frames(access.room, [chat_error_frame(0, code)])
      ()
    Ok(command) ->
      case handle_command(pool, executor, queue, access, command) do
        Ok(_) -> ()
        Err(error) -> send_error(access.room, chat_command_seq(command), error)
      end
  end
end

fn handshake_header(headers :: Map<String, String>, name :: String) -> Option<String> do
  case List.filter(Map.keys(headers), fn key -> String.to_lower(key) == name end) do
    [key] -> Some(Map.get(headers, key))
    _ -> None
  end
end

fn chat_project(path :: String) -> Option<Int> do
  case String.split(path, "/") do
    ["", "v1", "ws", "chat", project] -> logs_project_id(project)
    _ -> None
  end
end

pub fn start_chat_live_configured(pool :: PoolHandle, app_origin :: String, port :: Int,
  executor :: Option<QueryExecutor>, execution :: Option<ChatExecutionConfig>) -> Unit!String do
  if port < 1 || port > 65535 do
    return Err("chat WebSocket port must be between 1 and 65535")
  end
  let connections = ChatConnections.start()
  let queue = start_turn_workers(pool, execution)?
  let connect = fn(socket :: Int, path :: String, headers :: Map<String, String>) do
    if Process.shutdown_requested()
      || !matches_app_origin(app_origin, handshake_header(headers, "origin")) do
      return 0
    end
    let cookie = read_session_cookie(handshake_header(headers, "cookie"))
    case (chat_project(path), cookie) do
      (Some(project), Some(token)) ->
        let room = case Crypto.random_bytes(16) do
          Ok(bytes) -> "chat:#{Bytes.to_hex(bytes)}"
          Err(_) -> return 0
        end
        let access = ChatConnection { token: token, project: project, room: room }
        case Repo.transaction(pool,
          fn(conn :: borrow PgConn) -> authorize_chat(conn, access) end) do
          Ok(_) when Ws.join(socket, room) == 0 ->
            ChatConnections.open(connections, socket, access)
            1
          _ -> 0
        end
      _ -> 0
    end
  end
  let message = fn(socket :: Int, raw :: String) do
    case ChatConnections.get(connections, socket) do
      Some(access) -> on_command(pool, executor, queue, access, raw)
      None -> ()
    end
  end
  let close = fn(socket :: Int,
    _code :: Int,
    _reason :: String) -> ChatConnections.close(connections, socket) end
  # Bind's installed strict adapter uses a negative port for loopback and rejects binary messages.
  Ws.serve(connect, message, close, 0 - port)
  let options = WsClient.options()
    |> WsClient.connect_timeout(1000)
  let client = case WsClient.connect("ws://127.0.0.1:#{port}/healthz", options) do
    Ok(value) -> value
    Err(_) -> return Err("chat requires the strict Mesh WebSocket runtime and a free loopback port")
  end
  let reply = WsClient.recv(client, 1000)
  let _ = WsClient.close(client, 1000, "")
  case reply do
    Ok(message) when message.kind == "close"
      && message.close_code == 1008
      && message.close_reason == "expected one Origin and Cookie header" -> Ok(())
    _ -> Err("chat listener did not confirm strict WebSocket support")
  end
end

pub fn start_chat_live_with_executor(pool :: PoolHandle, app_origin :: String, port :: Int,
  executor :: Option<QueryExecutor>) -> Unit!String do
  start_chat_live_configured(pool, app_origin, port, executor, None)
end

pub fn start_chat_live(pool :: PoolHandle, app_origin :: String, port :: Int) -> Unit!String do
  start_chat_live_with_executor(pool, app_origin, port, None)
end
