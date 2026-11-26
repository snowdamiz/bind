from LoadFinish import finish_unit
from HostedLoad import HostedMatchers, pin_hosted_unit, project_hosted_record
from InstallSample import publish_install_samples
from LoadMeta import LoaderLease, pending_segments, renew_lease
from LoadPlan import SelectedUnit, UnitInputs, UnitPin, WriteTarget, bind_inputs, plan_unit
from LoadPlanStore import (
  ClaimedSnapshot,
  active_unit,
  claimed_snapshot,
  pin_claimed_unit,
  prepare_unit,
  select_batches,
  unit_manifest_prepared
)
from LoadSlot import read_pinned_slots, read_unpinned_slots
from ObjectStore import ObjectStore
from RawLog import project_raw_log
from Record import RawRecord

struct RawProjectState do
  project_id :: Int
  deleted :: Bool
end deriving(Row)

fn locked_deleted_projects(conn :: borrow PgConn, pin :: UnitPin) -> Set<Int>!String do
  let ids = List.map(Map.keys(pin.retention_days), fn id -> String.from(id) end)
  let param = "{" <> String.join(ids, ",") <> "}"
  let rows = Pg.query(conn,
    "SELECT project_id, deleted FROM public.loader_lock_raw_project_states($1::bigint[])",
    [param])?
  if List.length(rows) != List.length(ids) do
    return Err("load unit is missing a project deletion state")
  end
  let states = for row in rows do
    RawProjectState.from_row(row)?
  end
  Ok(Set.from_list(List.map(List.filter(states, fn state -> state.deleted end),
    fn state -> state.project_id end)))
end

fn unit_target(pin :: UnitPin) -> WriteTarget!String do
  case pin.target_incarnation do
    Some(incarnation) -> Ok(WriteTarget {
      first_ordinal: pin.first_ordinal,
      incarnation: incarnation
    })
    None -> Err("active load unit has no pinned target")
  end
end

fn prepare_selected_unit(conn :: borrow PgConn,
  lease :: LoaderLease,
  target :: WriteTarget,
  selected :: SelectedUnit,
  hosted :: Option<(HostedMatchers, String)>) -> Unit!String do
  Pg.transaction(conn,
    fn(tx :: borrow PgConn) do
      let deleted = locked_deleted_projects(tx, selected.pin)?
      let projection = case hosted do
        Some((matchers, authority)) -> Some(pin_hosted_unit(matchers, selected, deleted, authority)?)
        None -> None
      end
      let plan = plan_unit(selected,
        fn(snapshot, _ordinal, _index, record :: RawRecord) do
          if Set.contains(deleted, record.project_id) do
            Ok(DeletedRecord)
          else
            case projection do
              Some(unit) -> project_hosted_record(unit, snapshot, record)
              None -> project_raw_log(record)
            end
          end
        end)?
      prepare_unit(tx, lease, target, plan)
    end)
end

fn request_loaded_unit(conn :: borrow PgConn, lease :: LoaderLease) -> Bool!String do
  let rows = Pg.query(conn,
    "SELECT public.loader_request_write($1::integer, $2::bigint, $3::text)::text AS ready",
    ["#{lease.shard_id}", "#{lease.epoch}", lease.holder])?
  case rows do
    [row] -> Ok(Map.get(row, "ready") == "true")
    _ -> Err("dispatcher handoff returned no readiness status")
  end
end

fn finish_marked_unit(conn :: borrow PgConn,
  lease :: LoaderLease,
  target :: WriteTarget,
  inputs :: UnitInputs,
  raw_only :: Bool) -> Unit!String do
  Pg.transaction(conn,
    fn(tx :: borrow PgConn) do # Keep the qualification and lease locks through the first ledger charge.
      if !request_loaded_unit(tx, lease)? do
        return Ok(())
      end
      let deleted = locked_deleted_projects(tx, inputs.pin)?
      let finished = finish_unit(tx,
        lease,
        target,
        inputs,
        fn(_ordinal, _index, record :: RawRecord) -> Ok(Set.contains(deleted,
          record.project_id)) end)?
      if raw_only && finished.log_rows > 0 do
        publish_install_samples(tx, inputs)?
      end
      Ok(())
    end)
end

fn prepare_pinned_inputs(conn :: borrow PgConn,
  lease :: LoaderLease,
  target :: WriteTarget,
  inputs :: UnitInputs,
  hosted :: Option<(HostedMatchers, String)>) -> Unit!String do
  let selected = select_batches(conn, lease, inputs)?
  prepare_selected_unit(conn, lease, target, selected, hosted)?
  let _ = request_loaded_unit(conn, lease)?
  Ok(())
end

fn pinned_projection(conn :: borrow PgConn,
  pin :: UnitPin,
  matchers :: Option<HostedMatchers>) -> Option<(HostedMatchers, String)>!String do
  case claimed_snapshot(conn, pin)? do
    RawOnly -> Ok(None)
    Registry(authority) ->
      let cache = Option.ok_or(matchers, "registry receipt requires the qualified hosted loader")?
      Ok(Some((cache, authority)))
  end
end

fn resume_load_unit(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  ttl_ms :: Int,
  pin :: UnitPin,
  matchers :: Option<HostedMatchers>) -> Unit!String do
  let target = unit_target(pin)?
  let hosted = pinned_projection(conn, pin, matchers)?
  let prepared = unit_manifest_prepared(conn, lease, pin.first_ordinal)?
  if prepared && !request_loaded_unit(conn, lease)? do
    return Ok(())
  end
  let segments = read_pinned_slots(conn, store, secret, lease, ttl_ms, pin.segments)?
  let inputs = bind_inputs(pin, segments)?
  renew_lease(conn, lease, ttl_ms)?
  if prepared do
    finish_marked_unit(conn, lease, target, inputs, Option.is_none(hosted))
  else
    prepare_pinned_inputs(conn, lease, target, inputs, hosted)
  end
end

fn start_claimed_load_unit(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  ttl_ms :: Int,
  matchers :: Option<HostedMatchers>) -> Unit!String do
  let claims = pending_segments(conn, lease.shard_id, 32)?
  let segments = read_unpinned_slots(conn, store, secret, lease, ttl_ms, claims)?
  if List.length(segments) == 0 do
    return Ok(())
  end
  renew_lease(conn, lease, ttl_ms)?
  let pin = pin_claimed_unit(conn, lease, segments, Option.is_some(matchers))?
  let hosted = pinned_projection(conn, pin, matchers)?
  prepare_pinned_inputs(conn, lease, unit_target(pin)?, bind_inputs(pin, segments)?, hosted)
end

pub fn process_claimed_load(conn :: borrow PgConn,
  store :: ObjectStore,
  secret :: borrow SecretBytes,
  lease :: LoaderLease,
  ttl_ms :: Int,
  matchers :: Option<HostedMatchers>) -> Unit!String do
  case active_unit(conn, lease.shard_id)? do
    Some(pin) -> resume_load_unit(conn, store, secret, lease, ttl_ms, pin, matchers)
    None -> start_claimed_load_unit(conn, store, secret, lease, ttl_ms, matchers)
  end
end
