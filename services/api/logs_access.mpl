from Session import AuthenticatedSession, allow_session_mutation, authenticate_session

fn find_project(conn :: borrow PgConn,
  session :: AuthenticatedSession,
  project_id :: String,
  memberships :: List<Map<String, String>>) -> Int!String do
  case memberships do
    [] -> Err("project_not_found")
    membership :: remaining ->
      let org_id = Map.get(membership, "org_id")
      let _ = Pg.query(conn, "SELECT set_config('bind.org_id', $1, true)", [org_id])?
      let rows = Pg.query(conn,
        """
        SELECT p.id FROM public.projects AS p JOIN public.memberships AS m ON m.org_id = p.org_id
        WHERE p.id = $1::bigint AND p.org_id = $2::uuid AND m.user_id = $3::uuid
          AND (p.access = 'org' OR m.role IN ('owner', 'admin'))
        """,
        [project_id, org_id, session.user_id])?
      case rows do
        [row] -> Option.ok_or(String.to_int(Map.get(row, "id")), "invalid_stored_project_id")
        _ -> find_project(conn, session, project_id, remaining)
      end
  end
end

pub fn authorize_logs(pool :: PoolHandle,
  origin :: String,
  request :: Request,
  token :: String,
  project_id :: String) -> Int!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
      if !allow_session_mutation(session,
        origin,
        Request.header(request, "Origin"),
        Request.header(request, "Content-Type"),
        Request.header(request, "X-CSRF-Token")) do
        return Err("csrf_mismatch")
      end
      let _ = Pg.query(conn, "SELECT set_config('bind.user_id', $1, true)", [session.user_id])?
      let memberships = Pg.query(conn,
        "SELECT org_id FROM public.memberships WHERE user_id = $1::uuid ORDER BY org_id",
        [session.user_id])?
      find_project(conn, session, project_id, memberships)
    end)
end
