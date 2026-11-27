from DashboardRuns import (
  DashboardAutoplay, DashboardChangeBudget, DashboardClaim, DashboardPublication, DashboardRunAttempt,
  DashboardRunRef, DashboardRunStage, DashboardTrigger, SchemaSignal, abandon_dashboard_run,
  admit_dashboard_run, checkpoint_dashboard_stage, claim_dashboard_run, dashboard_run_actor_id,
  finish_dashboard_run, inspect_dashboard_run, lock_dashboard_publication, next_dashboard_stage,
  release_dashboard_attempt, renew_dashboard_attempt, set_dashboard_autoplay
)

fn integer(name :: String) -> Int!String do
  Option.ok_or(String.to_int(Env.get(name, "")), "invalid fixture integer #{name}")
end

fn trigger() -> DashboardTrigger!String do
  case Env.get("SIGNAL", "manual") do
    "first" -> Ok(FirstStructuredEvents(integer("FIRST_NS")?, integer("TYPES")?, integer("COUNT")?))
    "schema" ->
      let change = if Env.get("KNOWN", "") == "yes" do KnownSemantic else FirstActiveParser end
      Ok(SchemaChange(change, integer("FIRST_NS")?, integer("LAST_NS")?, integer("COUNT")?))
    "break" -> Ok(RegistryBreak(integer("LAST_NS")?, [Env.get("BROKEN", "itm_existing")]))
    "weekly" ->
      case String.to_int(Env.get("VIEW_NS", "")) do
        Some(last_view_ns) -> Ok(WeeklyReview(last_view_ns))
        None -> Ok(WeeklyReviewWithoutViews)
      end
    _ -> Ok(UserRequest(Env.get("ACTOR", "")))
  end
end

fn policy() -> DashboardAutoplay do
  case Env.get("POLICY", "") do
    "off" -> Off
    "suggest_only" -> SuggestOnly
    _ -> Automatic
  end
end

fn wait_for_parent() -> Unit!String do
  let _ = File.write(Env.get("READY", ""), "ready")?
  let release = Env.get("RELEASE", "")
  for _ in 0..500 do
    if File.exists(release) do return Ok(()) end
    Timer.sleep(10)
  end
  Err("fixture barrier timed out")
end

fn stage_plan() -> List<(DashboardRunStage, String, String)> do
  [
    (Profile, "profile", """{"source":"fixture-profile"}"""),
    (Load, "load", """{"inputs_hash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}"""),
    (Propose, "propose", """{"candidates":["c01"]}"""),
    (Score, "score", """{"scores":[0.81]}"""),
    (Arrange, "arrange", """{"model_output":{"ops":[]}}"""),
    (Execute, "execute", """{"dropped":[{"candidate":"c01","reason":"no_data"}]}"""),
    (Fill, "fill", """{"dropped":[]}""")
  ]
end

fn save_fixture_revision(conn :: borrow PgConn, attempt :: DashboardRunAttempt) -> Int!String do
  let head = Option.unwrap_or(Option.map(attempt.base_revision, fn value -> "#{value}" end), "")
  let rows = Pg.query(conn,
    """
    SELECT public.dashboard_publish_revision($1::bigint, nullif($2,'')::bigint,
      '{"spec_version":1,"pages":[],"items":[{"id":"itm_existing"}]}', 'agent', $3, $4,
      'Fixture revision', '[{"op":"add_item"}]')::text AS revision
    """, ["#{attempt.run.project_id}", head, dashboard_run_actor_id(attempt.run), attempt.trigger])?
  case rows do
    [row] -> Option.ok_or(String.to_int(Map.get(row, "revision")), "invalid fixture revision")
    _ -> Err("missing fixture revision")
  end
end

fn publish(pool :: PoolHandle, attempt :: DashboardRunAttempt) -> String!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let disposition = lock_dashboard_publication(conn, attempt)?
    if Env.get("HOLD", "") == "publication" do wait_for_parent()? end
    case disposition do
      Blocked(status) -> Ok(status)
      Suggest ->
        let evidence = Json.parse("""{"applied_patches":[],"suggestions":["fixture"]}""")?
        finish_dashboard_run(conn, attempt, evidence, None)?
        Ok("suggest")
      Apply(budget) ->
        if Env.get("EXPECT_BUDGET", "") == "blank" do
          case budget do
            AddAndEdit(24, 4, 0, 0) -> ()
            _ -> return Err("unexpected blank-slate budget")
          end
        end
        if Env.get("EXPECT_BUDGET", "") == "break" do
          case budget do
            RepairOnly(["itm_existing"]) -> ()
            _ -> return Err("unexpected registry repair budget")
          end
        end
        let revision = save_fixture_revision(conn, attempt)?
        let payload = if Env.get("BAD_FINISH", "") == "yes" do
          """{"applied_patches":"bad"}"""
        else
          """{"applied_patches":[{"op":"add_item"}]}"""
        end
        finish_dashboard_run(conn, attempt, Json.parse(payload)?, Some(revision))?
        Ok("apply")
    end
  end)
end

fn pipeline(pool :: PoolHandle, attempt :: DashboardRunAttempt) -> Json!String do
  let completed = List.length(attempt.stages)
  let remaining = List.drop(stage_plan(), if completed == 0 do 0 else completed - 1 end)
  let next = case remaining do
    [] -> None
    (stage, _, _) :: _ -> Some(stage)
  end
  if next != next_dashboard_stage(attempt) do
    return Err("incorrect next stage supplied by worker")
  end
  let executed = for (stage, name, payload) in remaining do
    if Env.get("HOLD", "") == name do wait_for_parent()? end
    let result = checkpoint_dashboard_stage(pool, attempt, stage, Json.parse(payload)?)?
    if result != "checkpointed" do return Ok(json { status: result, blocked_stage: name }) end
    if Env.get("STOP", "") == name do
      let released = release_dashboard_attempt(pool, attempt)?
      return Ok(json { status: released, stop: name })
    end
    name
  end
  if Env.get("HOLD", "") == "before_publication" do wait_for_parent()? end
  let status = publish(pool, attempt)?
  Ok(json { status: status, executed: executed })
end

fn actuator(run :: DashboardRunRef) -> DashboardRunAttempt do
  DashboardRunAttempt {
    run: run, lease: Env.get("LEASE", ""), cutoff_ns: 0, base_revision: None, deletion_epoch: 0,
    excluded_records: json {}, autoplay: Automatic, policy_epoch: 0, trigger: "", signal: json {}, stages: []
  }
end

fn go(pool :: PoolHandle) -> Json!String do
  let run = DashboardRunRef { project_id: integer("PROJECT")?, org_id: Env.get("ORG", ""), run_id: Env.get("RUN", "") }
  case Env.get("COMMAND", "") do
    "admit" ->
      let status = admit_dashboard_run(pool, run, trigger()?)?
      Ok(json { status: status })
    "policy" ->
      let allowed = set_dashboard_autoplay(pool, run.org_id, run.project_id, Env.get("ACTOR", ""), policy())?
      Ok(json { allowed: allowed })
    "read" -> inspect_dashboard_run(pool, run)
    "abandon" ->
      let status = abandon_dashboard_run(pool, actuator(run))?
      Ok(json { status: status })
    "renew" ->
      let status = renew_dashboard_attempt(pool, actuator(run))?
      Ok(json { status: status })
    "release" ->
      let status = release_dashboard_attempt(pool, actuator(run))?
      Ok(json { status: status })
    "checkpoint" ->
      let evidence = Json.parse(Env.get("EVIDENCE", "{}"))?
      let stage = if Env.get("STAGE", "") == "load" do Load else Profile end
      let status = checkpoint_dashboard_stage(pool, actuator(run), stage, evidence)?
      Ok(json { status: status })
    command ->
      case claim_dashboard_run(pool, run)? do
        Unavailable(status) -> Ok(json { status: status })
        Claimed(attempt) ->
          if command == "pipeline" do
            pipeline(pool, attempt)
          else
            Ok(json { status: "claimed", lease: attempt.lease, cutoff_ns: "#{attempt.cutoff_ns}",
              base_revision: attempt.base_revision, completed: List.length(attempt.stages) })
          end
      end
  end
end

fn main() do
  let answer = case Pool.open(Env.get("DB", ""), 1, 1, 5000) do
    Err(reason) -> Err(reason)
    Ok(pool) ->
      let result = go(pool)
      Pool.close(pool)
      result
  end
  case answer do
    Ok(value) -> println(Json.encode(value))
    Err(reason) -> println(Json.encode(json { error: reason }))
  end
end
