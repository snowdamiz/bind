from ActionDraft import ActionDraft
from Chat.Confirmation.Alert import validate_chat_alert
from Chat.Confirmation.Dashboard import rebuild_save, rebuild_update
from ChatActions import (
  ActionPublication, ChatDashboardPublication, PendingAction, PreparedAction, ThreadActionReceipt,
  confirm_thread_action, prepare_action
)
from ChatToolScope import authorize_chat_tool_read
from DashboardLiveValidation import dashboard_save_dependencies
from DashboardSave import DashboardSaveActor, DashboardSaveRequest, validate_dashboard_save
from DashboardValidation import DashboardRefreshBudget
from DeletionJournal import DeletionDecision, decode_deletion_snapshot
from QueryExecution import QueryExecutor, QueryScope
from ResultAuthority import ResultThread, ResultTurn
from SaveItem import read_chat_dashboard_snapshot

fn read_basis(conn :: borrow PgConn, turn :: ResultTurn) -> DeletionDecision!String do
  let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
  let scope = turn.scope
  let authority = Result.map_err(authorize_chat_tool_read(conn, scope), fn _ -> "action_scope_denied" end)?
  let rows = Pg.query(conn, """
    SELECT journal.epoch, journal.decision, journal.rec_seqs
    FROM public.dashboard_save_basis($1::bigint) AS basis
    CROSS JOIN public.deletion_read_snapshot($1::bigint) AS journal
    WHERE basis.registry_epoch = $2::bigint AND basis.deletion_epoch = journal.epoch
      AND journal.epoch = $3::bigint AND journal.decision = 'exclude_records'
    """, ["#{scope.project_id}", "#{turn.basis.registry_epoch}", "#{turn.basis.deletion_epoch}"])?
  if rows == [] || authority.deletion_epoch != turn.basis.deletion_epoch do
    return Err("action_authority_changed")
  end
  decode_deletion_snapshot(rows, scope.project_id)
end

fn read_dashboard(conn :: borrow PgConn, turn :: ResultTurn, base :: Option<Int>) -> String!String do
  let scope = turn.scope
  let rows = Pg.query(conn, "SELECT head_revision FROM public.dashboards WHERE project_id = $1::bigint",
    ["#{scope.project_id}"])?
  let head = case rows do
    [] -> ""
    [row] -> Map.get(row, "head_revision")
    _ -> return Err("action_validation_unavailable")
  end
  let expected = Option.unwrap_or(Option.map(base, fn revision -> "#{revision}" end), "")
  if head != expected do return Err("action_base_changed") end
  read_chat_dashboard_snapshot(conn, scope, base)
end

fn read_error(reason :: String) -> String do
  case reason do
    "action_scope_denied" | "action_authority_changed" | "action_base_changed" -> reason
    "save_item_too_large" -> "action_validation_shape"
    _ -> "action_validation_unavailable"
  end
end

fn save_error(reason :: String) -> String do
  let stages = ["shape", "references", "compilation", "execution", "health", "budget"]
  case List.find(stages, fn stage -> String.starts_with(reason, "dashboard_validation_#{stage} ") end) do
    Some(stage) -> "action_validation_#{stage}"
    None -> "action_validation_unavailable"
  end
end

fn validate_dashboard(pool :: PoolHandle, executor :: Option<QueryExecutor>, pending :: PendingAction,
  query_scope :: QueryScope, now_ns :: Int, base :: Option<Int>,
  rebuild :: Fun(String) -> ChatDashboardPublication!String) -> ActionPublication!String do
  let turn = pending.turn
  let loaded = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let deletion = read_basis(conn, turn)?
    let snapshot = read_dashboard(conn, turn, base)?
    Ok((deletion, snapshot))
  end)
  let (deletion, current) = Result.map_err(loaded, read_error)?
  let publication = rebuild(current)?
  let request = DashboardSaveRequest {
    project_id: query_scope.project_id, expected_head: base, snapshot: publication.snapshot,
    author: DashboardSaveActor.Chat, actor_id: pending.stamp.action_id, trigger: "chat_confirmation",
    summary: publication.summary, suggested: 0
  }
  let refresh = DashboardRefreshBudget { interval_ms: 30000, query_ms: 1000 }
  let deps = dashboard_save_dependencies(pool, turn.scope.org_id, deletion.journal, query_scope, executor)
  let snapshot = Result.map_err(validate_dashboard_save(request, now_ns, refresh, deps), save_error)?
  if Bytes.length(Bytes.from_utf8(snapshot)) > 1048576 do return Err("action_validation_shape") end
  Ok(PublishDashboard(%{publication | snapshot: snapshot}))
end

fn publication(pool :: PoolHandle, executor :: Option<QueryExecutor>,
  pending :: PendingAction) -> ActionPublication!String do
  let turn = pending.turn
  let scope = QueryScope { project_id: turn.scope.project_id,
    registry_snapshot: turn.basis.registry_epoch, deletion_epoch: turn.basis.deletion_epoch }
  let now_ns = DateTime.to_unix_ms(DateTime.utc_now()) * 1_000_000
  case pending.draft do
    ActionDraft.SaveItem(base, id, stored) ->
      validate_dashboard(pool, executor, pending, scope, now_ns, base,
        fn current -> rebuild_save(current, stored, id) end)
    ActionDraft.UpdateItem(base, id, stored) ->
      validate_dashboard(pool, executor, pending, scope, now_ns, Some(base),
        fn current -> rebuild_update(current, stored, id) end)
    ActionDraft.CreateAlert(id, policy) ->
      let _ = Result.map_err(Repo.transaction(pool, fn(conn :: borrow PgConn) -> read_basis(conn, turn) end), read_error)?
      let validation = validate_chat_alert(pool, executor, turn.scope.org_id, scope, id, policy, now_ns)?
      Ok(PublishAlert(validation))
  end
end

## Pass the pending value returned by read_action. The store publishes the
## prepared value and checks authority, stamp and head in its own transaction.
pub fn prepare_chat_confirmation(pool :: PoolHandle, executor :: Option<QueryExecutor>,
  pending :: PendingAction) -> PreparedAction!String do
  prepare_action(pending, fn stored -> publication(pool, executor, stored) end)
end

## Pass the thread from the authenticated connection and the action ID from the developer.
pub fn confirm_chat_action(pool :: PoolHandle, session_token :: String, thread :: ResultThread,
  action_id :: String, executor :: Option<QueryExecutor>) -> ThreadActionReceipt!String do
  confirm_thread_action(pool, session_token, thread, action_id, fn stored -> publication(pool, executor, stored) end)
end
