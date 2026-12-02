"""Pure transition guards shared in contract with mesh/transition.mpl.

The simulator executes these functions; the independent oracle does not.
The Mesh tests use vectors from these exact functions, not a toy state machine.
"""


def stream_can_end(put_pending, unloaded):
    return not put_pending and not unloaded


def writer_fenced(epoch, current_epoch, restore_uninstalled, predecessor_writes):
    return epoch != current_epoch or restore_uninstalled or predecessor_writes


def finish_allowed(fenced, done, writing, writes_pending, marks_complete):
    return not fenced and not done and writing and not writes_pending and marks_complete


def first_charge(already_billed, deleted):
    return not already_billed and not deleted


def watermark_after(previous, bound, has_bound, restoring):
    return previous if restoring or not has_bound else max(previous, bound)


def generation_member(project_matches, template_matches, edge, ts, start, seq, frontier):
    # Input is an already visible source log at generation open.
    return project_matches and template_matches and not edge and ts >= start and seq < frontier


def cutover_allowed(restoring, pending, marks_complete):
    return not restoring and pending and marks_complete


def generation_visible(row_generation, replacement_generation):
    return row_generation == replacement_generation


def source_live(ts, ttl_floor):
    return ts >= ttl_floor


def read_allowed(restoring, deleted):
    return not restoring and not deleted


def snapshot_refresh_allowed(previous, version, published):
    return previous <= version <= published


def rollup_install_allowed(restoring, packet_present, revision, current_revision, writes_pending):
    return not restoring and packet_present and revision == current_revision and not writes_pending


def metadata_recovery_allowed(boundary_known, image_position, expected_position,
                              suffix_complete, external_drained, effects_verified):
    return (boundary_known and external_drained and effects_verified and image_position <= expected_position
            and (image_position == expected_position or suffix_complete))


def metadata_operation_allowed(frozen):
    return not frozen


def privacy_allowed(restricted, pinned_policy, required_policy, provenance_known, verified_output):
    return not restricted or (pinned_policy == required_policy and provenance_known and verified_output)


def known_hosted_origin(edge, provenance_known):
    return not edge and provenance_known


def capped_charge(eligible_bytes, remaining_bytes):
    return max(0, min(eligible_bytes, remaining_bytes))


def recovery_uncertain(previous_uncertainty, exact_observation):
    return previous_uncertainty or not exact_observation


def cache_authority_current(publication, current_publication, deletion, current_deletion,
                            incarnation, current_incarnation):
    return (publication == current_publication and deletion == current_deletion
            and incarnation == current_incarnation)


def part_available(unresolved):
    return not unresolved


def cache_range_current(revision, current_revision, unresolved):
    return revision == current_revision and not unresolved


def terminal_receipt_current(receipt_id, admitted_id, exact_ticket):
    return receipt_id == admitted_id and exact_ticket
