from Session import AuthenticatedSession, allow_session_mutation, authenticate_session

pub struct VisibleProject do
  id :: Int
  org_id :: String
end

fn find_project(conn :: borrow PgConn,
  session :: AuthenticatedSession,
  project_id :: String,
  memberships :: List<Map<String, String>>) -> VisibleProject!String do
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
        [row] ->
          let id = Option.ok_or(String.to_int(Map.get(row, "id")), "invalid_stored_project_id")?
          Ok(VisibleProject { id: id, org_id: org_id })
        _ -> find_project(conn, session, project_id, remaining)
      end
  end
end

pub fn logs_project_id(id :: String) -> Option<Int> do
  case String.to_int(id) do
    Some(value) when value > 0 && value <= 4_294_967_295 && "#{value}" == id -> Some(value)
    _ -> None
  end
end

pub fn visible_project_scope(conn :: borrow PgConn,
  session :: AuthenticatedSession,
  project_id :: String) -> VisibleProject!String do
  let _ = Pg.query(conn, "SELECT set_config('bind.user_id', $1, true)", [session.user_id])?
  let memberships = Pg.query(conn,
    "SELECT org_id FROM public.memberships WHERE user_id = $1::uuid ORDER BY org_id",
    [session.user_id])?
  find_project(conn, session, project_id, memberships)
end

pub fn visible_project(conn :: borrow PgConn,
  session :: AuthenticatedSession,
  project_id :: String) -> Int!String do
  let scope = visible_project_scope(conn, session, project_id)?
  Ok(scope.id)
end

pub fn authorize_logs_live(pool :: PoolHandle,
  token :: String,
  project_id :: Int) -> VisibleProject!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.query(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
      let session = Option.ok_or(authenticate_session(conn, token)?, "unauthenticated")?
      visible_project_scope(conn, session, "#{project_id}")
    end)
end

pub fn authorize_logs(pool :: PoolHandle,
  origin :: String,
  request :: Request,
  token :: String,
  project_id :: String) -> VisibleProject!String do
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
      visible_project_scope(conn, session, project_id)
    end)
end
