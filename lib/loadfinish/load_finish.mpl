from LoadMeta import LoaderLease
from LoadPlan import UnitInputs, WriteTarget, bind_inputs
from Record import RawRecord
from RecordJson import JsonValue, encode_json_value
from Segment import IndexedRecord, ProjectCounts
from SegmentBilling import billable_bytes

pub struct FinishedRows do
  log_rows :: Int
  event_rows :: Int
end deriving(Row)

fn number(value :: Int) -> JsonValue = JsonNumber("#{value}")

fn count_json(count :: ProjectCounts) -> JsonValue do
  let project_id = case count.project_id do
    Some(id) -> number(id)
    None -> JsonNull
  end
  JsonObject([
    ("project_id", project_id),
    ("accepted", number(count.accepted)),
    ("unknown_key", number(count.rejected.unknown_key)),
    ("rate_limit", number(count.rejected.rate_limit)),
    ("quota", number(count.rejected.quota)),
    ("oversize", number(count.rejected.oversize))
  ])
end

fn deploy_label(text :: String) -> Bool do
  String.trim(text) != ""
    && !String.contains(text, "\0")
    && Bytes.length(Bytes.from_utf8(text)) <= 1024
end

fn release_observation(record :: RawRecord, deleted :: Bool) -> JsonValue do
  if deleted
    || record.observed_ts < 0
    || !deploy_label(record.service_name)
    || !deploy_label(record.release) do
    return JsonNull
  end
  JsonArray([
    JsonString(record.service_name),
    JsonString(record.release),
    number(record.observed_ts)
  ])
end

fn record_evidence(ordinal :: Int,
  row :: IndexedRecord,
  deleted :: Fun(Int, Int, RawRecord) -> Result<Bool, String>) -> (JsonValue, JsonValue)!String do
  case row.disposition do
    BadRecord(_, _) -> Ok((JsonNull, JsonNull))
    ValidRecord(record) ->
      let hidden = deleted(ordinal, row.index, record)?
      let billing = JsonArray([number(billable_bytes(record)?), JsonBool(hidden)])
      Ok((billing, release_observation(record, hidden)))
  end
end

fn finish_request(inputs :: UnitInputs,
  deleted :: Fun(Int, Int, RawRecord) -> Result<Bool, String>) -> String!String do
  let segments = for (member, source) in List.zip(inputs.pin.segments, inputs.segments) do
    let batches = for batch in source.decoded.batches do
      for row in batch.records do
        record_evidence(member.ordinal, row, deleted)?
      end
    end
    let records = List.flatten(batches)
    ("#{member.ordinal}",
      JsonObject([
        ("wire_sha256", JsonString(source.wire_sha256)),
        ("wire_billable_bytes", number(source.decoded.billable_bytes)),
        ("counts", JsonArray(List.map(source.decoded.counts, count_json))),
        ("records", JsonArray(List.map(records, fn((billing, _)) -> billing end))),
        ("release_observations",
          JsonArray(List.map(records, fn((_, observation)) -> observation end)))
      ]))
  end
  encode_json_value(JsonObject(segments))
end

fn persist(conn :: borrow PgConn,
  lease :: LoaderLease,
  target :: WriteTarget,
  evidence :: String) -> FinishedRows!String do
  let rows = Pg.query_as(conn,
    "SELECT log_rows, event_rows FROM public.loader_finish_unit($1::integer, $2::bigint, $3::bigint, $4::text, "
      <> "NULLIF($5::text, '')::jsonb)",
    [
      "#{lease.shard_id}",
      "#{lease.epoch}",
      "#{target.first_ordinal}",
      target.incarnation,
      evidence
    ],
    FinishedRows.from_row)?
  case rows do
    [row] -> row
    _ -> Err("finish did not return the unit row counts")
  end
end

## Supply the current deletion journal predicate for the first charge.
## Serialize that journal view with finish if deletion commits can race it.
pub fn finish_unit(conn :: borrow PgConn,
  lease :: LoaderLease,
  target :: WriteTarget,
  inputs :: UnitInputs,
  deleted :: Fun(Int, Int, RawRecord) -> Result<Bool, String>) -> FinishedRows!String do
  if inputs.pin.shard_id != lease.shard_id || inputs.pin.first_ordinal != target.first_ordinal do
    return Err("finish inputs and target must name the leased unit")
  end
  let verified = bind_inputs(inputs.pin, inputs.segments)?
  persist(conn, lease, target, finish_request(verified, deleted)?)
end

## Retry a committed finish or settle a retargeted unit after fresh exact marks.
## The restore path retains the original ledger and trailer metadata.
pub fn finish_replay(conn :: borrow PgConn,
  lease :: LoaderLease,
  target :: WriteTarget) -> FinishedRows!String do
  persist(conn, lease, target, "")
end
