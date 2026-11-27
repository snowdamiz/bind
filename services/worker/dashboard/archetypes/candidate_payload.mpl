pub type QueryDependency do
  SeriesEntityRole
  BreakdownForwardFormula
  ProjectEventFilter
  ActiveParserCoverage
end

pub type PresentationDependency do
  SeriesMeasureProjection
  RegistryGroupLogs
end

pub struct Presentation do
  primitive :: String
  config :: Json
  width :: Int
  height :: Int
  dependency :: Option<PresentationDependency>
end

pub type CandidateQuery do
  Executable(Json)
  RequiresCompiler(Json, QueryDependency)
  RequiresIR(QueryDependency)
end

pub struct Candidate do
  key :: String
  archetype :: String
  bound_ids :: List<String>
  title :: String
  reason :: String
  page :: String
  relevance_percent :: Int
  query :: CandidateQuery
  presentations :: List<Presentation>
end

pub fn compare_ids(a :: String, b :: String) -> Int do
  if a < b do -1 else if a == b do 0 else 1 end
end

pub fn label(value :: String, fallback :: String, max_length :: Int) -> String do
  let cleaned = String.trim(value)
  if cleaned == "" do
    fallback
  else if String.length(cleaned) > max_length do
    String.slice(cleaned, 0, max_length)
  else
    cleaned
  end
end

pub fn json_literal(body :: String) -> Json do
  case Json.parse(body) do
    Ok(value) -> value
    Err(reason) -> panic("invalid archetype JSON: #{reason}")
  end
end

pub fn array(values :: List<Json>) -> Json do
  json_literal("[" <> String.join(List.map(values, Json.encode), ",") <> "]")
end

pub fn event_source(id :: String) -> Json do
  json { event: id }
end

pub fn events_source(events :: List<String>) -> Json do
  case events do
    [event] -> event_source(event)
    _ -> json { events: events }
  end
end

pub fn project_source() -> Json do
  json { scope: "project" }
end

pub fn series(source :: Json, measures :: List<Json>, groups :: List<String>,
  range :: String, interval :: String, compare_previous :: Bool) -> Json do
  let time = if compare_previous do
    json { range: range, interval: interval, compare: "previous_period" }
  else
    json { range: range, interval: interval }
  end
  json { kind: "series", source: source, time: time, measures: array(measures), group_by: groups }
end

pub fn aggregate(name :: String, operation :: String) -> Json do
  json { name: name, agg: operation }
end

pub fn measure(name :: String, operation :: String, field :: String) -> Json do
  json { name: name, agg: operation, field: field }
end

pub fn formula(name :: String, expression :: String) -> Json do
  json { name: name, formula: expression }
end

pub fn breakdown(source :: Json, group :: String, measures :: List<Json>,
  order :: String, range :: String, limit :: Int, other :: Bool, filters :: List<Json>) -> Json do
  json { kind: "breakdown", source: source, time: json { range: range },
    measures: array(measures), group_by: [group], limit: limit, filters: array(filters),
    sort: json { by: order, direction: "desc" }, other_bucket: other }
end

pub fn column(key :: String, title :: String, format :: String) -> Json do
  json { key: key, label: title, format: format }
end

pub fn presentation(primitive :: String, config :: Json, width :: Int, height :: Int) -> Presentation do
  Presentation { primitive: primitive, config: config, width: width, height: height, dependency: None }
end

pub fn tile(format :: String, good :: String, sparkline :: Bool) -> Presentation do
  presentation("metric_tile", json { format: format, compare: "previous_period",
    good_direction: good, sparkline: sparkline }, 4, 2)
end

pub fn chart(style :: String, format :: String, stack :: Bool) -> Presentation do
  presentation("timeseries", json { style: style, y_format: format, stack: stack }, 8, 4)
end

pub fn bar(limit :: Int, other :: Bool) -> Presentation do
  presentation("bar", json { orientation: "horizontal", limit: limit, other_bucket: other }, 6, 4)
end

pub fn table(dimension :: Json, value :: Json, order :: String, link_logs :: Bool) -> Presentation do
  let columns = [dimension, value]
  let sort = json { column: order, direction: "desc" }
  let config = if link_logs do
    let row_link = json { to: "logs", filters_from: ["time", "group"] }
    json { columns: array(columns), sort: sort, row_link: row_link }
  else
    json { columns: array(columns), sort: sort }
  end
  presentation("table", config, 8, 4)
end

pub fn account_list(columns :: List<Json>) -> Presentation do
  let row_link = json { to: "entity_timeline", entity: "account", filters_from: ["time", "entity"] }
  presentation("entity_list", json { entity: "account", columns: array(columns), row_link: row_link }, 8, 5)
end

## Materialize a declared presentation for a new item/run. A schema-valid
## draft can still carry a compiler or presentation dependency on its candidate.
pub fn item_spec(candidate :: Candidate, primitive :: String, item_id :: String, run_id :: String) -> Option<Json> do
  let query_ir = case candidate.query do
    Executable(ir) -> ir
    RequiresCompiler(ir, _) -> ir
    RequiresIR(_) -> return None
  end
  let selected = List.find(candidate.presentations, fn view -> view.primitive == primitive end)
  Option.map(selected, fn(view) do
    let layout = json { w: view.width, h: view.height }
    let ownership = json { origin: "agent", pinned: false, user_modified: array([]) }
    let provenance = json { created_by: "dashboard-agent", run: run_id,
      reason: candidate.reason, archetype: candidate.archetype }
    json { spec_version: 1, id: item_id, primitive: primitive, title: candidate.title,
      description: candidate.reason, query: query_ir, config: view.config,
      layout: layout, ownership: ownership, provenance: provenance }
  end)
end
