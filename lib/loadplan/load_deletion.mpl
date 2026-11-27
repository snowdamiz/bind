struct ExcludedIdentity do
  project_id :: Int
  rec_seq :: String
end deriving(Row)

pub struct DeletionMask do
  projects :: Set<Int>
  records :: Set<String>
end

pub fn lock_deletion_mask(conn :: borrow PgConn,
  shard :: Int,
  epoch :: Int,
  first :: Int) -> DeletionMask!String do
  let data = Pg.query(conn,
    "SELECT project::bigint AS project_id, coalesce(seq, '') AS rec_seq "
      <> "FROM jsonb_each(public.loader_lock_unit_deletion_mask($1::integer, $2::bigint, $3::bigint)) "
      <> "AS scope(project, excluded) LEFT JOIN LATERAL "
      <> "jsonb_object_keys(CASE WHEN excluded = 'true'::jsonb THEN '{}'::jsonb ELSE excluded END) AS ids(seq) ON true",
    ["#{shard}", "#{epoch}", "#{first}"])?
  let rows = for row in data do
    ExcludedIdentity.from_row(row)?
  end
  let projects = Set.from_list(List.map(List.filter(rows, fn row -> row.rec_seq == "" end),
    fn row -> row.project_id end))
  let records = Set.from_list(List.map(List.filter(rows, fn row -> row.rec_seq != "" end),
    fn row -> "#{row.project_id}:#{row.rec_seq}" end))
  Ok(DeletionMask { projects: projects, records: records })
end

pub fn record_excluded(mask :: DeletionMask, project :: Int, seq :: String) -> Bool do
  Set.contains(mask.projects, project) || Set.contains(mask.records, "#{project}:#{seq}")
end
