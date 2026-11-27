from ArchetypeInput import (
  ActorHistory, ArchetypeInput, AuthorizedEvent, AuthorizedField,
  EntityLink, FieldKind, FieldSemantic
)
from CandidatePayload import (
  Candidate, CandidateQuery, PresentationDependency, QueryDependency, account_list, aggregate, bar,
  array, breakdown, chart, column, compare_ids, event_source, events_source, formula, json_literal, label,
  measure, presentation, project_source, series, table, tile
)
from ArchetypeCatalog import Archetype, candidate

struct MoneyBinding do
  name :: String
  format :: String
  amount :: Json
  outflow :: Bool
  relevance :: Option<Int>
end

fn event_name(event :: AuthorizedEvent) -> String do
  label(event.name, event.id, 100)
end

fn field_name(field :: AuthorizedField) -> String do
  label(field.name, field.id, 80)
end

fn numeric(field :: AuthorizedField) -> Bool do
  field.kind == FieldKind.Integer || field.kind == FieldKind.Decimal
end

fn groupable(field :: AuthorizedField) -> Bool do
  field.grouping_allowed && field.kind != FieldKind.Unsupported && field.semantic != FieldSemantic.Unknown
end

fn distinct_between(field :: AuthorizedField, lower :: Int, upper :: Int) -> Bool do
  case field.stats_7d do
    Some(stats) ->
      case stats.distinct_values do
        Some(count) -> count >= lower && count <= upper
        None -> false
      end
    None -> false
  end
end

fn complete_money(field :: AuthorizedField) -> Bool do
  case field.stats_7d do
    Some(stats) ->
      case stats.null_rate do
        Some(rate) -> rate >= 0.0 && rate < 0.10
        None -> false
      end
    None -> false
  end
end

fn money_binding(event :: AuthorizedEvent, field :: AuthorizedField) -> MoneyBinding do
  let names = String.to_lower(event.name <> " " <> field.name)
  let outflow = List.any(["refund", "chargeback", "cost", "fee", "discount", "tax"],
    fn word -> String.contains(names, word) end)
  let name = if outflow do "amount" else "revenue" end
  let unit = String.to_lower(Option.unwrap_or(field.unit, ""))
  let format = if Regex.is_match(~r/\A[a-z]{3}\z/, unit) do "currency_#{unit}" else "number" end
  MoneyBinding { name: name, format: format, amount: measure(name, "sum", field.id),
    outflow: outflow, relevance: if outflow do Some(40) else None end }
end

fn money_candidates(event :: AuthorizedEvent, field :: AuthorizedField, money :: MoneyBinding) -> List<Candidate> do
  let source = event_source(event.id)
  let ids = [event.id, field.id]
  let name = field_name(field)
  let reason = "#{event_name(event)} carries a money field (#{name}) with under 10% missing values."
  let headline = if money.outflow do Some("Total #{name}") else None end
  let trend = if money.outflow do Some("#{name} per day") else None end
  let average = if money.outflow do Some("Average #{name}") else None end
  let good = if money.outflow do "neutral" else "up" end
  let scalar = json { kind: "scalar", source: source,
    time: json { range: "30d", compare: "previous_period" }, measures: array([money.amount]) }
  let aov = if money.outflow do "average_amount" else "aov" end
  let average_measures = [formula(aov, "#{money.name} / orders"), money.amount, aggregate("orders", "count")]
  let core = [
    candidate(Archetype.RevenueTotal, ids, headline, reason, money.relevance,
      Executable(scalar), [tile(money.format, good, false)]),
    candidate(Archetype.RevenueOverTime, ids, trend, reason, money.relevance,
      Executable(series(source, [money.amount], [], "30d", "1d", false)), [chart("area", money.format, false)]),
    candidate(Archetype.OrderValue, ids, average, reason, money.relevance,
      Executable(series(source, average_measures, [], "30d", "1d", true)), [tile(money.format, good, true)])
  ]
  let distribution = if Option.unwrap_or(event.events_7d, 0) >= 200 do
    let percentiles = ["p50", "p95"]
    let ir = json { kind: "distribution", source: source, time: json { range: "30d" },
      field: field.id, buckets: 20, percentiles: percentiles }
    let config = json { buckets: 20, percentiles: percentiles, scale: "linear", format: money.format }
    let title = if money.outflow do Some("#{name} distribution") else None end
    [candidate(Archetype.OrderValueDistribution, ids, title, reason, money.relevance, Executable(ir),
      [presentation("distribution", config, 8, 4)])]
  else
    []
  end
  core ++ distribution
end

fn revenue_dimensions(event :: AuthorizedEvent, field :: AuthorizedField, money :: MoneyBinding) -> List<Candidate> do
  let name = field_name(field)
  let source = event_source(event.id)
  for dimension in event.fields when dimension.id != field.id && groupable(dimension)
    && distinct_between(dimension, 2, 20) do
    let prefix = if money.outflow do name else "Revenue" end
    let group = field_name(dimension)
    let ir = breakdown(source, dimension.id, [money.amount], money.name, "30d", 10, true, [])
    candidate(Archetype.RevenueByDimension, [event.id, field.id, dimension.id], Some("#{prefix} by #{group}"),
      "#{event_name(event)} carries #{name} and #{group} has 2 to 20 distinct values.",
      money.relevance, Executable(ir), [bar(10, true)])
  end
end

fn role_series(event :: AuthorizedEvent, binding :: EntityLink, archetype :: Archetype,
  role :: String, metric :: String, title :: Option<String>, reason :: String, with_tile :: Bool) -> Candidate do
  let ir = series(event_source(event.id), [measure(metric, "count_distinct", role)], [], "30d", "1d", with_tile)
  let views = [chart("line", "integer", false)] ++ if with_tile do [tile("integer", "up", true)] else [] end
  candidate(archetype, [event.id, binding.entity_id, binding.field_id], title, reason, None,
    RequiresCompiler(ir, QueryDependency.SeriesEntityRole), views)
end

fn half_covered(event :: AuthorizedEvent, binding :: EntityLink) -> Bool do
  case (event.events_7d, binding.present_rows_7d) do
    (Some(total), Some(present)) -> total > 0 && present >= 0 && present <= total && present >= total - present
    _ -> false
  end
end

fn entities_query(event :: AuthorizedEvent, measures :: List<Json>, sort_by :: String) -> Json do
  json { kind: "entities", source: event_source(event.id), time: json { range: "30d" },
    entity: "account", measures: array(measures), sort: json { by: sort_by, direction: "desc" }, limit: 25 }
end

fn account_candidates(event :: AuthorizedEvent, binding :: EntityLink) -> List<Candidate> do
  if !half_covered(event, binding) do
    return []
  end
  let reason = "At least half the records for #{event_name(event)} have an account."
  let ir = entities_query(event, [aggregate("event_count", "count")], "event_count")
  let config = account_list([column("account", "Account", "string"), column("event_count", "Events", "integer"),
    column("last_seen", "Last seen", "timestamp")])
  [
    candidate(Archetype.AccountActivity, [event.id, binding.entity_id, binding.field_id], None, reason, None,
      Executable(ir), [config]),
    role_series(event, binding, Archetype.ActiveAccounts, "account", "active_accounts", None, reason, false)
  ]
end

fn top_accounts(event :: AuthorizedEvent, field :: AuthorizedField, binding :: EntityLink,
  money :: MoneyBinding) -> Candidate do
  let name = if money.outflow do field_name(field) else "Revenue" end
  let title = if money.outflow do Some("Top accounts by #{name}") else None end
  let ir = entities_query(event, [money.amount], money.name)
  candidate(Archetype.TopAccounts, [event.id, field.id, binding.entity_id, binding.field_id], title,
    "#{event_name(event)} carries an account and the money field #{field_name(field)}.",
    money.relevance, Executable(ir),
    [account_list([column("account", "Account", "string"), column(money.name, name, money.format)])])
end

fn feature_candidates(event :: AuthorizedEvent, binding :: EntityLink, signup :: Option<String>) -> List<Candidate> do
  let active = if half_covered(event, binding) do
    [role_series(event, binding, Archetype.ActiveUsers, "actor", "active_users", None,
      "At least half the records for #{event_name(event)} have an actor.", false)]
  else
    []
  end
  if signup == Some(event.id) || Option.unwrap_or(event.severity, 0) >= 17 do
    return active
  end
  let name = event_name(event)
  let usage = role_series(event, binding, Archetype.FeatureUsage, "actor", "users", Some("Users of #{name}"),
    "#{name} records a feature action with an actor.", false)
  let groups = for field in event.fields when groupable(field) &&
    (field.semantic == FieldSemantic.Flag || distinct_between(field, 2, 20)) do
    let dimension = field_name(field)
    let ir = breakdown(event_source(event.id), field.id, [aggregate("events", "count")], "events", "30d", 10, true, [])
    candidate(Archetype.FeatureBreakdown, [event.id, field.id, binding.entity_id, binding.field_id],
      Some("#{name} by #{dimension}"), "#{name} records actors and can be grouped by #{dimension}.",
      None, Executable(ir), [bar(10, true)])
  end
  active ++ [usage] ++ groups
end

fn duration_format(field :: AuthorizedField) -> String do
  let unit = Option.unwrap_or(field.unit, "")
  if List.contains(["ns", "us", "ms", "s"], unit) do "duration_#{unit}" else "number" end
end

fn duration_candidates(event :: AuthorizedEvent, field :: AuthorizedField) -> List<Candidate> do
  let source = event_source(event.id)
  let format = duration_format(field)
  let sample_count = Option.and_then(field.stats_7d, fn stats -> stats.non_null_values end)
  let percentiles = if Option.unwrap_or(sample_count, 0) >= 1000 do
    let measures = List.map(["p50", "p95", "p99"], fn p -> measure(p, p, field.id) end)
    [candidate(Archetype.LatencyPercentiles, [event.id, field.id], None,
      "#{field_name(field)} on #{event_name(event)} has at least 1,000 duration values in seven days.",
      None, Executable(series(source, measures, [], "7d", "1d", false)), [chart("line", format, false)])]
  else
    []
  end
  let routes = for route in event.fields when route.semantic == FieldSemantic.UrlPath && groupable(route)
    && distinct_between(route, 0, 200) do
    let ir = breakdown(source, route.id, [measure("p95", "p95", field.id)], "p95", "7d", 20, false, [])
    candidate(Archetype.LatencyByRoute, [event.id, field.id, route.id], None,
      "#{event_name(event)} records #{field_name(field)} and has at most 200 distinct paths.",
      None, Executable(ir),
      [table(column(route.id, field_name(route), "string"), column("p95", "p95", format), "p95", false)])
  end
  percentiles ++ routes
end

fn count_by(event :: AuthorizedEvent, field :: AuthorizedField, archetype :: Archetype,
  reason :: String, errors :: Bool) -> Candidate do
  let filters = if errors do [json { field: field.id, op: "exists" }] else [] end
  let ir = breakdown(event_source(event.id), field.id, [aggregate("events", "count")],
    "events", "30d", 10, !errors, filters)
  let view = if errors do
    let error_table = table(column(field.id, field_name(field), "string"),
      column("events", "Events", "integer"), "events", true)
    %{error_table | dependency: Some(PresentationDependency.RegistryGroupLogs)}
  else
    bar(10, true)
  end
  candidate(archetype, [event.id, field.id], None, reason, None, Executable(ir), [view])
end

fn generic_series(event :: AuthorizedEvent, field :: AuthorizedField, archetype :: Archetype,
  op :: String, format :: String) -> List<Candidate> do
  if !numeric(field) do
    return []
  end
  let name = field_name(field)
  let metric = measure("value", op, field.id)
  let ir = series(event_source(event.id), [metric], [], "30d", "1d", false)
  [candidate(archetype, [event.id, field.id], Some("#{name} per day"),
    "#{event_name(event)} reports #{name}.", None, Executable(ir), [chart("line", format, false)])]
end

fn field_candidates(event :: AuthorizedEvent, field :: AuthorizedField) -> List<Candidate> do
  let dimension_reason = "#{event_name(event)} can be grouped by #{field_name(field)}."
  case field.semantic do
    FieldSemantic.Money when numeric(field) ->
      let money = money_binding(event, field)
      let revenue = if complete_money(field) do money_candidates(event, field, money) else [] end
      let accounts = case event.account_link do
        Some(binding) -> [top_accounts(event, field, binding, money)]
        None -> []
      end
      revenue ++ revenue_dimensions(event, field, money) ++ accounts
    FieldSemantic.Duration when numeric(field) -> duration_candidates(event, field)
    FieldSemantic.ErrorType when groupable(field) ->
      [count_by(event, field, Archetype.TopErrors, dimension_reason, true)]
    FieldSemantic.ErrorMessage when groupable(field) ->
      [count_by(event, field, Archetype.TopErrors, dimension_reason, true)]
    FieldSemantic.HttpStatus when groupable(field) ->
      let ir = series(event_source(event.id), [aggregate("responses", "count")], [field.id], "7d", "auto", false)
      [candidate(Archetype.StatusBreakdown, [event.id, field.id], None, dimension_reason, None,
        Executable(ir), [chart("area", "integer", true)])]
    FieldSemantic.Count -> generic_series(event, field, Archetype.GenericCount, "sum", "integer")
    FieldSemantic.Bytes -> generic_series(event, field, Archetype.GenericBytes, "sum", "bytes")
    FieldSemantic.Ratio -> generic_series(event, field, Archetype.GenericRatio, "avg", "ratio")
    FieldSemantic.GeoCountry when groupable(field) ->
      [count_by(event, field, Archetype.GenericGeoCountry, dimension_reason, false)]
    FieldSemantic.Version when groupable(field) ->
      [count_by(event, field, Archetype.GenericVersion, dimension_reason, false)]
    _ -> []
  end
end

fn signup_name(event :: AuthorizedEvent) -> Bool do
  let name = String.to_lower(event.name)
  List.any(["signup", "sign_up", "register", "account.created", "user.created"],
    fn clue -> String.contains(name, clue) end)
end

fn descending_count(a :: Int, b :: Int) -> Int do
  if a > b do -1 else if a == b do 0 else 1 end
end

fn observed_signup(event :: AuthorizedEvent, total :: Int, minimum :: Int) -> Bool do
  case event.actor_activity do
    Some(activity) -> activity.first_actors >= minimum && activity.first_actors <= total
    None -> false
  end
end

fn first_actors(event :: AuthorizedEvent) -> Int do
  Option.unwrap_or(Option.map(event.actor_activity, fn activity -> activity.first_actors end), 0)
end

fn signup_order(a :: AuthorizedEvent, b :: AuthorizedEvent) -> Int do
  let named_a = signup_name(a)
  let named_b = signup_name(b)
  if named_a && !named_b do -1 else if named_b && !named_a do 1 else compare_ids(a.id, b.id) end
end

fn pick_signup(events :: List<AuthorizedEvent>, history :: Option<ActorHistory>) -> Option<AuthorizedEvent> do
  let total = case history do
    Some(window) when window.distinct_actors >= 0 -> window.distinct_actors
    _ -> return None
  end
  let with_actor = List.filter(events, fn event -> Option.is_some(event.actor_link) end)
  let ranked = if total < 50 do
    List.sort(List.filter(with_actor, signup_name), signup_order)
  else
    let minimum = 3 * (total / 5) + (3 * (total % 5) + 4) / 5
    let eligible = List.filter(with_actor, fn event -> observed_signup(event, total, minimum) end)
    List.sort(eligible, fn(a, b) do
      let order = descending_count(first_actors(a), first_actors(b))
      if order == 0 do signup_order(a, b) else order end
    end)
  end
  case ranked do
    first :: _ -> Some(first)
    [] -> None
  end
end

fn same_actor(event :: AuthorizedEvent, entity :: String) -> Bool do
  case event.actor_link do
    Some(binding) -> entity == binding.entity_id
    None -> false
  end
end

fn actor_ids(events :: List<AuthorizedEvent>, entity :: String) -> List<String> do
  [entity] ++ List.flat_map(events, fn event ->
    [event.id] ++ Option.unwrap_or(Option.map(event.actor_link, fn binding -> [binding.field_id] end), [])
  end)
end

struct FunnelReach do
  event :: AuthorizedEvent
  actors :: Int
  median_seconds :: Int
end

fn later_reach(event :: AuthorizedEvent) -> List<FunnelReach> do
  case event.actor_activity do
    Some(activity) when activity.reached_actors > 0 ->
      case activity.median_seconds_from_first do
        Some(seconds) when seconds > 0 ->
          [FunnelReach { event: event, actors: activity.reached_actors, median_seconds: seconds }]
        _ -> []
      end
    _ -> []
  end
end

fn compare_reach(a :: FunnelReach, b :: FunnelReach) -> Int do
  let order = descending_count(a.actors, b.actors)
  if order == 0 do compare_ids(a.event.id, b.event.id) else order end
end

fn compare_step_time(a :: FunnelReach, b :: FunnelReach) -> Int do
  let order = descending_count(b.median_seconds, a.median_seconds)
  if order == 0 do compare_ids(a.event.id, b.event.id) else order end
end

fn funnels(signup :: AuthorizedEvent, binding :: EntityLink, events :: List<AuthorizedEvent>) -> List<Candidate> do
  let same_entity = List.filter(events, fn event -> event.id != signup.id && same_actor(event, binding.entity_id) end)
  let ranked = List.take(List.sort(List.flat_map(same_entity, later_reach), compare_reach), 4)
  for count in 2..(List.length(ranked) + 1) do
    let chosen = List.sort(List.take(ranked, count), compare_step_time)
    let steps = [signup] ++ List.map(chosen, fn step -> step.event end)
    let sources = List.map(steps, fn step -> step.id end)
    let selectors = for step in steps do json { event: step.id, label: event_name(step) } end
    let ir = json { kind: "funnel", source: events_source(sources), time: json { range: "30d" },
      entity: "actor", window: "7d", steps: array(selectors) }
    candidate(Archetype.ActivationFunnel, actor_ids(steps, binding.entity_id), None,
      "Signup and #{count} later events share an actor entity. Steps follow median time from the first event.",
      None, Executable(ir), [presentation("funnel", json { window: "7d" }, 8, 4)])
  end
end

fn signup_candidates(signup :: Option<AuthorizedEvent>, events :: List<AuthorizedEvent>) -> List<Candidate> do
  case signup do
    Some(event) ->
      case event.actor_link do
        Some(binding) ->
          [role_series(event, binding, Archetype.Signups, "actor", "signups", None,
            "#{event_name(event)} is the signup event.", true)] ++ funnels(event, binding, events)
        None -> []
      end
    None -> []
  end
end

fn retention_candidate(events :: List<AuthorizedEvent>, signup :: Option<AuthorizedEvent>,
  history :: Option<ActorHistory>) -> List<Candidate> do
  case history do
    Some(window) when window.days >= 14 && window.distinct_actors >= 200 -> ()
    _ -> return []
  end
  let cohort_events = case signup do
    Some(event) -> [event]
    None ->
      let candidates = List.filter(events, fn event -> Option.is_some(event.actor_link) end)
      List.sort(candidates, fn(a, b) do
        let order = descending_count(first_actors(a), first_actors(b))
        if order == 0 do compare_ids(a.id, b.id) else order end
      end)
  end
  let cohort = case cohort_events do
    event :: _ -> event
    [] -> return []
  end
  let binding = case cohort.actor_link do
    Some(binding) -> binding
    None -> return []
  end
  let others = List.filter(events, fn event -> event.id != cohort.id && same_actor(event, binding.entity_id) end)
  let selected = [cohort] ++ List.take(others, 31)
  let sources = List.map(selected, fn event -> event.id end)
  let ir = json { kind: "retention", source: events_source(sources), time: json { range: "56d" },
    entity: "actor", cohort: json { event: cohort.id }, period: "week", periods: 8 }
  [candidate(Archetype.Retention, actor_ids(selected, binding.entity_id), None,
    "At least 14 days of history include at least 200 distinct actors.", None, Executable(ir),
    [presentation("retention", json { period: "week", periods_shown: 8 }, 12, 5)])]
end

fn error_predicate() -> Json do
  json { field: "severity", op: "gte", value: 17 }
end

fn error_measures() -> List<Json> do
  [formula("error_rate", "errors / total"),
    json_literal("""{"name":"errors","agg":"count","where":[#{Json.encode(error_predicate())}]}"""),
    aggregate("total", "count")]
end

fn error_candidates(input :: ArchetypeInput) -> List<Candidate> do
  if Option.unwrap_or(input.error_records, 0) <= 0 do
    return []
  end
  let source = project_source()
  let reason = "This project has records at severity 17 or higher."
  let rate = series(source, error_measures(), [], "7d", "auto", true)
  let stream = json { kind: "logs", source: source, time: json { range: "24h" },
    filters: array([error_predicate()]), limit: 100 }
  let config = json { columns: ["ts", "severity", "service", "body"], live: true, wrap: false }
  let line = chart("line", "percent", false)
  [
    candidate(Archetype.ErrorRate, [], None, reason, None, Executable(rate),
      [tile("percent", "down", true), %{line | dependency: Some(PresentationDependency.SeriesMeasureProjection)}]),
    candidate(Archetype.RecentErrors, [], None, reason, None, Executable(stream),
      [presentation("log_stream", config, 12, 5)])
  ]
end

fn release_candidates(input :: ArchetypeInput) -> List<Candidate> do
  let releases = for release in input.release_volume when release.release != "" && release.records_14d >= 1000 do
    release.release
  end
  if Set.size(Set.from_list(releases)) < 2 do
    return []
  end
  let ir = breakdown(project_source(), "release", error_measures(), "error_rate", "14d", 10, false, [])
  [candidate(Archetype.ReleaseComparison, [], None,
    "At least two releases have 1,000 records each in the last 14 days.", None,
    RequiresCompiler(ir, QueryDependency.BreakdownForwardFormula), [bar(10, false)])]
end

fn request_event(event :: AuthorizedEvent) -> Bool do
  List.any(event.fields, fn field ->
    field.semantic == FieldSemantic.HttpMethod || field.semantic == FieldSemantic.HttpStatus ||
      field.semantic == FieldSemantic.UrlPath
  end)
end

fn throughput_candidates(events :: List<AuthorizedEvent>) -> List<Candidate> do
  let request_events = List.filter(events, request_event)
  let display = [chart("line", "rate_per_sec", false)]
  if List.length(request_events) > 0 do
    return for event in request_events do
      let ir = series(event_source(event.id), [aggregate("rps", "rate")], [], "7d", "auto", false)
      candidate(Archetype.Throughput, [event.id], None,
        "#{event_name(event)} carries an HTTP method, status, or path.", None, Executable(ir), display)
    end
  end
  let observed = List.filter(events, fn event -> Option.unwrap_or(event.events_7d, 0) > 0 end)
  let ranked = List.sort(observed, fn(a, b) do
    let order = descending_count(Option.unwrap_or(a.events_7d, 0), Option.unwrap_or(b.events_7d, 0))
    if order == 0 do compare_ids(a.id, b.id) else order end
  end)
  for event in List.take(ranked, 3) do
    candidate(Archetype.Throughput, [event.id], Some("#{event_name(event)} per second"),
      "#{event_name(event)} is among the three highest-volume events in the last seven days.", None,
      RequiresIR(QueryDependency.ProjectEventFilter), display)
  end
end

fn always_candidates() -> List<Candidate> do
  let ingestion = series(project_source(), [aggregate("records", "count")], ["service"], "12h", "1m", false)
  [
    candidate(Archetype.IngestionHealth, [], None, "Count all project records per minute by service.", None,
      Executable(ingestion), [chart("line", "rate_per_min", false)]),
    candidate(Archetype.UnparsedShare, [], None, "Share of project records with no active parser spec.", None,
      RequiresIR(QueryDependency.ActiveParserCoverage), [tile("percent", "down", false)])
  ]
end

## Pure entry point for a scoped registry and its optional observations.
pub fn generate_candidates(input :: ArchetypeInput) -> List<Candidate> do
  let events = List.sort(input.events, fn a, b -> compare_ids(a.id, b.id) end)
  let signup = pick_signup(events, input.actor_history)
  let signup_id = Option.map(signup, fn event -> event.id end)
  let scoped = List.flat_map(events, fn(event) do
    let fields = List.flat_map(event.fields, fn field -> field_candidates(event, field) end)
    let actors = case event.actor_link do
      Some(binding) -> feature_candidates(event, binding, signup_id)
      None -> []
    end
    let accounts = case event.account_link do
      Some(binding) -> account_candidates(event, binding)
      None -> []
    end
    fields ++ actors ++ accounts
  end)
  let candidates = scoped ++ signup_candidates(signup, events) ++ retention_candidate(events, signup, input.actor_history)
    ++ throughput_candidates(events) ++ error_candidates(input) ++ release_candidates(input) ++ always_candidates()
  List.sort(candidates, fn a, b -> compare_ids(a.key, b.key) end)
end
