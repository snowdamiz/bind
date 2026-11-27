from DashboardRuns import DashboardRunRef
from DashboardSuggestions import (
  DashboardSuggestionAcceptance,
  DashboardSuggestionActor,
  DashboardSuggestionOffer,
  accept_dashboard_suggestion,
  dismiss_dashboard_suggestion,
  read_dashboard_candidate_suppressions,
  read_dashboard_suggestions,
  stage_dashboard_suggestions
)
from RankIdentity import CandidateKey

fn exercise(pool :: PoolHandle) -> Json!String do
  let ref = DashboardRunRef {
    project_id: 1,
    org_id: "00000000-0000-0000-0000-000000000001",
    run_id: Env.get("RUN", "")
  }
  let principal = DashboardSuggestionActor {
    org_id: ref.org_id,
    project_id: ref.project_id,
    user_id: Env.get("USER_ID", "")
  }
  case Env.get("COMMAND", "") do
    "stage" ->
      Repo.transaction(pool,
        fn(conn :: borrow PgConn) do
          let offer = DashboardSuggestionOffer {
            patch: Json.parse(Env.get("PATCH", ""))?,
            candidate_keys: [CandidateKey.Key(Env.get("CANDIDATE", ""))],
            reason: "Use the observed order volume.",
            score: 0.74
          }
          let lease = Env.get("LEASE", "")
          let receipt = stage_dashboard_suggestions(conn, ref, lease, [offer])?
          let rows = Pg.query(conn,
            """
          SELECT public.dashboard_run_step(1, $1::uuid, 'finish', $2::uuid, NULL,
              '{"applied_patches":[]}', NULL) ->> 'status' AS status
          """,
            [ref.run_id, lease])?
          if Map.get(List.head(rows), "status") != "completed" do
            return Err("finish refused")
          end
          Ok(receipt)
        end)
    "list" ->
      case read_dashboard_suggestions(pool, principal)? do
        Some(suggestions) -> Ok(suggestions)
        None -> Json.parse("null")
      end
    "dismiss" ->
      let status = dismiss_dashboard_suggestion(pool, principal, Env.get("ID", ""))?
      Ok(json { status: status })
    "accept" ->
      let registry_epoch = Option.ok_or(String.to_int(Env.get("REGISTRY_EPOCH", "")),
        "registry epoch missing")?
      let deletion_epoch = Option.ok_or(String.to_int(Env.get("DELETION_EPOCH", "")),
        "deletion epoch missing")?
      let accepted = DashboardSuggestionAcceptance {
        registry_epoch: registry_epoch,
        deletion_epoch: deletion_epoch,
        snapshot: Env.get("SNAPSHOT", ""),
        changes: Env.get("CHANGES", "")
      }
      let head = Env.get("HEAD", "")
      let expected = if head == "" do
        None
      else
        Some(Option.ok_or(String.to_int(head), "invalid expected head")?)
      end
      accept_dashboard_suggestion(pool, principal, Env.get("ID", ""), expected, accepted)
    "suppressed" ->
      Repo.transaction(pool,
        fn(conn :: borrow PgConn) do
          let rows = read_dashboard_candidate_suppressions(conn,
            principal.org_id,
            principal.project_id)?
          Ok(json { count: List.length(rows) })
        end)
    _ -> Err("unknown fixture command")
  end
end

fn main() -> Unit do
  let pool = case Pool.open(Env.get("DB", ""), 1, 2, 4000) do
    Ok(value) -> value
    Err(reason) -> panic(reason)
  end
  let status = exercise(pool)
  Pool.close(pool)
  case status do
    Ok(receipt) -> println(Json.encode(receipt))
    Err(reason) -> panic(reason)
  end
end
