from DashboardReferences import DashboardEvent, DashboardField, DashboardRegistry, array, member, string
from DashboardSave import DashboardSaveActor, DashboardSaveRequest, save_dashboard
from DashboardValidation import (
  DashboardCompiledQuery, DashboardDataHealth, DashboardExecution,
  DashboardQueryLimits, DashboardRefreshBudget, DashboardValidation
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

fn check_shape(items :: String) -> Unit!String do
  let request = Http.build(:post, Env.get("SAVE_SHAPE", "")) |> Http.body(items) |> Http.timeout(3000)
  let response = Http.send(request)?
  if response.status == 200 do Ok(()) else Err(response.body) end
end

fn read_catalog(conn :: borrow PgConn, project :: Int) -> DashboardRegistry!String do
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{project}"])?
  let events = Pg.query(conn, "SELECT id, storage_id::text FROM public.registry_event_types", [])?
  let fields = Pg.query(conn,
    """
    SELECT id, event_type_id, field_type, slot, entity_id, (retired_at IS NOT NULL)::text AS retired
    FROM public.registry_fields
    """, [])?
  let entities = Pg.query(conn, "SELECT id FROM public.registry_entities", [])?
  let decoded_events = for row in events do
    let id = Map.get(row, "id")
    let bindings = List.filter(fields, fn field ->
      Map.get(field, "event_type_id") == id && Map.get(field, "entity_id") != ""
        && Map.get(field, "retired") == "false"
    end)
    let roles = List.map(bindings, fn field -> (Map.get(field, "slot"), Map.get(field, "entity_id")) end)
    let storage_id = U64.parse(Map.get(row, "storage_id"))?
    let entry = (id, DashboardEvent { storage_id: storage_id, retired: false, entity_roles: Map.from_list(roles) })
    entry
  end
  let decoded_fields = for row in fields do
    let id = Map.get(row, "id")
    let field_type = if Map.get(row, "field_type") == "int" do
      ReadFieldType.IntegerField
    else
      ReadFieldType.TextField
    end
    let field = DashboardField {
      event_id: Map.get(row, "event_type_id"), field_type: field_type, retired: Map.get(row, "retired") == "true"
    }
    let entry = (id, field)
    entry
  end
  Ok(DashboardRegistry {
    project_id: project, events: Map.from_list(decoded_events), fields: Map.from_list(decoded_fields),
    entities: Set.from_list(List.map(entities, fn row -> Map.get(row, "id") end))
  })
end

fn day() -> Int do
  86400000000000
end

fn fixture_compile(registry :: DashboardRegistry, query :: JsonValue, now :: Int) -> DashboardCompiledQuery!String do
  println("compile")
  let kind = string(member(query, "kind"))
  if kind != "series" && kind != "scalar" do
    return Err("fixture compiles scalar and series only")
  end
  let timing = member(query, "time")
  let span = case string(member(timing, "range")) do
    "7d" -> 7 * day()
    "30d" -> 30 * day()
    "31d" -> 31 * day()
    _ -> return Err("fixture time range is unsupported")
  end
  let periods = case string(member(timing, "compare")) do
    "previous_period" -> SeriesPeriods.PreviousPeriod
    _ -> SeriesPeriods.Current
  end
  let project = registry.project_id
  let source = string(member(member(query, "source"), "event"))
  let event_id = Map.get(registry.events, source).storage_id
  let template = U64.parse("99")?
  let snapshot = EventVisibilitySnapshot { project_id: project, pending: [], published: [], dirty: [] }
  let journal = EventDeletionJournal { project_id: project, deletions: ExcludeRecords([]) }
  let attempts = for measure in array(member(query, "measures")) do
    let name = string(member(measure, "name"))
    let id = string(member(measure, "field"))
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
  let from = if string(member(timing, "compare")) == "previous_period" do now - 2 * span else now - span end
  Ok(DashboardCompiledQuery {
    project_id: compiled.project_id, sql: compiled.sql, parameters: compiled.parameters,
    oldest_event_read_ns: Some(from)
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
  let data = array(member(metrics, "data"))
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
    changes: "[{\"op\":\"add_item\",\"item\":\"itm_AAAA\",\"reason\":\"Fixture\"}]", suggested: 0
  }
  let deps = DashboardValidation {
    check_shape: check_shape,
    load_registry: fn id -> Repo.transaction(pool, fn(conn :: borrow PgConn) -> read_catalog(conn, id) end) end,
    compile: fixture_compile, execute: fixture_execute
  }
  let budget = DashboardRefreshBudget { interval_ms: 30000, query_ms: Env.get_int("SAVE_BUDGET", 1000) }
  let now = Env.get_int("SAVE_NOW_NS", 0)
  case save_dashboard(pool, request, now, budget, deps) do
    Ok(revision) -> println("saved #{revision}")
    Err(error) -> println("rejected #{error}")
  end
end
