from DashboardReferences import (
  DashboardRegistry, dashboard_array, check_item_references, check_page_references,
  check_query_references, dashboard_member, string
)
from DashboardShape import create_dashboard_shape_check
from QueryRelation import QueryParameter
from RecordJson import JsonValue, encode_json_value, parse_json_value

pub struct DashboardQueryLimits do
  timeout_ms :: Int
  max_rows_read :: Int
  max_result_rows :: Int
end

pub type DashboardResultShape do
  AggregateRows
  DistributionPeriods
  RetentionPeriods
  FunnelPeriods
  EventRows
  EntityRanking
  LogPage(Int)
  TimelinePage(Int)
end

pub struct DashboardCompiledQuery do
  project_id :: Int
  sql :: String
  parameters :: List<QueryParameter>
  # None for hot-only relations. Include comparison and cohort lookbacks for event reads.
  oldest_event_read_ns :: Option<Int>
  result_shape :: DashboardResultShape
end

pub type DashboardDataHealth do
  NoData
  AllZero
  HasData
end

pub struct DashboardExecution do
  duration_ms :: Int
  rows_read :: Int
  rows :: List<JsonValue>
  # The reader classifies the complete display result, including nested measures.
  health :: DashboardDataHealth
  group_count :: Int
end

pub struct DashboardValidation do
  load_registry :: Fun(Int) -> DashboardRegistry!String
  compile :: Fun(DashboardRegistry, JsonValue, Int) -> DashboardCompiledQuery!String
  execute :: Fun(DashboardCompiledQuery, DashboardQueryLimits) -> DashboardExecution!String
end

pub struct DashboardRefreshBudget do
  interval_ms :: Int
  query_ms :: Int
end

pub struct DashboardValidationScope do
  project_id :: Int
  now_ns :: Int
  agent :: Bool
  refresh :: DashboardRefreshBudget
end

struct ItemQuery do
  binding :: String
  query :: JsonValue
end

struct DashboardItem do
  id :: String
  page :: String
  spec :: List<(String, JsonValue)>
  group_limit :: Int
  queries :: List<ItemQuery>
end

struct MeasuredItem do
  item :: DashboardItem
  queries :: List<JsonValue>
  warnings :: List<String>
  cost_ms :: Int
end

fn at<T>(value :: T!String, stage :: String, location :: String) -> T!String do
  case value do
    Ok(payload) -> Ok(payload)
    Err(reason) -> Err("dashboard_validation_#{stage} #{location}: #{reason}")
  end
end

fn unique_members(value :: JsonValue) -> Unit!String do
  case value do
    JsonObject(entries) ->
      let keys = List.map(entries, fn ((key, _)) -> key end)
      if Set.size(Set.from_list(keys)) != List.length(keys) do
        return Err("JSON contains a duplicate object member")
      end
      for (_, child) in entries do
        unique_members(child)?
      end
      Ok(())
    JsonArray(values) ->
      for child in values do
        unique_members(child)?
      end
      Ok(())
    _ -> Ok(())
  end
end

fn read_snapshot(snapshot :: JsonValue) -> (List<JsonValue>, List<JsonValue>)!String do
  unique_members(snapshot)?
  let version = dashboard_member(snapshot, "spec_version")
  case (version, dashboard_member(snapshot, "pages"), dashboard_member(snapshot, "items")) do
    (JsonNumber(token), JsonArray(pages), JsonArray(items)) ->
      if !Regex.is_match(~r/\A[1-9][0-9]*\z/, token) do
        return Err("spec_version must be a positive integer")
      end
      Ok((pages, items))
    _ -> Err("expected a versioned dashboard snapshot with pages and items")
  end
end

fn placements(pages :: List<JsonValue>, items :: List<JsonValue>) -> Map<String, String>!String do
  let item_ids = List.map(items, fn item -> string(dashboard_member(item, "id")) end)
  let ids = Set.from_list(item_ids)
  if Set.size(ids) != List.length(items) do
    return Err("duplicate dashboard item ID")
  end
  let page_ids = List.map(pages, fn page -> string(dashboard_member(page, "id")) end)
  if Set.size(Set.from_list(page_ids)) != List.length(pages) do
    return Err("duplicate dashboard page ID")
  end
  let links = for page in pages do
    let id = string(dashboard_member(page, "id"))
    if !Regex.is_match(~r/\Apg_[0-9A-Za-z]{4,64}\z/, id) || string(dashboard_member(page, "title")) == "" do
      return Err("every page requires a page ID and title")
    end
    let sections = case dashboard_member(page, "sections") do
      JsonArray(values) -> values
      _ -> return Err("page #{id} requires a section list")
    end
    let section_ids = List.map(sections, fn section -> string(dashboard_member(section, "id")) end)
    if List.contains(section_ids, "") || Set.size(Set.from_list(section_ids)) != List.length(sections) do
      return Err("page #{id} requires distinct section IDs")
    end
    let references = for section in sections do
      case dashboard_member(section, "items") do
        JsonArray(values) ->
          for value in values do
            let item_id = string(value)
            if !Set.contains(ids, item_id) do
              return Err("page #{id} references missing item #{item_id}")
            end
            let entry = (item_id, id)
            entry
          end
        _ -> return Err("every section requires an item list")
      end
    end
    List.flatten(references)
  end
  let entries = List.flatten(links)
  let result = Map.from_list(entries)
  if Map.size(result) != List.length(items) || Map.size(result) != List.length(entries) do
    return Err("every dashboard item must appear in exactly one section")
  end
  Ok(result)
end

fn queries(item :: JsonValue) -> List<ItemQuery> do
  case dashboard_member(item, "query") do
    JsonNull ->
      let config = dashboard_member(item, "config")
      case dashboard_member(config, "bindings") do
        JsonObject(bindings) ->
          for (name, binding) in bindings do
            ItemQuery { binding: name, query: dashboard_member(binding, "query") }
          end
        _ -> []
      end
    query -> [ItemQuery { binding: "", query: query }]
  end
end

pub fn dashboard_group_limit(item :: JsonValue) -> Int do
  case string(dashboard_member(item, "primitive")) do
    "metric_tile" -> 1
    "timeseries" -> 24
    "funnel" -> 12
    "heatmap" -> 400
    "bar" ->
      let config = dashboard_member(item, "config")
      let limit = case dashboard_member(config, "limit") do
        JsonNumber(text) -> Option.unwrap_or(String.to_int(text), 50)
        _ -> 50
      end
      case dashboard_member(config, "other_bucket") do
        JsonBool(true) -> limit + 1
        _ -> limit
      end
    "entity_list" -> 500
    _ -> 10000
  end
end

fn check_item(registry :: DashboardRegistry, item :: JsonValue, by_item :: Map<String, String>,
  pages :: Set<String>) -> DashboardItem!String do
  let id = string(dashboard_member(item, "id"))
  let spec = case item do
    JsonObject(fields) -> fields
    _ -> return Err("dashboard_validation_shape item must be an object")
  end
  at(check_item_references(registry, item, pages), "references", id)?
  let item_queries = queries(item)
  for entry in item_queries do
    at(check_query_references(registry, entry.query), "references", query_label(id, entry.binding))?
  end
  Ok(DashboardItem {
    id: id, page: Map.get(by_item, id), spec: spec,
    group_limit: dashboard_group_limit(item), queries: item_queries
  })
end

fn query_label(item :: String, binding :: String) -> String do
  if binding == "" do item else "#{item}/bindings/#{binding}" end
end

fn compile_item(deps :: DashboardValidation, registry :: DashboardRegistry,
  item :: DashboardItem, now_ns :: Int) -> List<DashboardCompiledQuery>!String do
  Ok(for query in item.queries do
    let label = query_label(item.id, query.binding)
    let plan = at(deps.compile(registry, query.query, now_ns), "compilation", label)?
    if plan.project_id != registry.project_id || plan.sql == "" do
      return Err("dashboard_validation_compilation #{label}: compiler did not return a scoped query")
    end
    plan
  end)
end

pub fn dashboard_query_limits(plan :: DashboardCompiledQuery, current_ns :: Int) -> DashboardQueryLimits do
  let timeout = case plan.oldest_event_read_ns do
    Some(oldest) when oldest < current_ns - 60 * 86400000000000 -> 15000
    _ -> 5000
  end
  DashboardQueryLimits { timeout_ms: timeout, max_rows_read: 500000000, max_result_rows: 10000 }
end

fn execute_query(deps :: DashboardValidation, plan :: DashboardCompiledQuery, limits :: DashboardQueryLimits,
  label :: String) -> DashboardExecution!String do
  let result = at(deps.execute(plan, limits), "execution", label)?
  if result.duration_ms < 0 || result.duration_ms > limits.timeout_ms
    || result.rows_read < 0 || result.rows_read > limits.max_rows_read
    || List.length(result.rows) > limits.max_result_rows || result.group_count < 0 do
    return Err("dashboard_validation_execution #{label}: execution exceeded limits or returned invalid metrics")
  end
  Ok(result)
end

pub fn dashboard_health_warnings(result :: DashboardExecution, group_limit :: Int) -> List<String> do
  let data = if List.length(result.rows) == 0 do NoData else result.health end
  let warnings = case data do
    NoData -> ["query returned no display data"]
    AllZero -> ["query returned only zeros"]
    HasData -> []
  end
  if result.group_count > group_limit do
    warnings ++ ["query returned #{result.group_count} groups, above the display limit of #{group_limit}"]
  else
    warnings
  end
end

fn record_query(plan :: DashboardCompiledQuery, result :: DashboardExecution, binding :: String,
  long_range :: Bool) -> JsonValue do
  JsonObject([
    ("binding", JsonString(binding)),
    ("sql", JsonString(plan.sql)),
    ("parameters", JsonObject(List.map(plan.parameters,
      fn parameter -> (parameter.name, JsonString(parameter.value)) end))),
    ("long_range", JsonBool(long_range)),
    ("row_count", JsonNumber("#{List.length(result.rows)}")),
    ("rows_read", JsonNumber("#{result.rows_read}")),
    ("duration_ms", JsonNumber("#{result.duration_ms}")),
    ("sample_rows", JsonArray(List.take(result.rows, 10)))
  ])
end

fn measure_item(deps :: DashboardValidation, scope :: DashboardValidationScope,
  item :: DashboardItem, plans :: List<DashboardCompiledQuery>) -> MeasuredItem!String do
  let measures = for (query, plan) in List.zip(item.queries, plans) do
    let label = query_label(item.id, query.binding)
    let limits = dashboard_query_limits(plan, scope.now_ns)
    let result = execute_query(deps, plan, limits, label)?
    let warnings = dashboard_health_warnings(result, item.group_limit)
    if scope.agent && List.length(warnings) > 0 do
      return Err("dashboard_validation_health #{label}: #{String.join(warnings, "; ")}")
    end
    let measured = (record_query(plan, result, query.binding, limits.timeout_ms == 15000),
      List.map(warnings, fn reason -> "#{label}: #{reason}" end), result.duration_ms)
    measured
  end
  Ok(MeasuredItem {
    item: item,
    queries: List.map(measures, fn ((record, _, _)) -> record end),
    warnings: List.flat_map(measures, fn ((_, warnings, _)) -> warnings end),
    cost_ms: List.reduce(measures, 0, fn total, (_, _, ms) -> total + ms end)
  })
end

fn refresh_interval(scope :: DashboardValidationScope, page :: String, cost_ms :: Int) -> Int!String do
  let budget = scope.refresh
  if cost_ms <= budget.query_ms do
    return Ok(budget.interval_ms)
  end
  if scope.agent do
    return Err("dashboard_validation_budget #{page}: #{cost_ms} ms exceeds the page's #{budget.query_ms} ms refresh budget")
  end
  let multiple = 1 + (cost_ms - 1) / budget.query_ms
  if multiple > 9223372036854775807 / budget.interval_ms do
    return Err("dashboard_validation_budget #{page}: required refresh interval is out of range")
  end
  Ok(multiple * budget.interval_ms)
end

fn checked_item(scope :: DashboardValidationScope, measured :: MeasuredItem, page_cost :: Int) -> JsonValue!String do
  if List.length(measured.queries) == 0 do
    return Ok(JsonObject(measured.item.spec))
  end
  let interval = refresh_interval(scope, measured.item.page, page_cost)?
  let warnings = if interval > scope.refresh.interval_ms do
    measured.warnings ++ ["page refresh interval increased to #{interval} ms"]
  else
    measured.warnings
  end
  let metadata = JsonObject([
    ("queries", JsonArray(measured.queries)),
    ("warnings", JsonArray(List.map(warnings, fn warning -> JsonString(warning) end))),
    ("refresh_interval_ms", JsonNumber("#{interval}"))
  ])
  Ok(JsonObject(measured.item.spec ++ [("validation", metadata)]))
end

## The input contains raw ItemSpecs. Validation metadata is generated for publication.
pub fn validate_dashboard_snapshot(raw :: String, scope :: DashboardValidationScope,
  deps :: DashboardValidation) -> String!String do
  if scope.project_id < 1 || scope.project_id > 4294967295 || scope.now_ns < 0 do
    return Err("dashboard_validation_scope requires an authorized project and clock")
  end
  if scope.refresh.interval_ms < 1 || scope.refresh.query_ms < 1 do
    return Err("dashboard_validation_budget requires a positive refresh interval and query allowance")
  end
  if Bytes.length(Bytes.from_utf8(raw)) > 1048576 do
    return Err("dashboard_validation_shape snapshot: snapshot exceeds 1 MiB")
  end
  let snapshot = at(parse_json_value(raw), "shape", "snapshot")?
  let (pages, items) = at(read_snapshot(snapshot), "shape", "snapshot")?
  let check_shape = at(create_dashboard_shape_check(), "shape", "snapshot")?
  at(check_shape(items), "shape", "snapshot")?
  let by_item = at(placements(pages, items), "shape", "snapshot")?
  let registry = at(deps.load_registry(scope.project_id), "references", "registry")?
  if registry.project_id != scope.project_id do
    return Err("dashboard_validation_references registry project does not match the authorized project")
  end
  let page_ids = Set.from_list(List.map(pages, fn page -> string(dashboard_member(page, "id")) end))
  for page in pages do
    at(check_page_references(registry, page), "references", string(dashboard_member(page, "id")))?
  end
  let checked = for item in items do
    check_item(registry, item, by_item, page_ids)?
  end
  let compiled = for item in checked do
    compile_item(deps, registry, item, scope.now_ns)?
  end
  let measured = for (item, plans) in List.zip(checked, compiled) do
    measure_item(deps, scope, item, plans)?
  end
  let page_cost = List.reduce(measured, Map.new(), fn(totals, item) do
    let page = item.item.page
    let previous = if Map.has_key(totals, page) do Map.get(totals, page) else 0 end
    Map.put(totals, page, previous + item.cost_ms)
  end)
  let saved = for item in measured do
    checked_item(scope, item, Map.get(page_cost, item.item.page))?
  end
  case snapshot do
    JsonObject(fields) ->
      let updated = for (key, value) in fields do
        let child = if key == "items" do JsonArray(saved) else value end
        let entry = (key, child)
        entry
      end
      encode_json_value(JsonObject(updated))
    _ -> Err("dashboard_validation_shape snapshot must be an object")
  end
end
