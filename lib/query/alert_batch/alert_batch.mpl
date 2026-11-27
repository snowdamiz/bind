from DeletionJournal import DeletionDecision
from EventVisibility import EventDeletions
from HistoricalGrid import HistoricalGrid, expand_history
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import QueryParameter, ScopedRelation

pub type AlertMetric do
  LogCount
  ErrorCount
  ErrorRate
  EventCount
  ActiveActors
  OtherQuery
end

pub struct AlertRead do
  key :: String
  metric :: AlertMetric
  from_ns :: Int
  horizon_ns :: Int
  delay_ns :: Int
  scope :: List<(String, String)>
  groups :: List<String>
end

pub type RollupSource do
  TemplateCounts
  EventActors
end deriving(Eq)

pub struct RollupRange do
  project_id :: Int
  source :: RollupSource
  from_ns :: Int
  horizon_ns :: Int
end deriving(Eq)

pub struct RollupCoverage do
  revision :: String
  template_event_counts_current :: Bool
end

pub struct RollupAuthority do
  deletion :: DeletionDecision
  watermark_ns :: Int
  coverage :: Option<RollupCoverage>
end

pub type BaseSource do
  ScopedLogs
  ScopedEvents
  OriginalQuery
end deriving(Display)

pub type FallbackReason do
  UnsupportedRule
  UnalignedWindow
  ActorDelayTooShort
  JournalExclusions
  RollupUnverified
  AuthorityChanged
  BindingBudgetExceeded
end deriving(Display)

pub type HoldReason do
  ProjectDeleted
  AuthorityUnavailable
end deriving(Display)

pub type MetricValue do
  Count(U64)
  Percent(Float)
end

pub struct AlertGroup do
  keys :: List<String>
  value :: MetricValue
end

pub type AlertObservation do
  Scalar(Option<MetricValue>)
  Breakdown(List<AlertGroup>)
end

pub type AlertReadOutcome do
  RollupRead(Int, AlertObservation)
  BaseRead(BaseSource, FallbackReason)
  Hold(HoldReason)
  ReadFailed(String)
end

pub struct AlertReadResult do
  key :: String
  outcome :: AlertReadOutcome
end

struct Filter do
  column :: String
  kind :: String
  value :: String
end

struct EligibleRead do
  read :: AlertRead
  range :: RollupRange
  filters :: List<Filter>
end

fn base_source(metric :: AlertMetric) -> BaseSource do
  case metric do
    EventCount -> ScopedEvents
    ActiveActors -> ScopedEvents
    OtherQuery -> OriginalQuery
    _ -> ScopedLogs
  end
end

fn fallback(read :: AlertRead, reason :: FallbackReason) -> AlertReadOutcome do
  BaseRead(base_source(read.metric), reason)
end

fn column(name :: String) -> String do
  case name do
    "event" -> "event_id"
    "template" -> "template_id"
    _ -> name
  end
end

fn scope_filter(name :: String, value :: String) -> Filter!FallbackReason do
  case name do
    "env" | "service" ->
      let bytes = Bytes.from_utf8(value)
      if Bytes.length(bytes) > 256 do return Err(UnsupportedRule) end
      Ok(Filter { column: column(name), kind: "String", value: Bytes.to_hex(bytes) })
    "event" | "template" ->
      let id = Result.map_err(U64.parse(value), fn _ -> UnsupportedRule end)?
      Ok(Filter { column: column(name), kind: "UInt64", value: U64.to_string(id) })
    "severity" ->
      let number = Option.ok_or(String.to_int(value), UnsupportedRule)?
      if number < 0 || number > 255 do return Err(UnsupportedRule) end
      Ok(Filter { column: name, kind: "UInt8", value: "#{number}" })
    _ -> Err(UnsupportedRule)
  end
end

fn name_order(a :: String, b :: String) -> Int do
  if a == b do 0 else if a < b do -1 else 1 end
end

fn eligible(project_id :: Int, read :: AlertRead) -> EligibleRead!FallbackReason do
  let source = rollup_source(read.metric)?
  let dimensions = case source do
    EventActors -> ["env", "event"]
    TemplateCounts -> ["env", "service", "event", "template", "severity"]
  end
  let scope_names = List.map(read.scope, fn((name, _)) -> name end)
  if Set.size(Set.from_list(scope_names)) != List.length(scope_names)
    || Set.size(Set.from_list(read.groups)) != List.length(read.groups)
    || List.length(read.groups) > 2
    || !List.all(scope_names ++ read.groups, fn name -> List.contains(dimensions, name) end) do
    return Err(UnsupportedRule)
  end
  if read.from_ns % 60_000_000_000 != 0 || read.horizon_ns % 60_000_000_000 != 0
    || read.horizon_ns / 1_000_000_000 > 4_294_967_295 do
    return Err(UnalignedWindow)
  end
  if source == EventActors && read.delay_ns < 300_000_000_000 do
    return Err(ActorDelayTooShort)
  end
  let ordered = List.sort(read.scope, fn((a, _), (b, _)) -> name_order(a, b) end)
  let filters = for (name, value) in ordered do scope_filter(name, value)? end
  Ok(EligibleRead { read: read, filters: filters, range: RollupRange {
    project_id: project_id, source: source, from_ns: read.from_ns, horizon_ns: read.horizon_ns
  } })
end

fn bind(name :: String, value :: String) -> QueryParameter do
  QueryParameter { name: "param_#{name}", value: value }
end

fn qualifiers(metric :: AlertMetric) -> List<String> do
  case metric do
    EventCount -> ["event_id != 0"]
    ActiveActors -> ["event_id != 0", "event_count > 0"]
    _ -> []
  end
end

fn predicate(item :: EligibleRead, bindings :: Map<(String, String), String>) -> String do
  let terms = for filter in item.filters do
    let name = Map.get(bindings, (filter.kind, filter.value))
    let value = "{#{name}:#{filter.kind}}"
    let literal = if filter.kind == "String" do "unhex(#{value})" else value end
    "#{filter.column} = #{literal}"
  end
  let terms = qualifiers(item.read.metric) ++ terms
  if terms == [] do "1" else String.join(terms, " AND ") end
end

fn aggregate(metric :: AlertMetric, condition :: String) -> String do
  case metric do
    ErrorCount -> "sumIf(record_count, #{condition} AND severity >= 17)"
    ErrorRate ->
      "100.0 * sumIf(record_count, #{condition} AND severity >= 17) / nullIf(sumIf(record_count, #{condition}), 0)"
    ActiveActors -> "uniqHLL12MergeIf(actors_hll, #{condition})"
    _ -> "sumIf(record_count, #{condition})"
  end
end

fn metric_alias(index :: Int) -> String = "m#{index}"

fn group_alias(index :: Int) -> String = "g#{index}"

fn compile(range :: RollupRange, items :: List<EligibleRead>, groups :: List<String>) -> ScopedRelation!FallbackReason do
  let literals = List.flat_map(items, fn item ->
    List.map(item.filters, fn filter -> (filter.kind, filter.value) end) end)
  let unique = List.reduce(literals, [], fn seen, key ->
    if List.contains(seen, key) do seen else List.append(seen, key) end end)
  let names = Map.from_list(List.map(List.enumerate(unique), fn((index, key)) -> (key, "a#{index}") end))
  let parameters = [
    bind("project", "#{range.project_id}"),
    bind("start", "#{range.from_ns / 1_000_000_000}"),
    bind("end", "#{range.horizon_ns / 1_000_000_000}")
  ] ++ List.map(List.enumerate(unique), fn((index, (_, value))) -> bind("a#{index}", value) end)
  # Names and values are URL-safe hex or decimal, so this is their encoded size.
  let size = List.reduce(parameters, 0, fn total, parameter ->
    total + String.length(parameter.name) + String.length(parameter.value) + 2 end)
  if List.length(items) > 100 || List.length(parameters) > 512 || size > 6000 do
    return Err(BindingBudgetExceeded)
  end
  let table = case range.source do
    TemplateCounts -> "template_counts_1m"
    EventActors -> "event_counts_1m"
  end
  let (select, suffix) = case (groups, items) do
    ([], _) ->
      let metrics = for (index, item) in List.enumerate(items) do
        let condition = predicate(item, names)
        "if(countIf(#{condition}) = 0, NULL, #{aggregate(item.read.metric, condition)}) AS #{metric_alias(index)}"
      end
      (metrics, "")
    (_, [item]) ->
      let keys = for (index, name) in List.enumerate(groups) do "#{column(name)} AS #{group_alias(index)}" end
      let order = String.join(List.map(List.enumerate(groups), fn((index, _)) -> group_alias(index) end), ", ")
      let suffix = " AND #{predicate(item, names)} GROUP BY #{order} ORDER BY m0 DESC, #{order} LIMIT 50"
      (keys ++ ["#{aggregate(item.read.metric, "1")} AS m0"], suffix)
    _ -> return Err(UnsupportedRule)
  end
  let sql = """
SELECT #{String.join(select, ", ")}
FROM bind.#{table}
WHERE project_id = {project:UInt32}
  AND minute >= toDateTime({start:UInt32}, 'UTC')
  AND minute < toDateTime({end:UInt32}, 'UTC')#{suffix}
"""
  Ok(ScopedRelation { project_id: range.project_id, sql: sql, parameters: parameters })
end

pub fn rollup_source(metric :: AlertMetric) -> RollupSource!FallbackReason do
  case metric do
    OtherQuery -> Err(FallbackReason.UnsupportedRule)
    ActiveActors -> Ok(RollupSource.EventActors)
    _ -> Ok(RollupSource.TemplateCounts)
  end
end

## The caller checks coverage and deletion before executing this fixed rollup plan.
pub fn compile_rollup_history(project :: Int,
  read :: AlertRead,
  grid :: HistoricalGrid) -> ScopedRelation!String do
  let item = Result.map_err(eligible(project, read), fn reason -> "#{reason}" end)?
  if grid.window_ns % 60_000_000_000 != 0
    || Option.unwrap_or(grid.comparison_offset_ns, 0) % 60_000_000_000 != 0 do
    return Err("Historical rollups require whole-minute windows and offsets.")
  end
  let table = case item.range.source do
    TemplateCounts -> "template_counts_1m"
    EventActors -> "event_counts_1m"
  end
  let bindings = Map.from_list(List.map(List.enumerate(item.filters),
    fn((index, filter)) -> ((filter.kind, filter.value), "history_filter#{index}") end))
  let group_columns = List.map(read.groups, column)
  let group_key = if group_columns == [] do
    "''"
  else
    let fields = List.map(group_columns, fn name -> "hex(toString(#{name}))" end)
    "toJSONString([#{String.join(fields, ", ")}])"
  end
  let columns = case item.range.source do
    TemplateCounts -> "record_count, env, service, severity, event_id, template_id"
    EventActors -> "event_count, actors_hll, env, event_id"
  end
  let sql = """
SELECT toDateTime64(minute, 9, 'UTC') AS ts, #{columns}
FROM bind.#{table}
WHERE project_id = {project:UInt32}
  AND minute >= toDateTime({start:UInt32}, 'UTC')
  AND minute < toDateTime({end:UInt32}, 'UTC')
  AND #{predicate(item,
    bindings)}
"""
  let parameters = [
    bind("project", "#{project}"),
    bind("start", "#{read.from_ns / 1_000_000_000}"),
    bind("end", "#{read.horizon_ns / 1_000_000_000}")
  ]
    ++ (for ((_, value), name) in Map.to_list(bindings) do
      bind(name, value)
    end)
  let relation = expand_history(ScopedRelation {
      project_id: project,
      sql: sql,
      parameters: parameters
    },
    grid)
  let sql = """
SELECT #{group_key} AS history_key, history_slot, history_period,
  toString(#{aggregate(read.metric,
    "1")}) AS history_value
FROM (#{relation.sql})
GROUP BY history_key, history_slot, history_period
"""
  Ok(%{relation | sql: sql})
end

fn fetch(reader :: ClickHouseLogReader, relation :: ScopedRelation, limit :: Int) -> Json!String do
  let request = scoped_log_request(reader, relation.project_id, 2000, 2_097_152)
    |> Http.query("default_format", "JSON")
    |> Http.query("output_format_json_quote_64bit_integers", "1")
    |> Http.query("max_execution_time", "2")
    |> Http.query("max_rows_to_read", "50000000")
    |> Http.body(relation.sql)
  let bound = List.reduce(relation.parameters, request, fn handle, item ->
    Http.query(handle, item.name, item.value) end)
  let response = Result.map_err(Http.send(bound), fn _ -> "ClickHouse alert read transport failed" end)?
  if response.status != 200 || Map.has_key(response.headers, "x-clickhouse-exception-code") do
    return Err("ClickHouse alert read failed: HTTP #{response.status}")
  end
  let payload = Json.parse(response.body)?
  let stats = Json.object_get(payload, "statistics")?
  let read = Json.as_int(Json.object_get(stats, "rows_read")?)?
  let count = Json.as_int(Json.object_get(payload, "rows")?)?
  let data = Json.object_get(payload, "data")?
  if read < 0 || read > 50_000_000 || count < 0 || count > limit || count != Json.array_length(data)? do
    return Err("ClickHouse alert read returned invalid row counts")
  end
  Ok(data)
end

fn metric_value(cell :: Json, metric :: AlertMetric) -> MetricValue!String do
  case metric do
    ErrorRate ->
      let value = Json.as_float(cell)?
      if !(value >= 0.0 && value <= 100.0) do return Err("invalid alert error rate") end
      Ok(Percent(value))
    _ -> Ok(Count(U64.parse(Json.as_string(cell)?)?))
  end
end

fn group_key(cell :: Json, dimension :: String) -> String!String do
  case dimension do
    "event" | "template" -> Ok(U64.to_string(U64.parse(Json.as_string(cell)?)?))
    "severity" ->
      let value = Json.as_int(cell)?
      if value < 0 || value > 255 do return Err("invalid alert severity") end
      Ok("#{value}")
    _ -> Json.as_string(cell)
  end
end

fn decode(data :: Json, items :: List<EligibleRead>, groups :: List<String>) -> List<AlertObservation>!String do
  case (groups, items) do
    ([], _) ->
      if Json.array_length(data)? != 1 do return Err("alert aggregate requires one row") end
      let row = Json.array_get(data, 0)?
      let values = for (index, item) in List.enumerate(items) do
        let cell = Json.object_get(row, metric_alias(index))?
        if Json.is_null(cell) do Scalar(None) else Scalar(Some(metric_value(cell, item.read.metric)?)) end
      end
      Ok(values)
    (_, [item]) ->
      let count = Json.array_length(data)?
      let rows = for row_index in 0..count do
        let row = Json.array_get(data, row_index)?
        let keys = for (index, name) in List.enumerate(groups) do
          group_key(Json.object_get(row, group_alias(index))?, name)?
        end
        AlertGroup { keys: keys, value: metric_value(Json.object_get(row, "m0")?, item.read.metric)? }
      end
      Ok([Breakdown(rows)])
    _ -> Err("invalid alert breakdown plan")
  end
end

fn checked_authority(range :: RollupRange,
  authority :: Fun(RollupRange) -> RollupAuthority!String) -> RollupAuthority!HoldReason do
  let current = Result.map_err(authority(range), fn _ -> AuthorityUnavailable end)?
  if current.deletion.journal.project_id != range.project_id || current.deletion.epoch < 0 do
    return Err(AuthorityUnavailable)
  end
  case current.deletion.journal.deletions do
    EventDeletions.ProjectDeleted -> Err(HoldReason.ProjectDeleted)
    _ -> Ok(current)
  end
end

fn safe_coverage(range :: RollupRange, current :: RollupAuthority) -> RollupCoverage!FallbackReason do
  case current.deletion.journal.deletions do
    EventDeletions.ExcludeRecords([]) -> ()
    _ -> return Err(JournalExclusions)
  end
  let lag = if range.source == EventActors do 180_000_000_000 else 0 end
  if current.watermark_ns < lag || range.horizon_ns > current.watermark_ns - lag do
    return Err(RollupUnverified)
  end
  case current.coverage do
    Some(coverage) when coverage.revision != "" -> Ok(coverage)
    _ -> Err(RollupUnverified)
  end
end

fn covered(coverage :: RollupCoverage, item :: EligibleRead) -> Bool do
  case item.read.metric do
    EventCount -> coverage.template_event_counts_current
    _ -> true
  end
end

fn results(items :: List<EligibleRead>, outcome :: Fun(EligibleRead) -> AlertReadOutcome) -> List<AlertReadResult> do
  List.map(items, fn item -> AlertReadResult { key: item.read.key, outcome: outcome(item) } end)
end

fn read_group(reader :: ClickHouseLogReader, range :: RollupRange, items :: List<EligibleRead>, groups :: List<String>,
  authority :: Fun(RollupRange) -> RollupAuthority!String) -> List<AlertReadResult> do
  let before = case checked_authority(range, authority) do
    Ok(current) -> current
    Err(reason) -> return results(items, fn _ -> Hold(reason) end)
  end
  let coverage = case safe_coverage(range, before) do
    Ok(proof) -> proof
    Err(reason) -> return results(items, fn item -> fallback(item.read, reason) end)
  end
  let ready = List.filter(items, fn item -> covered(coverage, item) end)
  let skipped = results(List.filter(items, fn item -> !covered(coverage, item) end),
    fn item -> fallback(item.read, RollupUnverified) end)
  if ready == [] do return skipped end
  let relation = case compile(range, ready, groups) do
    Ok(value) -> value
    Err(reason) -> return skipped ++ results(ready, fn item -> fallback(item.read, reason) end)
  end
  let limit = if groups == [] do 1 else 50 end
  let observations = case fetch(reader, relation, limit) |> Result.and_then(fn data -> decode(data, ready, groups) end) do
    Ok(value) -> value
    Err(error) -> return skipped ++ results(ready, fn _ -> ReadFailed(error) end)
  end
  let latest = case checked_authority(range, authority) do
    Ok(current) -> current
    Err(reason) -> return results(items, fn _ -> Hold(reason) end)
  end
  let next = case safe_coverage(range, latest) do
    Ok(proof) -> proof
    Err(reason) -> return results(items, fn item -> fallback(item.read, reason) end)
  end
  if before.deletion.epoch != latest.deletion.epoch || coverage.revision != next.revision do
    return results(items, fn item -> fallback(item.read, AuthorityChanged) end)
  end
  let observed = for (item, observation) in List.zip(ready, observations) do
    let outcome = if covered(next, item) do
      RollupRead(latest.deletion.epoch, observation)
    else
      fallback(item.read, AuthorityChanged)
    end
    AlertReadResult { key: item.read.key, outcome: outcome }
  end
  skipped ++ observed
end

## Read one authorized project. The trusted adapter checks current deletion and
## complete coverage on the serving replica before and after each statement.
## A coverage revision must change across any intervening invalidation or
## rewrite of the range, including a dirty bucket that becomes clean again.
## Supply unique keys for each observation, including comparison windows.
## Returned rollup values carry the deletion epoch for the caller's state write.
pub fn read_alert_rollups(reader :: ClickHouseLogReader, project_id :: Int, reads :: List<AlertRead>,
  authority :: Fun(RollupRange) -> RollupAuthority!String) -> List<AlertReadResult>!String do
  if project_id < 1 || project_id > 4_294_967_295 do return Err("alert reads require a positive UInt32 project") end
  if reader.user == "" || reader.endpoint == "" || String.contains(reader.endpoint, "?")
    || String.contains(reader.endpoint, "#") do
    return Err("alert reads require a dedicated ClickHouse reader and a plain endpoint")
  end
  let keys = List.map(reads, fn read -> read.key end)
  if Set.size(Set.from_list(keys)) != List.length(keys) || List.contains(keys, "")
    || List.any(reads, fn read -> read.from_ns < 0 || read.from_ns >= read.horizon_ns || read.delay_ns < 0 end) do
    return Err("alert reads require valid windows, delays, and distinct observation keys")
  end
  let ordered = List.sort(reads, fn a, b -> name_order(a.key, b.key) end)
  let classified = List.map(ordered, fn read -> (read, eligible(project_id, read)) end)
  let eligible_reads = List.flat_map(classified, fn((_, result)) ->
    case result do
      Ok(value) -> [value]
      Err(_) -> []
    end end)
  let rejected = List.flat_map(classified, fn((read, result)) ->
    case result do
      Ok(_) -> []
      Err(reason) -> [AlertReadResult { key: read.key, outcome: fallback(read, reason) }]
    end end)
  let scalars = List.filter(eligible_reads, fn item -> item.read.groups == [] end)
  let ranges = List.reduce(scalars, [], fn ranges, item ->
    if List.contains(ranges, item.range) do ranges else List.append(ranges, item.range) end end)
  let scalar_results = List.flat_map(ranges, fn range do
    let items = List.filter(scalars, fn item -> item.range == range end)
    read_group(reader, range, items, [], authority)
  end)
  let groups = List.filter(eligible_reads, fn item -> item.read.groups != [] end)
  let breakdown_results = List.flat_map(groups, fn item ->
    read_group(reader, item.range, [item], item.read.groups, authority) end)
  Ok(List.sort(rejected ++ scalar_results ++ breakdown_results, fn a, b -> name_order(a.key, b.key) end))
end
