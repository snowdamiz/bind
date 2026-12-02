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

pub fn metadata_operation_allowed(frozen :: Bool) -> Bool do
  !frozen
end

pub fn metadata_recovery_allowed(boundary_known :: Bool, image_position :: Int, expected_position :: Int, suffix_complete :: Bool, external_drained :: Bool, effects_verified :: Bool) -> Bool do
  boundary_known && external_drained && effects_verified && image_position <= expected_position && (image_position == expected_position || suffix_complete)
end

pub fn privacy_allowed(restricted :: Bool, pinned_policy :: Int, required_policy :: Int, provenance_known :: Bool, verified_output :: Bool) -> Bool do
  !restricted || (pinned_policy == required_policy && provenance_known && verified_output)
end

pub fn known_hosted_origin(edge :: Bool, provenance_known :: Bool) -> Bool do
  !edge && provenance_known
end


pub fn capped_charge(eligible_bytes :: Int, remaining_bytes :: Int) -> Int do
  if eligible_bytes <= 0 || remaining_bytes <= 0 do
    0
  else if eligible_bytes < remaining_bytes do
    eligible_bytes
  else
    remaining_bytes
  end
end


pub fn recovery_uncertain(previous_uncertainty :: Bool, exact_observation :: Bool) -> Bool do
  previous_uncertainty || !exact_observation
end

pub fn cache_authority_current(publication :: Int, current_publication :: Int, deletion :: Int, current_deletion :: Int, incarnation :: Int, current_incarnation :: Int) -> Bool do
  publication == current_publication && deletion == current_deletion && incarnation == current_incarnation
end


pub fn part_available(unresolved :: Bool) -> Bool do
  !unresolved
end

pub fn cache_range_current(revision :: Int, current_revision :: Int, unresolved :: Bool) -> Bool do
  revision == current_revision && !unresolved
end


pub fn terminal_receipt_current(receipt_id :: Int, admitted_id :: Int, exact_ticket :: Bool) -> Bool do
  receipt_id == admitted_id && exact_ticket
end
