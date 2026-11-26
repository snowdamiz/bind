from AuthEmail import allow_confirmation
from GithubIdentity import resolve_github_user
from GithubOauth import register_github_oauth_routes
from GithubProvider import GithubOAuth, VerifiedGithubIdentity
from Session import issue_session, read_session_cookie

fn confirm_github(pool :: PoolHandle,
  identity :: VerifiedGithubIdentity,
  cookie :: Option<String>) -> String!String do
  let previous = read_session_cookie(cookie)
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let user_id = resolve_github_user(conn, identity)?
      let session = issue_session(conn, user_id, previous)?
      Ok(session.set_cookie)
    end)
end

pub fn register_github_auth(router :: Router,
  pool :: PoolHandle,
  config :: GithubOAuth,
  ip_header :: String) -> Router do
  let admit = fn(request :: Request) -> allow_confirmation(pool, ip_header, request) end
  let issue = fn(identity :: VerifiedGithubIdentity,
    cookie :: Option<String>) -> confirm_github(pool, identity, cookie) end
  register_github_oauth_routes(router, pool, config, admit, issue)
end
