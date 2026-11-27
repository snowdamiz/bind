from GithubConnectState import begin_github_connect, claim_github_connect, finish_github_connect
from Session import authenticate_session

fn execute(pool :: PoolHandle, token :: String, args :: List<String>) -> String!String do
  case List.get(args, 1) do
    "begin" ->
      let project = Option.ok_or(String.to_int(List.get(args, 2)), "invalid project")?
      Repo.transaction(pool,
        fn(conn :: borrow PgConn) do
          let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
          let _ = Pg.query(conn,
            """
          SELECT set_config('bind.user_id', $1, true), set_config('bind.org_id', $2, true),
                 set_config('bind.project_id', $3, true)
          """,
            [session.user_id, List.get(args, 3), "#{project}"])?
          begin_github_connect(conn, project, token)
        end)
    "claim" ->
      case claim_github_connect(pool, token, List.get(args, 2))? do
        Some(target) -> Ok("claimed #{target.project_id} #{target.org_id}")
        None -> Ok("denied")
      end
    "finish" ->
      let installation = Option.ok_or(String.to_int(List.get(args, 3)), "invalid installation")?
      let result = finish_github_connect(pool,
        token,
        List.get(args, 2),
        installation,
        Json.parse(List.get(args, 4))?)?
      if result do
        Ok("recorded")
      else
        Ok("denied")
      end
    _ -> Err("invalid operation")
  end
end

fn run() -> String!String do
  let pool = Pool.open(Env.get("BIND_CONNECT_TEST_DB", ""), 1, 1, 1500)?
  let result = execute(pool, Env.get("BIND_CONNECT_TEST_SESSION", ""), Env.args())
  Pool.close(pool)
  result
end

fn main() do
  case run() do
    Ok(output) -> println(output)
    Err(error) ->
      io_eprintln(error)
      Process.exit(1)
  end
end
