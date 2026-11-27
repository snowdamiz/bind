pub struct ChatScope do
  project :: Int
  user :: String
end

pub struct ChatMessage do
  ordinal :: Int
  request_id :: String
  content :: String
end deriving(Row)

pub struct ChatReplay do
  head_seq :: Int
  messages :: List<ChatMessage>
end

fn thread_args(scope :: ChatScope, thread :: String) -> List<String> do
  ["#{scope.project}", scope.user, thread]
end

fn thread_head(conn :: borrow PgConn, scope :: ChatScope, thread :: String) -> Int!String do
  let rows = Pg.query(conn,
    """
    SELECT message_count FROM public.chat_threads
    WHERE (project_id, user_id, id) = ($1::bigint, $2::uuid, $3::uuid)
    """,
    thread_args(scope, thread))?
  case rows do
    [row] -> Option.ok_or(String.to_int(Map.get(row, "message_count")), "storage_unavailable")
    _ -> Err("thread_not_found")
  end
end

pub fn require_chat_thread(conn :: borrow PgConn,
  scope :: ChatScope,
  thread :: String) -> Unit!String do
  let _ = thread_head(conn, scope, thread)?
  Ok(())
end

fn find_or_create_thread(conn :: borrow PgConn,
  scope :: ChatScope,
  request :: String) -> String!String do
  let params = ["#{scope.project}", scope.user, request]
  let _ = Pg.execute(conn,
    """
    INSERT INTO public.chat_threads (project_id, user_id, first_request_id)
    VALUES ($1::bigint, $2::uuid, $3::uuid)
    ON CONFLICT (project_id, user_id, first_request_id) DO NOTHING
    """,
    params)?
  let rows = Pg.query(conn,
    """
    SELECT id FROM public.chat_threads
    WHERE (project_id, user_id, first_request_id) = ($1::bigint, $2::uuid, $3::uuid)
    """,
    params)?
  case rows do
    [row] -> Ok(Map.get(row, "id"))
    _ -> Err("storage_unavailable")
  end
end

fn reserve_chat_ask(conn :: borrow PgConn, scope :: ChatScope) -> Unit!String do
  let rows = Pg.query(conn,
    "SELECT public.chat_reserve_ask($1::uuid, $2::bigint)::text AS allowed",
    [scope.user, "#{scope.project}"])?
  case rows do
    [row] when Map.get(row, "allowed") == "true" -> Ok(())
    [row] when Map.get(row, "allowed") == "false" -> Err("rate_limited")
    _ -> Err("storage_unavailable")
  end
end

# The thread row lock serializes both idempotency and ordinal allocation.
pub fn append_chat_message(conn :: borrow PgConn,
  scope :: ChatScope,
  existing_thread :: Option<String>,
  request :: String,
  content :: String) -> (String, ChatMessage)!String do
  let thread = case existing_thread do
    Some(id) -> id
    None -> find_or_create_thread(conn, scope, request)?
  end
  let params = thread_args(scope, thread)
  let locked = Pg.query(conn,
    """
    SELECT 1 FROM public.chat_threads
    WHERE (project_id, user_id, id) = ($1::bigint, $2::uuid, $3::uuid)
    FOR NO KEY UPDATE
    """,
    params)?
  if List.length(locked) != 1 do
    return Err("thread_not_found")
  end
  let prior = Pg.query(conn,
    """
    SELECT ordinal, request_id, content FROM public.chat_messages
    WHERE (project_id, user_id, thread_id, request_id) = ($1::bigint, $2::uuid, $3::uuid, $4::uuid)
    """,
    params ++ [request])?
  case prior do
    [row] ->
      let message = ChatMessage.from_row(row)?
      if message.content != content do
        return Err("request_conflict")
      end
      return Ok((thread, message))
    _ -> ()
  end
  let _ = Pg.execute(conn, "SET LOCAL synchronous_commit = on", [])?
  reserve_chat_ask(conn, scope)?
  let advanced = Pg.query(conn,
    """
    UPDATE public.chat_threads
    SET message_count = message_count + 1, content_bytes = content_bytes + octet_length($4::text)
    WHERE (project_id, user_id, id) = ($1::bigint, $2::uuid, $3::uuid)
      AND content_bytes + octet_length($4::text) <= 600000
    RETURNING message_count
    """,
    params ++ [content])?
  case advanced do
    [row] ->
      let ordinal = Option.ok_or(String.to_int(Map.get(row, "message_count")),
        "storage_unavailable")?
      let _ = Pg.execute(conn,
        """
        INSERT INTO public.chat_messages (project_id, user_id, thread_id, ordinal, request_id, content)
        VALUES ($1::bigint, $2::uuid, $3::uuid, $4::int, $5::uuid, $6::text)
        """,
        params ++ ["#{ordinal}", request, content])?
      Ok((thread, ChatMessage { ordinal: ordinal, request_id: request, content: content }))
    _ -> Err("thread_limit")
  end
end

pub fn replay_chat(conn :: borrow PgConn,
  scope :: ChatScope,
  thread :: String,
  cursor :: Int) -> ChatReplay!String do
  let count = thread_head(conn, scope, thread)?
  if cursor > count * 2 do
    return Err("invalid_cursor")
  end
  let rows = Pg.query(conn,
    """
    SELECT ordinal, request_id, content FROM public.chat_messages
    WHERE (project_id, user_id, thread_id) = ($1::bigint, $2::uuid, $3::uuid)
      AND ordinal > $4::int AND ordinal <= $5::int
    ORDER BY ordinal
    LIMIT 16
    """,
    thread_args(scope, thread) ++ ["#{cursor / 2}", "#{count}"])?
  let messages = for row in rows do
    ChatMessage.from_row(row)?
  end
  Ok(ChatReplay { head_seq: count * 2, messages: messages })
end

pub fn recent_chat_context(conn :: borrow PgConn,
  scope :: ChatScope,
  thread :: String) -> List<ChatMessage>!String do
  require_chat_thread(conn, scope, thread)?
  let rows = Pg.query(conn,
    """
    SELECT ordinal, request_id, content FROM (
      SELECT ordinal, request_id, content,
        sum(octet_length(content)) OVER (ORDER BY ordinal DESC ROWS UNBOUNDED PRECEDING) AS content_bytes
      FROM (
        SELECT ordinal, request_id, content FROM public.chat_messages
        WHERE (project_id, user_id, thread_id) = ($1::bigint, $2::uuid, $3::uuid)
        ORDER BY ordinal DESC
        LIMIT 24
      ) AS recent
    ) AS budgeted
    WHERE content_bytes <= 6000
    ORDER BY ordinal
    """,
    thread_args(scope, thread))?
  let messages = for row in rows do
    ChatMessage.from_row(row)?
  end
  Ok(messages)
end
