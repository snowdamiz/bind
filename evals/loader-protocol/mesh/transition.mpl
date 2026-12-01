# These are the scalar decision functions executed by model.py through
# decisions.py, with the same explicit inputs. The schedule simulator checks
# the surrounding collection/state transitions, not just these predicates.

pub fn stream_can_end(put_pending :: Bool, unloaded :: Bool) -> Bool do
  !put_pending && !unloaded
end

pub fn writer_fenced(epoch :: Int, current_epoch :: Int, restore_uninstalled :: Bool, predecessor_writes :: Bool) -> Bool do
  epoch != current_epoch || restore_uninstalled || predecessor_writes
end

pub fn finish_allowed(fenced :: Bool, done :: Bool, writing :: Bool, writes_pending :: Bool, marks_complete :: Bool) -> Bool do
  !fenced && !done && writing && !writes_pending && marks_complete
end

pub fn first_charge(already_billed :: Bool, deleted :: Bool) -> Bool do
  !already_billed && !deleted
end

pub fn watermark_after(previous :: Int, bound :: Int, has_bound :: Bool, restoring :: Bool) -> Int do
  if restoring || !has_bound || previous >= bound do
    previous
  else
    bound
  end
end

pub fn generation_member(project_matches :: Bool, template_matches :: Bool, edge :: Bool, ts :: Int, start :: Int, seq :: Int, frontier :: Int) -> Bool do
  project_matches && template_matches && !edge && ts >= start && seq < frontier
end

pub fn cutover_allowed(restoring :: Bool, pending :: Bool, marks_complete :: Bool) -> Bool do
  !restoring && pending && marks_complete
end

pub fn generation_visible(row_generation :: Int, replacement_generation :: Int) -> Bool do
  row_generation == replacement_generation
end

pub fn source_live(ts :: Int, ttl_floor :: Int) -> Bool do
  ts >= ttl_floor
end

pub fn read_allowed(restoring :: Bool, deleted :: Bool) -> Bool do
  !restoring && !deleted
end

pub fn snapshot_refresh_allowed(previous :: Int, version :: Int, published :: Int) -> Bool do
  previous <= version && version <= published
end

pub fn rollup_install_allowed(restoring :: Bool, packet_present :: Bool, revision :: Int, current_revision :: Int, writes_pending :: Bool) -> Bool do
  !restoring && packet_present && revision == current_revision && !writes_pending
end
