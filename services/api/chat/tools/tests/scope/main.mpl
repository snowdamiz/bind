from ChatToolScope import ChatToolScope, authorize_chat_tool_read

fn check(pool :: PoolHandle) -> Json!String do
  let project = Option.ok_or(String.to_int(Env.get("FIXTURE_PROJECT", "")),
    "invalid fixture project")?
  let scope = ChatToolScope {
    project_id: project,
    org_id: Env.get("FIXTURE_ORG", ""),
    user_id: Env.get("FIXTURE_USER", ""),
    thread_id: Env.get("FIXTURE_THREAD", ""),
    turn_id: "00000000-0000-4000-8000-000000000001",
    cutoff_ns: 1
  }
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let basis = authorize_chat_tool_read(conn, scope)?
      Ok(json { epoch: basis.deletion_epoch })
    end)
end

fn main() -> Unit do
  let pool = case Pool.open(Env.get("FIXTURE_DATABASE_URL", ""), 1, 1, 5000) do
    Ok(pool) -> pool
    Err(reason) -> panic(reason)
  end
  let outcome = check(pool)
  Pool.close(pool)
  case outcome do
    Ok(body) -> println(Json.encode(body))
    Err(reason) -> println(Json.encode(json { error: reason }))
  end
end
