from LoadMeta import StreamKey
from Record import RawRecord
from Segment import (
  DecodedBatch,
  DecodedSegment,
  SegmentDecodeError,
  RecordDisposition,
  decode_segment
)

pub struct SegmentInput do
  key :: StreamKey
  segment_no :: Int
  wire_sha256 :: String
  decoded :: DecodedSegment
end

pub struct PinnedSegment do
  ordinal :: Int
  shard_id :: Int
  gateway_id :: String
  boot_id :: String
  segment_no :: Int
  wire_sha256 :: String
  original_rows :: Int
  flush_ns :: Int
  closed :: Bool
end deriving(Row)

pub struct UnitPin do
  shard_id :: Int
  first_ordinal :: Int
  snapshot_version :: Int
  retention_days :: Map<Int, Int>
  original_rows :: Int
  segments :: List<PinnedSegment>
  target_incarnation :: Option<String>
end

pub struct UnitInputs do
  pin :: UnitPin
  segments :: List<SegmentInput>
end

pub struct BatchInput do
  ordinal :: Int
  position :: Int
  project_id :: Int
  batch_id :: String
  rows :: Int
end

struct UnitBatch do
  ordinal :: Int
  flush_ns :: Int
  batch :: DecodedBatch
end

pub struct SelectedUnit do
  pin :: UnitPin
  batches :: List<(UnitBatch, Bool)>
end

pub struct LoadRow do
  ordinal :: Int
  record_index :: Int
  batch_position :: Int
  ts :: Int
  log_payload :: String
  event_payload :: Option<String>
end

pub struct UnitPlan do
  rows :: List<LoadRow>
  duplicate_rows :: Int
  bad_rows :: Int
  too_old_rows :: Int
  too_new_rows :: Int
  deleted_rows :: Int
end

## The writer supplies rec_seq, timestamp and project from the frozen PartRow.
## Projected payloads carry the other columns.
pub type Projection do
  Projected(String, Option<String>)
  DeletedRecord
end

type RowDecision do
  Keep(LoadRow)
  DuplicateBatch
  InvalidRecord
  TooOld
  TooNew
  Deleted
end

pub type LoadTable do
  Logs
  Events
end

## The partition key is a UTC epoch day. Events use the Monday of that week.
pub struct PartKey do
  chunk :: Int
  table_name :: LoadTable
  partition_day :: Int
end

pub struct PartRow do
  rec_seq :: String
  ts_ns :: Int
  project_id :: Int
  payload :: String
end

pub struct SequenceSpan do
  first_rec_seq :: String
  last_rec_seq :: String
end deriving(Row)

pub struct ExpectedPart do
  key :: PartKey
  rows :: List<PartRow>
end

pub struct PartObservation do
  partition_day :: Int
  rec_seqs :: List<String>
end

pub struct WriteTarget do
  first_ordinal :: Int
  incarnation :: String
end

pub type PartRecovery do
  AlreadyPresent(PartObservation)
  Repair(String, List<PartRow>)
end

pub fn read_segment(key :: StreamKey,
  segment_no :: Int,
  wire :: Bytes) -> Result<SegmentInput, SegmentDecodeError> do
  let decoded = decode_segment(wire)?
  Ok(SegmentInput {
    key: key,
    segment_no: segment_no,
    wire_sha256: Crypto.sha256_hex(wire),
    decoded: decoded
  })
end

pub fn bind_inputs(pin :: UnitPin, segments :: List<SegmentInput>) -> UnitInputs!String do
  if List.length(pin.segments) != List.length(segments) do
    return Err("input segments must cover the unit pin")
  end
  for (member, input) in List.zip(pin.segments, segments) do
    if input.key.shard_id != member.shard_id
      || input.key.gateway_id != member.gateway_id
      || input.key.boot_id != member.boot_id
      || input.segment_no != member.segment_no
      || input.wire_sha256 != member.wire_sha256
      || input.decoded.rows != member.original_rows
      || input.decoded.flush_time_ns != member.flush_ns
      || input.decoded.closed != member.closed do
      return Err("input segment differs from the unit pin")
    end
  end
  Ok(UnitInputs { pin: pin, segments: segments })
end

fn source_batches(inputs :: UnitInputs) -> List<UnitBatch> do
  let groups = for (member, segment) in List.zip(inputs.pin.segments, inputs.segments) do
    for batch in segment.decoded.batches do
      UnitBatch { ordinal: member.ordinal, flush_ns: member.flush_ns, batch: batch }
    end
  end
  List.flatten(groups)
end

pub fn batch_inventory(inputs :: UnitInputs) -> List<BatchInput> do
  for source in source_batches(inputs) do
    let batch = source.batch
    BatchInput {
      ordinal: source.ordinal,
      position: batch.position,
      project_id: batch.project_id,
      batch_id: batch.batch_id,
      rows: List.length(batch.records)
    }
  end
end

pub fn bind_selection(inputs :: UnitInputs, selections :: List<Bool>) -> SelectedUnit!String do
  let batches = source_batches(inputs)
  if List.length(selections) != List.length(batches) do
    return Err("batch selection must cover the unit inventory")
  end
  Ok(SelectedUnit { pin: inputs.pin, batches: List.zip(batches, selections) })
end

pub fn selected_projects(unit :: SelectedUnit) -> Set<Int> do
  Set.from_list(List.flat_map(unit.batches, fn ((source, selected)) ->
    if selected && List.length(source.batch.records) > 0 do
      [source.batch.project_id]
    else
      []
    end
  end))
end

pub fn rec_seq(ordinal :: Int, record_index :: Int) -> String!String do
  if ordinal < 1 || ordinal > 1099511627775 || record_index < 0 || record_index >= 16777216 do
    return Err("record identity is outside the rec_seq bit ranges")
  end
  # Mesh Int is signed. Compute the unsigned decimal in base 10^9 without overflowing.
  let base = 1000000000
  let low = (ordinal % base) * 16777216 + record_index
  let high = (ordinal / base) * 16777216 + low / base
  if high == 0 do
    Ok("#{low}")
  else
    let tail = "#{low % base}"
    Ok("#{high}" <> String.repeat("0", 9 - String.length(tail)) <> tail)
  end
end

fn plan_record(disposition :: RecordDisposition,
  ordinal :: Int,
  record_index :: Int,
  batch_position :: Int,
  flush_ns :: Int,
  retention :: Int,
  snapshot :: Int,
  project :: Fun(Int, Int, Int, RawRecord) -> Result<Projection, String>) -> RowDecision!String do
  let day_ns = 86400000000000
  case disposition do
    BadRecord(_, _) -> Ok(InvalidRecord)
    ValidRecord(record) ->
      let age_days = if retention < 90 do
        retention
      else
        90
      end
      if record.ts < flush_ns - age_days * day_ns do
        return Ok(TooOld)
      end
      if record.ts > flush_ns && record.ts - flush_ns > day_ns do
        return Ok(TooNew)
      end
      if record.ts < 4 * day_ns || record.ts / day_ns > 65535 do
        return Err("timestamp is outside the supported ClickHouse Date partition range")
      end
      case project(snapshot, ordinal, record_index, record)? do
        DeletedRecord -> Ok(Deleted)
        Projected(log, event) ->
          Ok(Keep(LoadRow {
            ordinal: ordinal,
            record_index: record_index,
            batch_position: batch_position,
            ts: record.ts,
            log_payload: log,
            event_payload: event
          }))
      end
  end
end

pub fn plan_unit(unit :: SelectedUnit,
  project :: Fun(Int, Int, Int, RawRecord) -> Result<Projection, String>) -> UnitPlan!String do
  let pin = unit.pin
  let decisions_by_batch = for (source, selected) in unit.batches do
    let batch = source.batch
    if selected do
      if !Map.has_key(pin.retention_days, batch.project_id) do
        return Err("missing pinned project retention")
      end
      let retention = Map.get(pin.retention_days, batch.project_id)
      for row in batch.records do
        plan_record(row.disposition,
          source.ordinal,
          row.index,
          batch.position,
          source.flush_ns,
          retention,
          pin.snapshot_version,
          project)?
      end
    else
      for _row in batch.records do
        DuplicateBatch
      end
    end
  end
  let decisions = List.flatten(decisions_by_batch)
  let rows = List.flat_map(decisions,
    fn decision do
      case decision do
        Keep(row) -> [row]
        _ -> []
      end
    end)
  Ok(UnitPlan {
    rows: rows,
    duplicate_rows: List.length(List.filter(decisions,
      fn d -> case d do
        DuplicateBatch -> true
        _ -> false
      end end)),
    bad_rows: List.length(List.filter(decisions,
      fn d -> case d do
        InvalidRecord -> true
        _ -> false
      end end)),
    too_old_rows: List.length(List.filter(decisions,
      fn d -> case d do
        TooOld -> true
        _ -> false
      end end)),
    too_new_rows: List.length(List.filter(decisions,
      fn d -> case d do
        TooNew -> true
        _ -> false
      end end)),
    deleted_rows: List.length(List.filter(decisions,
      fn d -> case d do
        Deleted -> true
        _ -> false
      end end))
  })
end

pub fn table_text(table_name :: LoadTable) -> String do
  case table_name do
    Logs -> "logs"
    Events -> "events"
  end
end

## Probe every original rec_seq span of the chunk in this partition, after the
## predecessor drain and with probe/admission serialized on the authoritative target.
## Events probes cover loader generation 0. The input preserves duplicate rows.
## Resolve an uncertain admission and probe again before using another repair.
pub fn reconcile_part(shard_id :: Int,
  target :: WriteTarget,
  part :: ExpectedPart,
  observed :: List<String>) -> PartRecovery!String do
  let expected = Set.from_list(List.map(part.rows, fn row -> row.rec_seq end))
  let present = Set.from_list(observed)
  if Set.size(present) != List.length(observed)
    || List.any(observed, fn id -> !Set.contains(expected, id) end) do
    return Err("partition has duplicate or unexpected rec_seq identities")
  end
  let missing = List.filter(part.rows, fn row -> !Set.contains(present, row.rec_seq) end)
  if List.length(missing) == 0 do
    return Ok(AlreadyPresent(PartObservation {
      partition_day: part.key.partition_day,
      rec_seqs: List.map(part.rows, fn row -> row.rec_seq end)
    }))
  end
  let ids = String.join(List.map(missing, fn row -> row.rec_seq end), ",")
  let table_name = table_text(part.key.table_name)
  let key = part.key
  let scope = "#{Json.encode_string(target.incarnation)}/#{shard_id}/#{target.first_ordinal}"
  let token = Crypto.sha256_hex(Bytes.from_utf8(scope
    <> "/#{key.chunk}/#{table_name}/#{key.partition_day}/#{ids}"))
  Ok(Repair(token, missing))
end
