from DashboardReferences import DashboardRegistry, dashboard_array, dashboard_member, string
from DashboardRegistrySource import read_dashboard_registry
from DashboardSave import DashboardSaveActor, DashboardSaveRequest, publish_dashboard_save, validate_dashboard_save
from DashboardValidation import (
  DashboardCompiledQuery, DashboardDataHealth, DashboardExecution,
  DashboardQueryLimits, DashboardRefreshBudget, DashboardResultShape, DashboardValidation
)
from EventVisibility import EventDeletionJournal, EventVisibilitySnapshot
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import ParserFieldEra, QueryWindow, ReadFieldType, RelationSource, ResolvedReadField
from RecordJson import JsonValue, parse_json_value
from Kinds.Series.Series import SeriesAggregation, SeriesColumn, SeriesInterval, SeriesMeasure, SeriesPeriods, SeriesQuery, compile_series

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(message) ->
      panic(message)
      require(result)
  end
end

fn day() -> Int do
  86400000000000
end

fn fixture_compile(registry :: DashboardRegistry, query :: JsonValue, now :: Int) -> DashboardCompiledQuery!String do
  println("compile")
  let kind = string(dashboard_member(query, "kind"))
  if kind != "series" && kind != "scalar" do
    return Err("fixture compiles scalar and series only")
  end
  let timing = dashboard_member(query, "time")
  let span = case string(dashboard_member(timing, "range")) do
    "7d" -> 7 * day()
    "30d" -> 30 * day()
    "31d" -> 31 * day()
    _ -> return Err("fixture time range is unsupported")
  end
  let periods = case string(dashboard_member(timing, "compare")) do
    "previous_period" -> SeriesPeriods.PreviousPeriod
    _ -> SeriesPeriods.Current
  end
  let project = registry.project_id
  let source = string(dashboard_member(dashboard_member(query, "source"), "event"))
  let event_id = Map.get(registry.events, source).storage_id
  let template = U64.parse("99")?
  let snapshot = EventVisibilitySnapshot { project_id: project, pending: [], published: [], dirty: [] }
  let journal = EventDeletionJournal { project_id: project, deletions: ExcludeRecords([]) }
  let attempts = for measure in dashboard_array(dashboard_member(query, "measures")) do
    let name = string(dashboard_member(measure, "name"))
    let id = string(dashboard_member(measure, "field"))
    let attempt = if id == "" do
      (SeriesMeasure.Aggregate(name, SeriesAggregation.Count, None, []), [])
    else
      let field = Map.get(registry.fields, id)
      let resolved = ResolvedReadField {
        field_id: id, event_id: event_id, field_type: field.field_type,
        eras: [ParserFieldEra { template_id: template, parser_version: 1, slot: FixedSlot(1) }]
      }
      (SeriesMeasure.Aggregate(name, SeriesAggregation.Sum, Some(SeriesColumn.Field(id)), []), [resolved])
    end
    attempt
  end
  let compiled = compile_series(project, RelationSource.EventRows(snapshot, [event_id]), journal,
    List.flat_map(attempts, fn attempt -> Tuple.second(attempt) end), SeriesQuery {
      window: QueryWindow { from_ns: now - span, until_ns: now },
      interval: SeriesInterval.Seconds(86400),
      periods: periods, filters: [], group_by: [],
      measures: List.map(attempts, fn attempt -> Tuple.first(attempt) end)
    })?
  let from = if string(dashboard_member(timing, "compare")) == "previous_period" do now - 2 * span else now - span end
  Ok(DashboardCompiledQuery {
    project_id: compiled.project_id, sql: compiled.sql, parameters: compiled.parameters,
    oldest_event_read_ns: Some(from), result_shape: DashboardResultShape.AggregateRows
  })
end

fn read_clickhouse(plan :: DashboardCompiledQuery, limits :: DashboardQueryLimits) -> DashboardExecution!String do
  let username = if limits.timeout_ms == 15000 do "save_dash_long" else "save_dash" end
  let client = ClickHouseLogReader { endpoint: Env.get("SAVE_CLICKHOUSE", ""), user: username, password: "" }
  let sql = plan.sql <> "\nFORMAT JSON"
  let request = scoped_log_request(client, plan.project_id, limits.timeout_ms, 1000000)
  let bound = List.reduce(plan.parameters, request,
    fn request, parameter -> Http.query(request, parameter.name, parameter.value) end)
  let response = Http.send(Http.body(bound, sql))?
  if response.status != 200 do
    return Err(response.body)
  end
  let result = Json.parse(response.body)?
  let stats = Json.object_get(result, "statistics")?
  let duration_s = Json.as_float(Json.object_get(stats, "elapsed")?)?
  let metrics = parse_json_value(response.body)?
  let data = dashboard_array(dashboard_member(metrics, "data"))
  let health = if List.length(data) == 0 do NoData else HasData end
  Ok(DashboardExecution {
    duration_ms: Float.to_int(duration_s * 1000.0),
    rows_read: Json.as_int(Json.object_get(stats, "rows_read")?)?,
    rows: data, health: health, group_count: 1
  })
end

fn fixture_execute(plan :: DashboardCompiledQuery, limits :: DashboardQueryLimits) -> DashboardExecution!String do
  println("execute #{limits.timeout_ms} #{limits.max_rows_read} #{limits.max_result_rows}")
  if Env.get("SAVE_EXECUTION", "") == "real" do
    return read_clickhouse(plan, limits)
  end
  let mode = Env.get("SAVE_EXECUTION", "")
  let value = if mode == "zero" do "0" else "42" end
  let row = JsonObject([("m0", JsonNumber(value))])
  let sample = for _ in 0..12 do row end
  let healthy = DashboardExecution {
    duration_ms: 75, rows_read: 100, rows: sample, health: HasData, group_count: 1
  }
  case mode do
    "empty" -> Ok(%{healthy | rows: [], health: NoData})
    "zero" -> Ok(%{healthy | health: AllZero})
    "groups" -> Ok(%{healthy | group_count: 25})
    "slow" -> Ok(%{healthy | duration_ms: limits.timeout_ms + 1})
    "reads" -> Ok(%{healthy | rows_read: limits.max_rows_read + 1})
    "rows" ->
      let rows = for _ in 0..(limits.max_result_rows + 1) do row end
      Ok(%{healthy | rows: rows})
    "driver-error" -> Err("query cancelled by reader")
    _ -> Ok(healthy)
  end
end

fn main() do
  let pool = require(Pool.open(Env.get("SAVE_PG_URL", ""), 1, 2, 2000))
  let project = Env.get_int("SAVE_PROJECT", 1)
  let head = case Env.get_int("SAVE_HEAD", 0) do
    0 -> None
    value -> Some(value)
  end
  let author = case Env.get("SAVE_ACTOR", "") do
    "agent" -> DashboardSaveActor.Agent
    "chat" -> DashboardSaveActor.Chat
    _ -> DashboardSaveActor.User
  end
  let request = DashboardSaveRequest {
    project_id: project, expected_head: head, snapshot: require(File.read(Env.get("SAVE_SNAPSHOT", ""))),
    author: author, actor_id: "fixture", trigger: "manual_edit", summary: "Save dashboard",
    suggested: 0
  }
  let org_id = Env.get("SAVE_ORG", "")
  let deps = DashboardValidation {
    load_registry: fn id -> read_dashboard_registry(pool, org_id, id) end,
    compile: fixture_compile, execute: fixture_execute
  }
  let budget = DashboardRefreshBudget { interval_ms: 30000, query_ms: Env.get_int("SAVE_BUDGET", 1000) }
  let now = Env.get_int("SAVE_NOW_NS", 0)
  let result = case validate_dashboard_save(request, now, budget, deps) do
    Ok(snapshot) ->
      Repo.transaction(pool, fn(conn :: borrow PgConn) do
        let changes = "[{\"op\":\"add_item\",\"item\":\"itm_AAAA\",\"reason\":\"Fixture\"}]"
        publish_dashboard_save(conn, request, snapshot, changes)
      end)
    Err(error) -> Err(error)
  end
  case result do
    Ok(revision) -> println("saved #{revision}")
    Err(error) -> println("rejected #{error}")
  end
end
