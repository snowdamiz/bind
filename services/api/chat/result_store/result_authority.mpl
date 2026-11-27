from ChatToolScope import ChatToolScope

## Construct from the authenticated principal and the selected chat thread.
pub struct ResultThread do
  project_id :: Int
  org_id :: String
  user_id :: String
  thread_id :: String
end

pub struct ResultBasis do
  registry_epoch :: Int
  deletion_epoch :: Int
end deriving(Row)

pub struct ResultTurn do
  scope :: ChatToolScope
  basis :: ResultBasis
end

pub fn exact_uuid(id :: String) -> Bool do
  Regex.is_match(~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/, id)
end

pub fn result_thread(scope :: ChatToolScope) -> ResultThread do
  ResultThread { project_id: scope.project_id, org_id: scope.org_id,
    user_id: scope.user_id, thread_id: scope.thread_id }
end

pub fn thread_params(thread :: ResultThread) -> List<String> do
  ["#{thread.project_id}", thread.user_id, thread.thread_id]
end

pub fn lock_member(conn :: borrow PgConn, thread :: ResultThread) -> Unit!String do
  if thread.project_id < 1 || thread.project_id > 4294967295 || !exact_uuid(thread.org_id)
    || !exact_uuid(thread.user_id) || !exact_uuid(thread.thread_id) do
    return Err("result_scope_denied")
  end
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true), set_config('bind.user_id', $3, true)",
    [thread.org_id, "#{thread.project_id}", thread.user_id])?
  let rows = Pg.query(conn, "SELECT public.chat_result_lock_membership($1::bigint, $2::uuid) AS allowed",
    ["#{thread.project_id}", thread.user_id])?
  case rows do
    [row] when Map.get(row, "allowed") == "t" -> Ok(())
    _ -> Err("result_scope_denied")
  end
end

fn lock_basis(conn :: borrow PgConn, project :: Int, basis :: ResultBasis) -> Unit!String do
  let rows = Pg.query(conn,
    "SELECT public.dashboard_lock_save_basis($1::bigint, $2::bigint, $3::bigint) AS allowed",
    ["#{project}", "#{basis.registry_epoch}", "#{basis.deletion_epoch}"])?
  case rows do
    [row] when Map.get(row, "allowed") == "t" -> Ok(())
    _ -> Err("result_authority_changed")
  end
end

pub fn current_basis(conn :: borrow PgConn, project :: Int) -> ResultBasis!String do
  let rows = Pg.query(conn, """
    SELECT registry_epoch, deletion_epoch FROM public.dashboard_save_basis($1::bigint)
    WHERE decision = 'exclude_records'
    """, ["#{project}"])?
  case rows do
    [row] ->
      let basis = ResultBasis.from_row(row)?
      lock_basis(conn, project, basis)?
      Ok(basis)
    _ -> Err("result_scope_denied")
  end
end

pub fn load_turn(conn :: borrow PgConn, thread :: ResultThread, turn_id :: String) -> Option<ResultTurn>!String do
  let rows = Pg.query(conn, """
    SELECT cutoff_ns, registry_epoch, deletion_epoch FROM public.chat_result_turns
    WHERE (project_id, user_id, thread_id, turn_id) = ($1::bigint, $2::uuid, $3::uuid, $4::uuid)
    """, thread_params(thread) ++ [turn_id])?
  case rows do
    [row] ->
      let basis = ResultBasis.from_row(row)?
      let cutoff = Option.ok_or(String.to_int(Map.get(row, "cutoff_ns")), "result_store_unavailable")?
      let scope = ChatToolScope {
        project_id: thread.project_id, org_id: thread.org_id, user_id: thread.user_id,
        thread_id: thread.thread_id, turn_id: turn_id, cutoff_ns: cutoff
      }
      Ok(Some(ResultTurn { scope: scope, basis: basis }))
    _ -> Ok(None)
  end
end

pub fn matching_basis(left :: ResultBasis, right :: ResultBasis) -> Bool do
  left.registry_epoch == right.registry_epoch && left.deletion_epoch == right.deletion_epoch
end

pub fn lock_turn(conn :: borrow PgConn, turn :: ResultTurn) -> Unit!String do
  let scope = turn.scope
  let thread = result_thread(scope)
  lock_member(conn, thread)?
  if !exact_uuid(scope.turn_id) do
    return Err("result_scope_denied")
  end
  let saved = Option.ok_or(load_turn(conn, thread, scope.turn_id)?, "result_scope_denied")?
  if scope.cutoff_ns != saved.scope.cutoff_ns || !matching_basis(turn.basis, saved.basis) do
    return Err("result_scope_denied")
  end
  lock_basis(conn, scope.project_id, turn.basis)
end

pub fn durable_result_write(conn :: borrow PgConn) -> Unit!String do
  let _ = Pg.execute(conn, "SET LOCAL synchronous_commit = on", [])?
  Ok(())
end

pub fn result_error(reason :: String) -> String do
  case reason do
    "result_scope_denied" | "result_authority_changed" | "result_call_conflict" -> reason
    "result_publication_conflict" | "result_invalid" | "result_expired" -> reason
    _ -> "result_store_unavailable"
  end
end
