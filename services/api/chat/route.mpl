from Chat.Confirmation.Adapter import confirm_chat_action
from Chat.Protocol import (
  ChatCommand,
  chat_applied_action_frame,
  chat_command_seq,
  chat_error_frame,
  chat_uuid,
  decode_chat_command
)
from Chat.Storage import (
  ChatMessage,
  ChatScope,
  append_chat_message,
  recent_chat_context,
  require_chat_thread
)
from ChatFrames import (
  ChatFrameAsk, ChatFramePage, ChatFrameScope, chat_frame_ask_receipt, chat_frame_replay_control,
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
end

type ChatCommandEffect do
  SendFrames(List<String>)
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
      let (scope, _) = authorize_chat(conn, ChatConnection { token: token, project: project })?
      recent_chat_context(conn, scope, thread)
    end)
end

fn apply_command(conn :: borrow PgConn,
  scope :: ChatScope,
  org_id :: String,
  command :: ChatCommand) -> ChatCommandEffect!String do
  let frame_scope = ChatFrameScope { project_id: scope.project, user_id: scope.user }
  case command do
    Ask(seq, thread, request, content) ->
      prepare_chat_frame_ask(conn, frame_scope, false)?
      let (thread_id, message) = append_chat_message(conn, scope, thread, request, content)?
      let ask = ChatFrameAsk { scope: frame_scope, thread_id: thread_id, request_id: message.request_id }
      Ok(SendFrames(chat_frame_ask_receipt(conn, ask, seq)?))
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

fn command_frames(pool :: PoolHandle, executor :: Option<QueryExecutor>,
  access :: ChatConnection, command :: ChatCommand) -> List<String>!String do
  let effect = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let (scope, org_id) = authorize_chat(conn, access)?
    apply_command(conn, scope, org_id, command)
  end)?
  case effect do
    SendFrames(frames) -> Ok(frames)
    ConfirmAction(seq, target, action) ->
      let applied = confirm_chat_action(pool, access.token, target, action, executor)?
      Ok([chat_applied_action_frame(seq, target.thread_id, applied.receipt)])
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
    "no_active_turn" -> error
    "unauthenticated" | "project_not_found" | "access_revoked" -> "access_revoked"
    _ -> "storage_unavailable"
  end
end

fn on_command(pool :: PoolHandle, executor :: Option<QueryExecutor>,
  socket :: Int, access :: ChatConnection, raw :: String) do
  case decode_chat_command(raw) do
    Err(code) ->
      let _ = Ws.send(socket, chat_error_frame(0, code))
      ()
    Ok(command) ->
      case command_frames(pool, executor, access, command) do
        Ok(frames) ->
          for frame in frames do
            if Ws.send(socket, frame) != 0 do
              return ()
            end
          end
          ()
        Err(error) ->
          let code = public_error(error)
          if code == "access_revoked" do
            let _ = Ws.send(socket, "\0chat access revoked")
            ()
          else
            let _ = Ws.send(socket, chat_error_frame(chat_command_seq(command), code))
            ()
          end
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

pub fn start_chat_live_with_executor(pool :: PoolHandle, app_origin :: String, port :: Int,
  executor :: Option<QueryExecutor>) -> Unit!String do
  if port < 1 || port > 65535 do
    return Err("chat WebSocket port must be between 1 and 65535")
  end
  let connections = ChatConnections.start()
  let connect = fn(socket :: Int, path :: String, headers :: Map<String, String>) do
    if Process.shutdown_requested()
      || !matches_app_origin(app_origin, handshake_header(headers, "origin")) do
      return 0
    end
    let cookie = read_session_cookie(handshake_header(headers, "cookie"))
    case (chat_project(path), cookie) do
      (Some(project), Some(token)) ->
        let access = ChatConnection { token: token, project: project }
        case Repo.transaction(pool,
          fn(conn :: borrow PgConn) -> authorize_chat(conn, access) end) do
          Ok(_) ->
            ChatConnections.open(connections, socket, access)
            1
          Err(_) -> 0
        end
      _ -> 0
    end
  end
  let message = fn(socket :: Int, raw :: String) do
    case ChatConnections.get(connections, socket) do
      Some(access) -> on_command(pool, executor, socket, access, raw)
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

pub fn start_chat_live(pool :: PoolHandle, app_origin :: String, port :: Int) -> Unit!String do
  start_chat_live_with_executor(pool, app_origin, port, None)
end
