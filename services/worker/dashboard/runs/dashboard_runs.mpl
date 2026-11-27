pub struct DashboardRunRef do
  project_id :: Int
  org_id :: String
  run_id :: String
end

pub type SchemaSignal do
  FirstActiveParser
  KnownSemantic
end

pub type DashboardTrigger do
  FirstStructuredEvents(Int, Int, Int)
  SchemaChange(SchemaSignal, Int, Int, Int)
  RegistryBreak(Int, List<String>)
  WeeklyReview(Int)
  WeeklyReviewWithoutViews
  UserRequest(String)
end

pub type DashboardAutoplay do
  Automatic
  SuggestOnly
  Off
end

pub type DashboardRunStage do
  Profile
  Load
  Propose
  Score
  Arrange
  Execute
  Fill
end deriving(Eq)

pub type DashboardChangeBudget do
  AddAndEdit(Int, Int, Int, Int)
  RepairOnly(List<String>)
  Suggestions
end

pub type DashboardPublication do
  Apply(DashboardChangeBudget)
  Suggest
  Blocked(String)
end

pub struct DashboardRunAttempt do
  run :: DashboardRunRef
  lease :: String
  cutoff_ns :: Int
  base_revision :: Option<Int>
  deletion_epoch :: Int
  excluded_records :: Json
  autoplay :: DashboardAutoplay
  policy_epoch :: Int
  trigger :: String
  signal :: Json
  stages :: List<Json>
end

pub type DashboardClaim do
  Claimed(DashboardRunAttempt)
  Unavailable(String)
end

fn trigger_args(trigger :: DashboardTrigger) -> (String, String, Json) do
  case trigger do
    FirstStructuredEvents(first_event_ns, published_event_types, total_events) ->
      ("first_structured_events", "", json {
        first_event_ns: first_event_ns, published_event_types: published_event_types, total_events: total_events
      })
    SchemaChange(change, first_change_ns, last_change_ns, event_count) ->
      let name = case change do
        FirstActiveParser -> "first_active_parser"
        KnownSemantic -> "known_semantic"
      end
      ("schema_change", "", json {
        change: name, first_change_ns: first_change_ns, last_change_ns: last_change_ns, event_count: event_count
      })
    RegistryBreak(last_break_ns, broken_items) ->
      ("registry_break", "", json { last_break_ns: last_break_ns, broken_items: broken_items })
    WeeklyReview(last_view_ns) -> ("weekly_review", "", json { last_view_ns: last_view_ns })
    WeeklyReviewWithoutViews -> ("weekly_review", "", json {})
    UserRequest(actor_id) -> ("user_request", actor_id, json {})
  end
end

fn autoplay_name(mode :: DashboardAutoplay) -> String do
  case mode do
    Automatic -> "automatic"
    SuggestOnly -> "suggest_only"
    Off -> "off"
  end
end

fn decode_autoplay(name :: String) -> DashboardAutoplay!String do
  case name do
    "automatic" -> Ok(Automatic)
    "suggest_only" -> Ok(SuggestOnly)
    "off" -> Ok(Off)
    _ -> Err("invalid dashboard autoplay receipt")
  end
end

fn stage_number(stage :: DashboardRunStage) -> Int do
  case stage do
    Profile -> 1
    Load -> 3
    Propose -> 4
    Score -> 5
    Arrange -> 6
    Execute -> 7
    Fill -> 8
  end
end

## The claim's ordered stage receipts include the database-owned trigger at position two.
pub fn next_dashboard_stage(attempt :: DashboardRunAttempt) -> Option<DashboardRunStage> do
  case List.length(attempt.stages) do
    0 -> Some(Profile)
    2 -> Some(Load)
    3 -> Some(Propose)
    4 -> Some(Score)
    5 -> Some(Arrange)
    6 -> Some(Execute)
    7 -> Some(Fill)
    _ -> None
  end
end

fn scoped(conn :: borrow PgConn, org_id :: String, project_id :: Int) -> Unit!String do
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '5000ms'", [])?
  let _ = Pg.query(conn,
    "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
    [org_id, "#{project_id}"])?
  Ok(())
end

fn query_value(conn :: borrow PgConn, sql :: String, params :: List<String>) -> String!String do
  let rows = Pg.query(conn, sql, params)?
  case rows do
    [row] -> Ok(Map.get(row, "value"))
    _ -> Err("missing dashboard run receipt")
  end
end

## Caller-supplied observations come from trusted, scoped signal readers.
## Reuse run_id and the same trigger data when retrying admission.
pub fn admit_dashboard_run(pool :: PoolHandle, run :: DashboardRunRef, trigger :: DashboardTrigger) -> String!String do
  let (name, actor_id, signal) = trigger_args(trigger)
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scoped(conn, run.org_id, run.project_id)?
    query_value(conn,
      """
      SELECT public.dashboard_run_admit($1::bigint, $2::uuid, $3::public.dashboard_run_trigger,
        nullif($4, '')::uuid, $5::jsonb) AS value
      """,
      ["#{run.project_id}", run.run_id, name, actor_id, Json.encode(signal)])
  end)
end

## Call using the API pool for an authenticated owner or admin.
pub fn set_dashboard_autoplay(pool :: PoolHandle, org_id :: String, project_id :: Int,
  actor_id :: String, mode :: DashboardAutoplay) -> Bool!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scoped(conn, org_id, project_id)?
    let allowed = query_value(conn,
      "SELECT public.dashboard_set_autoplay($1::bigint, $2::uuid, $3::public.dashboard_autoplay) AS value",
      ["#{project_id}", actor_id, autoplay_name(mode)])?
    Ok(allowed == "t")
  end)
end

fn run_step(conn :: borrow PgConn, run :: DashboardRunRef, operation :: String, lease :: String,
  stage :: String, evidence :: String, published_revision :: String) -> Json!String do
  scoped(conn, run.org_id, run.project_id)?
  let receipt = query_value(conn,
    """
    SELECT public.dashboard_run_step($1::bigint, $2::uuid, $3, nullif($4, '')::uuid,
      nullif($5, '')::integer, nullif($6, '')::jsonb, nullif($7, '')::bigint)::text AS value
    """, ["#{run.project_id}", run.run_id, operation, lease, stage, evidence, published_revision])?
  Json.parse(receipt)
end

fn field_text(row :: Json, key :: String) -> String!String do
  Json.as_string(Json.object_get(row, key)?)
end

fn field_int(row :: Json, key :: String) -> Int!String do
  Option.ok_or(String.to_int(field_text(row, key)?), "invalid dashboard run #{key}")
end

fn optional_revision(row :: Json) -> Option<Int>!String do
  let value = Json.object_get(row, "base_revision")?
  if Json.encode(value) == "null" do
    Ok(None)
  else
    Ok(Some(field_int(row, "base_revision")?))
  end
end

pub fn claim_dashboard_run(pool :: PoolHandle, run :: DashboardRunRef) -> DashboardClaim!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let receipt = run_step(conn, run, "claim", "", "", "", "")?
    let status = field_text(receipt, "status")?
    if status != "claimed" do
      return Ok(Unavailable(status))
    end
    let stored = Json.object_get(receipt, "stages")?
    let stages = for index in 0..Json.array_length(stored)? do
      Json.array_get(stored, index)?
    end
    Ok(Claimed(DashboardRunAttempt {
      run: %{run | run_id: field_text(receipt, "run_id")?},
      lease: field_text(receipt, "lease")?,
      cutoff_ns: field_int(receipt, "cutoff_ns")?,
      base_revision: optional_revision(receipt)?,
      deletion_epoch: field_int(receipt, "deletion_epoch")?,
      excluded_records: Json.object_get(receipt, "excluded_records")?,
      autoplay: decode_autoplay(field_text(receipt, "autoplay")?)?,
      policy_epoch: field_int(receipt, "policy_epoch")?,
      trigger: field_text(receipt, "trigger")?,
      signal: Json.object_get(receipt, "signal")?,
      stages: stages
    }))
  end)
end

pub fn inspect_dashboard_run(pool :: PoolHandle, run :: DashboardRunRef) -> Json!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) -> run_step(conn, run, "read", "", "", "", "") end)
end

pub fn checkpoint_dashboard_stage(pool :: PoolHandle, attempt :: DashboardRunAttempt,
  stage :: DashboardRunStage, evidence :: Json) -> String!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let receipt = run_step(conn, attempt.run, "checkpoint", attempt.lease,
      "#{stage_number(stage)}", Json.encode(evidence), "")?
    field_text(receipt, "status")
  end)
end

fn lease_operation(pool :: PoolHandle, attempt :: DashboardRunAttempt, operation :: String) -> String!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) do
    let receipt = run_step(conn, attempt.run, operation, attempt.lease, "", "", "")?
    field_text(receipt, "status")
  end)
end

pub fn renew_dashboard_attempt(pool :: PoolHandle, attempt :: DashboardRunAttempt) -> String!String do
  lease_operation(pool, attempt, "renew")
end

pub fn release_dashboard_attempt(pool :: PoolHandle, attempt :: DashboardRunAttempt) -> String!String do
  lease_operation(pool, attempt, "release")
end

pub fn abandon_dashboard_run(pool :: PoolHandle, attempt :: DashboardRunAttempt) -> String!String do
  lease_operation(pool, attempt, "abandon")
end

## AddAndEdit carries maximum items added, pages added, items retired and items renamed.
## Every automatic budget forbids moving or resizing existing items.
pub fn dashboard_change_budget(attempt :: DashboardRunAttempt) -> DashboardChangeBudget!String do
  if autoplay_name(attempt.autoplay) != "automatic" do
    return Ok(Suggestions)
  end
  case (attempt.trigger, attempt.base_revision) do
    ("first_structured_events", None) -> Ok(AddAndEdit(24, 4, 0, 0))
    ("schema_change", _) -> Ok(AddAndEdit(3, 1, 0, 0))
    ("weekly_review", _) -> Ok(AddAndEdit(4, 0, 3, 3))
    ("registry_break", _) ->
      let broken = Json.object_get(attempt.signal, "broken_items")?
      let items = for index in 0..Json.array_length(broken)? do
        Json.as_string(Json.array_get(broken, index)?)?
      end
      Ok(RepairOnly(items))
    _ -> Ok(Suggestions)
  end
end

## Call inside a short READ COMMITTED transaction before writing any effects.
## Keep the transaction open through dashboard publication or suggestion writes and finish.
pub fn lock_dashboard_publication(conn :: borrow PgConn, attempt :: DashboardRunAttempt) -> DashboardPublication!String do
  let receipt = run_step(conn, attempt.run, "publication", attempt.lease, "", "", "")?
  case field_text(receipt, "status")? do
    "apply" ->
      case dashboard_change_budget(attempt)? do
        Suggestions -> Ok(Suggest)
        budget -> Ok(Apply(budget))
      end
    "suggest" -> Ok(Suggest)
    status -> Ok(Blocked(status))
  end
end

pub fn dashboard_run_actor_id(run :: DashboardRunRef) -> String = "run_#{run.run_id}"

## Supply the revision returned by the existing dashboard publisher, or None for suggestions/no-op.
## Propagate an error to roll back the surrounding publication transaction.
pub fn finish_dashboard_run(conn :: borrow PgConn, attempt :: DashboardRunAttempt, evidence :: Json,
  published_revision :: Option<Int>) -> Unit!String do
  let revision = Option.unwrap_or(Option.map(published_revision, fn number -> "#{number}" end), "")
  let receipt = run_step(conn, attempt.run, "finish", attempt.lease, "", Json.encode(evidence), revision)?
  let status = field_text(receipt, "status")?
  if status != "completed" do
    return Err("dashboard run finish refused: #{status}")
  end
  Ok(())
end
