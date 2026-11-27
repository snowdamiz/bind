from RepoSyncAuthority import (
  RepoSyncBasis,
  RepoSyncCursor,
  RepoSyncTarget,
  decode_repo_sync_args,
  lock_repo_sync_target_in,
  resolve_repo_sync_page
)

fn target_json(target :: RepoSyncTarget) -> Json do
  let full_name = case target.full_name do
    Some(name) -> json { name: name }
    None -> json { }
  end
  json {
    project_id: target.project_id,
    org_id: target.org_id,
    installation_id: target.installation_id,
    repository_id: target.repository_id,
    metadata: full_name,
    git_ref: target.git_ref,
    is_default: target.is_default,
    is_release: target.is_release,
    deletion_epoch: target.basis.deletion_epoch,
    generation: target.basis.generation
  }
end

fn field(value :: Json, key :: String) -> String!String do
  Json.as_string(Json.object_get(value, key)?)
end

fn id(value :: Json, key :: String) -> Int!String do
  Json.as_int(Json.object_get(value, key)?)
end

fn saved_target(input :: Json) -> RepoSyncTarget!String do
  Ok(RepoSyncTarget {
    project_id: id(input, "project_id")?,
    org_id: field(input, "org_id")?,
    installation_id: id(input, "installation_id")?,
    repository_id: id(input, "repository_id")?,
    git_ref: field(input, "git_ref")?,
    full_name: None,
    is_default: false,
    is_release: false,
    basis: RepoSyncBasis {
      deletion_epoch: id(input, "deletion_epoch")?,
      generation: field(input, "generation")?
    }
  })
end

fn publish_in(conn :: borrow PgConn,
  target :: RepoSyncTarget,
  scoped_org :: String,
  sha :: String,
  mode :: String) -> String!String do
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
    [scoped_org, "#{target.project_id}"])?
  if !lock_repo_sync_target_in(conn, target)? do
    return Ok("denied")
  end
  let _ = Pg.execute(conn,
    """
    INSERT INTO public.repo_snapshots (project_id, repo_id, commit_sha, extractor_version, file_index_ids)
    VALUES ($1::bigint, $2::bigint, $3::public.repo_git_sha, 1, '{}')
    """,
    ["#{target.project_id}", "#{target.repository_id}", sha])?
  case mode do
    "hold" ->
      println("locked")
      let _ = IO.read_line()?
      Ok("published")
    "rollback" -> Err("fixture rollback")
    _ -> Ok("published")
  end
end

fn command(conn :: borrow PgConn, args :: List<String>) -> String!String do
  let input = Json.parse(List.get(args, 2))?
  case List.get(args, 1) do
    "resolve" ->
      let request = decode_repo_sync_args(input)?
      let cursor = if List.length(args) == 6 do
        let project = Option.ok_or(String.to_int(List.get(args, 4)), "invalid cursor project")?
        Some(RepoSyncCursor { project_id: project, git_ref: List.get(args, 5) })
      else
        None
      end
      let limit = Option.ok_or(String.to_int(List.get(args, 3)), "invalid page size")?
      let page = resolve_repo_sync_page(conn, request, cursor, limit)?
      let targets = List.map(page, fn target -> Json.encode(target_json(target)) end)
      Ok("[" <> String.join(targets, ",") <> "]")
    "publish" ->
      let target = saved_target(input)?
      publish_in(conn, target, List.get(args, 3), List.get(args, 4), List.get(args, 5))
    _ -> Err("unknown gate operation")
  end
end

fn run(args :: List<String>) -> String!String do
  let pool = Pool.open(Env.get("FIXTURE_DB", ""), 1, 1, 5000)?
  let result = Repo.transaction(pool, fn(conn :: borrow PgConn) do command(conn, args) end)
  let _ = Pool.close(pool)
  result
end

fn main() do
  case run(Env.args()) do
    Ok(output) -> println(output)
    Err(error) ->
      IO.eprintln(error)
      Process.exit(1)
  end
end
