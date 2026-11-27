from ChatToolScope import ChatToolScope, authorize_chat_tool_read
from DeletionJournal import decode_deletion_snapshot
from EventVisibility import EventDeletionJournal
from QueryExecution import QueryScope

pub struct UpdateItemBasis do
  query_scope :: QueryScope
  journal :: EventDeletionJournal
  snapshot :: String
end

fn read_basis(conn :: borrow PgConn, scope :: ChatToolScope, expected_head :: Int) -> QueryScope!String do
  # The editor check locks the membership and project for the duration of this read.
  let _ = Result.map_err(Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", []),
    fn _ -> "update_item_unavailable" end)?
  let authority = Result.map_err(authorize_chat_tool_read(conn, scope), fn _ -> "chat_scope_denied" end)?
  let project = "#{scope.project_id}"
  let allowed = Result.map_err(Pg.query(conn,
    "SELECT public.dashboard_user_can_edit($1::bigint, $2::uuid) AS allowed",
    [project, scope.user_id]), fn _ -> "update_item_unavailable" end)?
  case allowed do
    [row] when Map.get(row, "allowed") == "t" -> ()
    _ -> return Err("update_item_edit_denied")
  end
  let rows = Result.map_err(Pg.query(conn,
    """
    SELECT head.head_revision::text AS head, basis.registry_epoch::text, basis.deletion_epoch::text
    FROM public.dashboard_save_basis($1::bigint) AS basis
    LEFT JOIN public.dashboards AS head ON head.project_id = $1::bigint
    WHERE basis.decision = 'exclude_records'
    """, [project]), fn _ -> "update_item_unavailable" end)?
  let row = case rows do
    [row] -> row
    _ -> return Err("update_item_unavailable")
  end
  let head = Map.get(row, "head")
  if head == "" do return Err("update_item_not_found") end
  if head != "#{expected_head}" do return Err("update_item_stale_head") end
  let registry = Option.ok_or(String.to_int(Map.get(row, "registry_epoch")), "update_item_unavailable")?
  let deletion = Option.ok_or(String.to_int(Map.get(row, "deletion_epoch")), "update_item_unavailable")?
  if registry < 1 || deletion < 0 || deletion != authority.deletion_epoch do
    return Err("update_item_authority_changed")
  end
  Ok(QueryScope { project_id: scope.project_id, registry_snapshot: registry, deletion_epoch: deletion })
end

fn capture(conn :: borrow PgConn, scope :: ChatToolScope, expected_head :: Int) -> UpdateItemBasis!String do
  let basis = read_basis(conn, scope, expected_head)?
  let project = "#{scope.project_id}"
  let journal_rows = Result.map_err(Pg.query(conn,
    "SELECT epoch::text, decision, rec_seqs::text FROM public.deletion_read_snapshot($1::bigint)",
    [project]), fn _ -> "update_item_unavailable" end)?
  let deletion = Result.map_err(decode_deletion_snapshot(journal_rows, scope.project_id),
    fn _ -> "update_item_unavailable" end)?
  if deletion.epoch != basis.deletion_epoch do return Err("update_item_authority_changed") end
  let rows = Result.map_err(Pg.query(conn,
    """
    SELECT CASE WHEN octet_length(raw) <= 1048576 THEN raw END AS snapshot
    FROM (
      SELECT (revision.snapshot || jsonb_build_object('items', (
        SELECT coalesce(jsonb_agg(item.spec - 'validation' ORDER BY item.position), '[]'::jsonb)
        FROM jsonb_array_elements(revision.snapshot->'items') WITH ORDINALITY AS item(spec, position)
      )))::text AS raw
      FROM public.dashboard_revisions AS revision
      WHERE (revision.project_id, revision.revision) = ($1::bigint, $2::bigint)
    ) AS candidate
    """, [project, "#{expected_head}"]), fn _ -> "update_item_unavailable" end)?
  case rows do
    [row] when Map.get(row, "snapshot") != "" ->
      Ok(UpdateItemBasis { query_scope: basis, journal: deletion.journal, snapshot: Map.get(row, "snapshot") })
    [_] -> Err("update_item_snapshot_too_large")
    _ -> Err("update_item_not_found")
  end
end

fn fixed_pg_error(reason :: String) -> String do
  case reason do
    "chat_scope_denied" | "update_item_edit_denied" | "update_item_not_found" -> reason
    "update_item_stale_head" | "update_item_authority_changed" | "update_item_snapshot_too_large" -> reason
    _ -> "update_item_unavailable"
  end
end

pub fn capture_update_item_basis(pool :: PoolHandle, scope :: ChatToolScope, head :: Int) -> UpdateItemBasis!String do
  Result.map_err(Repo.transaction(pool, fn(conn :: borrow PgConn) -> capture(conn, scope, head) end), fixed_pg_error)
end

pub fn recheck_update_item_basis(pool :: PoolHandle, scope :: ChatToolScope, head :: Int, basis :: QueryScope) -> Unit!String do
  let current = Result.map_err(Repo.transaction(pool,
    fn(conn :: borrow PgConn) -> read_basis(conn, scope, head) end), fixed_pg_error)?
  if current.registry_snapshot != basis.registry_snapshot || current.deletion_epoch != basis.deletion_epoch do
    return Err("update_item_authority_changed")
  end
  Ok(())
end
