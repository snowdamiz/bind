from EventProjection import HostedProjection, project_hosted_defaults
from HostedLoad import (
  pin_hosted_unit,
  project_hosted_record,
  start_hosted_matchers,
  stop_hosted_matchers
)
from LoadMeta import StreamKey
from LoadPlan import (
  LoadTable, PartRow, PinnedSegment, Projection, UnitPin,
  bind_inputs, bind_selection, plan_unit, read_segment, rec_seq
)
from ParserRuntime.Transform import ParserContext, default_context
from ProjectMatcher import PinnedMatcher, ProjectMatcher, pin, read_status, start_published, start_registry, stop
from PublishedMatcher import compile_bundle
from RawLog import project_raw_log
from Record import decode_segment_record
from RecordJson import JsonValue
from RegistrySnapshot import BundleKey
from Resolve import RoutePlan, plan_route
from Segment import SegmentBatch, encode_segment
from WriteReplica import insert_body

fn await_ready(matcher :: ProjectMatcher, global_pin :: Int, deadline :: Int) -> PinnedMatcher!String do
  let status = read_status(matcher)?
  case status.failure do
    Some(failure) -> return Err(failure.reason)
    None -> ()
  end
  case status.ready do
    Some(ready) when ready.routes.as_of_snapshot >= global_pin -> pin(matcher, global_pin)
    _ ->
      if Monotonic.now_nanos() >= deadline do
        return Err("fixture matcher did not reach the global pin")
      end
      Timer.sleep(10)
      await_ready(matcher, global_pin, deadline)
  end
end

fn pin_publication(url :: String, project :: Int, global_pin :: Int) -> PinnedMatcher!String do
  let pool = Pool.open(url, 1, 2, 1000)?
  let result = case start_published(start_registry(), pool, project, compile_bundle) do
    Ok(matcher) ->
      let ready = await_ready(matcher, global_pin, Monotonic.now_nanos() + 5_000_000_000)
      let stopped = stop(matcher)
      case ready do
        Ok(bundle) -> Result.map(stopped, fn _ -> bundle end)
        Err(reason) -> Err(reason)
      end
    Err(reason) -> Err(reason)
  end
  Pool.close(pool)
  result
end

fn exercise(args :: List<String>) -> Unit!String do
  let record = decode_segment_record(File.read(List.get(args, 2))?)?
  let output = List.get(args, 3)
  let version = Option.ok_or(String.to_int(List.get(args, 4)), "fixture version")?
  let bundle_pin = Option.ok_or(String.to_int(List.get(args, 5)), "fixture pin")?
  let url = Env.get("BIND_REGISTRY_TEST_LOADER_PG", "")
  let pin_version = if url == "" do 713 else bundle_pin end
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
  let authority = Env.get("BIND_REGISTRY_TEST_RELEASE_AUTHORITY", "")
  let plan = if authority != "" do
    let matchers = start_hosted_matchers(url)?
    let pinned = pin_hosted_unit(matchers, selected, Set.new(), authority)
    stop_hosted_matchers(matchers)
    let unit = pinned?
    plan_unit(selected,
      fn(snapshot, _ordinal, _index, row) -> project_hosted_record(unit, snapshot, row) end)
  else
    let bundle = if url == "" do
      let key = BundleKey { project_id: 4294967295, version: 701 }
      let published = compile_bundle(key, File.read(List.get(args, 1))?)?
      Ok(PinnedMatcher {
        key: Some(key),
        routes: %{published.routes | as_of_snapshot: bundle_pin},
        published: Some(published)
      })
    else
      pin_publication(url, record.project_id, bundle_pin)
    end
    let bundle = bundle?
    plan_unit(selected,
      fn(snapshot, _ordinal, _index, row) do
        let template = if url == "" do
          9007199254740993
        else
          case plan_route(bundle.routes, snapshot, row, context) do
            Ok(SdkTemplateHit(id)) -> id
            _ -> return Err("fixture did not select the published SDK route")
          end
        end
        case project_hosted_defaults(bundle, snapshot, template, version, row, context)? do
          HostedMatch(projection) -> Ok(projection)
          HostedMiss -> project_raw_log(row)
          RequiresStage3 -> Err("requires stage 3")
        end
      end)
  end
  let plan = plan?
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
