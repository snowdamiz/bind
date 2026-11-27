from DashboardValidation import (
  DashboardRefreshBudget, DashboardValidation, DashboardValidationScope, validate_dashboard_snapshot
)

pub type DashboardSaveActor do
  Agent
  Chat
  User
end deriving(Eq)

pub struct DashboardSaveRequest do
  project_id :: Int
  expected_head :: Option<Int>
  snapshot :: String
  author :: DashboardSaveActor
  actor_id :: String
  trigger :: String
  summary :: String
  suggested :: Int
end

## Supply a validated snapshot and trusted changelog from the transaction
## that authorizes publication.
pub fn publish_dashboard_save(conn :: borrow PgConn, request :: DashboardSaveRequest,
  snapshot :: String, changes :: String) -> Int!String do
  let project = "#{request.project_id}"
  let head = case request.expected_head do
    None -> ""
    Some(value) -> "#{value}"
  end
  let kind = case request.author do
    Agent -> "agent"
    Chat -> "chat"
    User -> "user"
  end
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", [project])?
  let published = Pg.query(conn,
    """
    SELECT public.dashboard_publish_revision($1::bigint, nullif($2, '')::bigint, $3::jsonb,
      $4, $5, $6, $7, $8::jsonb, $9::integer)::text AS revision
    """, [project, head, snapshot, kind, request.actor_id, request.trigger, request.summary,
      changes, "#{request.suggested}"])
  case published do
    Ok([row]) ->
      Option.ok_or(String.to_int(Map.get(row, "revision")), "dashboard_save_invalid_revision")
    Ok(_) -> Err("dashboard_save_missing_revision")
    Err(reason) ->
      if String.starts_with(reason, "55000\t") do Err("dashboard_save_stale_head") else Err(reason) end
  end
end

## Validate outside the publication transaction so reads hold no write locks.
pub fn validate_dashboard_save(request :: DashboardSaveRequest,
  now_ns :: Int, refresh :: DashboardRefreshBudget, deps :: DashboardValidation) -> String!String do
  if String.trim(request.actor_id) == "" || String.trim(request.trigger) == "" || String.trim(request.summary) == ""
    || request.suggested < 0 || request.suggested > 2147483647 do
    return Err("dashboard_save_invalid_changelog")
  end
  case request.expected_head do
    Some(head) when head < 1 -> return Err("dashboard_save_invalid_head")
    _ -> ()
  end
  validate_dashboard_snapshot(request.snapshot, DashboardValidationScope {
    project_id: request.project_id, now_ns: now_ns, agent: request.author == Agent, refresh: refresh
  }, deps)
end
