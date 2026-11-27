pub struct DriftIndexRequest do
  org_id :: String
  project_id :: Int
  repo_id :: Int
  commit_sha :: String
  extractor_version :: Int
  deletion_epoch :: Int
  paths :: List<String>
end

pub struct IndexedDriftFile do
  path :: String
  blob_sha :: String
  language :: String
  callsites :: Json
end

pub type DriftIndexFile do
  IndexedDriftPath(IndexedDriftFile)
  UnindexedDriftPath(String)
end

pub type DriftIndexRead do
  DriftIndexFiles(List<DriftIndexFile>)
  DriftIndexManifestMissing
  DriftIndexUnverified
  DriftIndexTooLarge
end

fn current_authority(conn :: borrow PgConn, request :: DriftIndexRequest) -> Bool!String do
  let rows = Pg.query(conn,
    """
    SELECT 1 FROM public.project_repositories repo
    CROSS JOIN public.deletion_read_snapshot($1::bigint) authority
    WHERE (repo.project_id, repo.repo_id) = ($1::bigint, $2::bigint)
      AND authority.epoch = $3::bigint AND authority.decision = 'exclude_records'
      AND row_security_active('public.project_repositories'::regclass)
    """,
    ["#{request.project_id}", "#{request.repo_id}", "#{request.deletion_epoch}"])?
  Ok(List.length(rows) == 1)
end

fn read_manifest(conn :: borrow PgConn,
  request :: DriftIndexRequest,
  paths :: String) -> Map<String, String>!String do
  let rows = Pg.query(conn,
    """
    WITH manifest AS MATERIALIZED (
      SELECT snapshot.* FROM public.repo_snapshots snapshot
      CROSS JOIN public.deletion_read_snapshot($1::bigint) authority
      WHERE (snapshot.project_id, snapshot.repo_id, snapshot.commit_sha, snapshot.extractor_version) =
        ($1::bigint, $2::bigint, $3::public.repo_git_sha, $4::integer)
        AND authority.epoch = $6::bigint AND authority.decision = 'exclude_records'
        AND row_security_active('public.repo_snapshots'::regclass)
        AND row_security_active('public.repo_file_indexes'::regclass)
        AND row_security_active('public.callsites'::regclass)
    ), requested AS MATERIALIZED (
      SELECT path::public.repo_relative_path, position
      FROM jsonb_array_elements_text($5::jsonb) WITH ORDINALITY AS input(path, position)
    ), files AS MATERIALIZED (
      SELECT file.project_id, file.repo_id, file.id, file.path, file.blob_sha, file.language
      FROM manifest snapshot
      CROSS JOIN LATERAL unnest(snapshot.file_index_ids) AS member(id)
      JOIN public.repo_file_indexes file
        ON (file.project_id, file.repo_id, file.id, file.extractor_version) =
           (snapshot.project_id, snapshot.repo_id, member.id, snapshot.extractor_version)
      JOIN requested ON requested.path = file.path
    ), sites AS MATERIALIZED (
      SELECT file.id AS file_id, site.site_id,
        (to_jsonb(site) - 'project_id' - 'repo_id' - 'file_index_id') ||
        jsonb_build_object('site_id', site.site_id::text, 'skeleton_hash', site.skeleton_hash::text,
                           'variant_of', site.variant_of::text) AS body
      FROM files file
      JOIN public.callsites site
        ON (site.project_id, site.repo_id, site.file_index_id) = (file.project_id, file.repo_id, file.id)
      LIMIT 1025
    ), size AS (
      SELECT count(*) <= 1024 AND coalesce(sum(octet_length(body::text)), 0) <= 786432 AS fits FROM sites
    ), payload AS (
      SELECT jsonb_agg(jsonb_build_object(
        'path', requested.path, 'indexed', file.id IS NOT NULL, 'blob_sha', file.blob_sha,
        'language', file.language, 'callsites', coalesce(grouped.callsites, '[]'::jsonb)
      ) ORDER BY requested.position)::text AS body
      FROM requested
      LEFT JOIN files file USING (path)
      LEFT JOIN (
        SELECT file_id, jsonb_agg(body ORDER BY site_id) AS callsites FROM sites GROUP BY file_id
      ) grouped ON grouped.file_id = file.id
      WHERE (SELECT fits FROM size)
    )
    SELECT CASE
        WHEN NOT EXISTS (SELECT FROM manifest) THEN 'missing'
        WHEN NOT (SELECT fits FROM size) OR coalesce(octet_length(payload.body), 0) > 1048576 THEN 'too_large'
        ELSE 'read' END AS status,
      CASE WHEN octet_length(payload.body) <= 1048576 THEN payload.body ELSE '[]' END AS body
    FROM payload
    """,
    [
      "#{request.project_id}",
      "#{request.repo_id}",
      request.commit_sha,
      "#{request.extractor_version}",
      paths,
      "#{request.deletion_epoch}"
    ])?
  case rows do
    [row] -> Ok(row)
    _ -> Err("invalid drift index response")
  end
end

fn decode_indexed_file(entry :: Json, expected_path :: String) -> DriftIndexFile!String do
  let path = Json.as_string(Json.object_get(entry, "path")?)?
  if path != expected_path do
    return Err("drift index returned an unexpected path")
  end
  case Json.as_bool(Json.object_get(entry, "indexed")?)? do
    false -> Ok(UnindexedDriftPath(path))
    true ->
      let blob_sha = Json.as_string(Json.object_get(entry, "blob_sha")?)?
      let language = Json.as_string(Json.object_get(entry, "language")?)?
      let callsites = Json.object_get(entry, "callsites")?
      Ok(IndexedDriftPath(IndexedDriftFile {
        path: path,
        blob_sha: blob_sha,
        language: language,
        callsites: callsites
      }))
  end
end

fn decode_index_read(row :: Map<String, String>, paths :: List<String>) -> DriftIndexRead!String do
  case Map.get(row, "status") do
    "missing" -> Ok(DriftIndexManifestMissing)
    "too_large" -> Ok(DriftIndexTooLarge)
    "read" ->
      let entries = Json.parse(Map.get(row, "body"))?
      if Json.array_length(entries)? != List.length(paths) do
        return Err("invalid drift index path count")
      end
      let files = for index in 0..List.length(paths) do
        decode_indexed_file(Json.array_get(entries, index)?, List.nth(paths, index))?
      end
      Ok(DriftIndexFiles(files))
    _ -> Err("invalid drift index read status")
  end
end

## The worker supplies the authorized project, repository and current deletion epoch.
pub fn read_drift_index(pool :: PoolHandle,
  request :: DriftIndexRequest) -> DriftIndexRead!String do
  let path_count = List.length(request.paths)
  if request.project_id <= 0
    || request.repo_id <= 0
    || request.deletion_epoch < 0
    || request.extractor_version <= 0
    || request.extractor_version > 2147483647
    || !Regex.is_match(~r/\A[0-9a-f]{40}\z/, request.commit_sha)
    || path_count == 0
    || path_count > 64
    || Set.size(Set.from_list(request.paths)) != path_count
    || List.any(request.paths,
      fn path -> path == "" || Bytes.length(Bytes.from_utf8(path)) > 4096 end) do
    return Err("invalid drift index request")
  end
  let paths = "[#{String.join(List.map(request.paths, Json.encode_string), ",")}]"
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED, READ ONLY", [])?
      let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '2000ms'", [])?
      let _ = Pg.query(conn,
        "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
        [request.org_id, "#{request.project_id}"])?
      if !current_authority(conn, request)? do
        return Ok(DriftIndexUnverified)
      end
      let row = read_manifest(conn, request, paths)?
      if !current_authority(conn, request)? do
        return Ok(DriftIndexUnverified)
      end
      decode_index_read(row, request.paths)
    end)
end
