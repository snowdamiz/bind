from DashboardRanking import Suppression, SuppressionTarget
from DashboardRuns import DashboardRunRef
from RankIdentity import CandidateKey, key_string

pub struct DashboardSuggestionOffer do
  patch :: Json
  candidate_keys :: List<CandidateKey>
  reason :: String
  score :: Float
end

pub struct DashboardSuggestionActor do
  org_id :: String
  project_id :: Int
  user_id :: String
end

pub struct DashboardSuggestionAcceptance do
  registry_epoch :: Int
  deletion_epoch :: Int
  snapshot :: String
  changes :: String
end

fn suggestion_scope(conn :: borrow PgConn, org_id :: String, project_id :: Int) -> Unit!String do
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '5000ms'", [])?
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
    [org_id, "#{project_id}"])?
  Ok(())
end

fn suggestion_receipt(conn :: borrow PgConn,
  sql :: String,
  params :: List<String>) -> String!String do
  case Pg.query(conn, sql, params)? do
    [row] -> Ok(Map.get(row, "receipt"))
    _ -> Err("missing dashboard suggestion receipt")
  end
end

## Stage before any revision write, on the connection that will finish the run.
pub fn stage_dashboard_suggestions(conn :: borrow PgConn,
  run :: DashboardRunRef,
  lease :: String,
  offers :: List<DashboardSuggestionOffer>) -> Json!String do
  suggestion_scope(conn, run.org_id, run.project_id)?
  let batch = List.map(offers,
    fn(offer) do
      let keys = List.map(offer.candidate_keys, key_string)
      json { patch: offer.patch, candidate_keys: keys, reason: offer.reason, score: offer.score }
    end)
  let body = "[" <> String.join(List.map(batch, Json.encode), ",") <> "]"
  let receipt = suggestion_receipt(conn,
    "SELECT public.dashboard_stage_suggestions($1::bigint, $2::uuid, $3::uuid, $4::jsonb)::text AS receipt",
    ["#{run.project_id}", run.run_id, lease, body])?
  Json.parse(receipt)
end

pub fn read_dashboard_suggestions(pool :: PoolHandle,
  principal :: DashboardSuggestionActor) -> Option<Json>!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      suggestion_scope(conn, principal.org_id, principal.project_id)?
      let receipt = suggestion_receipt(conn,
        "SELECT coalesce(public.dashboard_read_suggestions($1::bigint, $2::uuid), 'null'::jsonb)::text AS receipt",
        ["#{principal.project_id}", principal.user_id])?
      if receipt == "null" do
        Ok(None)
      else
        Ok(Some(Json.parse(receipt)?))
      end
    end)
end

pub fn dismiss_dashboard_suggestion(pool :: PoolHandle,
  principal :: DashboardSuggestionActor,
  id :: String) -> String!String do
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      suggestion_scope(conn, principal.org_id, principal.project_id)?
      suggestion_receipt(conn,
        "SELECT public.dashboard_dismiss_suggestion($1::bigint, $2::uuid, $3::uuid) AS receipt",
        ["#{principal.project_id}", principal.user_id, id])
    end)
end

## Pass the snapshot produced by validating the server-stored patch, with the
## registry and deletion epochs captured before validation.
pub fn accept_dashboard_suggestion(pool :: PoolHandle,
  principal :: DashboardSuggestionActor,
  id :: String,
  expected_revision :: Option<Int>,
  accepted :: DashboardSuggestionAcceptance) -> Json!String do
  let expected = case expected_revision do
    Some(head) -> "#{head}"
    None -> ""
  end
  Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      suggestion_scope(conn, principal.org_id, principal.project_id)?
      let receipt = suggestion_receipt(conn,
        """
      SELECT public.dashboard_accept_suggestion($1::bigint, $2::uuid, $3::uuid, nullif($4, '')::bigint,
        $5::bigint, $6::bigint, $7::jsonb, $8::jsonb)::text AS receipt
      """,
        [
          "#{principal.project_id}",
          principal.user_id,
          id,
          expected,
          "#{accepted.registry_epoch}",
          "#{accepted.deletion_epoch}",
          accepted.snapshot,
          accepted.changes
        ])?
      Json.parse(receipt)
    end)
end

## Use in the scoped load stage before calling rank_candidates.
pub fn read_dashboard_candidate_suppressions(conn :: borrow PgConn,
  org_id :: String,
  project_id :: Int) -> List<Suppression>!String do
  suggestion_scope(conn, org_id, project_id)?
  let rows = Pg.query(conn,
    "SELECT candidate_key, expires_at_unix::text FROM public.dashboard_read_suppressions($1::bigint)",
    ["#{project_id}"])?
  let suppressions = for row in rows do
    let expires = Option.ok_or(String.to_int(Map.get(row, "expires_at_unix")),
      "invalid suggestion suppression expiry")?
    Suppression {
      target: SuppressionTarget.CandidateSuppression(CandidateKey.Key(Map.get(row,
        "candidate_key"))),
      expires_at: Some(expires)
    }
  end
  Ok(suppressions)
end
