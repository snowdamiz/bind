from EventVisibility import (
  EventDeletionJournal,
  EventDeletions,
  EventIdentity,
  EventVisibilitySnapshot,
  PublishedEventMember
)
from Kinds.Funnel.Compiler import FunnelEntityColumn, FunnelQuery, FunnelStep, compile_funnel
from Logs import ClickHouseLogReader, scoped_log_request
from Options import check_options, fixture_options
from QueryRelation import QueryWindow, RelationSource, ScopedRelation

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(error) ->
      panic(error)
      require(result)
  end
end

fn expect_error(result :: ScopedRelation!String, expected :: String) -> Unit!String do
  case result do
    Err(error) when error == expected -> Ok(())
    Err(error) -> Err("expected #{expected}, got #{error}")
    Ok(_) -> Err("expected #{expected}, query compiled")
  end
end

fn check_validation(window :: QueryWindow, source :: RelationSource, journal :: EventDeletionJournal,
  funnel :: FunnelQuery) -> Unit!String do
  let first = List.head(funnel.steps)
  let second = List.head(List.drop(funnel.steps, 1))
  let compile = fn input -> compile_funnel(1, window, source, journal, input) end
  let steps_error = "funnel requires 2 to 32 ordered steps"
  expect_error(compile(%{funnel | steps: []}), steps_error)?
  expect_error(compile(%{funnel | steps: [first]}), steps_error)?
  let too_many = for _index in 0..33 do
    first
  end
  expect_error(compile(%{funnel | steps: too_many}), steps_error)?
  let maximum = for index in 1..33 do
    %{first | event_id: U64.parse("#{index}")?}
  end
  let boundary_source = RelationSource.EventRows(
    EventVisibilitySnapshot { project_id: 1, pending: [], published: [], dirty: [] },
    List.map(maximum, fn step -> step.event_id end))
  let boundary = compile_funnel(1, window, boundary_source, journal, %{funnel | steps: maximum})?
  if List.length(boundary.parameters) != 35 do
    return Err("expected 32 bound step events plus the three window parameters")
  end
  expect_error(compile(%{funnel | steps: [first, first]}), "funnel step events must be distinct")?
  expect_error(compile(%{funnel | window_ms: 0}), "funnel window must be positive milliseconds")?
  let foreign = U64.parse("404")?
  let zero = U64.parse("0")?
  let event_error = "funnel step event is outside the authorized source"
  expect_error(compile(%{funnel | steps: [first, %{second | event_id: foreign}]}), event_error)?
  expect_error(compile(%{funnel | steps: [first, %{second | event_id: zero}]}), event_error)?
  let entity_error = "funnel steps must share one registered entity and column"
  expect_error(compile(%{funnel | steps: [first, %{second | entity_id: "ent_Other"}]}), entity_error)?
  expect_error(compile(%{funnel | steps: [first, %{second | entity_column: FunnelEntityColumn.Account}]}), entity_error)?
  expect_error(compile_funnel(1, window, RelationSource.LogRows, journal, funnel),
    "funnel requires an authorized event source")?
  expect_error(compile_funnel(1, window, source, %{journal | project_id: 2}, funnel),
    "query and deletion journal require the same authorized project")?
  expect_error(compile_funnel(2, window, source, %{journal | project_id: 2}, funnel),
    "event relation requires 1 to 64 event IDs for the authorized project")?
  expect_error(compile_funnel(1, %{window | until_ns: window.from_ns}, source, journal, funnel),
    "query requires a nonempty half-open time window")?
  Ok(())
end

fn fixture() -> Unit!String do
  let mode = Env.get("FIXTURE_MODE", "run")
  let variant = Env.get("FIXTURE_VARIANT", "baseline")
  let grouped = Env.get("FIXTURE_GROUP", "") != ""
  let project = Env.get_int("FIXTURE_PROJECT", 1)
  let from_ms = Env.get_int("FIXTURE_FROM_MS", 1700000000000)
  let span_ms = Env.get_int("FIXTURE_SPAN_MS", 50)
  let window = QueryWindow { from_ns: from_ms * 1000000, until_ns: (from_ms + span_ms) * 1000000 }
  let ids = for id in ["9007199254740993", "102", "103"] do
    U64.parse(id)?
  end
  let unrelated = U64.parse("999")?
  let template = U64.parse("15")?
  let (superseded_id, published_id, removed_id) = if variant == "baseline" do
    ("200", "210", "18446744073709551615")
  else if grouped do
    ("400", "410", "18446744073709551613")
  else
    ("300", "310", "18446744073709551614")
  end
  let superseded = U64.parse(superseded_id)?
  let published = U64.parse(published_id)?
  let removed = U64.parse(removed_id)?
  let prior = EventIdentity { template_id: template, parser_version: 1, generation: 0, rec_seq: superseded }
  let members = [
    PublishedEventMember {
      current: %{prior | parser_version: 2, generation: 8}, prior: Some(prior)
    },
    PublishedEventMember {
      current: %{prior | parser_version: 2, generation: 8, rec_seq: published}, prior: None
    }
  ]
  let snapshot = if project == 1 do
    EventVisibilitySnapshot { project_id: project, pending: [7], published: members, dirty: [] }
  else
    EventVisibilitySnapshot { project_id: project, pending: [], published: [], dirty: [] }
  end
  let deletions = if Env.get("FIXTURE_DELETED", "no") == "yes" do
    EventDeletions.ProjectDeleted
  else
    EventDeletions.ExcludeRecords([removed])
  end
  let journal = EventDeletionJournal { project_id: project, deletions: deletions }
  let source = RelationSource.EventRows(snapshot, ids ++ [unrelated])
  let (entity_id, entity_column) = if Env.get("FIXTURE_ENTITY", "actor") == "account" do
    ("ent_Workspace", FunnelEntityColumn.Account)
  else
    ("ent_User", FunnelEntityColumn.Actor)
  end
  let steps = List.map(ids, fn id ->
    FunnelStep { event_id: id, entity_id: entity_id, entity_column: entity_column }
  end)
  let query = FunnelQuery { window_ms: 10, steps: steps }
  if mode == "validate" do
    check_validation(window, source, journal, query)?
    check_options(window, source, journal, steps, unrelated)?
    println("Funnel validation passed")
    return Ok(())
  end
  let compiled = if variant == "baseline" do
    compile_funnel(project, window, source, journal, query)?
  else
    fixture_options(project, window, source, journal, steps, unrelated, variant)?
  end
  if mode == "golden" do
    println(compiled.sql)
    println("BINDINGS")
    for parameter in compiled.parameters do
      println("#{parameter.name}=#{parameter.value}")
    end
    return Ok(())
  end
  let reader = ClickHouseLogReader {
    endpoint: Env.get("FIXTURE_CLICKHOUSE", ""), user: "fixture_funnel_reader", password: ""
  }
  let request = List.reduce(compiled.parameters,
    scoped_log_request(reader, Env.get_int("FIXTURE_SCOPE_PROJECT", compiled.project_id), 12000, 4096),
    fn request, parameter -> Http.query(request, parameter.name, parameter.value) end)
  let format = if grouped do "JSONCompactEachRow" else "TabSeparatedRaw" end
  let response = Http.send(Http.body(request, compiled.sql <> "\nFORMAT #{format}"))?
  if response.status != 200 do
    return Err("funnel query failed: #{response.body}")
  end
  println(String.trim(response.body))
  Ok(())
end

fn main() do
  require(fixture())
end
