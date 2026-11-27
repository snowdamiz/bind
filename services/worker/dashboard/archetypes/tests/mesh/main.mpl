from ArchetypeInput import ArchetypeInput
from Archetypes import generate_candidates
from CandidatePayload import Candidate, PresentationDependency, QueryDependency, array, item_spec, json_literal
from CompileCandidate import compile_candidate
from Scenarios import scenario

fn dependency_name(dependency :: QueryDependency) -> String do
  case dependency do
    QueryDependency.SeriesEntityRole -> "series_entity_role"
    QueryDependency.BreakdownForwardFormula -> "breakdown_forward_formula"
    QueryDependency.ProjectEventFilter -> "project_event_filter"
    QueryDependency.ActiveParserCoverage -> "active_parser_coverage"
  end
end

fn presentation_dependency(dependency :: PresentationDependency) -> String do
  case dependency do
    PresentationDependency.SeriesMeasureProjection -> "series_measure_projection"
    PresentationDependency.RegistryGroupLogs -> "registry_group_logs"
  end
end

fn compile_payload(input :: ArchetypeInput, ir :: Json) -> String!String do
  let sql = compile_candidate(input, ir)?
  if !String.contains(sql, "project_id = 19") do
    return Err("compiled query lost the authorized project fence")
  end
  Ok(sql)
end

fn verify(input :: ArchetypeInput, request :: Json) -> Unit!String do
  let ir = Json.object_get(request, "query")?
  let requirement = Json.object_get(request, "requires")?
  if !Json.is_null(requirement) do
    let dependency = Json.as_string(requirement)?
    let expected = case dependency do
      "series_entity_role" -> "Unsupported query column for this source."
      "breakdown_forward_formula" -> "breakdown measure reference is outside the available measures"
      _ -> return Err("expected a compiler dependency")
    end
    case compile_candidate(input, ir) do
      Err(reason) when reason == expected ->
        println(dependency)
        return Ok(())
      Err(reason) -> return Err("unexpected compiler rejection: #{reason}")
      Ok(_) -> return Err("query capability changed: #{dependency}")
    end
  end
  let sql = compile_payload(input, ir)?
  if Json.as_bool(Json.object_get(request, "scalar_tile")?)? do
    let series_time = Json.object_get(ir, "time")?
    let range = Json.as_string(Json.object_get(series_time, "range")?)?
    let time = json { range: range, compare: "previous_period" }
    let scalar = json { kind: "scalar", time: time, source: Json.object_get(ir, "source")?,
      measures: Json.object_get(ir, "measures")? }
    let _ = compile_payload(input, scalar)?
  end
  println(sql)
  Ok(())
end

fn emit(candidate :: Candidate) do
  let (query_ir, requirement) = case candidate.query do
    Executable(ir) -> (ir, None)
    RequiresCompiler(ir, dependency) -> (ir, Some(dependency_name(dependency)))
    RequiresIR(dependency) -> (json_literal("null"), Some(dependency_name(dependency)))
  end
  let views = for view in candidate.presentations do
    let payload = case item_spec(candidate, view.primitive, "itm_" <> candidate.key, "run_ArchetypeFixture") do
      Some(item) -> item
      None -> json_literal("null")
    end
    json { primitive: view.primitive, config: view.config, item: payload,
      requires: Option.map(view.dependency, presentation_dependency) }
  end
  let row = json { key: candidate.key, archetype: candidate.archetype, ids: candidate.bound_ids,
    title: candidate.title, reason: candidate.reason, page: candidate.page, relevance: candidate.relevance_percent,
    query: query_ir, requires: requirement, views: array(views) }
  println(Json.encode(row))
end

fn run() -> Unit!String do
  let input = scenario(Env.get("BIND_ARCHETYPE_SCENARIO", "positive"))?
  if Env.get("BIND_ARCHETYPE_ACTION", "") == "compile" do
    return verify(input, Json.parse(IO.read_line()?)?)
  end
  for candidate in generate_candidates(input) do
    emit(candidate)
  end
  Ok(())
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(reason) ->
      io_eprintln(reason)
      Process.exit(1)
  end
end
