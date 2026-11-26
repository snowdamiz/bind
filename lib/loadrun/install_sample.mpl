from LoadPlan import UnitInputs
from Record import RawRecord
from RecordJson import JsonValue, encode_json_value
from Segment import DecodedBatch

struct InstallPosition do
  project_id :: Int
  segment_id :: Int
  record_index :: Int
end deriving(Row)

fn in_batch(position :: InstallPosition, segment_id :: Int, batch :: DecodedBatch) -> Bool do
  let offset = position.record_index - batch.first_record_index
  position.segment_id == segment_id && offset >= 0 && offset < List.length(batch.records)
end

fn sample_body(record :: RawRecord) -> String!String do
  let body = case (record.body, record.tpl) do
    (Some(value), _) -> value
    (None, Some(tpl)) -> JsonObject([
      ("strings", JsonArray(List.map(tpl.strings, fn value -> JsonString(value) end))),
      ("args", JsonArray(tpl.args))
    ])
    _ -> JsonNull
  end
  encode_json_value(body)
end

fn publish_sample(conn :: borrow PgConn,
  position :: InstallPosition,
  batch :: DecodedBatch) -> Unit!String do
  let row = List.get(batch.records, position.record_index - batch.first_record_index)
  case row.disposition do
    ValidRecord(record) ->
      if record.project_id != position.project_id
        || row.index != position.record_index
        || Option.is_some(record.edge) do
        return Err("install sample position differs from the verified raw gateway log")
      end
      let _ = Pg.query(conn,
        "SELECT public.loader_observe_raw_install_record($1::bigint, $2::bigint, $3::integer, $4::bigint, "
          <> "$5::text, $6::text, $7::text, $8::smallint, $9::text)",
        [
          "#{position.project_id}",
          "#{position.segment_id}",
          "#{position.record_index}",
          "#{record.observed_ts}",
          String.replace(record.service_name, "\0", "�"),
          String.replace(record.env, "\0", "�"),
          String.replace(record.release, "\0", "�"),
          "#{record.severity}",
          sample_body(record)?
        ])?
      Ok(())
    _ -> Err("install sample position differs from the verified raw gateway log")
  end
end

## Use the settled manifest to choose positions and the hash-bound gateway
## segment for the scrubbed JSON body and original receive timestamp.
pub fn publish_install_samples(conn :: borrow PgConn, inputs :: UnitInputs) -> Unit!String do
  let rows = Pg.query(conn,
    "SELECT project_id, segment_id, record_index FROM public.loader_install_positions($1::integer, $2::bigint)",
    ["#{inputs.pin.shard_id}", "#{inputs.pin.first_ordinal}"])?
  if List.length(rows) == 0 do
    return Ok(())
  end
  let positions = for row in rows do
    let position = InstallPosition.from_row(row)?
    (position.project_id, position)
  end
  let by_project = Map.from_list(positions)
  let found = for (member, segment) in List.zip(inputs.pin.segments, inputs.segments) do
    let ordinal = member.ordinal
    let batches = List.filter(segment.decoded.batches,
      fn batch do
        let project = batch.project_id
        Map.has_key(by_project, project) && in_batch(Map.get(by_project, project), ordinal, batch)
      end)
    for batch in batches do
      publish_sample(conn, Map.get(by_project, batch.project_id), batch)?
    end
  end
  if List.length(List.flatten(found)) != List.length(rows) do
    return Err("verified gateway segments do not cover the install sample positions")
  end
  Ok(())
end
