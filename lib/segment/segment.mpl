##! Bind segments are zstd-compressed, LF-terminated NDJSON.
##! RawRecord lines are followed by one versioned {"_segment":{...}} trailer.
##! Batch row counts cover consecutive lines in order, including damaged rows.
##! Accepted counts are per project and count batches. Unattributed rejects
##! use a null project ID. Count entries are sorted by project with null first.
##! Trailer billing bytes cover all original rows. Apply loader selection and
##! drop rules before tallying ledger bytes from surviving records.

from Bindings.Codec import zstd_encode, zstd_decode
from Record import RawRecord, decode_segment_record, encode_record
from RecordJson import JsonValue, parse_json_value, encode_json_value
from SegmentBilling import billable_bytes, minimum_billable_bytes

pub struct SegmentBatch do
  project_id :: Int
  batch_id :: String
  records :: List<RawRecord>
end

pub struct RejectCounts do
  unknown_key :: Int
  rate_limit :: Int
  quota :: Int
  oversize :: Int
end

pub struct ProjectCounts do
  project_id :: Option<Int>
  accepted :: Int
  rejected :: RejectCounts
end

pub type RecordDisposition do
  ValidRecord(RawRecord)
  BadRecord(Bytes, String)
end

pub struct IndexedRecord do
  index :: Int
  disposition :: RecordDisposition
end

pub struct DecodedBatch do
  project_id :: Int
  batch_id :: String
  position :: Int
  first_record_index :: Int
  billable_bytes :: Int
  records :: List<IndexedRecord>
end

pub struct DecodedSegment do
  flush_time_ns :: Int
  closed :: Bool
  rows :: Int
  billable_bytes :: Int
  counts :: List<ProjectCounts>
  batches :: List<DecodedBatch>
end

pub type SegmentDecodeError do
  InvalidCompression(String)
  InvalidSegment(String)
end

struct BatchBoundary do
  project_id :: Int
  batch_id :: String
  rows :: Int
  billable_bytes :: Int
end

struct Trailer do
  flush_time_ns :: Int
  closed :: Bool
  rows :: Int
  billable_bytes :: Int
  counts :: List<ProjectCounts>
  batches :: List<BatchBoundary>
end

fn max_segment_bytes() -> Int = 16777216

fn max_segment_rows() -> Int = 16777216

fn valid_project_id(project_id :: Int) -> Bool do
  project_id > 0 && project_id <= 4294967295
end

fn valid_key_component(component :: String) -> Bool do
  component != ""
    && component != "."
    && component != ".."
    && !String.contains(component, "/")
    && !String.contains(component, "\0")
end

pub fn stream_prefix(shard :: Int, gateway_id :: String, boot_id :: String) -> String!String do
  if shard < 0 || !valid_key_component(gateway_id) || !valid_key_component(boot_id) do
    return Err("invalid segment stream prefix")
  end
  Ok("segments/#{shard}/#{gateway_id}/#{boot_id}/")
end

## All nonnegative Int indexes fit a fixed-width decimal key.
pub fn object_key(shard :: Int,
  gateway_id :: String,
  boot_id :: String,
  index :: Int) -> String!String do
  if index < 0 do
    return Err("negative segment object index")
  end
  let prefix = stream_prefix(shard, gateway_id, boot_id)?
  let digits = String.from(index)
  let padded = String.repeat("0", 19 - String.length(digits)) <> digits
  Ok(prefix <> padded <> ".ndjson.zst")
end

fn number(value :: Int) -> JsonValue = JsonNumber(String.from(value))

fn batch_json(batch :: BatchBoundary) -> JsonValue do
  JsonObject([
    ("project_id", number(batch.project_id)),
    ("batch_id", JsonString(batch.batch_id)),
    ("rows", number(batch.rows)),
    ("billable_bytes", number(batch.billable_bytes))
  ])
end

fn counts_json(counts :: ProjectCounts) -> JsonValue do
  let project = case counts.project_id do
    None -> JsonNull
    Some(project_id) -> number(project_id)
  end
  JsonObject([
    ("project_id", project),
    ("accepted", number(counts.accepted)),
    ("unknown_key", number(counts.rejected.unknown_key)),
    ("rate_limit", number(counts.rejected.rate_limit)),
    ("quota", number(counts.rejected.quota)),
    ("oversize", number(counts.rejected.oversize))
  ])
end

fn trailer_json(trailer :: Trailer) -> JsonValue do
  JsonObject([
    ("_segment",
      JsonObject([
        ("version", number(1)),
        ("flush_time_ns", number(trailer.flush_time_ns)),
        ("closed", JsonBool(trailer.closed)),
        ("rows", number(trailer.rows)),
        ("billable_bytes", number(trailer.billable_bytes)),
        ("batches", JsonArray(List.map(trailer.batches, batch_json))),
        ("counts", JsonArray(List.map(trailer.counts, counts_json)))
      ]))
  ])
end

fn nonnegative(value :: JsonValue) -> Int!String do
  case value do
    JsonNumber(token) ->
      case String.to_int(token) do
        Some(value) when value >= 0 -> Ok(value)
        _ -> Err("expected a nonnegative Int")
      end
    _ -> Err("expected a nonnegative Int")
  end
end

fn project(value :: JsonValue) -> Int!String do
  let id = nonnegative(value)?
  if !valid_project_id(id) do
    return Err("invalid project ID")
  end
  Ok(id)
end

fn counts_key(id :: Option<Int>) -> Int do
  case id do
    Some(id) -> id
    None -> 0
  end
end

fn ordered_fields(value :: JsonValue, keys :: List<String>) -> List<JsonValue>!String do
  case value do
    JsonObject(members) ->
      let names = List.map(members, fn pair -> Tuple.first(pair) end)
      if names == keys do
        Ok(List.map(members, fn pair -> Tuple.second(pair) end))
      else
        Err("unexpected segment metadata keys")
      end
    _ -> Err("segment metadata must be a JSON object")
  end
end

fn decode_boundary(value :: JsonValue) -> BatchBoundary!String do
  let fields = ordered_fields(value, ["project_id", "batch_id", "rows", "billable_bytes"])?
  case fields do
    [id, JsonString(batch_id), rows, billing] ->
      let project_id = project(id)?
      let rows = nonnegative(rows)?
      let billing = nonnegative(billing)?
      if batch_id == "" do
        return Err("empty batch ID")
      end
      Ok(BatchBoundary {
        project_id: project_id,
        batch_id: batch_id,
        rows: rows,
        billable_bytes: billing
      })
    _ -> Err("invalid batch boundary")
  end
end

fn decode_counts(value :: JsonValue) -> ProjectCounts!String do
  let keys = ["project_id", "accepted", "unknown_key", "rate_limit", "quota", "oversize"]
  let fields = ordered_fields(value, keys)?
  case fields do
    [id, accepted, unknown_key, rate_limit, quota, oversize] ->
      let id = case id do
        JsonNull -> None
        _ -> Some(project(id)?)
      end
      let rejected = RejectCounts {
        unknown_key: nonnegative(unknown_key)?,
        rate_limit: nonnegative(rate_limit)?,
        quota: nonnegative(quota)?,
        oversize: nonnegative(oversize)?
      }
      Ok(ProjectCounts { project_id: id, accepted: nonnegative(accepted)?, rejected: rejected })
    _ -> Err("invalid project counts")
  end
end

fn trailer_fields(line :: String) -> List<JsonValue>!String do
  let value = parse_json_value(line)?
  let keys = ["version", "flush_time_ns", "closed", "rows", "billable_bytes", "batches", "counts"]
  case value do
    JsonObject([("_segment", trailer)]) -> ordered_fields(trailer, keys)
    _ -> Err("expected a segment trailer")
  end
end

fn decode_trailer(line :: String) -> Trailer!String do
  let fields = trailer_fields(line)?
  case fields do
    [JsonNumber("1"), flush, JsonBool(closed), rows, billing, JsonArray(batches), JsonArray(counts)] ->
      let boundaries = for batch in batches do
        decode_boundary(batch)?
      end
      let project_counts = for entry in counts do
        decode_counts(entry)?
      end
      Ok(Trailer {
        flush_time_ns: nonnegative(flush)?,
        closed: closed,
        rows: nonnegative(rows)?,
        billable_bytes: nonnegative(billing)?,
        counts: project_counts,
        batches: boundaries
      })
    _ -> Err("invalid segment trailer")
  end
end

fn accepted_count(totals :: Map<Int, Int>, project_id :: Int) -> Int do
  if Map.has_key(totals, project_id) do
    Map.get(totals, project_id)
  else
    0
  end
end

fn accepted_by_project(batches :: List<BatchBoundary>) -> Map<Int, Int> do
  List.reduce(batches,
    Map.new(),
    fn totals, batch do
      let initial = accepted_count(totals, batch.project_id)
      Map.put(totals, batch.project_id, initial + 1)
    end)
end

fn reject_counts_by_project(entries :: List<(Option<Int>, RejectCounts)>,
  counts :: Map<Int, RejectCounts>) -> Map<Int, RejectCounts>!String do
  case entries do
    [] -> Ok(counts)
    (id, rejected) :: rest ->
      let key = counts_key(id)
      if (id != None && !valid_project_id(key))
        || Map.has_key(counts, key)
        || rejected.unknown_key < 0
        || rejected.rate_limit < 0
        || rejected.quota < 0
        || rejected.oversize < 0 do
        return Err("invalid or duplicate reject counts")
      end
      reject_counts_by_project(rest, Map.put(counts, key, rejected))
  end
end

fn compile_counts(batches :: List<BatchBoundary>,
  entries :: List<(Option<Int>, RejectCounts)>) -> List<ProjectCounts>!String do
  let accepted = accepted_by_project(batches)
  let rejected = reject_counts_by_project(entries, Map.new())?
  let projects = Set.union(Set.from_list(Map.keys(accepted)), Set.from_list(Map.keys(rejected)))
  let sorted = List.sort(Set.to_list(projects), fn a, b -> a - b end)
  let empty = RejectCounts { unknown_key: 0, rate_limit: 0, quota: 0, oversize: 0 }
  Ok(for key in sorted do
    let id = if key == 0 do
      None
    else
      Some(key)
    end
    let rejects = if Map.has_key(rejected, key) do
      Map.get(rejected, key)
    else
      empty
    end
    ProjectCounts { project_id: id, accepted: accepted_count(accepted, key), rejected: rejects }
  end)
end

fn validate_counts(counts :: List<ProjectCounts>,
  accepted :: Map<Int, Int>,
  previous :: Int) -> Unit!String do
  case counts do
    [] ->
      if Map.size(accepted) != 0 do
        Err("missing accepted project counts")
      else
        Ok(())
      end
    count :: rest ->
      let key = counts_key(count.project_id)
      if key <= previous || count.accepted != accepted_count(accepted, key) do
        return Err("inconsistent project counts")
      end
      validate_counts(rest, Map.delete(accepted, key), key)
  end
end

fn encode_batch(batch :: SegmentBatch) -> (BatchBoundary, List<String>)!String do
  if !valid_project_id(batch.project_id) || batch.batch_id == "" do
    return Err("invalid batch identity")
  end
  let lines_and_billing = for record in batch.records do
    if record.project_id != batch.project_id do
      return Err("record project does not match its batch")
    end
    (encode_record(record)?, billable_bytes(record)?)
  end
  let lines = List.map(lines_and_billing, fn pair -> Tuple.first(pair) end)
  let billing = List.reduce(lines_and_billing, 0, fn total, pair -> total + Tuple.second(pair) end)
  let boundary = BatchBoundary {
    project_id: batch.project_id,
    batch_id: batch.batch_id,
    rows: List.length(lines),
    billable_bytes: billing
  }
  Ok((boundary, lines))
end

## Rejections are supplied per project. None attributes a rejection to no project.
pub fn encode_segment(flush_time_ns :: Int,
  closed :: Bool,
  batches :: List<SegmentBatch>,
  rejected :: List<(Option<Int>, RejectCounts)>) -> Bytes!String do
  if flush_time_ns < 0 do
    return Err("negative flush time")
  end
  let encoded = for batch in batches do
    encode_batch(batch)?
  end
  let boundaries = List.map(encoded, fn pair -> Tuple.first(pair) end)
  let rows = List.reduce(boundaries, 0, fn total, batch -> total + batch.rows end)
  if rows > max_segment_rows() do
    return Err("segment exceeds the rec_seq row limit")
  end
  let counts = compile_counts(boundaries, rejected)?
  let trailer = Trailer {
    flush_time_ns: flush_time_ns,
    closed: closed,
    rows: rows,
    billable_bytes: List.reduce(boundaries, 0, fn total, batch -> total + batch.billable_bytes end),
    counts: counts,
    batches: boundaries
  }
  let footer = encode_json_value(trailer_json(trailer))?
  let lines = List.flat_map(encoded, fn pair -> Tuple.second(pair) end)
  let payload = String.join(lines ++ [footer, ""], "\n")
  zstd_encode(Bytes.from_utf8(payload))
end

fn scan_binary_lines(payload :: Bytes,
  start :: Int,
  offset :: Int,
  size :: Int,
  lines :: List<Result<String, Bytes>>) -> List<Result<String, Bytes>>!String do
  if offset == size do
    return Ok(lines)
  end
  let byte = Bytes.get(payload, offset)?
  if byte == 10 do
    let line = Bytes.slice(payload, start, offset - start)?
    let entry = Result.map_err(Bytes.to_utf8(line), fn _ -> line end)
    scan_binary_lines(payload, offset + 1, offset + 1, size, List.append(lines, entry))
  else
    scan_binary_lines(payload, start, offset + 1, size, lines)
  end
end

fn split_lines(payload :: Bytes) -> List<Result<String, Bytes>>!String do
  let size = Bytes.length(payload)
  if size == 0 || Bytes.get(payload, size - 1)? != 10 do
    return Err("segment must end with a trailer and LF")
  end
  case Bytes.to_utf8(payload) do
    Ok(text) ->
      let split = String.split(text, "\n")
      Ok(for line in List.take(split, List.length(split) - 1) do
        Ok(line)
      end)
    Err(_) -> scan_binary_lines(payload, 0, 0, size, [])
  end
end

fn is_trailer(text :: String) -> Bool do
  if String.starts_with(text, "{\"_segment\":") do
    return true
  end
  # The common record path only parses JSON once, even when the payload has nested data.
  if !String.contains(text, "\"_segment\"") && !String.contains(text, "\\u") do
    return false
  end
  case parse_json_value(text) do
    Ok(JsonObject(members)) -> List.any(members, fn pair -> Tuple.first(pair) == "_segment" end)
    _ -> false
  end
end

fn decode_row(line :: Result<String, Bytes>, project_id :: Int) -> RecordDisposition!String do
  case line do
    Err(raw) -> Ok(BadRecord(raw, "invalid utf-8"))
    Ok(text) ->
      if is_trailer(text) do
        return Err("segment trailer precedes the end of the object")
      end
      case decode_segment_record(text) do
        Ok(record) when record.project_id == project_id -> Ok(ValidRecord(record))
        Ok(_) -> Ok(BadRecord(Bytes.from_utf8(text), "record project does not match its batch"))
        Err(reason) -> Ok(BadRecord(Bytes.from_utf8(text), reason))
      end
  end
end

fn validate_batch_billing(records :: List<IndexedRecord>,
  expected :: Int,
  known :: Int,
  bad :: Int) -> Unit!String do
  case records do
    [] ->
      if expected < known || (bad == 0 && expected != known) do
        Err("inconsistent batch billing bytes")
      else
        Ok(())
      end
    entry :: rest ->
      case entry.disposition do
        ValidRecord(record) ->
          validate_batch_billing(rest, expected, known + billable_bytes(record)?, bad)
        BadRecord(_, _) ->
          validate_batch_billing(rest, expected, known + minimum_billable_bytes(), bad + 1)
      end
  end
end

fn decode_batches(boundaries :: List<BatchBoundary>,
  lines :: List<Result<String, Bytes>>,
  index :: Int,
  billing_left :: Int,
  decoded :: List<DecodedBatch>) -> List<DecodedBatch>!String do
  case boundaries do
    [] ->
      if List.length(lines) != 0 || billing_left != 0 do
        Err("trailer totals do not match batch boundaries")
      else
        Ok(decoded)
      end
    batch :: rest ->
      if batch.rows > List.length(lines) || batch.billable_bytes > billing_left do
        return Err("batch boundary exceeds segment totals")
      end
      let records = for offset in 0..batch.rows do
        let disposition = decode_row(List.get(lines, offset), batch.project_id)?
        IndexedRecord { index: index + offset, disposition: disposition }
      end
      validate_batch_billing(records, batch.billable_bytes, 0, 0)?
      let entry = DecodedBatch {
        project_id: batch.project_id,
        batch_id: batch.batch_id,
        position: List.length(decoded),
        first_record_index: index,
        billable_bytes: batch.billable_bytes,
        records: records
      }
      decode_batches(rest,
        List.drop(lines, batch.rows),
        index + batch.rows,
        billing_left - batch.billable_bytes,
        List.append(decoded, entry))
  end
end

fn decode_payload(payload :: Bytes) -> DecodedSegment!String do
  let lines = split_lines(payload)?
  let rows = List.length(lines) - 1
  let footer = case List.last(lines) do
    Ok(text) -> text
    Err(_) -> return Err("segment trailer is not UTF-8")
  end
  let trailer = decode_trailer(footer)?
  if trailer.rows != rows || rows > max_segment_rows() do
    return Err("trailer row count does not match segment")
  end
  # Even if every damaged row was shortened, its original fields fit the segment byte cap.
  if trailer.billable_bytes > max_segment_bytes() + rows * minimum_billable_bytes() do
    return Err("trailer billing bytes exceed segment capacity")
  end
  validate_counts(trailer.counts, accepted_by_project(trailer.batches), -1)?
  let records = List.take(lines, rows)
  let batches = decode_batches(trailer.batches, records, 0, trailer.billable_bytes, [])?
  Ok(DecodedSegment {
    flush_time_ns: trailer.flush_time_ns,
    closed: trailer.closed,
    rows: rows,
    billable_bytes: trailer.billable_bytes,
    counts: trailer.counts,
    batches: batches
  })
end

## A successful decode has validated framing and metadata for the entire object.
## Damaged records retain their original bytes and place in the batch.
pub fn decode_segment(input :: Bytes) -> Result<DecodedSegment, SegmentDecodeError> do
  case zstd_decode(input, max_segment_bytes()) do
    Err(reason) -> Err(InvalidCompression(reason))
    Ok(bytes) -> Result.map_err(decode_payload(bytes), fn reason -> InvalidSegment(reason) end)
  end
end
