from ChatToolScope import ChatToolScope, authorize_chat_tool_read
from DeletionJournal import DeletionDecision, decode_deletion_snapshot

pub struct RunQueryBasis do
  registry_epoch :: Int
  deletion_epoch :: Int
end

## Call inside a read-only transaction before reading catalog or deletion data.
pub fn read_query_basis(conn :: borrow PgConn, scope :: ChatToolScope) -> RunQueryBasis!String do
  let authority = authorize_chat_tool_read(conn, scope)?
  let rows = Pg.query(conn, """
    SELECT registry_epoch::text FROM public.dashboard_save_basis($1::bigint)
    WHERE deletion_epoch = $2::bigint AND decision = 'exclude_records'
    """, ["#{scope.project_id}", "#{authority.deletion_epoch}"])?
  case rows do
    [row] ->
      let epoch = Option.ok_or(String.to_int(Map.get(row, "registry_epoch")), "query_scope_denied")?
      if epoch < 1 do
        return Err("query_scope_denied")
      end
      Ok(RunQueryBasis { registry_epoch: epoch, deletion_epoch: authority.deletion_epoch })
    _ -> Err("query_scope_denied")
  end
end

pub fn require_query_basis(conn :: borrow PgConn, scope :: ChatToolScope, basis :: RunQueryBasis) -> Unit!String do
  let current = read_query_basis(conn, scope)?
  if basis.registry_epoch != current.registry_epoch || basis.deletion_epoch != current.deletion_epoch do
    return Err("query_scope_denied")
  end
  Ok(())
end

pub fn begin_query_read(conn :: borrow PgConn) -> Unit!String do
  let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])?
  Ok(())
end

pub fn initial_query_basis(pool :: PoolHandle, scope :: ChatToolScope) -> (RunQueryBasis, DeletionDecision)!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    begin_query_read(conn)?
    let basis = read_query_basis(conn, scope)?
    let rows = Pg.query(conn, """
      SELECT epoch::text, decision, rec_seqs::text FROM public.deletion_read_snapshot($1::bigint)
      WHERE epoch = $2::bigint AND decision = 'exclude_records'
      """, ["#{scope.project_id}", "#{basis.deletion_epoch}"])?
    let deletion = decode_deletion_snapshot(rows, scope.project_id)?
    Ok((basis, deletion))
  end)
end

pub fn verify_query_basis(pool :: PoolHandle, scope :: ChatToolScope, basis :: RunQueryBasis) -> Unit!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    begin_query_read(conn)?
    require_query_basis(conn, scope, basis)
  end)
end
