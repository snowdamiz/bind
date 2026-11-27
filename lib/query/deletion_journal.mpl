from EventVisibility import EventDeletionJournal, EventDeletions

pub struct DeletionDecision do
  journal :: EventDeletionJournal
  epoch :: Int
end

fn record_exclusions(value :: String) -> EventDeletions!String do
  let array = Json.parse(value)?
  let count = Json.array_length(array)?
  if count > 1024 do
    return Err("deletion journal exceeds 1024 record identities")
  end
  let records = for index in 0..count do
    let item = Json.array_get(array, index)?
    U64.parse(Json.as_string(item)?)?
  end
  Ok(EventDeletions.ExcludeRecords(records))
end

pub fn decode_deletion_snapshot(rows :: List<Map<String, String>>, project_id :: Int) -> DeletionDecision!String do
  case rows do
    [row] ->
      let epoch = case String.to_int(Map.get(row, "epoch")) do
        Some(value) when value >= 0 -> value
        _ -> return Err("deletion journal returned an invalid epoch")
      end
      let deletions = case Map.get(row, "decision") do
        "project_deleted" -> EventDeletions.ProjectDeleted
        "exclude_records" -> record_exclusions(Map.get(row, "rec_seqs"))?
        "pending" -> return Err("project deletion resolution is pending")
        _ -> return Err("deletion journal returned an invalid decision")
      end
      Ok(DeletionDecision {
        journal: EventDeletionJournal { project_id: project_id, deletions: deletions },
        epoch: epoch
      })
    _ -> Err("deletion journal is unavailable for the authorized project")
  end
end

fn read_deletion_decision(conn :: borrow PgConn,
  org_id :: String,
  project_id :: Int) -> DeletionDecision!String do
  let project = "#{project_id}"
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
    [org_id, project])?
  let rows = Pg.query(conn,
    "SELECT epoch::text, decision, rec_seqs::text FROM public.deletion_read_snapshot($1::bigint)",
    [project])?
  decode_deletion_snapshot(rows, project_id)
end

## Pass the project and organization from authorization. An unavailable or
## pending journal must stop the read or write, including on a cache hit.
pub fn read_project_deletions(pool :: PoolHandle,
  org_id :: String,
  project_id :: Int) -> DeletionDecision!String do
  if project_id < 1 || project_id > 4294967295 do
    return Err("deletion journal requires a positive UInt32 project")
  end
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) -> read_deletion_decision(conn, org_id, project_id) end)
end
