from Record import RawRecord

# Trusted repository evidence, supplied only by an admitted repository reader
# or a normalized job reading current provider state. This is not SDK input.
pub struct RepositoryCommit do
  project_id :: Int
  repo_id :: Int
  commit_sha :: String
end

pub struct PushCommit do
  service_name :: String
  commit :: RepositoryCommit
end

# release is the exact independently known release value (the commit SHA
# when only the SHA is known). Neither the environment nor ref is a label.
pub struct DeploymentRelease do
  service_name :: String
  release :: String
  commit :: RepositoryCommit
end

pub type ReleaseResolution do
  Unknown
  Stale
  Exact(RepositoryCommit)
end

struct ReleaseRow do
  repo_id :: Option<Int>
  commit_sha :: Option<String>
end deriving(Row)

# A canonical full SHA is a candidate for an exact lookup, not evidence
# that the commit exists in the linked repository. Zero is a deleted ref.
pub fn commit_release_candidate(release :: String) -> Bool do
  Regex.is_match(~r/\A[0-9a-f]{40}\z/, release)
    && release != "0000000000000000000000000000000000000000"
end

fn scope(conn :: borrow PgConn, project_id :: Int) -> Unit!String do
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{project_id}"])?
  Ok(())
end

fn read_mapping(conn :: borrow PgConn, project_id :: Int,
  service_name :: String, release :: String) -> ReleaseResolution!String do
  let rows = Pg.query(conn,
    "SELECT repo_id, commit_sha FROM public.releases "
      <> "WHERE project_id = $1::bigint AND service_id = $2 AND release = $3",
    ["#{project_id}", service_name, release])?
  case rows do
    [] -> Ok(Unknown)
    [row] ->
      let stored = ReleaseRow.from_row(row)?
      case (stored.repo_id, stored.commit_sha) do
        (None, None) -> Ok(Stale)
        (Some(repo), Some(sha)) ->
          Ok(Exact(RepositoryCommit {project_id: project_id, repo_id: repo, commit_sha: sha}))
        _ -> Err("inconsistent release mapping")
      end
    _ -> Err("non-unique release mapping")
  end
end

# Retrying an event never updates an exact mapping or a stale tombstone.
# The separate read sees the committed winner of ON CONFLICT DO NOTHING.
fn record_event(pool :: PoolHandle, service_name :: String, release :: String,
  commit :: RepositoryCommit) -> ReleaseResolution!String do
  if !commit_release_candidate(commit.commit_sha) do
    return Err("expected a canonical commit SHA")
  end
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scope(conn, commit.project_id)?
    let _ = Pg.execute(conn,
      "INSERT INTO public.releases (project_id, service_id, release, repo_id, commit_sha) "
        <> "SELECT s.project_id, s.service_id, $3, s.repo_id, $5::public.repo_git_sha "
        <> "FROM public.services s JOIN public.project_repositories r USING (project_id, repo_id) "
        <> "WHERE s.project_id = $1::bigint AND s.service_id = $2 AND s.repo_id = $4::bigint "
        <> "ON CONFLICT (project_id, service_id, release) DO NOTHING",
      ["#{commit.project_id}", service_name, release, "#{commit.repo_id}", commit.commit_sha])?
    let result = read_mapping(conn, commit.project_id, service_name, release)?
    case result do
      Exact(stored) ->
        if stored.repo_id == commit.repo_id && stored.commit_sha == commit.commit_sha do
          Ok(result)
        else
          Err("release already maps to a different commit")
        end
      _ -> Ok(result)
    end
  end)
end

pub fn record_push(pool :: PoolHandle, event :: PushCommit) -> ReleaseResolution!String do
  record_event(pool, event.service_name, event.commit.commit_sha, event.commit)
end

pub fn record_deployment(pool :: PoolHandle, event :: DeploymentRelease) -> ReleaseResolution!String do
  record_event(pool, event.service_name, event.release, event.commit)
end

# Existing exact history takes precedence even for a non-SHA version value.
# A new SDK mapping needs either an indexed manifest or independent evidence
# of the precise commit in the record's currently linked repository.
pub fn record_sdk(pool :: PoolHandle, record :: RawRecord,
  confirmed :: Option<RepositoryCommit>) -> ReleaseResolution!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scope(conn, record.project_id)?
    let existing = read_mapping(conn, record.project_id, record.service_name, record.release)?
    case existing do
      Unknown ->
        if !commit_release_candidate(record.release) do
          return Ok(Unknown)
        end
        let (project, repo, sha) = case confirmed do
          Some(commit) -> ("#{commit.project_id}", "#{commit.repo_id}", commit.commit_sha)
          None -> ("", "", "")
        end
        let _ = Pg.execute(conn,
          "INSERT INTO public.releases (project_id, service_id, release, repo_id, commit_sha) "
            <> "SELECT s.project_id, s.service_id, $3::text, s.repo_id, $3::public.repo_git_sha "
            <> "FROM public.services s JOIN public.project_repositories r USING (project_id, repo_id) "
            <> "WHERE s.project_id = $1::bigint AND s.service_id = $2 "
            <> "AND (EXISTS (SELECT 1 FROM public.repo_snapshots m "
            <> "WHERE m.project_id = s.project_id AND m.repo_id = s.repo_id AND m.commit_sha = $3::public.repo_git_sha) "
            <> "OR (s.project_id = nullif($4, '')::bigint AND s.repo_id = nullif($5, '')::bigint AND $3::text = $6::text)) "
            <> "ON CONFLICT (project_id, service_id, release) DO NOTHING",
          ["#{record.project_id}", record.service_name, record.release, project, repo, sha])?
        read_mapping(conn, record.project_id, record.service_name, record.release)
      _ -> Ok(existing)
    end
  end)
end
