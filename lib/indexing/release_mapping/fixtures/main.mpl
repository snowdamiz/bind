from Record import RawRecord, decode_segment_record
from ReleaseMapping import RepositoryCommit, PushCommit, DeploymentRelease, ReleaseResolution, record_push, record_deployment, record_sdk

fn check(condition :: Bool, detail :: String) -> Unit!String do
  if condition do
    Ok(())
  else
    Err(detail)
  end
end

fn expect_exact(result :: ReleaseResolution, commit :: RepositoryCommit) -> Unit!String do
  case result do
    Exact(found) ->
      check(found.project_id == commit.project_id && found.repo_id == commit.repo_id
        && found.commit_sha == commit.commit_sha, "wrong exact release commit")
    _ -> Err("expected exact release")
  end
end

fn expect_unknown(result :: ReleaseResolution) -> Unit!String do
  case result do
    Unknown -> Ok(())
    _ -> Err("expected unknown release")
  end
end

fn expect_stale(result :: ReleaseResolution) -> Unit!String do
  case result do
    Stale -> Ok(())
    _ -> Err("expected stale exact release")
  end
end

fn commit(sha :: String) -> RepositoryCommit do
  RepositoryCommit {project_id: 1, repo_id: 101, commit_sha: sha}
end

fn raw(release :: String) -> RawRecord!String do
  decode_segment_record("{\"project_id\":1,\"env\":\"production\",\"service\":\"checkout\",\"release\":"
    <> Json.encode_string(release) <> ",\"ts\":1,\"observed_ts\":2,\"severity\":9,\"body\":\"paid\",\"attrs\":{}}")
end

fn exercise(pool :: PoolHandle) -> Unit!String do
  let indexed = commit(Env.get("BIND_TEST_INDEXED_SHA", ""))
  let pushed = commit(Env.get("BIND_TEST_PUSH_SHA", ""))
  let deployed = commit(Env.get("BIND_TEST_DEPLOY_SHA", ""))
  let confirmed = commit(Env.get("BIND_TEST_CONFIRMED_SHA", ""))
  let sdk_record = raw(indexed.commit_sha)?
  expect_exact(record_sdk(pool, sdk_record, None)?, indexed)?
  expect_exact(record_sdk(pool, sdk_record, None)?, indexed)?
  println("PASS named gate: RawRecord with actual Git SHA resolves from linked repo snapshot; replay exact")
  let push = PushCommit {service_name: "checkout", commit: pushed}
  expect_exact(record_push(pool, push)?, pushed)?
  expect_exact(record_push(pool, push)?, pushed)?
  expect_exact(record_sdk(pool, raw(pushed.commit_sha)?, None)?, pushed)?
  println("PASS normalized tracked push: exact SHA mapping without a manifest")
  let deployment = DeploymentRelease {service_name: "checkout", release: "v1.2.3", commit: deployed}
  expect_exact(record_deployment(pool, deployment)?, deployed)?
  expect_exact(record_deployment(pool, deployment)?, deployed)?
  expect_exact(record_sdk(pool, raw("v1.2.3")?, None)?, deployed)?
  let sha_deployment = DeploymentRelease {service_name: "checkout", release: deployed.commit_sha, commit: deployed}
  expect_exact(record_deployment(pool, sha_deployment)?, deployed)?
  expect_exact(record_sdk(pool, raw(deployed.commit_sha)?, None)?, deployed)?
  println("PASS normalized deployment: explicit release and SHA-only value")
  expect_unknown(record_sdk(pool, raw("v1.2.4")?, None)?)?
  let first = raw(confirmed.commit_sha)?
  expect_unknown(record_sdk(pool, first, None)?)?
  expect_exact(record_sdk(pool, first, Some(confirmed))?, confirmed)?
  expect_exact(record_sdk(pool, first, None)?, confirmed)?
  println("PASS first SDK SHA without manifest only resolves after independent commit evidence")
  let newer = DeploymentRelease {service_name: "checkout", release: "v1.2.3", commit: confirmed}
  check(Result.is_err(record_deployment(pool, newer)), "reused release label must not replace history")?
  expect_exact(record_sdk(pool, raw("v1.2.3")?, None)?, deployed)?
  let changed = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let _ = Pg.query(conn, "SELECT set_config('bind.project_id', '1', true)", [])?
    Pg.execute(conn, "UPDATE public.releases SET repo_id = NULL, commit_sha = NULL "
      <> "WHERE project_id = 1 AND service_id = 'checkout' AND release = 'v1.2.3'", [])
  end)?
  check(changed == 1, "expected one exact release retirement")?
  expect_stale(record_deployment(pool, deployment)?)?
  expect_stale(record_sdk(pool, raw("v1.2.3")?, None)?)?
  println("PASS immutable mapping, explicit stale retirement and replay")
  Ok(())
end

fn run() -> Unit!String do
  let port = Env.get_int("BIND_RELEASE_TEST_PORT", 0)
  check(port > 0 && port <= 65535, "expected owned literal loopback fixture port")?
  let pool = Pool.open("postgresql://bind_worker@127.0.0.1:#{port}/bind_test?sslmode=disable", 1, 1, 1000)?
  let result = exercise(pool)
  Pool.close(pool)
  result
end

fn main() do
  case run() do
    Ok(()) -> ()
    Err(error) ->
      println(error)
      Process.exit(1)
  end
end
