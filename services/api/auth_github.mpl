from GithubIdentity import resolve_github_user
from GithubOauth import register_github_oauth_routes
from GithubProvider import GithubOAuth, VerifiedGithubIdentity
from Session import allow_sign_in_attempt, issue_session, read_session_cookie

pub type ClientAddress = Fun(Request) -> Result<String, String>

fn audit_scope(conn :: borrow PgConn) -> Unit!String do
  let _ = Pg.query(conn, "SELECT set_config('bind.org_id', '00000000-0000-0000-0000-000000000000', true)", [])?
  Ok(())
end

fn append_audit(conn :: borrow PgConn, actor_type :: String, actor_id :: String,
  action :: String, target_id :: String, address :: String, agent :: String) -> Unit!String do
  let _ = Pg.execute(conn,
    """
    INSERT INTO public.audit_log (actor_type, actor_id, action, target_type, target_id, client_address, user_agent, metadata)
    VALUES ($1, nullif($2, ''), $3, 'identity', nullif($4, ''), $5::inet, nullif($6, ''), '{"provider":"github"}')
    """, [actor_type, actor_id, action, target_id, address, agent])?
  Ok(())
end

fn confirm_github(pool :: PoolHandle, identity :: VerifiedGithubIdentity,
  address :: String, request :: Request) -> String!String do
  let previous = read_session_cookie(Request.header(request, "Cookie"))
  let agent = Option.unwrap_or(Request.header(request, "User-Agent"), "")
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let (user_id, linked) = resolve_github_user(conn, identity)?
      let session = issue_session(conn, user_id, previous)?
      audit_scope(conn)?
      if linked do
        append_audit(conn, "user", user_id, "identity_link", user_id, address, agent)?
      end
      append_audit(conn, "user", user_id, "sign_in", user_id, address, agent)?
      Ok(session.set_cookie)
    end)
end

pub fn register_github_auth(router :: Router, pool :: PoolHandle,
  config :: GithubOAuth, client_address :: ClientAddress) -> Router do
  let admit = fn(request :: Request) do
    let address = client_address(request)?
    Repo.transaction(pool, fn(conn :: borrow PgConn) do allow_sign_in_attempt(conn, address) end)
  end
  let issue = fn(identity :: VerifiedGithubIdentity, request :: Request) do
    let address = client_address(request)?
    confirm_github(pool, identity, address, request)
  end
  let failure = fn(request :: Request) do
    let address = client_address(request)?
    let agent = Option.unwrap_or(Request.header(request, "User-Agent"), "")
    Repo.transaction(pool, fn(conn :: borrow PgConn) do
      audit_scope(conn)?
      append_audit(conn, "system", "", "failed_sign_in", "", address, agent)
    end)
  end
  register_github_oauth_routes(router, pool, config, admit, issue, failure)
end

pub fn github_router(pool :: PoolHandle, config :: GithubOAuth, client_address :: ClientAddress) -> Router do
  let health = fn(_request :: Request) -> HTTP.response(200, json { status: "ok", name: "api" }) end
  HTTP.router()
    |> HTTP.on_get("/healthz", health)
    |> register_github_auth(pool, config, client_address)
end
