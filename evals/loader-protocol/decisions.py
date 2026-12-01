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
