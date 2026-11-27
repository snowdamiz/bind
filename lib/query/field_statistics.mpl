from EventVisibility import EventDeletionJournal, EventVisibilitySnapshot
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import (
  QueryWindow,
  ReadFieldType,
  ResolvedReadField,
  ScopedRelation,
  compile_event_statistics_relation
)

pub struct StatisticsField do
  field :: ResolvedReadField
  include_top_values :: Bool
end

fn top_values(value :: String) -> String do
  let text = "toString(#{value})"
  let bounded = "length(#{text}) <= 512"
  let frequencies = "topKIf(20, 1, 'counts')(#{value}, #{bounded})"
  let valid_counts = "arrayAll(pair -> pair.3 = 0, #{frequencies})"
  let total = "arraySum(arrayMap(pair -> pair.2, #{frequencies}))"
  let sorted = "arraySort(pair -> (-toInt64(pair.2), pair.1), #{frequencies})"
  let top = "arrayMap(pair -> (toString(pair.1), pair.2), arraySlice(#{sorted}, 1, 5))"
  "if(uniqUpTo(20)(#{value}) <= 20 AND #{valid_counts} AND #{total} = count(#{value}), #{top}, [])"
end

fn field_statistics_sql(index :: Int, request :: StatisticsField) -> List<String> do
  let column = "f#{index}"
  let value = case request.field.field_type do
    FloatField -> "if(isFinite(#{column}), #{column}, NULL)"
    _ -> column
  end
  let totals = [
    "countIf(isNull(#{value})) AS #{column}_nulls",
    "uniq(#{value}) AS #{column}_cardinality"
  ]
  let extrema = case request.field.field_type do
    IntegerField -> numeric_statistics(column, value)
    FloatField -> numeric_statistics(column, value)
    _ -> []
  end
  let frequencies = if request.include_top_values do
    ["#{top_values(value)} AS #{column}_top"]
  else
    []
  end
  totals ++ extrema ++ frequencies
end

fn numeric_statistics(column :: String, value :: String) -> List<String> do
  [
    "toString(minOrNull(#{value})) AS #{column}_minimum",
    "toString(maxOrNull(#{value})) AS #{column}_maximum",
    "if(count(#{value}) = 0, [NULL, NULL], quantilesTDigest(0.5, 0.95)(#{value})) AS #{column}_percentiles"
  ]
end

## Compile one seven-day aggregate for the statistics reader. The inventory is
## ordered by the caller, which must take it from the authorized registry.
## Set include_top_values only for fields with PII class none.
pub fn compile_field_statistics(project_id :: Int,
  until_ns :: Int,
  snapshot :: EventVisibilitySnapshot,
  journal :: EventDeletionJournal,
  event_id :: U64,
  fields :: List<StatisticsField>) -> ScopedRelation!String do
  let week_ns = 604_800_000_000_000
  if until_ns < -9_223_372_036_854_775_808 + week_ns do
    return Err("statistics window exceeds the nanosecond range")
  end
  let ids = Set.from_list(List.map(fields, fn entry -> entry.field.field_id end))
  if Set.size(ids) != List.length(fields) do
    return Err("statistics inventory includes duplicate fields")
  end
  let window = QueryWindow { from_ns: until_ns - week_ns, until_ns: until_ns }
  let resolved = List.map(fields, fn entry -> entry.field end)
  let relation = compile_event_statistics_relation(project_id,
    window,
    snapshot,
    journal,
    event_id,
    resolved)?
  let metrics = ["count() AS event_count", "toUnixTimestamp64Milli(maxOrNull(ts)) AS last_seen_ms"]
    ++ List.flat_map(List.enumerate(fields),
      fn((index, field)) -> field_statistics_sql(index, field) end)
  let sql = "SELECT " <> String.join(metrics, ",\n") <> "\nFROM (" <> relation.sql <> ")"
  if Bytes.length(Bytes.from_utf8(sql)) > 196_608 do
    return Err("event statistics exceed the ClickHouse SQL body budget")
  end
  Ok(%{relation | sql: sql})
end

## Use a dedicated ClickHouse statistics login with the 50-million-row
## read limit enforced by its settings profile.
pub fn read_field_statistics(reader :: ClickHouseLogReader,
  project_id :: Int,
  until_ns :: Int,
  snapshot :: EventVisibilitySnapshot,
  journal :: EventDeletionJournal,
  event_id :: U64,
  fields :: List<StatisticsField>) -> Json!String do
  if reader.endpoint == ""
    || String.contains(reader.endpoint, "?")
    || String.contains(reader.endpoint, "#")
    || reader.user == "" do
    return Err("event statistics require a configured ClickHouse reader")
  end
  let compiled = compile_field_statistics(project_id,
    until_ns,
    snapshot,
    journal,
    event_id,
    fields)?
  let request = scoped_log_request(reader, project_id, 12_000, 2_097_152)
    |> Http.query("default_format", "JSON")
    |> Http.body(compiled.sql)
  let bound = List.reduce(compiled.parameters,
    request,
    fn handle, item -> Http.query(handle, item.name, item.value) end)
  let response = Result.map_err(Http.send(bound),
    fn _ -> "ClickHouse statistics transport failed" end)?
  if response.status != 200 || Map.has_key(response.headers, "x-clickhouse-exception-code") do
    return Err("ClickHouse statistics query failed: HTTP #{response.status}")
  end
  let payload = Json.parse(response.body)?
  let statistics = Json.object_get(payload, "statistics")?
  let rows_read = Json.as_int(Json.object_get(statistics, "rows_read")?)?
  let rows = Json.object_get(payload, "data")?
  if rows_read < 0 || rows_read > 50_000_000 || Json.array_length(rows)? != 1 do
    return Err("event statistics response exceeds its query budget or has invalid row count")
  end
  Json.array_get(rows, 0)
end
