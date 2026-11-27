from Catalog.QueryCatalog import CatalogRequest, QueryEntityRef
from Ir.Series.Formula import decode_formula
from Kinds.Breakdown.Compiler import BreakdownDirection
from Kinds.Distribution.Compile import DistributionOptions
from Kinds.Entities.Entities import EntitiesDirection, EntitiesOrder, EntitySlot
from Kinds.EntityTimeline.Compiler import TimelineCursor, TimelineOrder
from Kinds.Retention.Retention import RetentionPeriod
from Kinds.Rows.Rows import (
  RowsColumn,
  RowsDirection,
  RowsSelection,
  RowsSelectionColumn,
  selection_name
)
from Kinds.Series.Series import (
  SeriesAggregation,
  SeriesColumn,
  SeriesComparison,
  SeriesFilter,
  SeriesFormulaTerm,
  SeriesInterval,
  SeriesMeasure,
  SeriesPeriods,
  SeriesQuery,
  SeriesValue
)
from QueryRelation import ReadFieldType, ResolvedReadField
from QueryTime import QueryTime, decode_query_time, duration_ns, parse_rfc3339_ns
from RecordJson import JsonValue, encode_json_value, parse_json_value

pub type IrFilter do
  Compare(SeriesColumn, SeriesComparison, Json)
  In(SeriesColumn, List<Json>)
  Contains(SeriesColumn, String)
  Exists(SeriesColumn)
  Missing(SeriesColumn)
end

pub type IrMeasure do
  Aggregate(String, SeriesAggregation, Option<SeriesColumn>, List<IrFilter>)
  EntityDistinct(String, EntitySlot, List<IrFilter>)
  Formula(String, List<SeriesFormulaTerm>)
end

pub type AggregateKind do
  Series
  Scalar
  Breakdown(BreakdownOptions)
  Distribution(DistributionSelection)
  Rows(RowsSelection)
  EntityTimeline(TimelineSelection)
  Retention(RetentionSelection)
  Funnel(FunnelSelection)
  Entities(EntityRanking)
end

pub struct BreakdownOptions do
  top :: Int
  other_bucket :: Bool
  sort :: Option<(String, BreakdownDirection)>
end

pub struct DistributionSelection do
  field_id :: String
  options :: DistributionOptions
end

pub struct TimelineSelection do
  identity :: QueryEntityRef
  value :: String
  order :: TimelineOrder
  limit :: Int
  cursor :: Option<TimelineCursor>
end

pub struct RetentionSelection do
  identity :: QueryEntityRef
  cohort_event :: String
  cohort_filters :: List<IrFilter>
  return_events :: Option<List<String>>
  return_filters :: List<IrFilter>
  period :: RetentionPeriod
  periods :: Int
end

pub struct FunnelSelectionStep do
  event :: String
  label :: String
  filters :: List<IrFilter>
end

pub struct FunnelSelection do
  identity :: QueryEntityRef
  window :: String
  steps :: List<FunnelSelectionStep>
end

pub struct EntityRanking do
  identity :: QueryEntityRef
  order :: Option<EntitiesOrder>
  limit :: Int
end

pub struct AggregateIr do
  kind :: AggregateKind
  catalog_request :: CatalogRequest
  groups :: List<SeriesColumn>
  group_names :: List<String>
  filters :: List<IrFilter>
  measures :: List<IrMeasure>
  timing :: QueryTime
  relative :: Bool
end

fn closed(value :: JsonValue, allowed :: List<String>) -> Unit!String do
  case value do
    JsonObject(entries) ->
      let keys = List.map(entries, fn((key, _)) -> key end)
      if Set.size(Set.from_list(keys)) != List.length(keys) do
        return Err("The query object contains a duplicate member.")
      end
      if !List.all(keys, fn key -> List.contains(allowed, key) end) do
        return Err("The query object contains an unexpected member.")
      end
      Ok(())
    _ -> Err("Expected a query object.")
  end
end

fn member(value :: JsonValue, key :: String) -> JsonValue!String do
  case value do
    JsonObject(entries) ->
      case List.find(entries, fn((name, _)) -> name == key end) do
        Some((_, child)) -> Ok(child)
        None -> Err("Missing query member #{key}.")
      end
    _ -> Err("Expected a query object.")
  end
end

fn string(value :: JsonValue) -> String!String do
  case value do
    JsonString(text) -> Ok(text)
    _ -> Err("Expected a string in the query.")
  end
end

fn string_member(value :: JsonValue, name :: String) -> String!String do
  string(member(value, name)?)
end

fn array(value :: JsonValue, minimum :: Int, maximum :: Int) -> List<JsonValue>!String do
  case value do
    JsonArray(items) ->
      let size = List.length(items)
      if size < minimum || size > maximum do
        return Err("Expected an array with #{minimum} to #{maximum} entries.")
      end
      Ok(items)
    _ -> Err("Expected a query array.")
  end
end

fn optional_array(value :: JsonValue,
  name :: String,
  minimum :: Int,
  maximum :: Int) -> List<JsonValue>!String do
  case member(value, name) do
    Err(_) -> Ok([])
    Ok(items) -> array(items, minimum, maximum)
  end
end

fn event_id(value :: JsonValue) -> String!String do
  let id = string(value)?
  if !Regex.is_match(~r/\Aevt_[A-Za-z0-9]{4,64}\z/, id) do
    return Err("Use a registry event ID in the query source.")
  end
  Ok(id)
end

fn source_events(source :: JsonValue) -> List<String>!String do
  case (member(source, "event"), member(source, "events"), member(source, "scope")) do
    (Ok(event), Err(_), Err(_)) ->
      closed(source, ["event"])?
      Ok([event_id(event)?])
    (Err(_), Ok(events), Err(_)) ->
      closed(source, ["events"])?
      let ids = for value in array(events, 1, 32)? do
        event_id(value)?
      end
      if Set.size(Set.from_list(ids)) != List.length(ids) do
        return Err("Query event IDs must be unique.")
      end
      Ok(ids)
    (Err(_), Err(_), Ok(scope)) ->
      closed(source, ["scope"])?
      if string(scope)? != "project" do
        return Err("Use project for a project-wide query source.")
      end
      Ok([])
    _ -> Err("Use one query source: event, events, or project scope.")
  end
end

fn column(name :: String, event_source :: Bool) -> SeriesColumn!String do
  case name do
    "env" -> Ok(SeriesColumn.Env)
    "service" -> Ok(SeriesColumn.Service)
    "release" -> Ok(SeriesColumn.Release)
    "severity" -> Ok(SeriesColumn.Severity)
    "event" -> Ok(SeriesColumn.Event)
    "template" -> Ok(SeriesColumn.Template)
    _ ->
      if event_source && Regex.is_match(~r/\Afld_[A-Za-z0-9]{4,64}\z/, name) do
        return Ok(SeriesColumn.Field(name))
      end
      Err("Unsupported query column for this source.")
  end
end

fn comparison(op :: String) -> SeriesComparison!String do
  case op do
    "eq" -> Ok(SeriesComparison.Eq)
    "ne" -> Ok(SeriesComparison.Ne)
    "gt" -> Ok(SeriesComparison.Gt)
    "gte" -> Ok(SeriesComparison.Gte)
    "lt" -> Ok(SeriesComparison.Lt)
    "lte" -> Ok(SeriesComparison.Lte)
    _ -> Err("Unsupported filter operator.")
  end
end

fn filter_operand(ref :: SeriesColumn, input :: JsonValue, ordered :: Bool) -> Json!String do
  case input do
    JsonString(_) -> ()
    JsonNumber(_) -> ()
    JsonBool(_) when !ordered -> ()
    _ -> return Err("Field filters require scalar operands of the appropriate type.")
  end
  let value = Json.parse(encode_json_value(input)?)?
  case ref do
    SeriesColumn.Severity ->
      let level = Json.as_int(value)?
      if level < 0 || level > 255 do
        return Err("Severity must be between 0 and 255.")
      end
    SeriesColumn.Field(_) -> ()
    _ ->
      let text = Json.as_string(value)?
      if Bytes.length(Bytes.from_utf8(text)) > 256 do
        return Err("Text filter values may contain at most 256 bytes.")
      end
  end
  Ok(value)
end

fn decode_filter(value :: JsonValue, event_source :: Bool, in_limit :: Int) -> IrFilter!String do
  closed(value, ["field", "op", "value"])?
  let field = string_member(value, "field")?
  let ref = column(field, event_source)?
  case ref do
    SeriesColumn.Event -> return Err("Event is not a filter field.")
    SeriesColumn.Template -> return Err("Template is not a filter field.")
    _ -> ()
  end
  let op = string_member(value, "op")?
  if op == "exists" do
    case member(value, "value") do
      Ok(JsonNull) -> return Ok(IrFilter.Exists(ref))
      Ok(JsonBool(true)) -> return Ok(IrFilter.Exists(ref))
      Ok(JsonBool(false)) -> return Ok(IrFilter.Missing(ref))
      Err(_) -> return Ok(IrFilter.Exists(ref))
      _ -> return Err("Exists accepts an omitted, null, or boolean value.")
    end
  end
  let rhs = member(value, "value")?
  case op do
    "in" ->
      let items = for item in array(rhs, 1, in_limit)? do
        filter_operand(ref, item, false)?
      end
      Ok(IrFilter.In(ref, items))
    "contains" ->
      if field == "severity" do
        return Err("Severity does not support contains.")
      end
      let text = string(rhs)?
      if (String.starts_with(field, "fld_") && text == "")
        || Bytes.length(Bytes.from_utf8(text)) > 256 do
        return Err("Invalid contains value.")
      end
      Ok(IrFilter.Contains(ref, text))
    _ ->
      let ordered = op != "eq" && op != "ne"
      Ok(IrFilter.Compare(ref, comparison(op)?, filter_operand(ref, rhs, ordered)?))
  end
end

fn aggregation(name :: String) -> SeriesAggregation!String do
  case name do
    "count" -> Ok(SeriesAggregation.Count)
    "count_distinct" -> Ok(SeriesAggregation.CountDistinct)
    "rate" -> Ok(SeriesAggregation.Rate)
    "sum" -> Ok(SeriesAggregation.Sum)
    "avg" -> Ok(SeriesAggregation.Avg)
    "min" -> Ok(SeriesAggregation.Min)
    "max" -> Ok(SeriesAggregation.Max)
    "p50" -> Ok(SeriesAggregation.P50)
    "p90" -> Ok(SeriesAggregation.P90)
    "p95" -> Ok(SeriesAggregation.P95)
    "p99" -> Ok(SeriesAggregation.P99)
    _ -> Err("Unsupported aggregation.")
  end
end

fn decode_measure(value :: JsonValue,
  event_source :: Bool,
  in_limit :: Int,
  ranked :: Bool) -> IrMeasure!String do
  let name = string_member(value, "name")?
  if !Regex.is_match(~r/\A[a-z][a-z0-9_]{0,63}\z/, name) do
    return Err("Use a snake-case measure name.")
  end
  case member(value, "formula") do
    Ok(formula) ->
      closed(value, ["name", "formula"])?
      return Ok(IrMeasure.Formula(name, decode_formula(string(formula)?)?))
    Err(_) -> ()
  end
  closed(value, ["name", "agg", "field", "where"])?
  let agg = aggregation(string_member(value, "agg")?)?
  let where_filters = for item in optional_array(value, "where", 1, 16)? do
    decode_filter(item, event_source, in_limit)?
  end
  if ranked && agg == SeriesAggregation.CountDistinct do
    case member(value, "field") do
      Ok(JsonString("actor")) -> return Ok(IrMeasure.EntityDistinct(name,
        EntitySlot.Actor,
        where_filters))
      Ok(JsonString("account")) -> return Ok(IrMeasure.EntityDistinct(name,
        EntitySlot.Account,
        where_filters))
      _ -> ()
    end
  end
  let field = case member(value, "field") do
    Err(_) -> None
    Ok(field) -> Some(column(string(field)?, event_source)?)
  end
  case (agg, field) do
    (SeriesAggregation.Count, None) -> ()
    (SeriesAggregation.Rate, None) -> ()
    (SeriesAggregation.Count, Some(_)) -> return Err("Count takes no field.")
    (SeriesAggregation.Rate, Some(_)) -> return Err("Rate takes no field.")
    (SeriesAggregation.CountDistinct, Some(_)) -> ()
    (_, Some(SeriesColumn.Field(_))) -> ()
    _ -> return Err("The aggregation requires a registry field.")
  end
  Ok(IrMeasure.Aggregate(name, agg, field, where_filters))
end

fn field_ids(refs :: List<SeriesColumn>) -> List<String> do
  List.flat_map(refs,
    fn ref -> case ref do
      SeriesColumn.Field(id) -> [id]
      _ -> []
    end end)
end

fn filter_column(filter :: IrFilter) -> SeriesColumn do
  case filter do
    IrFilter.Compare(ref, _, _) -> ref
    IrFilter.In(ref, _) -> ref
    IrFilter.Contains(ref, _) -> ref
    IrFilter.Exists(ref) -> ref
    IrFilter.Missing(ref) -> ref
  end
end

fn measure_columns(measure :: IrMeasure) -> List<SeriesColumn> do
  case measure do
    IrMeasure.Aggregate(_, _, field, filters) ->
      let own = case field do
        Some(ref) -> [ref]
        None -> []
      end
      own ++ List.map(filters, filter_column)
    IrMeasure.Formula(_, _) -> []
    IrMeasure.EntityDistinct(_, _, filters) -> List.map(filters, filter_column)
  end
end

fn measure_name(measure :: IrMeasure) -> String do
  case measure do
    IrMeasure.Aggregate(name, _, _, _) -> name
    IrMeasure.EntityDistinct(name, _, _) -> name
    IrMeasure.Formula(name, _) -> name
  end
end

fn breakdown_options(value :: JsonValue) -> BreakdownOptions!String do
  let top = case member(value, "limit") do
    Err(_) -> 50
    Ok(JsonNumber(token)) ->
      case String.to_float(token) do
        Some(value) when value >= 1.0 && value <= 200.0 ->
          let integer = Float.to_int(value)
          if Int.to_float(integer) != value do
            return Err("Breakdown limit must be an integer from 1 to 200.")
          end
          integer
        _ -> return Err("Breakdown limit must be an integer from 1 to 200.")
      end
    _ -> return Err("Breakdown limit must be an integer from 1 to 200.")
  end
  let other_bucket = case member(value, "other_bucket") do
    Err(_) -> false
    Ok(JsonBool(flag)) -> flag
    _ -> return Err("Breakdown other_bucket must be true or false.")
  end
  let sort = case member(value, "sort") do
    Err(_) -> None
    Ok(sort) ->
      closed(sort, ["by", "direction"])?
      let key = string_member(sort, "by")?
      let direction = case string_member(sort, "direction")? do
        "asc" -> BreakdownDirection.Ascending
        "desc" -> BreakdownDirection.Descending
        _ -> return Err("Breakdown sort direction must be asc or desc.")
      end
      Some((key, direction))
  end
  Ok(BreakdownOptions { top: top, other_bucket: other_bucket, sort: sort })
end

pub fn measure_names(ir :: AggregateIr) -> List<String> do
  List.map(ir.measures, measure_name)
end

fn distribution_selection(value :: JsonValue) -> DistributionSelection!String do
  let id = string_member(value, "field")?
  if !Regex.is_match(~r/\Afld_[A-Za-z0-9]{4,64}\z/, id) do
    return Err("Distribution requires a registry field ID.")
  end
  let buckets = case member(value, "buckets") do
    Err(_) -> 12
    Ok(JsonNumber(token)) ->
      case String.to_float(token) do
        Some(number) when number >= 2.0 && number <= 200.0 ->
          let integer = Float.to_int(number)
          if Int.to_float(integer) != number do
            return Err("Distribution bucket count must be an integer.")
          end
          integer
        _ -> return Err("Distribution bucket count must be between 2 and 200.")
      end
    _ -> return Err("Distribution bucket count must be an integer.")
  end
  let quantiles = for percentile in optional_array(value, "percentiles", 1, 6)? do
    case string(percentile)? do
      "p25" -> 2500
      "p50" -> 5000
      "p75" -> 7500
      "p90" -> 9000
      "p95" -> 9500
      "p99" -> 9900
      _ -> return Err("Unsupported distribution percentile.")
    end
  end
  if Set.size(Set.from_list(quantiles)) != List.length(quantiles) do
    return Err("Distribution percentiles must be unique.")
  end
  Ok(DistributionSelection {
    field_id: id,
    options: DistributionOptions { buckets: buckets, quantile_bps: quantiles }
  })
end

fn row_selection_column(value :: JsonValue) -> RowsSelectionColumn!String do
  let name = string(value)?
  case name do
    "ts" -> Ok(RowsSelectionColumn.Time)
    "event" -> Ok(RowsSelectionColumn.Event)
    "env" -> Ok(RowsSelectionColumn.Builtin(RowsColumn.Env))
    "service" -> Ok(RowsSelectionColumn.Builtin(RowsColumn.Service))
    "release" -> Ok(RowsSelectionColumn.Builtin(RowsColumn.Release))
    "severity" -> Ok(RowsSelectionColumn.Builtin(RowsColumn.Severity))
    "actor" -> Ok(RowsSelectionColumn.Builtin(RowsColumn.Actor))
    "account" -> Ok(RowsSelectionColumn.Builtin(RowsColumn.Account))
    _ when Regex.is_match(~r/\Afld_[A-Za-z0-9]{4,64}\z/,
      name) -> Ok(RowsSelectionColumn.Registry(name))
    _ -> Err("Unsupported rows column.")
  end
end

fn rows_selection(value :: JsonValue) -> RowsSelection!String do
  let columns = for cell in array(member(value, "fields")?, 1, 32)? do
    row_selection_column(cell)?
  end
  if Set.size(Set.from_list(List.map(columns, selection_name))) != List.length(columns) do
    return Err("Rows columns must be unique.")
  end
  let (sort, direction) = case member(value, "sort") do
    Err(_) -> (RowsSelectionColumn.Time, RowsDirection.Descending)
    Ok(sort) ->
      closed(sort, ["field", "direction"])?
      let field = row_selection_column(member(sort, "field")?)?
      let direction = case string_member(sort, "direction")? do
        "asc" -> RowsDirection.Ascending
        "desc" -> RowsDirection.Descending
        _ -> return Err("Rows sort direction must be asc or desc.")
      end
      (field, direction)
  end
  let limit = case member(value, "limit") do
    Err(_) -> 100
    Ok(JsonNumber(token)) ->
      case String.to_float(token) do
        Some(number) when number >= 1.0 && number <= 10000.0 ->
          let integer = Float.to_int(number)
          if Int.to_float(integer) != number do
            return Err("Rows limit must be an integer.")
          end
          integer
        _ -> return Err("Rows limit must be between 1 and 10000.")
      end
    _ -> return Err("Rows limit must be an integer.")
  end
  Ok(RowsSelection { columns: columns, sort: sort, direction: direction, limit: limit })
end

fn decode_entity_ref(ref :: String) -> QueryEntityRef!String do
  case ref do
    "actor" -> Ok(QueryEntityRef.Actor)
    "account" -> Ok(QueryEntityRef.Account)
    _ when Regex.is_match(~r/\Aent_[A-Za-z0-9]{4,64}\z/, ref) -> Ok(QueryEntityRef.Registry(ref))
    _ -> Err("Use actor, account, or a registry entity ID.")
  end
end

fn timeline_selection(value :: JsonValue) -> TimelineSelection!String do
  let identity = decode_entity_ref(string_member(value, "entity")?)?
  let identity_value = case member(value, "entity_value") do
    Ok(member) -> string(member)?
    Err(_) -> return Err("Select an entity value to load its timeline.")
  end
  if identity_value == "" || String.length(identity_value) > 256 do
    return Err("Entity value must contain 1 to 256 characters.")
  end
  let order = case member(value, "order") do
    Err(_) -> TimelineOrder.Ascending
    Ok(JsonString("asc")) -> TimelineOrder.Ascending
    Ok(JsonString("desc")) -> TimelineOrder.Descending
    _ -> return Err("Timeline order must be asc or desc.")
  end
  let limit = case member(value, "limit") do
    Err(_) -> 100
    Ok(JsonNumber(token)) ->
      case String.to_float(token) do
        Some(number) when number >= 1.0 && number <= 1000.0 ->
          let integer = Float.to_int(number)
          if Int.to_float(integer) != number do
            return Err("Timeline limit must be an integer.")
          end
          integer
        _ -> return Err("Timeline limit must be from 1 to 1000.")
      end
    _ -> return Err("Timeline limit must be an integer from 1 to 1000.")
  end
  Ok(TimelineSelection { identity: identity, value: identity_value, order: order, limit: limit, cursor: None })
end

fn retention_selection(value :: JsonValue) -> RetentionSelection!String do
  let identity = case member(value, "entity") do
    Err(_) -> QueryEntityRef.Actor
    Ok(ref) -> decode_entity_ref(string(ref)?)?
  end
  let cohort = member(value, "cohort")?
  closed(cohort, ["event", "where"])?
  let cohort_event = event_id(member(cohort, "event")?)?
  let cohort_filters = for item in optional_array(cohort, "where", 1, 16)? do
    decode_filter(item, true, 64)?
  end
  let (return_events, return_filters) = case member(value, "return") do
    Err(_) -> (None, [])
    Ok(returning) ->
      closed(returning, ["event", "events", "where"])?
      let ids = case (member(returning, "event"), member(returning, "events")) do
        (Ok(id), Err(_)) -> Some([event_id(id)?])
        (Err(_), Ok(items)) ->
          let ids = for item in array(items, 1, 32)? do event_id(item)? end
          if List.length(ids) != Set.size(Set.from_list(ids)) do
            return Err("Return event IDs must be unique.")
          end
          Some(ids)
        (Err(_), Err(_)) -> None
        _ -> return Err("Use event or events for the retention return selector.")
      end
      let filters = for item in optional_array(returning, "where", 1, 16)? do
        decode_filter(item, true, 64)?
      end
      (ids, filters)
  end
  let period = case string_member(value, "period")? do
    "hour" -> RetentionPeriod.Hour
    "day" -> RetentionPeriod.Day
    "week" -> RetentionPeriod.Week
    "month" -> RetentionPeriod.Month
    _ -> return Err("Use hour, day, week, or month for retention.")
  end
  let periods = case member(value, "periods")? do
    JsonNumber(token) ->
      case String.to_float(token) do
        Some(number) when number >= 1.0 && number <= 52.0 && Int.to_float(Float.to_int(number)) == number ->
          Float.to_int(number)
        _ -> return Err("Retention periods must be an integer from 1 to 52.")
      end
    _ -> return Err("Retention periods must be an integer from 1 to 52.")
  end
  Ok(RetentionSelection {
    identity: identity, cohort_event: cohort_event, cohort_filters: cohort_filters,
    return_events: return_events, return_filters: return_filters, period: period, periods: periods
  })
end

fn funnel_selection(value :: JsonValue) -> FunnelSelection!String do
  let identity = case member(value, "entity") do
    Err(_) -> QueryEntityRef.Actor
    Ok(ref) -> decode_entity_ref(string(ref)?)?
  end
  let window = string_member(value, "window")?
  let _ = duration_ns(window)?
  let steps = for step in array(member(value, "steps")?, 2, 10)? do
    closed(step, ["event", "label", "where"])?
    let event = event_id(member(step, "event")?)?
    let label = case member(step, "label") do
      Err(_) -> event
      Ok(value) ->
        let name = string(value)?
        if name == "" || String.length(name) > 120 do
          return Err("Funnel step labels must contain 1 to 120 characters.")
        end
        name
    end
    let filters = for item in optional_array(step, "where", 1, 16)? do
      decode_filter(item, true, 64)?
    end
    FunnelSelectionStep { event: event, label: label, filters: filters }
  end
  Ok(FunnelSelection { identity: identity, window: window, steps: steps })
end

fn entity_ranking(value :: JsonValue) -> EntityRanking!String do
  let identity = decode_entity_ref(string_member(value, "entity")?)?
  let order = case member(value, "sort") do
    Err(_) -> None
    Ok(sort) ->
      closed(sort, ["by", "direction"])?
      let direction = case string_member(sort, "direction")? do
        "asc" -> EntitiesDirection.Ascending
        "desc" -> EntitiesDirection.Descending
        _ -> return Err("Entity ranking direction must be asc or desc.")
      end
      let key = string_member(sort, "by")?
      Some(case key do
        "first_seen" -> EntitiesOrder.FirstSeen(direction)
        "last_seen" -> EntitiesOrder.LastSeen(direction)
        _ -> EntitiesOrder.Measure(key, direction)
      end)
  end
  let limit = case member(value, "limit") do
    Err(_) -> 50
    Ok(JsonNumber(token)) ->
      case String.to_float(token) do
        Some(number) when number >= 1.0
          && number <= 500.0
          && Int.to_float(Float.to_int(number)) == number ->
          Float.to_int(number)
        _ -> return Err("Entity ranking limit must be an integer from 1 to 500.")
      end
    _ -> return Err("Entity ranking limit must be an integer from 1 to 500.")
  end
  Ok(EntityRanking { identity: identity, order: order, limit: limit })
end

pub fn decode_aggregate_ir(body :: String, now_ns :: Int) -> AggregateIr!String do
  decode_ir_value(parse_json_value(body)?, now_ns)
end

fn decode_ir_value(value :: JsonValue, now_ns :: Int) -> AggregateIr!String do
  let common = ["kind", "source", "filters", "measures", "time"]
  let kind = case string_member(value, "kind")? do
    "series" ->
      closed(value, common ++ ["group_by", "limit"])?
      case member(value, "limit") do
        Ok(_) -> return Err("Series group limits are unavailable in this compiler.")
        Err(_) -> ()
      end
      AggregateKind.Series
    "scalar" ->
      closed(value, common)?
      AggregateKind.Scalar
    "breakdown" ->
      closed(value, common ++ ["group_by", "limit", "sort", "other_bucket"])?
      AggregateKind.Breakdown(breakdown_options(value)?)
    "distribution" ->
      closed(value, ["kind", "source", "field", "filters", "buckets", "percentiles", "time"])?
      AggregateKind.Distribution(distribution_selection(value)?)
    "rows" ->
      closed(value, ["kind", "source", "fields", "filters", "sort", "limit", "time"])?
      AggregateKind.Rows(rows_selection(value)?)
    "entity_timeline" ->
      closed(value, ["kind", "source", "entity", "entity_value", "filters", "limit", "order", "time"])?
      AggregateKind.EntityTimeline(timeline_selection(value)?)
    "retention" ->
      closed(value, ["kind", "source", "entity", "cohort", "return", "period", "periods", "filters", "time"])?
      AggregateKind.Retention(retention_selection(value)?)
    "funnel" ->
      closed(value, ["kind", "source", "entity", "steps", "window", "filters", "group_by", "time"])?
      AggregateKind.Funnel(funnel_selection(value)?)
    "entities" ->
      closed(value, common ++ ["entity", "sort", "limit"])?
      AggregateKind.Entities(entity_ranking(value)?)
    _ -> return Err("Use kind scalar, series, breakdown, distribution, rows, entity_timeline, retention, funnel, or entities.")
  end
  let events = source_events(member(value, "source")?)?
  let event_source = List.length(events) > 0
  let (group_values, filter_limit, in_limit) = case kind do
    AggregateKind.Breakdown(_) -> (array(member(value, "group_by")?, 1, 2)?, 32, 64)
    AggregateKind.Distribution(_) ->
      if !event_source do
        return Err("Distribution requires an event source.")
      end
      ([], 32, 64)
    AggregateKind.Rows(_) ->
      if !event_source do
        return Err("Rows require an event source.")
      end
      ([], 32, 64)
    AggregateKind.EntityTimeline(_) -> ([], 32, 64)
    AggregateKind.Retention(selection) ->
      let requested = [selection.cohort_event] ++ Option.unwrap_or(selection.return_events, [])
      if !List.all(requested, fn event -> List.contains(events, event) end) do
        return Err("Retention selectors must use events in the query source.")
      end
      ([], 32, 64)
    AggregateKind.Funnel(selection) ->
      if !List.all(selection.steps, fn step -> List.contains(events, step.event) end) do
        return Err("Funnel steps must use events in the query source.")
      end
      (optional_array(value, "group_by", 0, 1)?, 32, 64)
    AggregateKind.Entities(_) ->
      if !event_source do
        return Err("Entity ranking requires an event source.")
      end
      ([], 32, 64)
    _ -> (optional_array(value, "group_by", 0, 2)?, 16, 32)
  end
  let groups = for item in group_values do
    string(item)?
  end
  if Set.size(Set.from_list(groups)) != List.length(groups) do
    return Err("Query group columns must be unique.")
  end
  let group_columns = for group in groups do
    column(group, event_source)?
  end
  let filters = for item in optional_array(value, "filters", 0, filter_limit)? do
    decode_filter(item, event_source, in_limit)?
  end
  let measure_values = case kind do
    AggregateKind.Distribution(_) -> []
    AggregateKind.Rows(_) -> []
    AggregateKind.EntityTimeline(_) -> []
    AggregateKind.Retention(_) -> []
    AggregateKind.Funnel(_) -> []
    _ -> array(member(value, "measures")?, 1, 16)?
  end
  let ranked = case kind do
    AggregateKind.Entities(_) -> true
    _ -> false
  end
  let measures = for item in measure_values do
    decode_measure(item, event_source, in_limit, ranked)?
  end
  if Set.size(Set.from_list(List.map(measures, measure_name))) != List.length(measures) do
    return Err("Measure names must be unique.")
  end
  let time_keys = ["range", "from", "until", "from_ns", "until_ns", "compare"]
  let time = case kind do
    AggregateKind.Series ->
      let time = member(value, "time")?
      closed(time, time_keys ++ ["interval"])?
      time
    AggregateKind.Distribution(_) ->
      let time = member(value, "time")?
      closed(time, time_keys)?
      time
    AggregateKind.Retention(_) ->
      let time = member(value, "time")?
      closed(time, time_keys)?
      time
    AggregateKind.Funnel(_) ->
      let time = member(value, "time")?
      closed(time, time_keys)?
      time
    AggregateKind.Entities(_) ->
      let time = member(value, "time")?
      closed(time, time_keys)?
      time
    AggregateKind.Rows(_) ->
      let time = member(value, "time")?
      closed(time, ["range", "from", "until", "from_ns", "until_ns"])?
      time
    AggregateKind.EntityTimeline(_) ->
      let time = member(value, "time")?
      closed(time, ["range", "from", "until", "from_ns", "until_ns"])?
      time
    _ ->
      case member(value, "time") do
        Ok(time) ->
          closed(time, time_keys)?
          time
        Err(_) -> JsonObject([("range", JsonString("30d"))])
      end
  end
  let timing = decode_query_time(Json.parse(encode_json_value(time)?)?, now_ns)?
  let refs = group_columns
    ++ List.map(filters, filter_column)
    ++ List.flat_map(measures, measure_columns)
  let requested_fields = case kind do
    AggregateKind.Distribution(distribution) -> [distribution.field_id] ++ field_ids(refs)
    AggregateKind.Rows(selection) -> field_ids(refs)
      ++ List.flat_map(selection.columns ++ [selection.sort],
        fn column -> case column do
          RowsSelectionColumn.Registry(id) -> [id]
          _ -> []
        end end)
    AggregateKind.Retention(selection) ->
      field_ids(refs ++ List.map(selection.cohort_filters ++ selection.return_filters, filter_column))
    AggregateKind.Funnel(selection) ->
      let local = List.flat_map(selection.steps, fn step -> List.map(step.filters, filter_column) end)
      field_ids(refs ++ local)
    _ -> field_ids(refs)
  end
  let fields = List.sort(Set.to_list(Set.from_list(requested_fields)),
    fn a, b -> if a == b do
      0
    else if a < b do
      -1
    else
      1
    end end)
  if List.length(fields) > 32 do
    return Err("Queries accept at most 32 registry fields.")
  end
  let relative = Result.is_ok(member(time, "range"))
  Ok(AggregateIr {
    kind: kind,
    catalog_request: CatalogRequest { events: events, templates: [], fields: fields, entities: [] },
    groups: group_columns,
    group_names: groups,
    filters: filters,
    measures: measures,
    timing: timing,
    relative: relative
  })
end

## Pagination is a transport envelope. A persisted query contains only Query IR.
pub fn decode_dashboard_query(body :: String, now_ns :: Int) -> AggregateIr!String do
  let input = parse_json_value(body)?
  case member(input, "query") do
    Err(_) -> decode_ir_value(input, now_ns)
    Ok(query) ->
      closed(input, ["query", "page_after"])?
      let ir = decode_ir_value(query, now_ns)?
      let timeline = case ir.kind do
        AggregateKind.EntityTimeline(timeline) -> timeline
        _ -> return Err("Only entity timelines accept a cursor.")
      end
      if ir.relative do
        return Err("Timeline continuation requires the original absolute window.")
      end
      let cursor = member(input, "page_after")?
      closed(cursor, ["ts_ms", "rec_seq"])?
      let ts_text = string_member(cursor, "ts_ms")?
      let seq_text = string_member(cursor, "rec_seq")?
      let ts = Option.ok_or(String.to_int(ts_text), "Use an Int64 millisecond cursor.")?
      let rec_seq = U64.parse(seq_text)?
      if ts_text != "#{ts}" || seq_text != U64.to_string(rec_seq)
        || ts < -9_223_372_036_854 || ts > 9_223_372_036_854 do
        return Err("Use exact decimal timeline cursor values.")
      end
      let key = TimelineCursor { ts_ms: ts, rec_seq: rec_seq }
      Ok(%{ir | kind: AggregateKind.EntityTimeline(%{timeline | cursor: Some(key)})})
  end
end

fn filter_type(ref :: SeriesColumn, fields :: List<ResolvedReadField>) -> ReadFieldType!String do
  case ref do
    SeriesColumn.Field(id) ->
      case List.find(fields, fn field -> field.field_id == id end) do
        Some(field) -> Ok(field.field_type)
        None -> Err("The filter needs an approved registry field.")
      end
    SeriesColumn.Severity -> Ok(ReadFieldType.IntegerField)
    _ -> Ok(ReadFieldType.TextField)
  end
end

fn literal(kind :: ReadFieldType, value :: Json) -> SeriesValue!String do
  case kind do
    ReadFieldType.TextField -> Ok(SeriesValue.Text(Json.as_string(value)?))
    ReadFieldType.JsonField -> Ok(SeriesValue.Text(Json.as_string(value)?))
    ReadFieldType.BoolField -> Ok(SeriesValue.Boolean(Json.as_bool(value)?))
    ReadFieldType.IntegerField -> Ok(SeriesValue.Integer(Json.as_int(value)?))
    ReadFieldType.FloatField -> Ok(SeriesValue.Number(Json.as_float(value)?))
    ReadFieldType.TimestampField ->
      let ns = parse_rfc3339_ns(Json.as_string(value)?)?
      if ns % 1_000_000 != 0 do
        return Err("Timestamp filters use millisecond precision.")
      end
      Ok(SeriesValue.TimestampMs(ns / 1_000_000))
  end
end

fn resolve_filter(filter :: IrFilter, fields :: List<ResolvedReadField>) -> SeriesFilter!String do
  case filter do
    IrFilter.Exists(ref) -> Ok(SeriesFilter.Exists(ref))
    IrFilter.Missing(ref) -> Ok(SeriesFilter.Missing(ref))
    IrFilter.Contains(ref, text) ->
      let kind = filter_type(ref, fields)?
      case kind do
        ReadFieldType.TextField -> Ok(SeriesFilter.Contains(ref, text))
        ReadFieldType.JsonField -> Ok(SeriesFilter.Contains(ref, text))
        _ -> Err("Contains requires a text or JSON field.")
      end
    IrFilter.Compare(ref, op, rhs) -> Ok(SeriesFilter.Compare(ref,
      op,
      literal(filter_type(ref, fields)?, rhs)?))
    IrFilter.In(ref, items) ->
      let kind = filter_type(ref, fields)?
      let values = for value in items do
        literal(kind, value)?
      end
      Ok(SeriesFilter.In(ref, values))
  end
end

pub fn resolve_aggregate_inputs(ir :: AggregateIr,
  fields :: List<ResolvedReadField>) -> (List<SeriesFilter>, List<SeriesMeasure>)!String do
  let filters = resolve_filter_inputs(ir.filters, fields)?
  let measures = for measure in ir.measures do
    case measure do
      IrMeasure.Aggregate(name, agg, ref, predicates) ->
        let local_filters = resolve_filter_inputs(predicates, fields)?
        SeriesMeasure.Aggregate(name, agg, ref, local_filters)
      IrMeasure.EntityDistinct(_, _, _) -> return Err("Entity role measures require an entity ranking.")
      IrMeasure.Formula(name, terms) -> SeriesMeasure.Formula(name, terms)
    end
  end
  Ok((filters, measures))
end

pub fn resolve_filter_inputs(filters :: List<IrFilter>,
  fields :: List<ResolvedReadField>) -> List<SeriesFilter>!String do
  let resolved = for filter in filters do resolve_filter(filter, fields)? end
  Ok(resolved)
end

pub fn resolve_series_ir(ir :: AggregateIr,
  fields :: List<ResolvedReadField>,
  time :: QueryTime) -> SeriesQuery!String do
  let (filters, measures) = resolve_aggregate_inputs(ir, fields)?
  let interval = case time.interval_seconds do
    Some(seconds) -> SeriesInterval.Seconds(seconds)
    None -> SeriesInterval.Auto
  end
  let periods = if time.compare_previous do
    SeriesPeriods.PreviousPeriod
  else
    SeriesPeriods.Current
  end
  Ok(SeriesQuery {
    window: time.window,
    interval: interval,
    periods: periods,
    group_by: ir.groups,
    filters: filters,
    measures: measures
  })
end
