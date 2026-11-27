from EventVisibility import EventDeletionJournal
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import compile_log_deletion_filter

pub struct RegistryObservation do
  count :: U64
  first_seen :: String
  last_seen :: String
  samples :: List<String>
end

fn wire_time(row :: Json, key :: String) -> String!String do
  let value = Json.as_string(Json.object_get(row, key)?)?
  if !Regex.is_match(~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{9}Z\z/, value) do
    return Err("invalid registry observation time")
  end
  Ok(value)
end

fn decode_samples(row :: Json, count :: U64) -> List<String>!String do
  let values = Json.object_get(row, "samples")?
  let size = Json.array_length(values)?
  if size > 20 || U64.compare(U64.parse("#{size}")?, count) > 0 do
    return Err("invalid registry sample count")
  end
  let lines = for index in 0..size do
    Json.as_string(Json.array_get(values, index)?)?
  end
  Ok(lines)
end

fn decode_observation(row :: Json, detail :: Bool) -> RegistryObservation!String do
  let count = U64.parse(Json.as_string(Json.object_get(row, "record_count")?)?)?
  let first = wire_time(row, "first_seen")?
  let last = wire_time(row, "last_seen")?
  if U64.to_string(count) == "0" || first > last do
    return Err("invalid registry observation")
  end
  let samples = if detail do decode_samples(row, count)? else [] end
  Ok(RegistryObservation { count: count, first_seen: first, last_seen: last, samples: samples })
end

# The group exists only for templates with retained records. In detail, the
# samples come from the same read as the count and bounds. The reversed sort
# keys keep the newest 20 entries with stored bodies.
pub fn read_registry_observations(reader :: ClickHouseLogReader,
  project :: Int,
  journal :: EventDeletionJournal,
  catalog_ids :: List<Int>,
  detail :: Bool) -> Map<Int, RegistryObservation>!String do
  let deletions = compile_log_deletion_filter(project, journal)?
  if List.length(catalog_ids) == 0 do
    return Ok(%{})
  end
  let sample_column = if detail do
    """
    , arrayMap(sample -> sample.3, groupArraySortedIf(20)((
        bitNot(toUnixTimestamp64Nano(ts)), bitNot(rec_seq), toValidUTF8(substring(body, 1, 4096))
      ), src != 2 AND body != '')) AS samples
    """
  else
    ""
  end
  # Match the logs TTL even when expired rows still await a merge.
  let sql = """
    SELECT toString(template_id) AS storage_id, toString(count()) AS record_count,
           concat(replaceOne(toString(min(ts)), ' ', 'T'), 'Z') AS first_seen,
           concat(replaceOne(toString(max(ts)), ' ', 'T'), 'Z') AS last_seen
           #{sample_column}
    FROM bind.logs
    WHERE project_id = {project:UInt32}
      AND template_id IN {templates:Array(UInt64)}
      AND #{deletions}
      AND toDateTime(ts) + toIntervalDay(retention_days) > now()
    GROUP BY template_id
    FORMAT JSON
    """
  let ids = String.join(List.map(catalog_ids, Int.to_string), ",")
  let response = scoped_log_request(reader, project, 5500, 524_288)
    |> Http.query("param_project", "#{project}")
    |> Http.query("param_templates", "[#{ids}]")
    |> Http.query("max_bytes_to_read", "67108864")
    |> Http.query("max_threads", "2")
    |> Http.body(sql)
    |> Http.send()?
  if response.status != 200 do
    return Err("registry ClickHouse read failed")
  end
  let payload = Json.parse(response.body)?
  let data = Json.object_get(payload, "data")?
  let size = Json.array_length(data)?
  if size > List.length(catalog_ids) || Json.as_int(Json.object_get(payload, "rows")?)? != size do
    return Err("invalid registry result size")
  end
  let catalog = Set.from_list(catalog_ids)
  let entries = for index in 0..size do
    let row = Json.array_get(data, index)?
    let raw_id = Json.as_string(Json.object_get(row, "storage_id")?)?
    let id = Option.ok_or(String.to_int(raw_id), "invalid template storage ID")?
    if "#{id}" != raw_id || !Set.contains(catalog, id) do
      return Err("unexpected template storage ID")
    end
    (id, decode_observation(row, detail)?)
  end
  let observations = Map.from_list(entries)
  if Map.size(observations) != size do
    return Err("duplicate template observation")
  end
  Ok(observations)
end
