from DashboardRanking import Suppression, SuppressionTarget
from RankIdentity import CandidateKey

pub struct DashboardNegativeSignals do
  suppressions :: List<Suppression>
  suppressed_renames :: List<(String, String)>
end

fn expiry(value :: String) -> Option<Int>!String do
  if value == "" do
    Ok(None)
  else
    let seconds = Option.ok_or(String.to_int(value), "invalid dashboard suppression expiry")?
    Ok(Some(seconds))
  end
end

## Read on the scoped load connection before ranking. Refresh after taking the
## publication locks if this run's ranking or patch inputs can be stale.
pub fn read_dashboard_negative_signals(conn :: borrow PgConn,
  org_id :: String, project_id :: Int) -> DashboardNegativeSignals!String do
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '5000ms'", [])?
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
    [org_id, "#{project_id}"])?
  let rows = Pg.query(conn,
    """
    SELECT kind, target, coalesce(title, '') AS title, coalesce(expires_at_unix::text, '') AS expiry
    FROM public.dashboard_read_negative_signals($1::bigint)
    ORDER BY kind, target COLLATE "C", title COLLATE "C"
    """,
    ["#{project_id}"])?
  let suppressions = for row in rows when Map.get(row, "kind") != "rename" do
    let id = Map.get(row, "target")
    let target = case Map.get(row, "kind") do
      "candidate" -> SuppressionTarget.CandidateSuppression(CandidateKey.Key(id))
      "archetype" -> SuppressionTarget.ArchetypeSuppression(id)
      _ -> return Err("invalid dashboard suppression kind")
    end
    Suppression { target: target, expires_at: expiry(Map.get(row, "expiry"))? }
  end
  let renames = for row in rows when Map.get(row, "kind") == "rename" do
    (Map.get(row, "target"), Map.get(row, "title"))
  end
  Ok(DashboardNegativeSignals { suppressions: suppressions, suppressed_renames: renames })
end
