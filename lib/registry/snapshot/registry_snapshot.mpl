pub struct BundleKey do
  project_id :: Int
  version :: Int
end

pub type BundleRead do
  Empty
  Unchanged(BundleKey)
  Published(BundleKey, String)
end

pub struct ProjectSnapshot do
  project_id :: Int
  as_of_snapshot :: Int
  bundle :: BundleRead
end

struct BundleRow do
  bundle_version :: Option<Int>
  bundle_json :: Option<String>
end deriving(Row)

## A ready project can reuse its resolved bundle until the global clock advances.
## Zero is the cold-cache marker, not a registry pin. The caller must stop new
## claims on a regressed clock and handle historical replay separately.
pub fn needs_refresh(ready_version :: Int, observed_version :: Int) -> Bool do
  ready_version >= 0 && observed_version > ready_version
end

## Only pass a real cache key belonging to the requested project to PostgreSQL.
pub fn usable_cache_key(project_id :: Int, cached_project_id :: Int, cached_version :: Int) -> Bool do
  project_id >= 1 && project_id <= 4294967295 && project_id == cached_project_id && cached_version > 0
end

pub fn current_version(pool :: PoolHandle) -> Int!String do
  let rows = Pool.query(pool,
    "SELECT version FROM public.registry_snapshot_clock WHERE singleton",
    [])?
  case rows do
    [row] ->
      case String.to_int(Map.get(row, "version")) do
        Some(version) -> Ok(version)
        None -> Err("invalid global registry version")
      end
    _ -> Err("global registry clock is unavailable")
  end
end

fn read_bundle(conn :: borrow PgConn,
  project_id :: Int,
  as_of_snapshot :: Int,
  cached_version :: Option<Int>) -> BundleRead!String do
  let project = "#{project_id}"
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", [project])?
  let cached_param = case cached_version do
    Some(version) -> "#{version}"
    None -> ""
  end
  let rows = Pg.query(conn,
    "SELECT bundle_version, bundle_json "
      <> "FROM public.loader_registry_snapshot($1::bigint, $2::bigint, nullif($3, '')::bigint)",
    [project, "#{as_of_snapshot}", cached_param])?
  let row = case rows do
    [row] -> BundleRow.from_row(row)?
    _ -> return Err("invalid registry snapshot response")
  end
  case (row.bundle_version, row.bundle_json) do
    (None, None) -> Ok(Empty)
    (Some(version), Some(content)) ->
      Ok(Published(BundleKey { project_id: project_id, version: version }, content))
    (Some(version), None) when cached_version == Some(version) ->
      Ok(Unchanged(BundleKey { project_id: project_id, version: version }))
    _ -> Err("inconsistent registry snapshot response")
  end
end

## Use the project authenticated at ingest and validated against the segment batch.
pub fn read_at(pool :: PoolHandle,
  project_id :: Int,
  as_of_snapshot :: Int,
  cached :: Option<BundleKey>) -> ProjectSnapshot!String do
  let cached_version = case cached do
    Some(key) when usable_cache_key(project_id, key.project_id, key.version) -> Some(key.version)
    _ -> None
  end
  let bundle = Repo.transaction(pool,
    fn(conn :: borrow PgConn) -> read_bundle(conn, project_id, as_of_snapshot, cached_version) end)?
  Ok(ProjectSnapshot { project_id: project_id, as_of_snapshot: as_of_snapshot, bundle: bundle })
end
