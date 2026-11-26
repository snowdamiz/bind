from BrowserHttp import browser_response, browser_error, browser_unavailable, browser_post_rejection
from Projects import list_session_orgs
from Session import (
  AuthenticatedSession,
  allow_session_mutation,
  authenticate_session,
  clear_session_cookie,
  invalidate_session,
  read_session_cookie
)

fn session_json(conn :: borrow PgConn,
  session :: AuthenticatedSession) -> Result<Option<Json>, String> do
  let rows = Pg.query(conn,
    """
    SELECT jsonb_build_object('id', u.id::text, 'name', u.display_name, 'email', i.email)::text AS user_json
    FROM public.users u
    CROSS JOIN LATERAL (
      SELECT email FROM public.identities WHERE user_id = u.id AND email_verified
      ORDER BY provider, subject LIMIT 1
    ) i
    WHERE u.id = $1::uuid
    """,
    [session.user_id])?
  case rows do
    [row] ->
      let user = Json.parse(Map.get(row, "user_json"))?
      let orgs = list_session_orgs(conn, session)?
      Ok(Some(json { user: user, orgs: orgs, csrf_token: session.csrf_token }))
    _ -> Ok(None)
  end
end

fn get_session(pool :: PoolHandle, token :: String) -> Result<Option<Json>, String> do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      case authenticate_session(conn, token)? do
        Some(session) -> session_json(conn, session)
        None -> Ok(None)
      end
    end)
end

fn session_response(pool :: PoolHandle, origin :: String, request :: Request) -> Response do
  let result = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(token) -> get_session(pool, token)
    None -> Ok(None)
  end
  case result do
    Ok(Some(session)) -> browser_response(request, origin, 200, session, %{})
    Ok(None) -> browser_error(request,
      origin,
      401,
      "unauthenticated",
      "You are not signed in.",
      "Sign in at /login.")
    Err(_) -> browser_unavailable(request, origin)
  end
end

fn revoke_session(pool :: PoolHandle,
  origin :: String,
  request :: Request,
  token :: String) -> Result<Unit, String> do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      case authenticate_session(conn, token)? do
        Some(session) ->
          if !allow_session_mutation(session,
            origin,
            Request.header(request, "Origin"),
            Request.header(request, "Content-Type"),
            Request.header(request,
              "X-CSRF-Token")) do # Roll back the idle timestamp update along with the rejected mutation.
            return Err("csrf_mismatch")
          end
          invalidate_session(conn, token)
        None -> Ok(())
      end
    end)
end

fn logout(pool :: PoolHandle, origin :: String, request :: Request) -> Response do
  case browser_post_rejection(request, origin) do
    Some(rejection) -> return rejection
    None -> ()
  end
  case Json.parse(Request.body(request)) do
    Err(_) -> return browser_error(request,
      origin,
      400,
      "invalid_request",
      "The sign-out request is invalid.",
      "Send a JSON body.")
    Ok(_) -> ()
  end
  let result = case read_session_cookie(Request.header(request, "Cookie")) do
    Some(token) -> revoke_session(pool, origin, request, token)
    None -> Ok(())
  end
  case result do
    Ok(_) -> browser_response(request, origin, 204, "", %{"Set-Cookie" => clear_session_cookie()})
    Err("csrf_mismatch") -> browser_error(request,
      origin,
      403,
      "csrf_mismatch",
      "The sign-out request could not be verified.",
      "Refresh the page and try again.")
    Err(_) -> browser_unavailable(request, origin)
  end
end

pub fn register_session_auth(router :: Router, pool :: PoolHandle, origin :: String) -> Router do
  let session = fn(request :: Request) -> session_response(pool, origin, request) end
  let sign_out = fn(request :: Request) -> logout(pool, origin, request) end
  router
    |> HTTP.on_get("/v1/session", session)
    |> HTTP.on_post("/v1/auth/logout", sign_out)
end
