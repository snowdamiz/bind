from Dashboard.Revisions.Inverse import dashboard_inverse

pub struct DashboardRevert do
  project_id :: Int
  expected_head :: Int
  target_revision :: Int
  actor_kind :: String
  actor_id :: String
end

# The caller supplies a transaction scoped to an authorized project.
pub fn revert_dashboard_revision(conn :: borrow PgConn, request :: DashboardRevert,
  validate :: Fun(String) -> Unit!String) -> Int!String do
  let project = "#{request.project_id}"
  let head = "#{request.expected_head}"
  let target = "#{request.target_revision}"
  let rows = Pg.query(conn,
    """
    SELECT d.head_revision::text AS head, live.snapshot::text AS current_snapshot,
           after.snapshot::text AS target_snapshot, before.snapshot::text AS predecessor_snapshot
    FROM public.dashboards d
    JOIN public.dashboard_revisions live
      ON (live.project_id, live.revision) = (d.project_id, d.head_revision)
    LEFT JOIN public.dashboard_changelog entry
      ON (entry.project_id, entry.revision) = (d.project_id, $2::bigint)
    LEFT JOIN public.dashboard_revisions after
      ON (after.project_id, after.revision) = (entry.project_id, entry.revision)
    LEFT JOIN public.dashboard_revisions before
      ON (before.project_id, before.revision) = (entry.project_id, entry.base_revision)
    WHERE d.project_id = $1::bigint
    """, [project, target])?
  let row = case rows do
    [row] -> row
    _ -> return Err("dashboard_revert_not_found")
  end
  if Map.get(row, "head") != head do
    return Err("dashboard_revert_stale_head")
  end
  let target_snapshot = Map.get(row, "target_snapshot")
  if target_snapshot == "" do
    return Err("dashboard_revert_not_found")
  end
  let reason = "Reverted dashboard revision #{target}."
  let inverse = dashboard_inverse(Map.get(row, "predecessor_snapshot"), target_snapshot,
    Map.get(row, "current_snapshot"), reason)?
  validate(inverse.snapshot)?
  let published = Pg.query(conn,
    """
    SELECT public.dashboard_publish_revision($1::bigint, $2::bigint, $3::jsonb,
      $4, $5, 'revert', $6, $7::jsonb, 0, $8::bigint)::text AS revision
    """, [project, head, inverse.snapshot, request.actor_kind, request.actor_id, reason, inverse.changes, target])
  case published do
    Ok([revision]) -> Option.ok_or(String.to_int(Map.get(revision, "revision")), "invalid published revision")
    Ok(_) -> Err("missing published revision")
    Err(error) ->
      if String.starts_with(error, "55000\t") do Err("dashboard_revert_stale_head") else Err(error) end
  end
end
