from EventProjection import HostedProjection, bind_projection_bundle, project_hosted_defaults
from LoadMeta import StreamKey
from LoadPlan import (
  LoadTable, PartRow, PinnedSegment, Projection, UnitPin,
  bind_inputs, bind_selection, plan_unit, read_segment, rec_seq
)
from ParserRuntime.Transform import ParserContext, default_context
from RawLog import project_raw_log
from Record import decode_segment_record
from RecordJson import JsonValue
from Segment import SegmentBatch, encode_segment
from WriteReplica import insert_body

fn exercise(args :: List<String>) -> Unit!String do
  let bundle_text = File.read(List.get(args, 1))?
  let record = decode_segment_record(File.read(List.get(args, 2))?)?
  let output = List.get(args, 3)
  let version = Option.ok_or(String.to_int(List.get(args, 4)), "fixture version")?
  let project = 4294967295
  let pin_version = 713
  let bundle_pin = Option.ok_or(String.to_int(List.get(args, 5)), "fixture pin")?
  let bundle = bind_projection_bundle(project, bundle_pin, bundle_text)?
  let ordinal = 1099511627775
  let batch = SegmentBatch { project_id: record.project_id, batch_id: "fixture", records: [record] }
  let wire = encode_segment(record.ts, false, [batch], [])?
  let key = StreamKey { shard_id: 1, gateway_id: "fixture", boot_id: "fixture-boot" }
  let segment = case read_segment(key, 1, wire) do
    Ok(segment) -> segment
    _ -> return Err("fixture segment decode failed")
  end
  let member = PinnedSegment {
    ordinal: ordinal, shard_id: key.shard_id, gateway_id: key.gateway_id, boot_id: key.boot_id,
    segment_no: 1, wire_sha256: segment.wire_sha256, original_rows: 1,
    flush_ns: record.ts, closed: false
  }
  let retention = Map.from_list([(record.project_id, 30)])
  let pin = UnitPin {
    shard_id: key.shard_id, first_ordinal: ordinal, snapshot_version: pin_version,
    retention_days: retention, original_rows: 1, segments: [member], target_incarnation: None
  }
  let selected = bind_selection(bind_inputs(pin, [segment])?, [true])?
  let context = if List.get(args, 6) == "hash-keys" do
    ParserContext {
      syslog_year: 1970,
      hash_keys: Some((Bytes.from_utf8("fixture-edge"), Bytes.from_utf8("fixture-server")))
    }
  else
    default_context()
  end
  let plan = plan_unit(selected, fn(snapshot, _ordinal, _index, row) do
    case project_hosted_defaults(bundle, snapshot, 9007199254740993, version, row, context)? do
      HostedMatch(projection) -> Ok(projection)
      HostedMiss -> project_raw_log(row)
      RequiresStage3 -> Err("requires stage 3")
    end
  end)?
  let row = case plan.rows do
    [row] -> row
    _ -> return Err("expected one planned log")
  end
  let identity = rec_seq(row.ordinal, row.record_index)?
  let log = PartRow { rec_seq: identity, ts_ns: row.ts, project_id: record.project_id, payload: row.log_payload }
  case row.event_payload do
    Some(event) ->
      let part = PartRow { rec_seq: identity, ts_ns: row.ts, project_id: record.project_id, payload: event }
      File.write(output <> ".events", insert_body(Events, retention, [part])?)?
    None -> ()
  end
  File.write(output <> ".logs", insert_body(Logs, retention, [log])?)
end

fn main() do
  case exercise(Env.args()) do
    Ok(_) -> ()
    Err(reason) ->
      io_eprintln(reason)
      Process.exit(1)
  end
end
