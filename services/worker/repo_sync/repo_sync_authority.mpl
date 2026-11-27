pub type RepoSyncSelection do
  CoalescedPush
  ExplicitLink(Int, String)
end

pub struct RepoSyncArgs do
  installation_id :: Int
  repository_id :: Int
  selection :: RepoSyncSelection
end

pub struct RepoSyncBasis do
  deletion_epoch :: Int
  generation :: String
end

pub struct RepoSyncTarget do
  project_id :: Int
  org_id :: String
  installation_id :: Int
  repository_id :: Int
  full_name :: Option<String>
  git_ref :: String
  is_default :: Bool
  is_release :: Bool
  basis :: RepoSyncBasis
end

pub struct RepoSyncCursor do
  project_id :: Int
  git_ref :: String
end

struct TargetRow do
  project_id :: Int
  org_id :: String
  full_name :: Option<String>
  git_ref :: String
  is_default :: Bool
  is_release :: Bool
  deletion_epoch :: Int
  generation :: String
end deriving(Row)

fn exact_positive_id(value :: Json) -> Int!String do
  let id = Json.as_int(value)?
  if id > 0 && Json.encode(value) == "#{id}" do
    Ok(id)
  else
    Err("expected a positive integer repo.sync identifier")
  end
end

## Decode the args object from the durable Jobs envelope.
pub fn decode_repo_sync_args(args :: Json) -> RepoSyncArgs!String do
  let installation = exact_positive_id(Json.object_get(args, "installation_id")?)?
  let repository = exact_positive_id(Json.object_get(args, "repository_id")?)?
  let git_ref = Json.as_string(Json.object_get(args, "ref")?)?
  if !String.starts_with(git_ref, "refs/heads/") || git_ref == "refs/heads/" do
    return Err("expected a repo.sync branch ref")
  end
  let selection = case (Json.object_get(args, "project_id"), Json.object_get(args, "head_sha")) do
    (Ok(project), Err(_)) -> ExplicitLink(exact_positive_id(project)?, git_ref)
    (Err(_), Ok(head)) ->
      let sha = Json.as_string(head)?
      if !Regex.is_match(~r/\A[0-9a-f]{40}\z/, sha) do
        return Err("expected a repo.sync push SHA")
      end
      CoalescedPush
    _ -> return Err("invalid repo.sync selection")
  end
  Ok(RepoSyncArgs {
    installation_id: installation,
    repository_id: repository,
    selection: selection
  })
end

## Continue after the last (project_id, git_ref) until the page is empty.
## Each page reads live state. Recheck each target before publication.
pub fn resolve_repo_sync_page(conn :: borrow PgConn,
  args :: RepoSyncArgs,
  cursor :: Option<RepoSyncCursor>,
  limit :: Int) -> List<RepoSyncTarget>!String do
  if limit < 1 || limit > 256 do
    return Err("repo.sync page size must be between 1 and 256")
  end
  let (project, git_ref) = case args.selection do
    CoalescedPush -> ("", "")
    ExplicitLink(id, ref) -> ("#{id}", ref)
  end
  let (after_project, after_ref) = case cursor do
    Some(position) -> ("#{position.project_id}", position.git_ref)
    None -> ("0", "")
  end
  let rows = Pg.query_as(conn,
    """
    SELECT * FROM public.github_repo_sync_targets(
      $1::bigint, $2::bigint, nullif($3, '')::bigint, nullif($4, ''), $5::bigint, $6, $7::integer)
    ORDER BY project_id, git_ref COLLATE "C"
    """,
    [
      "#{args.installation_id}",
      "#{args.repository_id}",
      project,
      git_ref,
      after_project,
      after_ref,
      "#{limit}"
    ],
    TargetRow.from_row)?
  let targets = for row in rows do
    let value = row?
    RepoSyncTarget {
      project_id: value.project_id,
      org_id: value.org_id,
      installation_id: args.installation_id,
      repository_id: args.repository_id,
      full_name: value.full_name,
      git_ref: value.git_ref,
      is_default: value.is_default,
      is_release: value.is_release,
      basis: RepoSyncBasis { deletion_epoch: value.deletion_epoch, generation: value.generation }
    }
  end
  Ok(targets)
end

## Set transaction-local bind.org_id and bind.project_id for this target first.
## Call before writes and publish only on Ok(true), using the same transaction.
pub fn lock_repo_sync_target_in(conn :: borrow PgConn, target :: RepoSyncTarget) -> Bool!String do
  let basis = target.basis
  let rows = Pg.query(conn,
    """
    SELECT public.github_lock_repo_sync_target(
      $1::bigint, $2::uuid, $3::bigint, $4::bigint, $5, $6::bigint, $7) AS allowed
    """,
    [
      "#{target.project_id}",
      target.org_id,
      "#{target.installation_id}",
      "#{target.repository_id}",
      target.git_ref,
      "#{basis.deletion_epoch}",
      basis.generation
    ])?
  case rows do
    [row] -> case Map.get(row, "allowed") do
      "t" -> Ok(true)
      "f" -> Ok(false)
      _ -> Err("invalid repo.sync authority result")
    end
    _ -> Err("invalid repo.sync authority result")
  end
end
