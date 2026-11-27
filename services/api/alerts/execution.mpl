from Alerts.Spec import AlertComparison, AlertQuery, Builtin, RuleSpec
from DashboardQuery.Execution import DashboardQueryError, prepare_dashboard_query
from DeletionJournal import read_project_deletions
from EventVisibility import EventDeletions, EventDeletionJournal
from Ir.AggregateIr import decode_aggregate_ir
from QueryExecution import QueryExecutor, QueryScope, ScopedQuery, execute
from QueryRelation import QueryParameter, ScopedRelation
from RecordJson import JsonValue, encode_json_value

pub type SaveError do
  InvalidRule(String)
  QueryUnavailable
end

struct Cost do
  rows_read :: Int
  result_rows :: Int
  duration_ms :: Int
end

fn dimension(name :: String) -> String do
  case name do
    "event" -> "event_id"
    "template" -> "template_id"
    _ -> name
  end
end

fn rollup_query(project :: Int, spec :: Builtin, from_ns :: Int, until_ns :: Int) -> ScopedQuery do
  let (table, aggregate, extra) = case spec.name do
    "error_count" -> ("template_counts_1m", "sumIf(record_count, severity >= 17)", "")
    "error_rate" -> ("template_counts_1m",
      "100.0 * sumIf(record_count, severity >= 17) / nullIf(sum(record_count), 0)", "")
    "event_count" -> ("template_counts_1m", "sum(record_count)", " AND event_id != 0")
    "active_actors" -> ("event_counts_1m", "uniqHLL12Merge(actors_hll)", "")
    _ -> ("template_counts_1m", "sum(record_count)", "")
  end
  let groups = List.map(spec.groups, dimension)
  let select = String.join(groups ++ ["#{aggregate} AS m0"], ", ")
  let group = if groups == [] do "" else
    let keys = String.join(groups, ", ")
    " GROUP BY #{keys} ORDER BY m0 DESC, #{keys} LIMIT 50"
  end
  let filters = for (key, _) in spec.scope do
    # Hex parameters preserve literal bytes through the ClickHouse HTTP decoder.
    " AND #{key} = unhex({alert_#{key}:String})"
  end
  let scope_params = for (key, value) in spec.scope do
    QueryParameter { name: "param_alert_#{key}", value: Bytes.to_hex(Bytes.from_utf8(value)) }
  end
  let sql = """
    SELECT #{select} FROM bind.#{table}
    WHERE project_id = {alert_project:UInt32}
      AND minute >= toDateTime({alert_from:UInt32}, 'UTC')
      AND minute < toDateTime({alert_until:UInt32}, 'UTC')#{extra}#{String.join(filters, "")}#{group}
    """
  let parameters = [
    QueryParameter { name: "param_alert_project", value: "#{project}" },
    QueryParameter { name: "param_alert_from", value: "#{from_ns / 1_000_000_000}" },
    QueryParameter { name: "param_alert_until", value: "#{until_ns / 1_000_000_000}" }
  ] ++ scope_params
  ScopedQuery {
    statement: ScopedRelation { project_id: project, sql: sql, parameters: parameters },
    from_ns: from_ns, bucket: None
  }
end

fn ir_query(pool :: PoolHandle, org :: String, journal :: EventDeletionJournal,
  fields :: List<(String, JsonValue)>, from_ns :: Int, until_ns :: Int, compare :: Bool,
  now_ns :: Int) -> Result<ScopedQuery, SaveError> do
  let compare = if compare do [("compare", JsonString("previous_period"))] else [] end
  let time = JsonObject([("from_ns", JsonString("#{from_ns}")), ("until_ns", JsonString("#{until_ns}"))] ++ compare)
  let input = JsonObject(fields ++ [("time", time)])
  let wire = Result.map_err(encode_json_value(input), fn err -> SaveError.InvalidRule(err) end)?
  let ir = Result.map_err(decode_aggregate_ir(wire, now_ns), fn err -> SaveError.InvalidRule(err) end)?
  case prepare_dashboard_query(pool, org, journal, ir, now_ns / 1_000_000) do
    Ok(plan) -> Ok(%{plan.query | bucket: None})
    Err(DashboardQueryError.InvalidQuery(reason)) -> Err(SaveError.InvalidRule(reason))
    Err(DashboardQueryError.QueryUnavailable) -> Err(SaveError.QueryUnavailable)
  end
end

fn prepare(pool :: PoolHandle, org :: String, journal :: EventDeletionJournal,
  rule :: RuleSpec, now_ns :: Int) -> Result<List<ScopedQuery>, SaveError> do
  let minute_ns = 60_000_000_000
  let until = ((now_ns - rule.delay_ns) / minute_ns) * minute_ns
  let from = until - rule.window_ns
  case rule.query do
    AlertQuery.Ir(fields) ->
      let compare = case rule.comparison do
        Some(AlertComparison.PreviousWindow) -> true
        _ -> false
      end
      let current = ir_query(pool, org, journal, fields, from, until, compare, now_ns)?
      case rule.comparison do
        Some(AlertComparison.Offset(offset)) ->
          let prior = ir_query(pool, org, journal, fields, from - offset, until - offset, false, now_ns)?
          Ok([current, prior])
        _ -> Ok([current])
      end
    AlertQuery.Rollup(spec) ->
      # Aggregate rollups carry no record IDs. Require proof that no
      # record exclusions need to be applied before reading them.
      case journal.deletions do
        EventDeletions.ExcludeRecords([]) -> ()
        _ -> return Err(SaveError.QueryUnavailable)
      end
      let current = rollup_query(journal.project_id, spec, from, until)
      case rule.comparison do
        Some(AlertComparison.PreviousWindow) ->
          Ok([current, rollup_query(journal.project_id, spec, from - rule.window_ns, from)])
        Some(AlertComparison.Offset(offset)) ->
          Ok([current, rollup_query(journal.project_id, spec, from - offset, until - offset)])
        None -> Ok([current])
      end
    AlertQuery.NoQuery -> Ok([])
  end
end

fn measure(executor :: QueryExecutor, scope :: QueryScope,
  plan :: ScopedQuery) -> Result<Cost, SaveError> do
  let result = Result.map_err(execute(executor, scope, plan), fn _ -> SaveError.QueryUnavailable end)?
  let body = Result.map_err(Json.parse(result.body), fn _ -> SaveError.QueryUnavailable end)?
  let stats = Result.map_err(Json.object_get(body, "statistics"), fn _ -> SaveError.QueryUnavailable end)?
  let rows = Result.map_err(Json.object_get(stats, "rows_read"), fn _ -> SaveError.QueryUnavailable end)?
  let read = Result.map_err(Json.as_int(rows), fn _ -> SaveError.QueryUnavailable end)?
  if read < 0 do return Err(SaveError.QueryUnavailable) end
  Ok(Cost { rows_read: read, result_rows: result.rows, duration_ms: result.age_ms })
end

pub fn validate_execution(pool :: PoolHandle, executor :: Option<QueryExecutor>, org :: String,
  scope :: QueryScope, rule :: RuleSpec, now_ns :: Int) -> Result<String, SaveError> do
  let source = case rule.query do
    AlertQuery.NoQuery -> return Ok(Json.encode(json { execution: "not_applicable" }))
    AlertQuery.Ir(_) -> "ir"
    AlertQuery.Rollup(_) -> "rollup"
  end
  let authority = Result.map_err(read_project_deletions(pool, org, scope.project_id),
    fn _ -> SaveError.QueryUnavailable end)?
  if authority.epoch != scope.deletion_epoch do
    return Err(SaveError.QueryUnavailable)
  end
  let plans = prepare(pool, org, authority.journal, rule, now_ns)?
  let engine = Option.ok_or(executor, SaveError.QueryUnavailable)?
  let costs = for plan in plans do measure(engine, scope, plan)? end
  let read = List.reduce(costs, 0, fn total, cost -> total + cost.rows_read end)
  let rows = List.reduce(costs, 0, fn total, cost -> total + cost.result_rows end)
  let elapsed = List.reduce(costs, 0, fn total, cost -> total + cost.duration_ms end)
  case rule.query do
    AlertQuery.Ir(_) when read > 5_000_000 && rule.cadence == "1m" ->
      return Err(SaveError.InvalidRule("A raw query reading over five million rows requires at least a five-minute cadence."))
    _ -> ()
  end
  Ok(Json.encode(json { execution: "measured", rows_read: read, result_rows: rows,
    duration_ms: elapsed, source: source, statements: List.length(plans) }))
end
