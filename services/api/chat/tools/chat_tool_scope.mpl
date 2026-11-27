pub struct ChatToolScope do
  project_id :: Int
  org_id :: String
  user_id :: String
  thread_id :: String
  turn_id :: String
  cutoff_ns :: Int
end

pub struct ChatReadAuthority do
  deletion_epoch :: Int
end

## A caller derives scope from the authenticated chat connection and its owned
## thread. Each database tool checks the scope in its own read transaction.
pub fn authorize_chat_tool_read(conn :: borrow PgConn,
  scope :: ChatToolScope) -> ChatReadAuthority!String do
  if scope.project_id < 1 || scope.project_id > 4294967295 || scope.cutoff_ns <= 0 do
    return Err("chat_scope_denied")
  end
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true), set_config('bind.user_id', $3, true)",
    [scope.org_id, "#{scope.project_id}", scope.user_id])?
  let rows = Pg.query(conn,
    """
    SELECT journal.epoch::text FROM public.projects AS project
    JOIN public.memberships AS member ON member.org_id = project.org_id AND member.user_id = $3::uuid
    JOIN public.chat_threads AS thread ON thread.project_id = project.id AND thread.user_id = member.user_id
      AND thread.id = $4::uuid
    CROSS JOIN LATERAL public.deletion_read_snapshot(project.id) AS journal
    WHERE (project.org_id, project.id) = ($1::uuid, $2::bigint)
      AND (project.access = 'org' OR member.role IN ('owner', 'admin'))
      AND journal.decision = 'exclude_records' AND jsonb_array_length(journal.rec_seqs) <= 1024
    """,
    [scope.org_id, "#{scope.project_id}", scope.user_id, scope.thread_id])?
  case rows do
    [row] ->
      let epoch = Option.ok_or(String.to_int(Map.get(row, "epoch")), "chat_scope_denied")?
      Ok(ChatReadAuthority { deletion_epoch: epoch })
    _ -> Err("chat_scope_denied")
  end
end
