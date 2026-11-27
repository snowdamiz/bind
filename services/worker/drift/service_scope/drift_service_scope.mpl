from CheckoutPath import retained_path, valid_relative_path
from DriftGithub import DriftFile, DriftFileStatus, DriftPullFence, DriftSnapshot
from DriftPairing import MappedFile
from IncrementalCheckout import RepositoryScope
from PathGlobs import valid_repo_path
from ServicePaths import ServiceMapping, ServiceScope, compile_scope, path_in_scope

pub struct DriftServiceRequest do
  org_id :: String
  project_id :: Int
  repository :: RepositoryScope
end

pub struct DriftServiceFiles do
  service_id :: String
  files :: List<MappedFile>
end

pub struct DriftScopedPull do
  request :: DriftServiceRequest
  fence :: DriftPullFence
  merge_base_sha :: Option<String>
  deletion_epoch :: Int
  services :: List<DriftServiceFiles>
end

pub type DriftServiceRead do
  DriftServiceScoped(DriftScopedPull)
  DriftServiceUnverified
end

struct SourceChange do
  base_path :: Option<String>
  head_path :: Option<String>
  ambiguous :: Bool
end

fn valid_sha(sha :: String) -> Bool do
  Regex.is_match(~r/\A[0-9a-f]{40}\z/, sha) && sha != "0000000000000000000000000000000000000000"
end

fn validate_snapshot(request :: DriftServiceRequest, snapshot :: DriftSnapshot) -> Unit!String do
  let fence = snapshot.fence
  let base = fence.base
  let head = fence.head
  let pull = fence.pull
  let origin = request.repository
  let pull_origin = pull.repository
  let valid_head_repo = Option.unwrap_or(head.repository_id, 1) > 0
  let valid_merge_base = case snapshot.merge_base_sha do
    Some(sha) -> valid_sha(sha)
    None -> true
  end
  if request.org_id == "" || request.project_id <= 0
    || origin.installation_id <= 0 || origin.repository_id <= 0
    || pull_origin.installation_id != origin.installation_id
    || pull_origin.repository_id != origin.repository_id
    || base.repository_id != Some(origin.repository_id)
    || pull.number <= 0 || !valid_head_repo || !valid_merge_base
    || !valid_sha(base.sha) || !valid_sha(head.sha)
    || pull.expected_head != Some(head.sha) do
    return Err("invalid drift service scope identity")
  end
  let count = List.length(snapshot.files)
  if count > 3000 || fence.changed_files != count do
    return Err("invalid drift service scope file count")
  end
  let names = List.map(snapshot.files, fn file -> file.filename end)
  if Set.size(Set.from_list(names)) != count do
    return Err("duplicate drift service scope filename")
  end
  Ok(())
end

fn current_authority(conn :: borrow PgConn, request :: DriftServiceRequest) -> Option<Int>!String do
  let rows = Pg.query(conn,
    """
    SELECT authority.epoch::text AS epoch FROM public.project_repositories repo
    CROSS JOIN public.deletion_read_snapshot($1::bigint) authority
    WHERE (repo.project_id, repo.repo_id) = ($1::bigint, $2::bigint)
      AND authority.decision = 'exclude_records'
      AND row_security_active('public.project_repositories'::regclass)
      AND row_security_active('public.services'::regclass)
    """,
    ["#{request.project_id}", "#{request.repository.repository_id}"])?
  case rows do
    [] -> Ok(None)
    [row] ->
      case String.to_int(Map.get(row, "epoch")) do
        Some(epoch) when epoch >= 0 -> Ok(Some(epoch))
        _ -> Err("invalid drift service scope deletion epoch")
      end
    _ -> Err("invalid drift service scope authority")
  end
end

fn string_array(value :: Json) -> List<String>!String do
  let entries = for index in 0..Json.array_length(value)? do
    Json.as_string(Json.array_get(value, index)?)?
  end
  Ok(entries)
end

fn applied_mappings(conn :: borrow PgConn, request :: DriftServiceRequest,
  epoch :: Int) -> Option<List<ServiceMapping>>!String do
  let rows = Pg.query(conn,
    """
    WITH authorized AS MATERIALIZED (
      SELECT repo.project_id, repo.repo_id FROM public.project_repositories repo
      CROSS JOIN public.deletion_read_snapshot($1::bigint) authority
      WHERE (repo.project_id, repo.repo_id) = ($1::bigint, $2::bigint)
        AND authority.epoch = $3::bigint AND authority.decision = 'exclude_records'
        AND row_security_active('public.project_repositories'::regclass)
        AND row_security_active('public.services'::regclass)
    ), mappings AS MATERIALIZED (
      SELECT service_id, include_globs, exclude_globs
      FROM authorized JOIN public.services USING (project_id, repo_id)
      ORDER BY service_id LIMIT 513
    ), bounds AS (
      SELECT count(*) <= 512 AND coalesce(sum(CASE
        WHEN cardinality(include_globs)::bigint + cardinality(exclude_globs) > 512 THEN 1048577
        ELSE octet_length(service_id)::bigint + octet_length(include_globs::text) + octet_length(exclude_globs::text)
        END), 0) <= 1048576 AS fits FROM mappings
    ), payload AS (
      SELECT coalesce(jsonb_agg(to_jsonb(mappings) ORDER BY service_id), '[]'::jsonb)::text AS body
      FROM mappings WHERE (SELECT fits FROM bounds)
    )
    SELECT bounds.fits AND octet_length(body) <= 1048576 AS fits,
      CASE WHEN octet_length(body) <= 1048576 THEN body ELSE '[]' END AS body
    FROM authorized CROSS JOIN bounds CROSS JOIN payload
    """,
    ["#{request.project_id}", "#{request.repository.repository_id}", "#{epoch}"])?
  let body = case rows do
    [] -> return Ok(None)
    [row] when Map.get(row, "fits") == "t" -> Json.parse(Map.get(row, "body"))?
    [_] -> return Err("drift service mappings exceed the input limit")
    _ -> return Err("invalid drift service mappings response")
  end
  let mappings = for index in 0..Json.array_length(body)? do
    let row = Json.array_get(body, index)?
    ServiceMapping {
      service_id: Json.as_string(Json.object_get(row, "service_id")?)?,
      include_globs: string_array(Json.object_get(row, "include_globs")?)?,
      exclude_globs: string_array(Json.object_get(row, "exclude_globs")?)?
    }
  end
  Ok(Some(mappings))
end

fn source_path(path :: String) -> Option<String>!String do
  if !valid_relative_path(path) do
    return Err("invalid drift changed path")
  end
  if !retained_path(path) || !Regex.is_match(~r/[^\/]+\.(?:ts|tsx|mts|cts|js|jsx|mjs|cjs|swift)\z/, path) do
    return Ok(None)
  end
  if !valid_repo_path(path) do
    return Err("drift source path exceeds the service glob path limit")
  end
  Ok(Some(path))
end

fn source_change(file :: DriftFile) -> Option<SourceChange>!String do
  let current = source_path(file.filename)?
  let change = case (file.status, file.previous_filename) do
    (DriftFileStatus.Renamed, Some(previous)) when previous != file.filename ->
      SourceChange { base_path: source_path(previous)?, head_path: current, ambiguous: false }
    (DriftFileStatus.Copied, _) | (DriftFileStatus.Added, None) ->
      SourceChange { base_path: None, head_path: current, ambiguous: false }
    (DriftFileStatus.Removed, None) -> SourceChange { base_path: current, head_path: None, ambiguous: false }
    (DriftFileStatus.Modified, None) -> SourceChange { base_path: current, head_path: current, ambiguous: false }
    (DriftFileStatus.Changed | DriftFileStatus.Unchanged, None) ->
      SourceChange { base_path: current, head_path: current, ambiguous: true }
    _ -> return Err("invalid drift changed-file history")
  end
  if change.base_path == None && change.head_path == None do
    Ok(None)
  else
    Ok(Some(change))
  end
end

fn compare_files(left :: DriftFile, right :: DriftFile) -> Int do
  if left.filename < right.filename do -1 else if left.filename == right.filename do 0 else 1 end
end

fn scoped_path(scope :: ServiceScope, path :: Option<String>) -> Option<String> do
  case path do
    Some(value) when path_in_scope(scope, value) -> path
    _ -> None
  end
end

fn present<T>(value :: Option<T>) -> List<T> do
  case value do
    Some(item) -> [item]
    None -> []
  end
end

fn map_file(scope :: ServiceScope, change :: SourceChange) -> Option<MappedFile>!String do
  let base = scoped_path(scope, change.base_path)
  let head = scoped_path(scope, change.head_path)
  case (base, head) do
    (None, None) -> Ok(None)
    _ when change.ambiguous -> Err("unsupported GitHub status for a mapped drift source file")
    (Some(from), Some(to)) when from == to -> Ok(Some(MappedFile.Modified(to)))
    (Some(from), Some(to)) -> Ok(Some(MappedFile.Renamed(from, to)))
    (Some(from), None) -> Ok(Some(MappedFile.Removed(from)))
    (None, Some(to)) -> Ok(Some(MappedFile.Added(to)))
  end
end

fn map_services(mappings :: List<(String, ServiceScope)>, changes :: List<SourceChange>,
  remaining :: Int, acc :: List<DriftServiceFiles>) -> List<DriftServiceFiles>!String do
  case mappings do
    [] -> Ok(List.reverse(acc))
    (service_id, scope) :: rest ->
      let candidates = for change in changes do
        map_file(scope, change)?
      end
      let files = List.flat_map(candidates, present)
      let count = List.length(files)
      if count > remaining do
        return Err("drift service files exceed the assignment limit")
      end
      let next = if count == 0 do acc else [DriftServiceFiles { service_id: service_id, files: files }] ++ acc end
      map_services(rest, changes, remaining - count, next)
  end
end

fn resolve_files(mappings :: List<ServiceMapping>, files :: List<DriftFile>) -> List<DriftServiceFiles>!String do
  if List.length(mappings) == 0 do
    return Ok([])
  end
  let scopes = for mapping in mappings do
    (mapping.service_id, compile_scope(Some(mapping))?)
  end
  let candidates = for file in List.sort(files, compare_files) do
    source_change(file)?
  end
  let changes = List.flat_map(candidates, present)
  let base_paths = List.flat_map(changes, fn change -> present(change.base_path) end)
  if Set.size(Set.from_list(base_paths)) != List.length(base_paths) do
    return Err("duplicate drift base source path")
  end
  let glob_count = List.reduce(mappings, 0,
    fn count, mapping -> count + List.length(mapping.include_globs) + List.length(mapping.exclude_globs) end)
  if List.length(changes) * glob_count > 1536000 do
    return Err("drift service matching exceeds the work limit")
  end
  map_services(scopes, changes, 12000, [])
end

## Supply the admitted repository grant and the current snapshot from DriftGithub.
pub fn read_drift_service_scope(pool :: PoolHandle, request :: DriftServiceRequest,
  snapshot :: DriftSnapshot) -> DriftServiceRead!String do
  validate_snapshot(request, snapshot)?
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED, READ ONLY", [])?
    let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '2000ms'", [])?
    let _ = Pg.query(conn, "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
      [request.org_id, "#{request.project_id}"])?
    case current_authority(conn, request)? do
      None -> Ok(DriftServiceUnverified)
      Some(epoch) ->
        let mappings = case applied_mappings(conn, request, epoch)? do
          None -> return Ok(DriftServiceUnverified)
          Some(value) -> value
        end
        let services = resolve_files(mappings, snapshot.files)?
        if current_authority(conn, request)? != Some(epoch) do
          return Ok(DriftServiceUnverified)
        end
        Ok(DriftServiceScoped(DriftScopedPull {
          request: request, fence: snapshot.fence, merge_base_sha: snapshot.merge_base_sha,
          deletion_epoch: epoch, services: services
        }))
    end
  end)
end
