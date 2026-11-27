from AcceptedPatchWire import read_suggestion_base
from ArchetypeInput import ArchetypeInput, AuthorizedEvent, AuthorizedField, FieldStats
from DashboardCandidateExecution import read_candidate_query_scope
from DashboardNegativeSignals import read_dashboard_negative_signals
from DashboardRanking import ArchetypeUsage, RankingInput, RankingProfile, Suppression
from DashboardRetirement import RetirementEvidence
from DashboardRuns import DashboardRunAttempt, DashboardRunRef
from FieldStats import FieldStatsProject, FieldStatsRefresh, refresh_scoped_field_stats
from Logs import ClickHouseLogReader
from PatchEvidence import CurrentAdmission, PatchBase
from PatchSnapshot import PatchLayout, by_id, id_of, refs, sections, value_text
from PatchTypes import CandidateOption, CurrentItemSpec, CurrentPageSpec, CurrentSectionSpec, ItemEvidence, PatchText, ScopeChoices, group_fields
from ProfileOutput import ProfileOutput, decode_profile
from QueryExecution import QueryScope
from RankIdentity import visible_identity
from RankingQuery import read_query_value
from RecordJson import JsonValue, encode_json_value

pub type DashboardCoordinatorError do
  Retry(String)
  Permanent(String)
  Stopped(String)
end

## The source uses one cutoff and the claimed record exclusions for every observation.
pub struct DashboardLoadBasis do
  run :: DashboardRunRef
  cutoff_ns :: Int
  base_revision :: Option<Int>
  authority :: QueryScope
  excluded_records :: Json
end

pub struct DashboardObservations do
  archetypes :: ArchetypeInput
  last_seen_by_event :: Map<String, Int>
  project_events_7d :: Option<Int>
  project_last_seen :: Option<Int>
  usage_by_archetype :: Map<String, ArchetypeUsage>
  retirements :: Map<String, RetirementEvidence>
  scope :: ScopeChoices
end deriving(Json)

pub struct LoadedDashboard do
  registry_epoch :: Int
  base_hash :: String
  observations :: DashboardObservations
  suppressions :: List<Suppression>
end deriving(Json)

pub fn retry<T>(value :: T!String) -> T!DashboardCoordinatorError do
  case value do
    Ok(payload) -> Ok(payload)
    Err(reason) -> Err(Retry(reason))
  end
end

pub fn permanent<T>(value :: T!String) -> T!DashboardCoordinatorError do
  case value do
    Ok(payload) -> Ok(payload)
    Err(reason) -> Err(Permanent(reason))
  end
end

pub fn scoped(conn :: borrow PgConn, run :: DashboardRunRef) -> Unit!String do
  let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '5000ms'", [])?
  let _ = Pg.query(conn, "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
    [run.org_id, "#{run.project_id}"])?
  Ok(())
end

pub fn load_profile(pool :: PoolHandle, attempt :: DashboardRunAttempt,
  repo :: Option<Int>) -> Option<ProfileOutput>!DashboardCoordinatorError do
  let id = case repo do
    None -> return Ok(None)
    Some(id) when id > 0 -> id
    _ -> return Err(Permanent("invalid dashboard profile repository"))
  end
  let rows = retry(Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scoped(conn, attempt.run)?
    Pg.query(conn, """
      SELECT profile::text AS profile FROM public.app_profiles
      WHERE project_id = $1::bigint AND repo_id = $2::bigint
        AND project_id = public.event_visibility_project()
        AND updated_at <= to_timestamp($3::numeric / 1000000000)
      """, ["#{attempt.run.project_id}", "#{id}", "#{attempt.cutoff_ns}"])
  end))?
  case rows do
    [] -> Ok(None)
    [row] ->
      let value = permanent(Json.parse(Map.get(row, "profile")))?
      Result.map_err(Result.map(decode_profile(value), fn profile -> Some(profile) end),
        fn _ -> Permanent("invalid saved dashboard app profile") end)
    _ -> Err(Permanent("ambiguous dashboard app profile"))
  end
end

pub fn read_base(pool :: PoolHandle, attempt :: DashboardRunAttempt) -> PatchBase!DashboardCoordinatorError do
  let run = attempt.run
  let revision = Option.map(attempt.base_revision, fn number -> "#{number}" end)
  let snapshot = case revision do
    None -> """{"spec_version":1,"pages":[],"items":[]}"""
    Some(number) ->
      let rows = retry(Repo.transaction(pool, fn(conn :: borrow PgConn) do
        scoped(conn, run)?
        Pg.query(conn, """
          SELECT snapshot::text AS snapshot FROM public.dashboard_revisions
          WHERE project_id = $1::bigint AND revision = $2::bigint
            AND project_id = public.event_visibility_project()
          """, ["#{run.project_id}", number])
      end))?
      case rows do
        [row] -> Map.get(row, "snapshot")
        _ -> return Err(Stopped("stale_revision"))
      end
  end
  Ok(PatchBase { project_id: run.project_id, run: run.run_id, revision: revision, snapshot: snapshot })
end

pub fn hash_text(value :: String) -> String = Crypto.sha256_hex(Bytes.from_utf8(value))

pub fn query_scope(pool :: PoolHandle, attempt :: DashboardRunAttempt,
  expected_registry :: Option<Int>) -> QueryScope!DashboardCoordinatorError do
  let scope = retry(read_candidate_query_scope(pool, attempt.run.org_id, attempt.run.project_id))?
  if scope.deletion_epoch != attempt.deletion_epoch do
    return Err(Stopped("deletion_changed"))
  end
  if Option.is_some(expected_registry) && expected_registry != Some(scope.registry_snapshot) do
    return Err(Stopped("registry_changed"))
  end
  Ok(scope)
end

fn statistics_fields(event :: AuthorizedEvent, selected :: Json, count :: Int) -> List<AuthorizedField> do
  List.map(event.fields, fn(field) do
    case Json.object_get(selected, field.id) do
      Ok(value) ->
        let null_rate = case Json.object_get(value, "null_rate") |> Result.and_then(fn cell -> Json.as_float(cell) end) do
          Ok(number) -> Some(number)
          Err(_) -> None
        end
        let distinct = case Json.object_get(value, "distinct_count") |> Result.and_then(fn cell -> Json.as_int(cell) end) do
          Ok(number) -> Some(number)
          Err(_) -> None
        end
        let samples = Option.map(null_rate, fn rate -> Float.to_int(Int.to_float(count) * (1.0 - rate)) end)
        let stats = FieldStats { null_rate: null_rate, distinct_values: distinct, non_null_values: samples }
        let enriched = %{field | stats_7d: Some(stats)}
        enriched
      Err(_) -> field
    end
  end)
end

fn merge_field_statistics(pool :: PoolHandle, attempt :: DashboardRunAttempt,
  observations :: DashboardObservations) -> DashboardObservations!DashboardCoordinatorError do
  let events = observations.archetypes.events
  if List.length(events) == 0 do return Ok(observations) end
  let run = attempt.run
  let ids = Json.encode(List.map(events, fn event -> event.id end))
  let rows = retry(Repo.transaction(pool, fn(conn :: borrow PgConn) do
    scoped(conn, run)?
    Pg.query(conn, """
      SELECT id, result::text AS payload
      FROM jsonb_array_elements_text($1::jsonb) AS requested(id)
      CROSS JOIN LATERAL public.read_field_stats($2::bigint, id, $3::bigint) AS result
      WHERE (result->>'cutoff_ns')::bigint = $4::bigint
      """, [ids, "#{run.project_id}", "#{attempt.deletion_epoch}", "#{attempt.cutoff_ns}"])
  end))?
  let observed = Map.from_list(List.map(events, fn event -> (event.id, event.events_7d) end))
  let records = for row in rows do
    let id = Map.get(row, "id")
    let value = permanent(Json.parse(Map.get(row, "payload")))?
    let count = permanent(Json.as_int(permanent(Json.object_get(value, "event_count"))?))?
    let fields = permanent(Json.object_get(value, "fields"))?
    let seen = case Json.object_get(value, "last_seen_ms") |> Result.and_then(fn cell -> Json.as_int(cell) end) do
      Ok(ms) -> Some(ms / 1000)
      Err(_) -> None
    end
    let entry = (id, (count, fields, seen))
    entry
  end
  # A late arrival can change the visible population between two reads at the
  # same cutoff. Keep the reader's count, freshness and coverage together.
  let compatible = List.filter(records, fn((id, (count, _, seen))) ->
    (!Map.has_key(observed, id) || Option.unwrap_or(Map.get(observed, id), count) == count)
      && (!Map.has_key(observations.last_seen_by_event, id) || Some(Map.get(observations.last_seen_by_event, id)) == seen)
  end)
  let by_event = Map.from_list(compatible)
  let hydrated = for event in events do
    if !Map.has_key(by_event, event.id) do
      event
    else
      let (count, fields, _) = Map.get(by_event, event.id)
      %{event | events_7d: Some(count), fields: statistics_fields(event, fields, count)}
    end
  end
  let seen = List.reduce(compatible, observations.last_seen_by_event, fn(seen, (id, (_, _, at))) do
    case at do
      Some(seconds) -> Map.put(seen, id, seconds)
      None -> Map.delete(seen, id)
    end
  end)
  Ok(%{observations | archetypes: %{observations.archetypes | events: hydrated}, last_seen_by_event: seen})
end

pub fn load_dashboard(pool :: PoolHandle, attempt :: DashboardRunAttempt, base :: PatchBase,
  statistics :: Fun(DashboardRunRef) -> Option<ClickHouseLogReader>!DashboardCoordinatorError,
  observe :: Fun(DashboardLoadBasis) -> DashboardObservations!DashboardCoordinatorError) -> LoadedDashboard!DashboardCoordinatorError do
  let run = attempt.run
  let scope = query_scope(pool, attempt, None)?
  if attempt.trigger == "first_structured_events" do
    case statistics(run)? do
      Some(reader) ->
        let project = FieldStatsProject { project_id: run.project_id, org_id: run.org_id }
        let _ = retry(refresh_scoped_field_stats(pool, reader, FieldStatsRefresh {
          project: project, cutoff_ns: attempt.cutoff_ns }))?
        ()
      None -> ()
    end
  end
  let basis = DashboardLoadBasis { run: run, cutoff_ns: attempt.cutoff_ns, base_revision: attempt.base_revision,
    authority: scope, excluded_records: attempt.excluded_records }
  let observations = merge_field_statistics(pool, attempt, observe(basis)?)?
  let signals = retry(Repo.transaction(pool, fn(conn :: borrow PgConn) ->
    read_dashboard_negative_signals(conn, run.org_id, run.project_id) end))?
  let _ = query_scope(pool, attempt, Some(scope.registry_snapshot))?
  Ok(LoadedDashboard { registry_epoch: scope.registry_snapshot, base_hash: hash_text(base.snapshot),
    observations: observations, suppressions: signals.suppressions })
end

pub fn rank_input(base :: PatchBase, loaded :: LoadedDashboard, profile :: Option<ProfileOutput>,
  cutoff :: Int) -> RankingInput!DashboardCoordinatorError do
  let (_, layout) = permanent(read_suggestion_base(base))?
  let visible = for item in layout.items do
    let query = case read_query_value(item, "query") do
      JsonNull -> None
      value -> Some(permanent(Json.parse(permanent(encode_json_value(value))?))?)
    end
    let provenance = read_query_value(item, "provenance")
    let archetype = value_text(provenance, "archetype")
    permanent(visible_identity(query, None, if archetype == "" do None else Some(archetype) end,
      value_text(item, "primitive"), loaded.observations.archetypes.events))?
  end
  let observations = loaded.observations
  Ok(RankingInput { now: cutoff / 1000000000,
    profile: Option.map(profile, fn value -> RankingProfile { app_kind: value.app_kind, business_model: value.business_model } end),
    events: observations.archetypes.events, last_seen_by_event: observations.last_seen_by_event,
    project_events_7d: observations.project_events_7d, project_last_seen: observations.project_last_seen,
    usage_by_archetype: observations.usage_by_archetype, suppressions: loaded.suppressions, visible: visible })
end

pub fn planner_pages(layout :: PatchLayout, current :: List<CurrentAdmission>) -> List<CurrentPageSpec>!String do
  Ok(for page in layout.pages do
    let blocks = for section in sections(page) do
      let items = for id in refs(section) do
        let item = Option.ok_or(by_id(layout.items, id), "missing item in dashboard base section")?
        let primitive = value_text(item, "primitive")
        let title = value_text(item, "title")
        let admission = List.find(current, fn row -> row.item == id end)
        let (fields, options) = case admission do
          Some(row) -> (row.fields, row.options)
          None -> ([], [])
        end
        let evidence = ItemEvidence { groupable: List.length(group_fields(options)) > 0, fields: fields, options: options,
          fallback: PatchText { title: title, description: None }, text_tokens: [] }
        CurrentItemSpec { id: id, note: primitive == "note", evidence: evidence }
      end
      CurrentSectionSpec { id: id_of(section), items: items }
    end
    CurrentPageSpec { id: id_of(page), sections: blocks }
  end)
end

pub fn current_evidence(layout :: PatchLayout, events :: List<AuthorizedEvent>) -> List<CurrentAdmission>!String do
  let allowed = List.flat_map(events, fn event -> event.fields end)
  let items = for item in layout.items do
    let value = read_query_value(item, "query")
    case value do
      JsonNull -> []
      _ ->
        let query = Json.parse(encode_json_value(value)?)?
        let groups = case read_query_value(value, "group_by") do
          JsonArray(entries) ->
            List.flat_map(entries, fn entry ->
              case entry do
                JsonString(id) when List.any(allowed, fn field -> field.id == id && field.grouping_allowed end) -> [id]
                _ -> []
              end
            end)
          _ -> []
        end
        let kind = value_text(value, "kind")
        let options = if List.contains(["series", "breakdown", "funnel"], kind) do
          List.map(groups, fn id -> CandidateOption.BreakdownField(id) end)
        else
          []
        end
        [CurrentAdmission { item: id_of(item), query: query, fields: groups, group_fields: groups, options: options }]
    end
  end
  Ok(List.flatten(items))
end
