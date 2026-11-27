from LoadMeta import LoaderLease
from LoadPlan import (
  SegmentInput,
  PinnedSegment,
  UnitPin,
  UnitInputs,
  BatchInput,
  SelectedUnit,
  LoadRow,
  UnitPlan,
  PartKey,
  PartRow,
  SequenceSpan,
  ExpectedPart,
  PartObservation,
  LoadTable,
  WriteTarget,
  batch_inventory,
  bind_selection,
  table_text
)
from Record import RawRecord
from Segment import DecodedSegment, RecordDisposition
from RecordJson import JsonValue, parse_json_value, encode_json_value

pub type ClaimedSnapshot do
  RawOnly
  Registry(String)
end

pub struct SnapshotFrontier do
  first_rec_seq :: String
  lower_units_settled :: Bool
end deriving(Row)

struct UnitRow do
  shard_id :: Int
  first_ordinal :: Int
  snapshot_version :: Int
  retention_json :: String
  original_rows :: Int
  target_incarnation :: Option<String>
end deriving(Row)

struct PartData do
  chunk :: Int
  table_name :: String
  partition_day :: Int
  rec_seqs :: String
  payloads :: String
end deriving(Row)

fn number(value :: Int) -> JsonValue = JsonNumber("#{value}")

fn retention_json(retention :: Map<Int, Int>) -> JsonValue do
  JsonObject(for id in Map.keys(retention) do
    ("#{id}", number(Map.get(retention, id)))
  end)
end

fn segment_json(segment :: SegmentInput) -> JsonValue do
  let decoded :: DecodedSegment = segment.decoded
  JsonObject([
    ("gateway_id", JsonString(segment.key.gateway_id)),
    ("boot_id", JsonString(segment.key.boot_id)),
    ("segment_no", number(segment.segment_no)),
    ("wire_sha256", JsonString(segment.wire_sha256)),
    ("original_rows", number(decoded.rows)),
    ("flush_ns", number(decoded.flush_time_ns)),
    ("closed", JsonBool(decoded.closed))
  ])
end

fn batch_json(batch :: BatchInput) -> JsonValue do
  JsonArray([
    number(batch.ordinal),
    number(batch.position),
    number(batch.project_id),
    JsonString(batch.batch_id),
    number(batch.rows)
  ])
end

fn row_json(row :: LoadRow) -> JsonValue do
  let event = case row.event_payload do
    Some(payload) -> JsonString(payload)
    None -> JsonNull
  end
  JsonArray([
    number(row.ordinal),
    number(row.record_index),
    number(row.batch_position),
    number(row.ts),
    JsonString(row.log_payload),
    event
  ])
end

fn as_int(text :: String) -> Int!String do
  case String.to_int(text) do
    Some(value) -> Ok(value)
    None -> Err("load plan metadata contains an invalid integer")
  end
end

fn retention_map(text :: String) -> Map<Int, Int>!String do
  case parse_json_value(text)? do
    JsonObject(members) ->
      let pairs = for (key, value) in members do
        case value do
          JsonNumber(days) -> (as_int(key)?, as_int(days)?)
          _ -> return Err("load plan metadata contains invalid retention")
        end
      end
      Ok(List.reduce(pairs,
        Map.new(),
        fn map, pair do Map.put(map, Tuple.first(pair), Tuple.second(pair)) end))
    _ -> Err("load plan metadata is missing its retention map")
  end
end

fn strings(text :: String) -> List<String>!String do
  case parse_json_value(text)? do
    JsonArray(items) ->
      let values = for item in items do
        case item do
          JsonString(value) -> value
          _ -> return Err("load plan metadata contains an invalid string list")
        end
      end
      Ok(values)
    _ -> Err("load plan metadata is missing a string list")
  end
end

fn unit_predicate() -> String do
  "SELECT shard_id, first_ordinal, snapshot_version, retention::text AS retention_json, "
    <> "original_rows, target_incarnation FROM public.loader_units WHERE shard_id = $1::integer"
end

fn read_pin(conn :: borrow PgConn, row :: UnitRow) -> UnitPin!String do
  let sql = "SELECT member.ordinal, member.shard_id, claim.gateway_id, claim.boot_id, "
    <> "claim.segment_no, member.wire_sha256, member.original_rows, member.flush_ns, member.closed "
    <> "FROM public.loader_unit_segments AS member JOIN public.loader_segments AS claim USING (ordinal) "
    <> "WHERE member.shard_id = $1::integer AND member.first_ordinal = $2::bigint ORDER BY member.ordinal"
  let rows = Pg.query(conn, sql, ["#{row.shard_id}", "#{row.first_ordinal}"])?
  let segments = for member in rows do
    PinnedSegment.from_row(member)?
  end
  Ok(UnitPin {
    shard_id: row.shard_id,
    first_ordinal: row.first_ordinal,
    snapshot_version: row.snapshot_version,
    retention_days: retention_map(row.retention_json)?,
    original_rows: row.original_rows,
    segments: segments,
    target_incarnation: row.target_incarnation
  })
end

pub fn active_unit(conn :: borrow PgConn, shard_id :: Int) -> Option<UnitPin>!String do
  let rows = Pg.query(conn, unit_predicate() <> " AND settled_at IS NULL", ["#{shard_id}"])?
  case rows do
    [] -> Ok(None)
    row :: [] -> Ok(Some(read_pin(conn, UnitRow.from_row(row)?)?))
    _ -> Err("load plan metadata has more than one active unit")
  end
end

fn segment_specs(lease :: LoaderLease, segments :: List<SegmentInput>) -> String!String do
  if List.any(segments, fn segment -> segment.key.shard_id != lease.shard_id end) do
    return Err("load unit contains a segment on a different shard")
  end
  encode_json_value(JsonArray(List.map(segments, segment_json)))
end

fn pin_by_ordinal(conn :: borrow PgConn, shard_id :: Int, first :: String) -> UnitPin!String do
  let pin = Pg.query(conn,
    unit_predicate() <> " AND first_ordinal = $2::bigint",
    ["#{shard_id}", first])?
  read_pin(conn, UnitRow.from_row(List.head(pin))?)
end

## Submit a bounded segment group in discovery order, placing any already
## claimed segments first in ordinal order. An active pin must be resumed.
pub fn pin_unit(conn :: borrow PgConn,
  lease :: LoaderLease,
  snapshot_version :: Int,
  retention_days :: Map<Int, Int>,
  segments :: List<SegmentInput>) -> UnitPin!String do
  let policy = encode_json_value(retention_json(retention_days))?
  let specs = segment_specs(lease, segments)?
  let rows = Pg.query(conn,
    "SELECT public.loader_pin_unit($1::integer, $2::bigint, $3::bigint, $4::jsonb, $5::jsonb) AS first_ordinal",
    ["#{lease.shard_id}", "#{lease.epoch}", "#{snapshot_version}", policy, specs])?
  pin_by_ordinal(conn, lease.shard_id, Map.get(List.head(rows), "first_ordinal"))
end

pub fn pin_claimed_unit(conn :: borrow PgConn,
  lease :: LoaderLease,
  segments :: List<SegmentInput>,
  hosted :: Bool) -> UnitPin!String do
  let project_ids = Set.from_list(List.flatten(for segment in segments do
    List.map(segment.decoded.batches, fn batch -> batch.project_id end)
  end))
  let projects = encode_json_value(JsonArray(List.map(Set.to_list(project_ids), number)))?
  let specs = segment_specs(lease, segments)?
  let params = ["#{lease.shard_id}", "#{lease.epoch}", projects, specs]
  let rows = if hosted do
    let keys = Set.from_list(List.flatten(List.flatten(for segment in segments do
      for batch in segment.decoded.batches do
        List.flat_map(batch.records, fn row -> case row.disposition do
          ValidRecord(record) -> [(batch.project_id, record.service_name, record.release)]
          _ -> []
        end end)
      end
    end)))
    let release_keys = encode_json_value(JsonArray(for (project, service_name, release) in Set.to_list(keys) do
      JsonObject([("project_id", number(project)), ("service", JsonString(service_name)), ("release", JsonString(release))])
    end))?
    Pg.query(conn,
      "SELECT public.loader_pin_registry_unit($1::integer, $2::bigint, $3::jsonb, $4::jsonb, $5::jsonb) AS first_ordinal",
      params ++ [release_keys])?
  else
    Pg.query(conn,
      "SELECT public.loader_pin_raw_unit($1::integer, $2::bigint, $3::jsonb, $4::jsonb) AS first_ordinal",
      params)?
  end
  pin_by_ordinal(conn, lease.shard_id, Map.get(List.head(rows), "first_ordinal"))
end

pub fn claimed_snapshot(conn :: borrow PgConn, pin :: UnitPin) -> ClaimedSnapshot!String do
  let rows = Pg.query(conn,
    "SELECT snapshot_kind, hosted_authority::text AS hosted_authority FROM public.loader_units "
      <> "WHERE (shard_id, first_ordinal) = ($1::integer, $2::bigint)",
    ["#{pin.shard_id}", "#{pin.first_ordinal}"])?
  case rows do
    [row] ->
      case Map.get(row, "snapshot_kind") do
        "raw_only" -> Ok(RawOnly)
        "registry" -> Ok(Registry(Map.get(row, "hosted_authority")))
        _ -> Err("load unit has an invalid snapshot source")
      end
    _ -> Err("load unit snapshot source is missing")
  end
end

pub fn unit_manifest_prepared(conn :: borrow PgConn,
  lease :: LoaderLease,
  first :: Int) -> Bool!String do
  let rows = Pg.query(conn,
    "SELECT (drop_counts IS NOT NULL)::text AS prepared FROM public.loader_units "
      <> "WHERE shard_id = $1::integer AND first_ordinal = $2::bigint AND settled_at IS NULL",
    ["#{lease.shard_id}", "#{first}"])?
  case rows do
    [row] -> Ok(Map.get(row, "prepared") == "true")
    _ -> Err("load unit disappeared before processing")
  end
end

## A registry frontier is fixed at claim time, while settlement can change on restore.
pub fn snapshot_frontier(conn :: borrow PgConn,
  shard_id :: Int,
  snapshot_version :: Int) -> Option<SnapshotFrontier>!String do
  let sql = "SELECT first_rec_seq::text, lower_units_settled "
    <> "FROM public.loader_snapshot_frontier($1::integer, $2::bigint)"
  let rows = Pg.query(conn, sql, ["#{shard_id}", "#{snapshot_version}"])?
  case rows do
    [] -> Ok(None)
    row :: [] -> Ok(Some(SnapshotFrontier.from_row(row)?))
    _ -> Err("load plan metadata has more than one snapshot frontier")
  end
end

pub fn select_batches(conn :: borrow PgConn,
  lease :: LoaderLease,
  inputs :: UnitInputs) -> SelectedUnit!String do
  if lease.shard_id != inputs.pin.shard_id do
    return Err("load unit and lease are on different shards")
  end
  let inventory = batch_inventory(inputs)
  let data = encode_json_value(JsonArray(List.map(inventory, batch_json)))?
  let rows = Pg.query(conn,
    "SELECT public.loader_select_unit_batches($1::integer, $2::bigint, $3::bigint, $4::jsonb)::text AS selected",
    ["#{lease.shard_id}", "#{lease.epoch}", "#{inputs.pin.first_ordinal}", data])?
  case parse_json_value(Map.get(List.head(rows), "selected"))? do
    JsonArray(items) ->
      let selected = for item in items do
        case item do
          JsonBool(value) -> value
          _ -> return Err("load plan metadata contains an invalid batch selection")
        end
      end
      bind_selection(inputs, selected)
    _ -> Err("load plan metadata is missing the batch selection")
  end
end

fn target_parameters(lease :: LoaderLease, target :: WriteTarget) -> List<String> do
  ["#{lease.shard_id}", "#{lease.epoch}", "#{target.first_ordinal}", target.incarnation]
end

## Persist projected row payloads under the pin before any target access.
## On a prepared replay, read the frozen parts directly.
pub fn prepare_unit(conn :: borrow PgConn,
  lease :: LoaderLease,
  target :: WriteTarget,
  plan :: UnitPlan) -> Unit!String do
  let rows = encode_json_value(JsonArray(List.map(plan.rows, row_json)))?
  let counts = encode_json_value(JsonArray([
    number(plan.duplicate_rows),
    number(plan.bad_rows),
    number(plan.too_old_rows),
    number(plan.too_new_rows),
    number(plan.deleted_rows)
  ]))?
  let _ = Pg.query(conn,
    "SELECT public.loader_prepare_unit($1::integer, $2::bigint, $3::bigint, $4::text, $5::jsonb, $6::jsonb)",
    target_parameters(lease, target) ++ [rows, counts])?
  Ok(())
end

pub fn unmarked_parts(conn :: borrow PgConn,
  shard_id :: Int,
  target :: WriteTarget) -> List<ExpectedPart>!String do
  let sql = "SELECT part.chunk, part.table_name, part.partition_day, part.rec_seqs::text, part.payloads::text "
    <> "FROM public.loader_unit_parts AS part JOIN public.loader_units AS unit USING (shard_id, first_ordinal) "
    <> "WHERE part.shard_id = $1::integer AND part.first_ordinal = $2::bigint "
    <> "AND unit.target_incarnation = $3::text AND unit.settled_at IS NULL "
    <> "AND NOT EXISTS (SELECT FROM public.loader_unit_marks AS mark WHERE "
    <> "(mark.shard_id, mark.first_ordinal, mark.chunk, mark.table_name) "
    <> "= (part.shard_id, part.first_ordinal, part.chunk, part.table_name)) "
    <> "ORDER BY part.chunk, part.table_name DESC, part.partition_day"
  let rows = Pg.query(conn, sql, ["#{shard_id}", "#{target.first_ordinal}", target.incarnation])?
  let parts = for row in rows do
    let part = PartData.from_row(row)?
    let ids = strings(part.rec_seqs)?
    let planned = case parse_json_value(part.payloads)? do
      JsonArray(items) ->
        if List.length(ids) != List.length(items) do
          return Err("load plan metadata has misaligned partition payloads")
        end
        for (id, item) in List.zip(ids, items) do
          case item do
            JsonArray([JsonNumber(ts), JsonNumber(project), JsonString(payload)]) ->
              PartRow {
                rec_seq: id,
                ts_ns: as_int(ts)?,
                project_id: as_int(project)?,
                payload: payload
              }
            _ -> return Err("load plan metadata has an invalid partition payload")
          end
        end
      _ -> return Err("load plan metadata is missing its partition payloads")
    end
    let table_name = if part.table_name == "logs" do
      Logs
    else
      Events
    end
    ExpectedPart {
      key: PartKey { chunk: part.chunk, table_name: table_name, partition_day: part.partition_day },
      rows: planned
    }
  end
  Ok(parts)
end

## Inclusive original rec_seq spans for probing a chunk. The spans include
## skipped positions and exclude ordinals allocated to other units or shards.
pub fn chunk_spans(conn :: borrow PgConn,
  shard_id :: Int,
  target :: WriteTarget,
  chunk :: Int) -> List<SequenceSpan>!String do
  let sql = "WITH positions AS ("
    <> "SELECT ordinal, sum(member.original_rows) OVER (ORDER BY ordinal) - member.original_rows AS start_pos, "
    <> "sum(member.original_rows) OVER (ORDER BY ordinal) AS stop_pos "
    <> "FROM public.loader_unit_segments AS member JOIN public.loader_units AS unit USING (shard_id, first_ordinal) "
    <> "WHERE member.shard_id = $1::integer AND member.first_ordinal = $2::bigint "
    <> "AND unit.target_incarnation = $3::text AND unit.settled_at IS NULL), "
    <> "bounds AS (SELECT ordinal, start_pos, greatest(start_pos, $4::bigint * 50000) AS lower_pos, "
    <> "least(stop_pos, ($4::bigint + 1) * 50000) AS upper_pos FROM positions) "
    <> "SELECT (ordinal::numeric * 16777216 + lower_pos - start_pos)::text AS first_rec_seq, "
    <> "(ordinal::numeric * 16777216 + upper_pos - start_pos - 1)::text AS last_rec_seq "
    <> "FROM bounds WHERE lower_pos < upper_pos ORDER BY ordinal"
  let rows = Pg.query(conn,
    sql,
    ["#{shard_id}", "#{target.first_ordinal}", target.incarnation, "#{chunk}"])?
  let spans = for row in rows do
    SequenceSpan.from_row(row)?
  end
  Ok(spans)
end

## Confirm the PostgreSQL lease immediately before submission. ClickHouse
## admission must independently validate the epoch and target incarnation.
pub fn check_write_lease(conn :: borrow PgConn,
  lease :: LoaderLease,
  target :: WriteTarget,
  part :: PartKey) -> Unit!String do
  let _ = Pg.query(conn,
    "SELECT public.loader_check_unit_write($1::integer, $2::bigint, $3::bigint, $4::text, $5::integer, $6::text, $7::integer)",
    target_parameters(lease, target)
      ++ ["#{part.chunk}", table_text(part.table_name), "#{part.partition_day}"])?
  Ok(())
end

## Supply the complete observations returned by reconcile_part for this chunk
## and table. Keep physical removals fenced while reconciling its manifest.
pub fn mark_chunk(conn :: borrow PgConn,
  lease :: LoaderLease,
  target :: WriteTarget,
  chunk :: Int,
  table_name :: LoadTable,
  parts :: List<PartObservation>) -> Unit!String do
  let partition_days = List.map(parts, fn part -> part.partition_day end)
  if Set.size(Set.from_list(partition_days)) != List.length(parts) do
    return Err("chunk evidence repeats a partition")
  end
  let observations = for part in parts do
    ("#{part.partition_day}", JsonArray(List.map(part.rec_seqs, fn id -> JsonString(id) end)))
  end
  let observed = encode_json_value(JsonObject(observations))?
  let _ = Pg.query(conn,
    "SELECT public.loader_mark_unit_chunk($1::integer, $2::bigint, $3::bigint, $4::text, $5::integer, $6::text, $7::jsonb)",
    target_parameters(lease, target) ++ ["#{chunk}", table_text(table_name), observed])?
  Ok(())
end

## Call before updating ledger, segments and watermark in the finish transaction.
pub fn check_finish(conn :: borrow PgConn,
  lease :: LoaderLease,
  target :: WriteTarget) -> Unit!String do
  let _ = Pg.query(conn,
    "SELECT public.loader_check_unit_finish($1::integer, $2::bigint, $3::bigint, $4::text)",
    target_parameters(lease, target))?
  Ok(())
end

## Call in the same finish transaction after updating ledger, segments and watermark.
pub fn settle_unit(conn :: borrow PgConn,
  lease :: LoaderLease,
  target :: WriteTarget) -> Unit!String do
  let _ = Pg.query(conn,
    "SELECT public.loader_settle_unit($1::integer, $2::bigint, $3::bigint, $4::text)",
    target_parameters(lease, target))?
  Ok(())
end
