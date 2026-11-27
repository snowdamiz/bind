from AcceptedPatchWire import read_suggestion_base
from CandidatePayload import array
from DashboardPatches import assemble_dashboard_patches
from DashboardRuns import (
  DashboardChangeBudget, DashboardPublication, DashboardRunAttempt, DashboardRunRef, finish_dashboard_run,
  inspect_dashboard_run, lock_dashboard_publication
)
from DashboardSuggestions import DashboardSuggestionOffer, stage_dashboard_suggestions
from PatchEvidence import PatchBase, PatchEvidence
from PatchSnapshot import PatchLayout
from PatchTypes import PlannerResponse
from PublicationEffects import PublicationEffects, content_digest, drop_evidence, publication_effects
from PublicationOffers import compile_publication_offers, rebase_offer_evidence, refresh_patch_evidence
from RecordJson import JsonValue

## The stage coordinator supplies the validator's output for its automatic
## assembly. The validator may add or refresh ItemSpec.validation.
pub struct ValidatedDashboardSnapshot do
  snapshot :: String
end

pub struct DashboardPublicationReceipt do
  revision :: Option<Int>
  evidence :: Json
end

pub type DashboardPublicationResult do
  Committed(DashboardPublicationReceipt)
  Replayed(DashboardPublicationReceipt)
  PublicationBlocked(String)
end

fn revision_text(revision :: Int) -> String = "#{revision}"

fn check_base(conn :: borrow PgConn, attempt :: DashboardRunAttempt, base :: PatchBase) -> Unit!String do
  if base.project_id != attempt.run.project_id || base.run != attempt.run.run_id
    || base.revision != Option.map(attempt.base_revision, revision_text) do
    return Err("dashboard publication base does not match the claimed run")
  end
  let rows = Pg.query(conn, """
    SELECT ((SELECT head_revision FROM public.dashboards WHERE project_id = $1::bigint)
      IS NOT DISTINCT FROM nullif($2, '')::bigint AND ($3::jsonb) = coalesce(
      (SELECT snapshot FROM public.dashboard_revisions WHERE project_id = $1::bigint AND revision = nullif($2, '')::bigint),
      CASE WHEN $2 = '' THEN '{"spec_version":1,"pages":[],"items":[]}'::jsonb END
    ))::text AS matches
    """, ["#{base.project_id}", Option.unwrap_or(Option.map(attempt.base_revision, revision_text), ""), base.snapshot])?
  case rows do
    [row] when Map.get(row, "matches") == "true" -> Ok(())
    _ -> Err("dashboard publication base snapshot does not match the locked revision")
  end
end

fn stage_offers(conn :: borrow PgConn, attempt :: DashboardRunAttempt,
  offers :: List<DashboardSuggestionOffer>) -> Int!String do
  if List.length(offers) == 0 do return Ok(0) end
  let staged = stage_dashboard_suggestions(conn, attempt.run, attempt.lease, offers)?
  let status = Json.as_string(Json.object_get(staged, "status")?)?
  if status != "staged" do return Err("dashboard suggestion staging refused: #{status}") end
  Json.as_int(Json.object_get(staged, "count")?)
end

fn publish_revision(conn :: borrow PgConn, attempt :: DashboardRunAttempt, base :: PatchBase,
  effective :: PatchBase, effects :: PublicationEffects, suggested :: Int) -> Int!String do
  let run = attempt.run
  let summary = "Applied #{effects.count} dashboard agent changes."
  let rows = Pg.query(conn, """
    SELECT public.dashboard_publish_agent_revision($1::bigint, nullif($2, '')::bigint,
      $3::uuid, $4::uuid, $5::jsonb, $6, $7::jsonb, $8::int, $9::jsonb)::text AS revision
    """, ["#{base.project_id}", Option.unwrap_or(base.revision, ""), run.run_id, attempt.lease,
    effective.snapshot, summary, Json.encode(effects.changes), "#{suggested}", Json.encode(effects.applied)])?
  case rows do
    [row] ->
      let published = Option.ok_or(String.to_int(Map.get(row, "revision")), "invalid dashboard revision receipt")?
      if effective.revision != Some(revision_text(published)) do
        return Err("dashboard publisher returned a different revision from the offer base")
      end
      Ok(published)
    _ -> Err("missing dashboard revision receipt")
  end
end

fn commit_publication(conn :: borrow PgConn, attempt :: DashboardRunAttempt, base :: PatchBase,
  plan :: PlannerResponse, evidence :: PatchEvidence, validation :: Option<ValidatedDashboardSnapshot>,
  budget :: DashboardChangeBudget) -> DashboardPublicationResult!String do
  let (snapshot, original) = read_suggestion_base(base)?
  check_base(conn, attempt, base)?
  let evidence = refresh_patch_evidence(conn, attempt.run, plan, evidence)?
  let assembly = assemble_dashboard_patches(base, plan, budget, evidence)?
  # The offer must bind the exact JSONB snapshot stored by the revision CAS, including validation.
  let next = Option.unwrap_or(attempt.base_revision, 0) + 1
  let draft = %{base | snapshot: assembly.snapshot, revision: Some(revision_text(next))}
  let (draft_value, draft_layout) = read_suggestion_base(draft)?
  let before_content = content_digest(snapshot, original)?
  let draft_content = content_digest(draft_value, draft_layout)?
  let writes_revision = before_content != draft_content
  let (effective, layout) = if writes_revision do
    let checked = Option.ok_or(validation, "dashboard publication needs a validated snapshot")?
    let effective = %{draft | snapshot: checked.snapshot}
    let (validated_value, validated_layout) = read_suggestion_base(effective)?
    if content_digest(validated_value, validated_layout)? != draft_content do
      return Err("dashboard validated snapshot does not match the locked assembly")
    end
    let pair = (effective, validated_layout)
    pair
  else
    let pair = (base, original)
    pair
  end
  let effects = publication_effects(original, layout, assembly.changes)?
  if writes_revision != (effects.count > 0) do
    return Err("dashboard resolved operations do not match the revision effect")
  end
  let offer_evidence = rebase_offer_evidence(evidence, layout, assembly.changes)
  let (offers, rejected) = compile_publication_offers(effective, offer_evidence, assembly.suggestions)
  let suggested = stage_offers(conn, attempt, offers)?
  let published = if writes_revision do
    Some(publish_revision(conn, attempt, base, effective, effects, suggested)?)
  else
    None
  end
  let mode = case budget do Suggestions -> "suggest"; _ -> "apply" end
  let receipt = json { mode: mode, applied_patches: effects.changes, suggested: suggested,
    dropped: array(List.map(assembly.dropped, drop_evidence)), rejected_offers: array(rejected),
    unfilled_offers: List.length(offers) - suggested }
  finish_dashboard_run(conn, attempt, receipt, published)?
  Ok(Committed(DashboardPublicationReceipt { revision: published, evidence: receipt }))
end

pub fn replay_dashboard_publication(pool :: PoolHandle, run :: DashboardRunRef) -> DashboardPublicationResult!String do
  let stored = inspect_dashboard_run(pool, run)?
  let status = Json.as_string(Json.object_get(stored, "status")?)?
  if status != "finished" do return Ok(PublicationBlocked(status)) end
  let stage = Json.array_get(Json.object_get(stored, "stages")?, 8)?
  let value = Json.object_get(stage, "revision")?
  let revision = if Json.encode(value) == "null" do
    None
  else
    Some(Option.ok_or(String.to_int(Json.as_string(value)?), "invalid saved dashboard revision")?)
  end
  Ok(Replayed(DashboardPublicationReceipt { revision: revision, evidence: Json.object_get(stage, "evidence")? }))
end

fn lock_registry(conn :: borrow PgConn, attempt :: DashboardRunAttempt, registry_epoch :: Int) -> Bool!String do
  let rows = Pg.query(conn,
    "SELECT public.dashboard_lock_save_basis($1::bigint, $2::bigint, $3::bigint) AS locked",
    ["#{attempt.run.project_id}", "#{registry_epoch}", "#{attempt.deletion_epoch}"])?
  case rows do
    [row] -> Ok(Map.get(row, "locked") == "t")
    _ -> Err("missing dashboard publication authority receipt")
  end
end

## Use a claimed run after its fill checkpoint. Assemble and validate the
## automatic draft outside the transaction. The locked assembly must still
## match that draft before a revision can be published.
pub fn publish_dashboard_run(pool :: PoolHandle, attempt :: DashboardRunAttempt, registry_epoch :: Int, base :: PatchBase,
  plan :: PlannerResponse, evidence :: PatchEvidence,
  validation :: Option<ValidatedDashboardSnapshot>) -> DashboardPublicationResult!String do
  let outcome = Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let disposition = lock_dashboard_publication(conn, attempt)?
    case disposition do
      Blocked(status) -> return Ok(PublicationBlocked(status))
      _ -> ()
    end
    if !lock_registry(conn, attempt, registry_epoch)? do
      return Ok(PublicationBlocked("registry_changed"))
    end
    case disposition do
      Apply(budget) -> commit_publication(conn, attempt, base, plan, evidence, validation, budget)
      Suggest -> commit_publication(conn, attempt, base, plan, evidence, None, Suggestions)
      Blocked(status) -> Ok(PublicationBlocked(status))
    end
  end)?
  case outcome do
    PublicationBlocked("finished") -> replay_dashboard_publication(pool, attempt.run)
    _ -> Ok(outcome)
  end
end
