"""Independent action journal and expectations, not a second storage engine."""
from collections import Counter, defaultdict
from copy import deepcopy
from dataclasses import dataclass
from typing import NamedTuple


# Contract constants deliberately independent of the transition implementation.
MINUTES_PER_DAY = 1440
ORDINAL_STRIDE = 16777216
REPLAY_DAYS = 7
ROLLUP_DELAY = 3


class Violation(Exception):
    def __init__(self, invariant, detail):
        self.invariant = invariant
        self.detail = detail
        super().__init__(f"I{invariant} {detail}")


def require(ok, invariant, detail):
    if not ok:
        raise Violation(invariant, detail)


@dataclass(frozen=True)
class InputSegment:
    key: tuple
    shard: int
    flush: int
    batches: tuple
    corrupt: bool
    closed: bool


class Admission(NamedTuple):
    # Independent journal record constructed from action input and the
    # oracle's allocator, not a model-owned attempt or lock-map entry.
    attempt_id: int
    epoch: int
    unit: int
    part: tuple
    incarnation: int
    rows: tuple


class Oracle:
    def __init__(self, chunk_size=2):
        self.chunk_size = chunk_size
        self.now = 100 * MINUTES_PER_DAY
        self.snapshot = 1
        self.retention = 30
        self.loader_snapshot = {}
        self.last_pin = {}
        self.next_ordinal = 1
        self.stream_shards = {}
        self.stream_numbers = Counter()
        self.stream_loaded = {}
        self.closed_streams = set()
        self.pending_puts = {}
        self.landed = {}
        self.retired = set()
        self.discovery = defaultdict(dict)
        self.claimed = set()
        self.unit_segments = {}
        self.segment_done = {}
        self.segment_done_ordinals = set()
        self.project_shards = {}
        self.first_copy = set()
        self.accepted = set()
        self.candidates = {}
        self.finished = {}
        self.corrupt_inputs = set()
        self.bad_records = set()
        self.ledger = {}
        self.hard_cap = None
        self.watermarks = {}
        self.journal = set()
        self.pending_corrections = {}
        self.pinned_chunks = {}
        self.expired_pins = defaultdict(set)
        self.corrections = {}
        self.frontiers = {}
        self.log_ttl_cut = 0
        self.event_ttl_cut = 0
        self.restoring = False
        self.target_incarnation = 0
        self.lease_epochs = {}
        self.unit_crashes = Counter()
        self.next_attempt_id = 1
        # Historical admission IDs survive both a terminal outcome and a
        # restored metadata image. Tokens are a separate target-side window.
        self.attempt_history = {}
        self.terminal_history = {}
        self.dedup_tokens = {}
        self.ever_admitted_tokens = set()
        self.restore_installed = False
        self.restored_generation_evidence = False
        self.observed = 0
        self.coverage = set()
        self.filled_chunks = set()
        self.ever_filled_chunks = set()
        # Per-target physical expectations derived from the independent
        # pinned inputs and journal at each successful completion mark.
        self.marked_chunks = {}
        self.pending_writes = {}
        self.previous_logs = ()
        self.previous_events = ()
        self.previous_clean_rollups = set()
        self.expiry_keys = set()
        self.generation_probe = None
        self.cutover_probe = None
        self.fresh_rollup_packet = None
        # This journal never rolls back with the model's Postgres image.
        self.metadata_effects = 0
        self.last_commit = None
        self.metadata_images = {}
        self.metadata_fault = None
        self.recovered_metadata = False
        self.selected_owners = {}
        self.admissions = set()
        self.policies = {}
        self.restrictions = set()
        self.unit_policies = {}
        self.generation_policies = {}
        self.generation_projects = {}
        self.privacy_probes = set()
        self.cached_projects = set()
        self.cache_captures = {}
        # Invalidation is derived from the action journal, not the model's
        # cache revision tags or the observed visible projection.
        self.invalidated_captures = defaultdict(set)
        self.unit_manifests = {}
        self.metadata_image_expected = None
        self.external_before_fault = None
        self.rollback_checkpoint = False
        self.privacy_invalidation_keys = set()
        self.rollup_packets = []
        self.restricted_packets = set()
        self.restore_cuts = {}
        self.restore_journal = set()
        self.restore_ttl = {}
        self.base_effects = {}
        self.generation_effects = {}
        self.published_chunks = {}
        self.backup_evidence = {}
        self.replaying_units = set()
        self.physical_probe = None
        self.inspect_probe = None
        self.bad_recovery_target = False

    @staticmethod
    def row_multiset(store):
        return Counter((key, tuple(row)) for key, rows in store.items() for row in rows)

    def target_matches(self, model):
        return (self.row_multiset(model.parts) == self.row_multiset(self.base_effects)
                and self.row_multiset(model.generated) == self.row_multiset(self.generation_effects))

    def slots_match(self, model):
        actual = {key: (obj.flush, obj.batches, obj.corrupt, obj.closed)
                  for key, obj in model.objects.items()}
        expected = {key: (segment.flush, segment.batches, segment.corrupt, segment.closed)
                    for key, segment in self.landed.items() if key not in self.retired}
        return actual == expected and model.retired_slots == self.retired

    def recovery_target_matches(self, model):
        return self.target_matches(model) and self.slots_match(model)

    def cache_input(self, project):
        # Reconstruct rows from independent admitted effects, original
        # membership and publication history. Include visible unfinished
        # writes but never a pending or superseded generation.
        candidates = {row[0]: row[5] for rows in self.candidates.values() for row in rows}
        physical = [row for (_, part), rows in self.base_effects.items()
                    if part[0] == "events" for row in rows]
        physical.extend(row for (generation, _), rows in self.generation_effects.items()
                        if generation in self.published_chunks for row in rows)
        return Counter(row for row in physical
                       if row[1] == project and not self.hidden(project, row[4])
                       and not self.restricted(project) and row[4].ts >= self.event_ttl_cut
                       and (row[5], row[6]) == self.corrections.get(row[0], (candidates.get(row[0]), 0)))

    def invalidate_caches(self, projects, reason):
        for project in projects:
            if project in self.cache_captures:
                self.invalidated_captures[project].add(reason)

    def cache_pending(self, project):
        return any(project == key[1] for keys in self.pending_writes.values() for key in keys)

    def invalidate_range(self, projects, reason):
        # No retained result can be authorized on the hidden replay target.
        # Its old entries are independently invalidated when it reopens.
        if not self.restoring:
            self.invalidate_caches(projects, reason)

    def check_cache_read(self, project, result, *, credit=True):
        capture = self.cache_captures.get(project)
        if result is not None:
            require(not self.restoring, 6, "restore exposed retained cached result")
            require(all(row.project == project and row.record.ts >= self.event_ttl_cut
                        and not self.hidden(row.project, row.record)
                        and not self.restricted(row.project) for row in result),
                    2, "expired or deleted cached event visible")
            require(capture is not None, 2, "uncaptured cached event visible")
            base_versions = {row[0]: row[5] for rows in self.candidates.values() for row in rows}
            for row in result:
                # A valid original parse may no longer be current even
                # though it is neither deleted nor expired.
                require((row.version, row.generation) == self.corrections.get(
                    row.seq, (base_versions.get(row.seq), 0)), 2, "superseded cached event visible")
            require(project not in self.invalidated_captures, 2,
                    "invalidated cached result authority reused")
            require(not self.cache_pending(project), 5, "cached result exposed during unresolved write")
            require(Counter(map(tuple, result)) == capture, 2, "cached result differs from captured event history")
            require(Counter(map(tuple, result)) == self.cache_input(project), 2,
                    "cached result differs from current independent event history")
        if capture is not None:
            valid = (project not in self.invalidated_captures and not self.restoring
                     and not self.restricted(project) and not self.cache_pending(project)
                     and all(row[4].ts >= self.event_ttl_cut and not self.hidden(project, row[4])
                             for row in capture))
            require((result is not None) == valid, 2, "cache read did not follow independent authority history")
            if valid and credit:
                self.coverage.add("cache-current-authority-readable")
            elif credit and project in self.invalidated_captures and not self.restoring:
                self.coverage.add("cache-invalidated-authority-rejected")
                for reason in self.invalidated_captures[project]:
                    self.coverage.add(f"cache-rejected-after-{reason}")

    def expected_group(self, unit_id, group=None):
        return Counter(((unit_id, part), row)
                       for part, rows in self.unit_manifests[unit_id].items()
                       if group is None or part[:2] == group
                       for row in rows
                       if not (self.restoring and self.restore_installed and (self.matches_journal(row, self.restore_journal)
                                                   or row[4].ts < self.restore_ttl[part[0]])))

    @staticmethod
    def matches_journal(row, journal):
        return (row[1], None) in journal or (row[1], row[4].actor) in journal

    def physical_base_group(self, model, unit_id, group):
        ordinals = range(unit_id, unit_id + len(self.unit_segments[unit_id]))
        expected = self.expected_group(unit_id, group)
        expected_ids = {row[0] for _, row in expected}
        actual = Counter((key, tuple(row))
                         for key, rows in model.parts.items() for row in rows
                         if (key[0] == unit_id or row[0] // ORDINAL_STRIDE in ordinals)
                         and (group is None or key[1][:2] == group
                              or (key[1][0] == group[0] and row[0] in expected_ids)))
        return actual, expected

    def check_base_probe(self, model, unit_id, group, success):
        actual, expected = self.physical_base_group(model, unit_id, group)
        if not success:
            # Count extra/misplaced physical rows, not an ordinary pending
            # missing write that independently prevents completion.
            if actual - expected and (not self.restoring or self.restore_installed):
                self.coverage.add("base-mark-physical-mismatch-rejected" if group is not None
                                  else "base-finish-physical-mismatch-rejected")
            return
        require(not any(write.unit == unit_id and (group is None or write.part[:2] == group)
                        for write in self.pending_writes),
                1 if group is None or group[0] == "logs" else 2,
                "base completion with unresolved writes")
        if group is not None:
            require(actual == expected, 1 if group[0] == "logs" else 2,
                    "base mark lacks exact physical membership")
        else:
            for table, invariant in (("logs", 1), ("events", 2)):
                require(Counter({k: v for k, v in actual.items() if k[0][1][0] == table})
                        == Counter({k: v for k, v in expected.items() if k[0][1][0] == table}),
                        invariant, "base finish lacks exact physical membership")

    def before(self, model, action):
        self.physical_probe = None
        self.inspect_probe = None
        self.admission_probe = None
        self.terminal_probe = None
        if action == "settle_write":
            self.before_terminal_parts = model.parts.copy()
            self.before_terminal_position = model.metadata_position
            self.before_terminal_tokens = dict(self.dedup_tokens)
            self.before_terminal_dirty = set(model.dirty)
            self.before_terminal_revision = model.revision
        self.observed_action = action
        if action == "recover_metadata":
            self.current_recovery_target_exact = self.recovery_target_matches(model)
        if action == "rollback_metadata":
            self.bad_recovery_target = not self.recovery_target_matches(model)
            if not self.target_matches(model):
                self.coverage.add("metadata-preexisting-physical-mismatch")
            if not self.slots_match(model):
                self.coverage.add("metadata-preexisting-slot-mismatch")
            # These are previously observed external effects, not a source
            # of truth for which metadata ought to have committed.
            self.external_before_fault = (model.parts.copy(), model.generated.copy(),
                                          model.rollups.copy(), model.cached_results.copy(),
                                          set(model.retired_slots))
            self.external_slots_before_fault = {key: (obj.flush, obj.batches, obj.corrupt, obj.closed)
                                                for key, obj in model.objects.items()}
            self.rollback_checkpoint = True

    def prepared_manifest(self, unit_id):
        # Start from input journal and independent candidate selection,
        # count every original position including skipped batches, and
        # apply the journal that was current when preparation committed.
        by_seq = {row[0]: row for row in self.candidates[unit_id]}
        manifest = defaultdict(list)
        position = 0
        for ordinal, key in enumerate(self.unit_segments[unit_id], unit_id):
            segment = self.landed[key]
            if segment.corrupt:
                continue
            offset = 0
            for batch in segment.batches:
                for _ in batch.records:
                    value = by_seq.get(ordinal * ORDINAL_STRIDE + offset)
                    if value is not None and not self.hidden(value[1], value[4]):
                        row = (*value, 0)
                        day = value[4].ts // MINUTES_PER_DAY
                        chunk = position // self.chunk_size
                        manifest["logs", chunk, day].append(row)
                        manifest["events", chunk, (day + 3) // 7].append(row)
                    offset += 1
                    position += 1
        return {part: tuple(rows) for part, rows in manifest.items()}

    # Observe permitted operations independently of the model's guard.
    AUTHORITATIVE = frozenset("""
        register begin_put ack close_stream discover claim refresh_snapshot
        publish lose_lease read select prepare inspect submit mark finish
        set_hard_cap change_retention publish_watermark janitor delete purge expire_logs expire_events
        begin_generation fill_generation mark_generation cutover begin_restore
        install_restore restore_generations reopen install_rollups restrict_privacy
        cache_result
    """.split())
    READ_ONLY = frozenset({"ack", "inspect", "cache_result", "discover"})

    def _metadata_observe(self, action, args, kwargs, result):
        if action == "checkpoint_metadata":
            self.metadata_images[id(result)] = (
                self.metadata_effects, set(self.stream_shards), dict(self.selected_owners),
                set(self.admissions), set(self.finished), set(self.journal),
                dict(self.corrections), set(self.restrictions),
                {"streams": set(self.stream_shards),
                 "floors": dict(self.stream_loaded), "units": dict(self.unit_segments),
                 "manifests": dict(self.unit_manifests), "pins": dict(self.unit_policies),
                 "owners": {owner: (ordinal, position)
                            for owner, (_, ordinal, position) in self.selected_owners.items()},
                 "ledger": deepcopy(self.ledger), "hard_cap": self.hard_cap, "journal": set(self.journal),
                 "watermarks": dict(self.watermarks), "writes": set(self.pending_writes),
                 "epochs": dict(self.lease_epochs), "next_attempt_id": self.next_attempt_id,
                 "incarnation": self.target_incarnation,
                 "next_ordinal": self.next_ordinal, "corrections": dict(self.corrections),
                 "restrictions": set(self.restrictions), "frontiers": dict(self.frontiers),
                 "log_ttl_cut": self.log_ttl_cut, "event_ttl_cut": self.event_ttl_cut}
            )
        elif action == "rollback_metadata":
            image = self.metadata_images[id(args[0])]
            position, streams, owners, admissions, finished, deletes, corrections, restrictions, expected = image
            self.metadata_image_expected = expected
            missing = position != self.metadata_effects
            if missing and self.last_commit:
                self.coverage.add(f"metadata-rollback-after-{self.last_commit}")
            self.metadata_fault = (kwargs["boundary_known"], kwargs["suffix_complete"],
                                   missing, kwargs["effects_verified"])
            if not missing and not kwargs["boundary_known"]:
                self.coverage.add("metadata-unknown-boundary-consistent-image")
            if any(not any(key[0] == name for key in self.landed)
                   and name not in self.pending_puts for name in self.stream_shards.keys() - streams):
                self.coverage.add("metadata-lost-registration-without-slot")
            physical_rows = (row for store in self.external_before_fault[:2]
                             for rows in store.values() for row in rows)
            physical_owners = {(row.project, row.batch) for row in physical_rows}
            if any(owner not in owners and owner not in physical_owners and slot in self.retired
                   and all(self.hidden(batch.project, record)
                           for batch in self.landed[slot].batches if (batch.project, batch.id) == owner
                           for record in batch.records)
                   for owner, (slot, _, _) in self.selected_owners.items()):
                self.coverage.add("metadata-lost-owner-after-retirement")
            if self.admissions - admissions:
                self.coverage.add("metadata-lost-admission")
            if self.finished.keys() - finished:
                self.coverage.add("metadata-lost-finish")
            if self.journal - deletes:
                self.coverage.add("metadata-lost-deletion")
                if any(not any((row[1] == p and (actor is None or row[4].actor == actor))
                               for rows in self.finished.values() for row in rows)
                       for p, actor in self.journal - deletes):
                    self.coverage.add("metadata-lost-deletion-no-row-reference")
            if self.corrections != corrections:
                self.coverage.add("metadata-lost-publication")
            if self.restrictions - restrictions:
                self.coverage.add("metadata-lost-privacy-restriction")
        elif action == "recover_metadata":
            known, complete, missing, effects = self.metadata_fault
            drained = not self.pending_puts and not self.pending_writes
            reconciled = effects and not self.bad_recovery_target and self.current_recovery_target_exact
            allowed = known and (complete or not missing) and drained and reconciled
            require(result is allowed, 4, "metadata reopened without complete recovery qualification")
            if result:
                self.metadata_fault = None
                self.recovered_metadata = True
                self.invalidate_caches(self.cache_captures, "metadata-recovery")
                self.metadata_effects += 1
                self.raise_all_epochs()
                self.coverage.add("metadata-exact-recovery")
            else:
                if not drained:
                    self.coverage.add("metadata-recovery-fenced-inflight")
                if not known or missing and not complete:
                    self.coverage.add("metadata-recovery-missing-evidence")
                if not reconciled:
                    self.coverage.add("metadata-recovery-external-unverified")
                if self.bad_recovery_target and self.current_recovery_target_exact:
                    self.coverage.add("metadata-recovery-repaired-observation-still-fenced")
        elif self.metadata_fault:
            if action in self.AUTHORITATIVE:
                require(result is False, 4, f"metadata-unqualified operation {action}")
                self.coverage.add(f"metadata-fenced-{action}")
                if action == "install_rollups" and args[0] is not None:
                    self.coverage.add("metadata-fenced-stale-rollup-packet")
                return True
            if action in ("read_rollups", "read_cached_result", "read_cached_rollup",
                          "read_watermark", "read_ledger"):
                invariant = {"read_ledger": 3, "read_watermark": 4}.get(action, 5)
                require(result is None, invariant, f"metadata-unqualified consumer {action}")
                self.coverage.add(f"metadata-fenced-{action}")
                return True
            if action == "settle_put" or action == "settle_write" and result is not None:
                self.coverage.add(f"metadata-late-{action}")
        elif action in self.AUTHORITATIVE - self.READ_ONLY and kwargs.get("commit", True):
            self.metadata_effects += 1
            if result is not False and not (action in ("claim", "begin_generation") and result is None):
                self.last_commit = action
        elif action == "settle_put" or action == "settle_write" and result is not None:
            self.metadata_effects += 1
            self.last_commit = action
        return False

    def restricted(self, project):
        return project in self.restrictions

    def _privacy_observe(self, action, args, result):
        # No historical scope/remedy has been qualified. Project-wide blocking
        # applies independently of row presence, parser version and pin.
        project = None
        restricted = False
        if action in ("prepare",):
            unit_id = next((u for u, keys in self.unit_segments.items()
                            if self.landed[keys[0]].shard == args[0] and u not in self.finished), None)
            restricted = any(p in self.restrictions for p in self.unit_policies.get(unit_id, {}))
        elif action in ("inspect", "mark", "finish"):
            restricted = any(p in self.restrictions for p in self.unit_policies.get(args[0], {}))
        elif action == "submit":
            restricted = any(p in self.restrictions for p in self.unit_policies.get(args[0].unit, {}))
        elif action in ("fill_generation", "mark_generation", "cutover"):
            project = self.generation_projects[args[0]]
        elif action in ("begin_generation", "cache_result", "read_cached_result"):
            project = args[0]
        elif action == "read_cached_rollup":
            project = args[0][1]
        elif action == "begin_put":
            restricted = any(batch.project in self.restrictions for batch in args[1])
        elif action == "ack":
            restricted = any(batch.project in self.restrictions for batch in self.landed[args[0]].batches)
        elif action == "install_rollups" and id(args[0]) in self.restricted_packets:
            require(result is False, 5, "superseded privacy rollup packet installed")
            self.coverage.add("privacy-stale-rollup-packet-rejected")
        elif action == "restore_generations":
            restricted = any(p in self.restrictions for p in self.generation_projects.values())
        if restricted or project in self.restrictions:
            if action in ("inspect", "begin_generation", "read_cached_result", "read_cached_rollup"):
                require(result is None, 6, f"privacy-unqualified {action}")
            else:
                require(result is False, 6, f"privacy-unqualified {action}")
            self.privacy_probes.add(action)
            if action == "prepare" and any(
                    p in self.restrictions and pin == self.policies[p]
                    for p, pin in self.unit_policies.get(unit_id, {}).items()):
                self.coverage.add("privacy-current-pin-unverified")
            self.coverage.add(f"privacy-fenced-{action}")
            if action == "inspect" and self.restoring and any(
                    p in self.restrictions and pin < self.policies[p]
                    for p, pin in self.unit_policies[args[0]].items()):
                self.coverage.add("privacy-superseded-restore-replay")
            return True
        return False

    def hidden(self, project, record):
        return (project, None) in self.journal or (project, record.actor) in self.journal

    def publish_watermark(self, shard):
        if self.restoring:
            return
        bounds = [loaded for stream, loaded in self.stream_loaded.items()
                  if self.stream_shards[stream] == shard and stream not in self.closed_streams]
        if bounds:
            self.watermarks[shard] = max(self.watermarks[shard], min(bounds))

    def unit_shard(self, unit_id):
        return self.landed[self.unit_segments[unit_id][0]].shard

    def raise_all_epochs(self):
        for shard in self.lease_epochs:
            self.lease_epochs[shard] += 1

    def active_unit(self, shard):
        return next((uid for uid in self.unit_segments if self.unit_shard(uid) == shard
                     and (uid not in self.finished or uid in self.replaying_units)), None)

    def predecessor_pending(self, shard):
        return any(self.unit_shard(w.unit) == shard and w.epoch != self.lease_epochs[shard]
                   for w in self.pending_writes)

    def lease_transition(self, action, args, kwargs, result):
        # In particular, prepare can lose the lease internally when a
        # selected poison record crashes; derive that from original inputs.
        # Never accept an epoch just because a model receipt names it.
        if action == "lose_lease":
            shard = args[0] if args else kwargs.get("shard", 0)
            self.lease_epochs[shard] += 1
            require(result == self.lease_epochs[shard], 1, "incorrect lease turnover receipt")
            uid = self.active_unit(shard)
            if uid is not None and kwargs.get("crash", False):
                self.unit_crashes[uid] += 1
        elif action == "begin_restore":
            self.raise_all_epochs()
        elif action in ("read", "select", "prepare"):
            shard, epoch = args
            if epoch != self.lease_epochs[shard]:
                require(result is False, 1, f"stale epoch accepted at {action}")
                return
            if action == "prepare":
                uid = self.active_unit(shard)
                if uid is not None and self.unit_crashes[uid] < 3:
                    crash_expected = any(
                        r.fault == "crash"
                        for ordinal, key in enumerate(self.unit_segments[uid], uid)
                        if not self.landed[key].corrupt
                        for pos, batch in enumerate(self.landed[key].batches)
                        if self.selected_owners[(batch.project, batch.id)] == (key, ordinal, pos)
                        for r in batch.records
                    )
                    if crash_expected:
                        require(result is False, 1, "crashing preparation returned success")
                        self.lease_epochs[shard] += 1
                        self.unit_crashes[uid] += 1
        elif action == "claim":
            shard = args[0] if args else kwargs.get("shard", 0)
            epoch = args[2] if len(args) > 2 else kwargs.get("epoch")
            if epoch is not None and epoch != self.lease_epochs[shard]:
                require(result is None, 1, "stale epoch accepted at claim")
        elif action in ("mark", "finish"):
            shard = self.unit_shard(args[0])
            epoch = args[-1]
            if (epoch != self.lease_epochs[shard] or self.predecessor_pending(shard)
                    or self.restoring and not self.restore_installed):
                require(result is False, 1, f"unqualified lease accepted at {action}")

    @staticmethod
    def token_for(write):
        return write.incarnation, write.unit, tuple(write.part), tuple(row[0] for row in write.rows)

    def observe(self, action, args, kwargs, result):
        # Only action inputs and success receipts cross this boundary. A claim
        # receipt is checked against independently assigned ordinals and pins;
        # the oracle never uses a model-owned manifest, membership, clock,
        # snapshot, owner index, or TTL floor to compute expected rows.
        self.privacy_invalidation_keys.clear()
        if self._metadata_observe(action, args, kwargs, result):
            return
        if self.restrictions and self._privacy_observe(action, args, result):
            self.expiry_keys.clear()
            self.generation_probe = None
            self.cutover_probe = None
            self.fresh_rollup_packet = None
            return
        self.expiry_keys.clear()
        self.generation_probe = None
        self.cutover_probe = None
        self.lease_transition(action, args, kwargs, result)
        fresh_rollup_packet = self.fresh_rollup_packet
        self.fresh_rollup_packet = None
        if action == "advance":
            self.now += args[0]
            self.dedup_tokens = {token: at for token, at in self.dedup_tokens.items()
                                 if self.now - at < 8 * MINUTES_PER_DAY}
        elif action == "token_eviction":
            self.dedup_tokens.clear()
        elif action == "set_hard_cap":
            self.hard_cap = args[0]
        elif action == "change_retention":
            self.retention = args[0]
        elif action == "publish":
            self.snapshot += args[0] if args else kwargs.get("versions", 1)
            require(result == self.snapshot, 2, "incorrect published snapshot")
        elif action == "refresh_snapshot":
            shard, version = args
            previous = max(self.loader_snapshot.get(shard, 1), self.last_pin.get(shard, 1))
            allowed = version >= previous and version <= self.snapshot
            require(result is allowed, 2, "invalid snapshot refresh receipt")
            if allowed:
                self.loader_snapshot[shard] = version
            elif version < previous:
                self.coverage.add("snapshot-downgrade-rejected")
                if version < self.last_pin.get(shard, 1) and shard not in self.loader_snapshot:
                    self.coverage.add("snapshot-downgrade-after-implicit-pin-rejected")
            else:
                self.coverage.add("unpublished-snapshot-rejected")
        elif action == "register":
            name = args[0]
            shard = args[1] if len(args) > 1 else kwargs.get("shard", 0)
            self.stream_shards[name] = shard
            self.lease_epochs.setdefault(shard, 1)
            self.watermarks.setdefault(shard, 0)
            self.stream_loaded[name] = max(self.now, self.watermarks[shard])
        elif action == "begin_put":
            name = args[0]
            batches = args[1] if len(args) > 1 else kwargs.get("batches", ())
            self.stream_numbers[name] += 1
            key = name, self.stream_numbers[name]
            require(result == key, 1, "incorrect stream slot")
            for batch in batches:
                self.project_shards.setdefault(batch.project, self.stream_shards[name])
            self.pending_puts[name] = InputSegment(
                key, self.stream_shards[name], self.now, batches,
                kwargs.get("corrupt", False), kwargs.get("closed", False)
            )
        elif action == "settle_put":
            name = args[0]
            landed = args[1] if len(args) > 1 else kwargs.get("landed", True)
            segment = self.pending_puts.pop(name)
            require(result == segment.key, 1, "settled wrong stream slot")
            if landed:
                self.landed[segment.key] = segment
        elif action == "ack":
            segment = self.landed.get(args[0])
            require(segment is not None and result == segment.batches, 1,
                    "acknowledgement differs from landed input")
            self.accepted.update((batch.project, batch.id) for batch in segment.batches)
        elif action == "close_stream" and result:
            self.closed_streams.add(args[0])
            self.publish_watermark(self.stream_shards[args[0]])
        elif action == "janitor" and not self.restoring:
            for key, done in self.segment_done.items():
                if self.now - done >= REPLAY_DAYS * MINUTES_PER_DAY and key not in self.corrupt_inputs:
                    self.retired.add(key)
        elif action == "discover":
            shard = args[0] if args else kwargs.get("shard", 0)
            reverse = args[1] if len(args) > 1 else kwargs.get("newest_stream_first", False)
            for name in sorted(self.stream_shards, reverse=reverse):
                if self.stream_shards[name] != shard or name in self.closed_streams:
                    continue
                for key, segment in self.landed.items():
                    if key[0] == name and key not in self.claimed and key not in self.retired:
                        self.discovery[shard][key] = segment
        elif action == "claim" and result:
            shard = args[0] if args else kwargs.get("shard", 0)
            limit = args[1] if len(args) > 1 else kwargs.get("limit", 2)
            unit_id = self.next_ordinal
            keys = tuple(self.discovery[shard])[:limit]
            version = self.loader_snapshot.get(shard, self.snapshot)
            require(bool(keys) and result.id == unit_id and result.shard == shard,
                    1, "incorrect claim identity")
            require(tuple(s.key for s in result.segments) == keys
                    and tuple(s.ordinal for s in result.segments) == tuple(range(unit_id, unit_id + len(keys))),
                    1, "incorrect claim membership or ordinal")
            require(result.snapshot >= self.last_pin.get(shard, 1), 2, "snapshot pin moved backwards")
            require(result.snapshot == version and result.retention == self.retention,
                    1, "incorrect claim policy pin")
            pins = {batch.project: self.policies.get(batch.project, 1)
                    for key in keys for batch in self.landed[key].batches}
            require(result.policies == pins, 1, "incorrect privacy policy pin")
            self.unit_policies[unit_id] = pins
            self.last_pin[shard] = version
            self.unit_segments[unit_id] = keys
            for v in range(1, version + 1):
                self.frontiers.setdefault((shard, v), unit_id * ORDINAL_STRIDE)
            expected = []
            for ordinal, key in enumerate(keys, unit_id):
                segment = self.discovery[shard].pop(key)
                self.claimed.add(key)
                if segment.corrupt:
                    self.corrupt_inputs.add(key)
                    continue
                offset = 0
                for batch in segment.batches:
                    identity = batch.project, batch.id
                    if identity not in self.first_copy:
                        self.first_copy.add(identity)
                        for index, record in enumerate(batch.records):
                            age = segment.flush - record.ts
                            seq = ordinal * ORDINAL_STRIDE + offset + index
                            if record.fault:
                                self.bad_records.add(seq)
                            elif -MINUTES_PER_DAY <= age <= min(self.retention, 90) * MINUTES_PER_DAY:
                                expected.append((seq, batch.project, batch.id, index,
                                                 record, 1 if record.edge else version))
                    offset += len(batch.records)
            self.next_ordinal += len(keys)
            self.candidates[unit_id] = expected
        elif action == "select" and result:
            shard = args[0]
            for unit_id, keys in self.unit_segments.items():
                if self.landed[keys[0]].shard != shard or unit_id in self.finished:
                    continue
                for key in keys:
                    if not self.landed[key].corrupt:
                        for position, batch in enumerate(self.landed[key].batches):
                            ordinal = unit_id + keys.index(key)
                            self.selected_owners.setdefault((batch.project, batch.id), (key, ordinal, position))
        elif action == "prepare" and result:
            shard = args[0]
            unit_id = next(u for u, keys in self.unit_segments.items()
                           if self.landed[keys[0]].shard == shard and u not in self.finished)
            self.unit_manifests[unit_id] = self.prepared_manifest(unit_id)
        elif action == "inspect":
            unit_id, part, epoch = args
            shard = self.unit_shard(unit_id)
            overlapping = [w for w in self.pending_writes
                           if w.incarnation == self.target_incarnation and w.unit == unit_id
                           and tuple(w.part) == tuple(part)]
            if overlapping:
                require(result is None, 1 if part[0] == "logs" else 2,
                        "physical part probed before terminal settlement")
                self.coverage.add("unresolved-part-probe-rejected")
                if any(w.epoch == epoch for w in overlapping):
                    self.coverage.add("same-epoch-part-probe-rejected")
            if epoch != self.lease_epochs[shard]:
                require(result is None, 1, "stale epoch allowed at inspection")
                self.coverage.add("stale-epoch-probe-rejected")
            if self.predecessor_pending(shard):
                require(result is None, 1, "shard probed before predecessor settlement")
            if self.restoring and not self.restore_installed:
                require(result is None, 1, "old target probed while restore uninstalled")
            if result is not None:
                require((result.epoch, result.unit, tuple(result.part), result.incarnation)
                        == (epoch, unit_id, tuple(part), self.target_incarnation), 1,
                        "inspection receipt differs from current write authority")
                self.inspect_probe = unit_id, part[:2]
                self.admission_probe = result
        elif action == "submit":
            ticket = args[0]
            overlapping = [w for w in self.pending_writes
                           if w.incarnation == ticket.incarnation and w.unit == ticket.unit
                           and tuple(w.part) == tuple(ticket.part)]
            if overlapping:
                require(not result, 1 if ticket.part[0] == "logs" else 2,
                        "physical part admitted before terminal settlement")
                self.coverage.add("unresolved-part-admission-rejected")
                if any(w.rows != ticket.rows for w in overlapping):
                    self.coverage.add("changed-subset-admission-rejected")
            shard = self.unit_shard(ticket.unit)
            if ticket.epoch != self.lease_epochs[shard]:
                require(not result, 1, "stale epoch admitted")
                if not self.pending_writes:
                    self.coverage.add("stale-epoch-admission-rejected-without-predecessor")
            if ticket.incarnation != self.target_incarnation:
                require(not result, 1, "write admitted to stale target incarnation")
                self.coverage.add("stale-incarnation-admission-rejected")
            if self.predecessor_pending(shard):
                require(not result, 1, "shard admitted before predecessor settlement")
            if self.restoring and not self.restore_installed:
                require(not result, 1, "write admitted before restore target installation")
            if not result:
                return
            require(ticket.unit not in self.finished or ticket.unit in self.replaying_units,
                    1, "write admitted to completed unit")
            expected = Admission(self.next_attempt_id, ticket.epoch, ticket.unit,
                                 ticket.part, ticket.incarnation, tuple(ticket.rows))
            require(tuple(result)[1:] == tuple(expected)[1:], 1, "admission changed the proposed write")
            require(result.attempt_id == expected.attempt_id and result.attempt_id not in self.attempt_history,
                    1, "physical attempt identity reused or not freshly allocated")
            self.next_attempt_id += 1
            token = self.token_for(ticket)
            if token in self.ever_admitted_tokens:
                self.coverage.add("distinct-attempt-same-token")
            self.ever_admitted_tokens.add(token)
            if any(self.unit_shard(w.unit) == shard and w.epoch == ticket.epoch
                   and w.part != ticket.part for w in self.pending_writes):
                self.coverage.add("same-epoch-distinct-part-admitted")
            self.attempt_history[expected.attempt_id] = expected
            self.admissions.add(expected)
            self.admission_probe = ticket
            # The admitted attempt, exact input tuple and deterministic token
            # have different roles. Keep original receipt and dirty buckets.
            keys = {self.rollup_key(ticket.part.table, row) for row in ticket.rows}
            self.pending_writes[expected] = keys
            mature_projects = {key[1] for key in keys
                               if key[-1] + ROLLUP_DELAY < self.watermarks[self.project_shards[key[1]]]}
            self.invalidate_range({key[1] for key in keys}, "write-admission")
            self.invalidate_range(mature_projects, "late-admission")
            if any(key[-1] + ROLLUP_DELAY < self.watermarks[self.project_shards[key[1]]]
                   for key in keys):
                self.coverage.add("mature-write-admitted")
        elif action == "settle_write":
            receipt = args[0]
            landed = args[1] if len(args) > 1 else kwargs.get("landed", True)
            original = self.attempt_history.get(receipt.attempt_id)
            valid = original is not None and tuple(original) == tuple(receipt) and original in self.pending_writes
            require(result is (landed if valid else None), 1 if receipt.part[0] == "logs" else 2,
                    "terminal receipt lacks exact outstanding attempt authority")
            self.terminal_probe = (original if valid else None, landed)
            if not valid:
                if original is not None and tuple(original) == tuple(receipt) and receipt.attempt_id in self.terminal_history:
                    self.coverage.add("duplicate-terminal-receipt-rejected")
                    if any(self.token_for(w) == self.token_for(receipt) for w in self.pending_writes):
                        self.coverage.add("stale-terminal-rejected-during-identical-retry")
                if original is not None and tuple(original) != tuple(receipt):
                    self.coverage.add("mismatched-terminal-receipt-rejected")
                if receipt.incarnation != self.target_incarnation:
                    self.coverage.add("old-incarnation-terminal-receipt-rejected")
                if self.metadata_fault:
                    self.coverage.add("frozen-stale-terminal-receipt-rejected")
                return
            self.terminal_history[original.attempt_id] = landed
            if original.epoch != self.lease_epochs[self.unit_shard(original.unit)]:
                self.coverage.add("predecessor-terminal-receipt-accepted")
            token = self.token_for(original)
            if landed and token in self.dedup_tokens:
                self.coverage.add("dedup-suppressed-terminal-effect")
            if landed and token not in self.dedup_tokens:
                self.dedup_tokens[token] = self.now
                key = original.unit, tuple(original.part)
                manifest = self.unit_manifests.get(original.unit, {}).get(tuple(original.part), ())
                authorized = {tuple(row) for row in original.rows}.intersection(manifest)
                self.base_effects[key] = tuple(sorted(set(self.base_effects.get(key, ())) | authorized))
            if landed and any(row.project in self.restrictions for row in original.rows):
                self.coverage.add("privacy-late-write-hidden")
            keys = self.pending_writes.pop(original)
            if landed:
                self.invalidate_range({key[1] for key in keys}, "write-settlement")
        elif action == "read_rollups":
            self.fresh_rollup_packet = result
            if result:
                self.rollup_packets.append(result)
        elif action == "read_watermark":
            require(result == (None if self.restoring else self.watermarks.get(args[0])),
                    4, "watermark consumer differs from public bound")
        elif action == "read_cached_result":
            self.check_cache_read(args[0], result)
        elif action == "read_ledger":
            require(result == (None if self.restoring else self.ledger),
                    3, "billing consumer differs from authoritative ledger")
        elif action == "install_rollups" and args[0]:
            if result:
                self.invalidate_range({key[1] for key in args[0][1]}, "rollup-install")
            if any(keys.intersection(args[0][1]) for keys in self.pending_writes.values()):
                require(not result, 5, "rollup installed with unresolved write")
                # Count a freshly read packet (no intervening action), not
                # an already stale packet that could fail on revision alone.
                if args[0] is fresh_rollup_packet:
                    self.coverage.add("rollup-install-fenced-unsettled-write")
        elif action == "finish" and not kwargs.get("commit", True):
            require(result is False, 3, "aborted finish returned success")
            self.coverage.add("metadata-atomic-finish-abort")
        elif action == "mark":
            if args[0] in self.unit_manifests:
                self.physical_probe = args[0], args[1], result
        elif action == "finish" and not result:
            if args[0] in self.unit_manifests and (not self.restoring or self.restore_installed):
                self.physical_probe = args[0], None, False
        elif action == "finish" and result:
            unit_id = args[0]
            self.physical_probe = unit_id, None, True
            self.replaying_units.discard(unit_id)
            if unit_id not in self.finished:
                if self.pending_corrections:
                    self.coverage.add("live-finish-while-generation-pending")
                self.finished[unit_id] = self.candidates[unit_id]
                for seq, project, batch, _, record, _ in self.finished[unit_id]:
                    if not self.hidden(project, record):
                        key = seq // ORDINAL_STRIDE, project
                        amount = record.size
                        if self.hard_cap is not None:
                            charged = sum(sum(counter.values()) for counter in self.ledger.values())
                            amount = max(0, min(record.size, self.hard_cap - charged))
                            if amount < record.size:
                                self.coverage.add("hard-cap-clamped-eligible-finish")
                        if amount:
                            self.ledger.setdefault(key, Counter())[batch] += amount
            for ordinal, key in enumerate(self.unit_segments[unit_id], unit_id):
                segment = self.landed[key]
                self.segment_done.setdefault(key, self.now)
                self.segment_done_ordinals.add(ordinal)
                self.stream_loaded[key[0]] = max(self.stream_loaded[key[0]], segment.flush)
                self.publish_watermark(segment.shard)
        elif action == "restrict_privacy":
            require(result is True, 6, "privacy restriction not committed")
            project = args[0]
            self.restrictions.add(project)
            self.restricted_packets.update(id(packet) for packet in self.rollup_packets
                                           if any(key[1] == project for key in packet[1]))
            self.privacy_invalidation_keys = {key for key in self.previous_clean_rollups if key[1] == project}
            if self.privacy_invalidation_keys:
                self.coverage.add("privacy-clean-rollup-invalidated")
            self.policies[project] = self.policies.get(project, 1) + 1
            # Independent affected set based on all historical candidates,
            # not just source logs that still survive at restriction time.
            for rows in self.finished.values():
                for _, p, _, _, rec, _ in rows:
                    if p == project and rec.edge:
                        self.coverage.add("privacy-restricted-edge")
                    if p == project and not rec.provenance_known:
                        self.coverage.add("privacy-missing-provenance")
                    if p == project and rec.ts < self.log_ttl_cut:
                        self.coverage.add("privacy-expired-source")
            if any(p == project for unit_id, pins in self.unit_policies.items()
                   if unit_id not in self.finished for p in pins):
                self.coverage.add("privacy-restricted-unfinished-unit")
            if any(self.generation_projects[g] == project for g in self.pending_corrections):
                self.coverage.add("privacy-restricted-pending-generation")
        elif action == "cache_result":
            if self.cache_pending(args[0]):
                require(not result, 5, "cache captured with unresolved write")
                self.coverage.add("cache-capture-fenced-unresolved-write")
            if not result:
                return
            require(not self.restoring and not self.restricted(args[0]), 6, "cache captured on unavailable target")
            self.cached_projects.add(args[0])
            self.cache_captures[args[0]] = self.cache_input(args[0])
            self.invalidated_captures.pop(args[0], None)
        elif action == "delete":
            project, *actor = args
            entry = (project, actor[0] if actor else kwargs.get("actor"))
            self.journal.add(entry)
            self.invalidate_caches((project,), "deletion")
            pinned = set().union(*(identities for _, identities in self.pending_corrections.values()))
            if any(seq in pinned and row_project == project
                   and (entry[1] is None or record.actor == entry[1])
                   for rows in self.finished.values()
                   for seq, row_project, _, _, record, _ in rows):
                self.coverage.add("delete-pinned-generation-input")
        elif action == "purge" and result:
            project, *actor = args
            journal = {(project, actor[0] if actor else kwargs.get("actor"))}
            for store in (self.base_effects, self.generation_effects):
                for key, rows in store.items():
                    store[key] = tuple(row for row in rows if not self.matches_journal(row, journal))
        elif action == "expire_logs":
            previous = self.log_ttl_cut
            self.log_ttl_cut = max(previous, args[0])
            self.invalidate_range({row[1] for (_, part), rows in self.base_effects.items()
                                   if part[0] == "logs" for row in rows
                                   if previous <= row[4].ts < self.log_ttl_cut}, "log-expiry")
            for (uid, part), rows in self.base_effects.items():
                if part[0] == "logs" and uid in self.finished and uid not in self.replaying_units:
                    self.base_effects[uid, part] = tuple(row for row in rows if row[4].ts >= self.log_ttl_cut)
            newly_expired = {
                seq for rows in self.finished.values()
                for seq, project, _, _, record, _ in rows
                if previous <= record.ts < self.log_ttl_cut and not self.hidden(project, record)
            }
            if newly_expired:
                self.coverage.add("committed-log-expiry")
            # The previous checkpoint already validated these public rows
            # against the input journal. TTL must invalidate their keys even
            # if the row's unit has not finished and the physical part stays.
            for row in self.previous_logs:
                if previous <= row.record.ts < self.log_ttl_cut:
                    key = self.rollup_key("logs", row)
                    self.expiry_keys.add(key)
                    if row.seq // ORDINAL_STRIDE not in self.segment_done_ordinals:
                        self.coverage.add("unfinished-log-expiry")
                        if (key in self.previous_clean_rollups
                            and key[-1] + ROLLUP_DELAY < self.watermarks[self.project_shards[key[1]]]):
                            self.coverage.add("unfinished-log-expiry-after-clean-rollup")
            for generation, (_, identities) in self.pending_corrections.items():
                if newly_expired & identities:
                    self.expired_pins[generation].update(newly_expired & identities)
                    self.coverage.add("pinned-input-expires-while-pending")
                    for day, rows in self.pinned_chunks[generation].items():
                        if not any(row[0] in newly_expired for row in rows):
                            continue
                        chunk = generation, day
                        self.coverage.add("pinned-expiry-after-fill" if chunk in self.filled_chunks
                                          else "pinned-expiry-before-first-fill")
                        if chunk in self.marked_chunks:
                            self.coverage.add("pinned-expiry-after-mark")
        elif action == "expire_events":
            previous = self.event_ttl_cut
            self.event_ttl_cut = max(previous, args[0])
            self.invalidate_range({row[1] for (_, part), rows in self.base_effects.items()
                                   if part[0] == "events" for row in rows
                                   if previous <= row[4].ts < self.event_ttl_cut}
                                  | {row[1] for rows in self.generation_effects.values() for row in rows
                                     if previous <= row[4].ts < self.event_ttl_cut}, "event-expiry")
            if any(previous <= row.record.ts < self.event_ttl_cut for row in self.previous_events):
                self.coverage.add("ordinary-event-expiry")
            for (uid, part), rows in self.base_effects.items():
                if part[0] == "events" and uid in self.finished and uid not in self.replaying_units:
                    self.base_effects[uid, part] = tuple(row for row in rows if row[4].ts >= self.event_ttl_cut)
            for (gen, day), rows in self.generation_effects.items():
                if gen in self.published_chunks:
                    self.generation_effects[gen, day] = tuple(row for row in rows if row[4].ts >= self.event_ttl_cut)
            for row in self.previous_events:
                if previous <= row.record.ts < self.event_ttl_cut:
                    self.expiry_keys.add(self.rollup_key("events", row))
                    if row.seq // ORDINAL_STRIDE not in self.segment_done_ordinals:
                        self.coverage.add("unfinished-event-expiry")
                        if self.rollup_key("events", row) in self.previous_clean_rollups:
                            self.coverage.add("unfinished-event-expiry-after-clean-rollup")
        elif action == "begin_generation" and result is not None:
            project, shard, version, start = args
            require((shard, version) in self.frontiers, 2, "generation opened before frontier")
            frontier = self.frontiers[shard, version]
            require(not self.restoring and all(
                unit_id in self.finished
                for unit_id, keys in self.unit_segments.items()
                if self.landed[keys[0]].shard == shard and unit_id * ORDINAL_STRIDE < frontier
            ), 2, "generation opened before older units settled")
            lower_bound = max(start, self.log_ttl_cut)
            identities = {
                seq
                for rows in self.finished.values()
                for seq, row_project, _, _, record, _ in rows
                if (row_project == project and record.template == 1 and not record.edge
                    and record.provenance_known and record.ts >= lower_bound and seq < frontier
                    and not self.hidden(project, record))
            }
            if any(start <= record.ts < self.log_ttl_cut and seq < frontier
                   and row_project == project and record.template == 1 and not record.edge
                   and record.provenance_known and not self.hidden(project, record)
                   for rows in self.finished.values()
                   for seq, row_project, _, _, record, _ in rows):
                self.coverage.add("expired-before-generation-open")
            if any(row_project == project and not record.edge and not record.provenance_known
                   and record.ts >= lower_bound and seq < frontier
                   for rows in self.finished.values()
                   for seq, row_project, _, _, record, _ in rows):
                self.coverage.add("privacy-unknown-origin-excluded-at-open")
            if identities:
                self.coverage.add("nonempty-generation")
            if identities & self.corrections.keys():
                self.coverage.add("successive-correction-of-same-record")
            self.generation_projects[result] = project
            self.generation_policies[result] = self.policies.get(project, 1)
            self.pending_corrections[result] = version, identities
            chunks = defaultdict(list)
            for rows in self.finished.values():
                for seq, project, batch, index, record, _ in rows:
                    if seq in identities:
                        chunks[record.ts // MINUTES_PER_DAY].append(
                            (seq, project, batch, index, record, version, result)
                        )
            self.pinned_chunks[result] = dict(chunks)
        elif action in ("fill_generation", "mark_generation"):
            chunk = tuple(args)
            self.generation_probe = action, chunk, result, chunk in self.marked_chunks
            if action == "fill_generation" and result:
                if chunk in self.ever_filled_chunks:
                    self.coverage.add("generation-chunk-refilled")
                self.generation_effects[chunk] = tuple(
                    row for row in self.pinned_chunks[chunk[0]][chunk[1]]
                    if not self.hidden(row[1], row[4]) and row[4].ts >= self.event_ttl_cut)
                self.filled_chunks.add(chunk)
                self.ever_filled_chunks.add(chunk)
            elif action == "mark_generation" and result:
                generation, day = chunk
                self.marked_chunks[chunk] = tuple(
                    row for row in self.pinned_chunks[generation].get(day, ())
                    if not self.hidden(row[1], row[4]) and row[4].ts >= self.event_ttl_cut
                )
        elif action == "cutover" and result:
            generation = args[0]
            require(all((generation, day) in self.marked_chunks
                        for day in self.pinned_chunks[generation]), 2,
                    "generation cutover lacks verified chunk marks")
            self.cutover_probe = generation, {
                day: self.marked_chunks.pop((generation, day))
                for day in self.pinned_chunks[generation]
            }
            version, identities = self.pending_corrections.pop(args[0])
            self.published_chunks[generation] = self.pinned_chunks.pop(generation)
            project = self.generation_projects[generation]
            if project in self.cache_captures:
                self.invalidate_caches((project,), "publication")
                if identities.intersection(row[0] for row in self.cache_captures[project]):
                    self.coverage.add("cache-publication-replaced-captured-identity")
            expired = self.expired_pins.pop(args[0], set())
            if any(seq in expired and not self.hidden(project, record)
                   for rows in self.finished.values()
                   for seq, project, _, _, record, _ in rows):
                self.coverage.add("expired-pinned-input-published")
            for seq in identities:
                self.corrections[seq] = version, args[0]
        elif action == "backup":
            cuts = {shard: min((uid for uid, keys in self.unit_segments.items()
                                if uid not in self.finished and self.landed[keys[0]].shard == shard),
                               default=self.next_ordinal)
                    for shard in self.watermarks}
            require(result.cuts == cuts, 1, "backup cut differs from source history")
            self.backup_evidence[id(result)] = (self.base_effects.copy(), cuts)
        elif action == "begin_restore":
            self.restore_installed = False
            self.restored_generation_evidence = False
            self.backup_parts, self.restore_cuts = self.backup_evidence[id(args[0])]
            self.backup_observed = args[0].parts

            if self.pending_corrections:
                self.coverage.add("restore-with-pending-generation")
            self.restoring = True
        elif action == "install_restore":
            missing = {key for uid, keys in self.unit_segments.items()
                       if uid >= self.restore_cuts.get(self.landed[keys[0]].shard, 0)
                       for key in keys if key in self.retired}
            if missing:
                require(not result, 1, "restore installed without required replay source")
                self.coverage.add("restore-missing-source-blocked")
                if any(batch.project in self.restrictions for key in missing
                       for batch in self.landed[key].batches):
                    self.coverage.add("privacy-missing-required-source")
                    self.privacy_probes.add(action)
            def prefix(store):
                return {key: rows for key, rows in store.items()
                        if key[0] not in self.unit_segments
                        or key[0] < self.restore_cuts.get(self.landed[self.unit_segments[key[0]][0]].shard, 0)}
            exact_backup = (self.row_multiset(prefix(self.backup_observed))
                            == self.row_multiset(prefix(self.backup_parts)))
            if not exact_backup:
                require(not result, 1, "restore installed corrupt retained base prefix")
                self.coverage.add("restore-corrupt-retained-prefix-rejected")
            if result:
                require(not self.pending_writes, 1, "target installed with unresolved writes")
                self.target_incarnation += 1
                self.restore_installed = True
                self.restore_journal = set(self.journal)
                self.restore_ttl = {"logs": self.log_ttl_cut, "events": self.event_ttl_cut}
                self.base_effects = {key: tuple(row for row in rows
                                               if not self.hidden(row[1], row[4]) and not self.restricted(row[1])
                                               and row[4].ts >= self.restore_ttl[key[1][0]])
                                     for key, rows in prefix(self.backup_parts).items()}
                self.generation_effects = {}
                self.replaying_units = {uid for uid, keys in self.unit_segments.items()
                                        if uid >= self.restore_cuts.get(self.landed[keys[0]].shard, 0)}
                # Pending target marks/fills are discarded on install.
                self.filled_chunks.clear()
                self.marked_chunks.clear()
        elif action == "restore_generations" and result:
            self.restored_generation_evidence = True
            self.generation_effects = {
                (gen, day): tuple(row for row in rows if not self.hidden(row[1], row[4])
                                  and row[4].ts >= self.event_ttl_cut)
                for gen, chunks in self.published_chunks.items() for day, rows in chunks.items()
            }
        elif action == "reopen" and not result:
            self.physical_probe = "rejected-reopen"
        elif action == "reopen" and result:
            self.physical_probe = "reopen"
            self.restoring = False
            self.invalidate_caches(self.cache_captures, "restore")
            self.restore_installed = False
            for shard in self.watermarks:
                self.publish_watermark(shard)

    def check(self, m, *, settled=False, blocked=None):
        self.observed += 1
        require(m.externally_pending_writes == self.pending_writes.keys(), 1,
                "outstanding attempt authority differs from history")
        require(m.tokens == self.dedup_tokens, 1, "dedup tokens differ from terminal effect history")
        if self.terminal_probe:
            attempt, landed = self.terminal_probe
            physical = self.before_terminal_parts.copy()
            if attempt is None:
                require(m.metadata_position == self.before_terminal_position
                        and m.dirty == self.before_terminal_dirty and m.revision == self.before_terminal_revision,
                        1, "ignored terminal receipt changed metadata")
            elif landed and self.token_for(attempt) not in self.before_terminal_tokens:
                key = attempt.unit, attempt.part
                physical[key] = physical.get(key, ()) + attempt.rows
            require(self.row_multiset(m.parts) == self.row_multiset(physical), 1,
                    "terminal receipt produced different physical effects")
        if self.metadata_fault:
            if self.rollback_checkpoint:
                # Assert a genuine atomic image rollback, while external
                # payloads/rows/results from the newer primary survive.
                expected = self.metadata_image_expected
                require(m.streams.keys() == expected["streams"]
                        and {name: stream.loaded for name, stream in m.streams.items()} == expected["floors"]
                        and {uid: tuple(obj.key for obj in unit.segments)
                             for uid, unit in m.units.items()} == expected["units"]
                        and all(m.units[uid].plan == plan for uid, plan in expected["manifests"].items())
                        and all(m.units[uid].policies == pins for uid, pins in expected["pins"].items())
                        and m.owners == expected["owners"]
                        and m.ledger == expected["ledger"]
                        and m.hard_cap == expected["hard_cap"]
                        and m.journal == expected["journal"]
                        and m.watermarks == expected["watermarks"]
                        and m.writes == expected["writes"]
                        and m.epochs == expected["epochs"]
                        and m.next_attempt_id == expected["next_attempt_id"]
                        and m.incarnation == expected["incarnation"]
                        and m.next_ordinal == expected["next_ordinal"]
                        and m.restrictions == expected["restrictions"]
                        and m.frontiers == expected["frontiers"]
                        and m.log_ttl_cut == expected["log_ttl_cut"]
                        and m.event_ttl_cut == expected["event_ttl_cut"], 4,
                        "fault did not install the independently expected older metadata image")
                published = {}
                for generation, job in m.generations.items():
                    if not job.pending:
                        published.update({row.seq: (job.version, generation)
                                          for rows in job.chunks.values() for row in rows})
                require(published == expected["corrections"], 2,
                        "fault did not roll back generation publication")
                require((m.parts, m.generated, m.rollups, m.cached_results, m.retired_slots)
                        == self.external_before_fault, 1,
                        "metadata rollback incorrectly rolled external effects back")
                require({key: (obj.flush, obj.batches, obj.corrupt, obj.closed)
                         for key, obj in m.objects.items()} == self.external_slots_before_fault,
                        1, "metadata rollback changed surviving slot payloads")
                self.rollback_checkpoint = False
            if not self.recovery_target_matches(m):
                if not self.bad_recovery_target:
                    self.coverage.add("metadata-first-mismatch-during-freeze")
                self.bad_recovery_target = True
                self.coverage.add("metadata-recovery-external-mismatch")
            elif (not self.bad_recovery_target and self.observed_action == "replace_part_rows"):
                self.coverage.add("metadata-exact-observation-during-freeze")
            require(not settled, 1, "unqualified metadata counted as settled")
            require(not m.visible("logs") and not m.visible("events"), 6,
                    "metadata-unqualified target exposed rows")
            require(m.read_rollups() is None, 5, "metadata-unqualified target exposed rollups")
            for project in self.cached_projects:
                require(m.read_cached_result(project) is None, 6, "metadata-unqualified cached result exposed")
            require(m.objects.keys() == self.landed.keys() - self.retired
                    and m.retired_slots == self.retired, 1,
                    "metadata rollback changed surviving external objects or markers")
            if blocked == "metadata":
                self.coverage.add("metadata-fail-closed")
            return
        require(blocked != "metadata", 4, "expected unavailable metadata recovered")
        if self.cutover_probe:
            generation, expected = self.cutover_probe
            # Inspect the whole physical target, independently of the
            # model's plan, mark evidence, journal filter and visible rows.
            # Compare day as well as payload, preserving multiplicity.
            days = set()
            physical = Counter()
            for (gen, day), rows in m.generated.items():
                if gen == generation:
                    days.add(day)
                    physical.update((day, tuple(row)) for row in rows)
            require(days == expected.keys() and physical == Counter(
                (day, row) for day, rows in expected.items() for row in rows
            ), 2, "generation cutover lacks exact physical target membership")
        logs = m.visible("logs")
        events = m.visible("events")

        for row in (*logs, *events):
            require(not self.restricted(row.project), 6, "privacy-restricted row visible")
            require(not self.hidden(row.project, row.record), 6, f"deleted row visible {row.logical_id}")
        require(not self.restoring or not (logs or events), 6, "restore exposed a partial target")

        log_ids = {row.logical_id for row in logs}
        log_by_seq = {row.seq: row for row in logs}
        require(len(logs) == len(log_ids) == len(log_by_seq), 1, "duplicate log record")
        event_by_seq = {row.seq: row for row in events}
        event_ids = {row.logical_id for row in events}
        require(len(events) == len(event_by_seq) == len(event_ids), 2, "duplicate visible event")

        if not self.restoring:
            # Unfinished units may expose a subset of their base rows. Even
            # those rows must match the source and published generation; no
            # pending-generation row or expired log is permitted to leak.
            candidates = {row[0]: row[1:] for rows in self.candidates.values() for row in rows}
            for row in logs:
                expected = candidates.get(row.seq)
                require(expected == (row.project, row.batch, row.index, row.record, row.version)
                        and row.record.ts >= self.log_ttl_cut and row.generation == 0,
                        1, f"unexpected or changed visible log {row.seq}")
            for row in events:
                require(row.record.ts >= self.event_ttl_cut, 2, "expired event visible")
                expected = candidates.get(row.seq)
                require(expected is not None and expected[:4] == (
                    row.project, row.batch, row.index, row.record),
                    2, f"unexpected or changed visible event payload {row.seq}")
                require((row.version, row.generation) == self.corrections.get(row.seq, (expected[4], 0)),
                        2, f"incorrect visible event version or generation {row.seq}")

            for rows in self.finished.values():
                for seq, project, _, _, record, _ in rows:
                    if self.hidden(project, record) or self.restricted(project):
                        continue
                    if record.ts >= self.log_ttl_cut:
                        require(seq in log_by_seq, 1, f"missing committed log {seq}")
                    if record.ts >= self.event_ttl_cut:
                        require(seq in event_by_seq, 2, f"missing committed event {seq}")

        if self.admission_probe:
            ticket = self.admission_probe
            group = ticket.part[:2]
            actual, expected = self.physical_base_group(m, ticket.unit, group)
            inv = 1 if ticket.part[0] == "logs" else 2
            require(not actual - expected, inv, "base repair admitted with misplaced or extra physical rows")
            missing = Counter(row for (key, row), count in (expected - actual).items()
                              if key == (ticket.unit, ticket.part) for _ in range(count))
            require(missing and Counter(map(tuple, ticket.rows)) == missing,
                    inv, "write ticket differs from exact missing membership")
        if self.inspect_probe:
            unit_id, group = self.inspect_probe
            actual, expected = self.physical_base_group(m, unit_id, group)
            require(not actual - expected, 1 if group[0] == "logs" else 2,
                    "base repair admitted with misplaced or extra physical rows")
        if self.physical_probe == "rejected-reopen":
            if (self.restoring and self.restore_installed and self.restored_generation_evidence
                    and not self.replaying_units and not self.target_matches(m)):
                self.coverage.add("restore-physical-mismatch-rejected")
        elif self.physical_probe == "reopen" or settled:
            for table, invariant in (("logs", 1), ("events", 2)):
                actual = {key: rows for key, rows in m.parts.items() if key[1][0] == table}
                expected = {key: rows for key, rows in self.base_effects.items() if key[1][0] == table}
                require(self.row_multiset(actual) == self.row_multiset(expected), invariant,
                        "base target lacks exact physical effects")
            require(all(key[1][0] in ("logs", "events") for key, rows in m.parts.items() if rows),
                    1, "unexpected base table")

            require(self.row_multiset(m.generated) == self.row_multiset(self.generation_effects), 2,
                    "generation target lacks exact physical effects")
        elif self.physical_probe is not None:
            self.check_base_probe(m, *self.physical_probe)
        if self.recovered_metadata or self.restrictions:
            require(m.policies == self.policies and m.restrictions == self.restrictions,
                    6, "privacy state differs from committed restrictions")
            for uid, pins in self.unit_policies.items():
                require(m.units[uid].policies == pins, 1, "privacy policy pin rewritten")
            for uid, plan in self.unit_manifests.items():
                require(m.units[uid].plan == plan, 1, "prepared manifest rewritten")
            require(self.privacy_invalidation_keys <= m.dirty, 5,
                    "privacy restriction did not invalidate clean rollup")
            for gen, pins in self.generation_policies.items():
                require(m.generations[gen].policy == pins, 2, "generation privacy pin rewritten")
            for gen, chunks in self.pinned_chunks.items():
                require({day: Counter(map(tuple, rows)) for day, rows in m.generations[gen].chunks.items()}
                        == {day: Counter(rows) for day, rows in chunks.items()},
                        2, "frozen generation membership rewritten")
            for project in self.restrictions & self.cached_projects:
                require(m.read_cached_result(project) is None, 6, "privacy-restricted cached result exposed")
            for key in m.rollups:
                if key[1] in self.restrictions:
                    require(m.read_cached_rollup(key) is None, 5, "privacy-restricted cached rollup exposed")
        if self.recovered_metadata:
            require(m.log_ttl_cut == self.log_ttl_cut and m.event_ttl_cut == self.event_ttl_cut,
                    2, "recovered expiry state changed")
            require(m.streams.keys() == self.stream_shards.keys(), 4, "recovered registration missing")
            require(all(m.streams[name].loaded == floor for name, floor in self.stream_loaded.items()),
                    4, "recovered stream floor changed")
            require(m.owners == {owner: (ordinal, position)
                                 for owner, (_, ordinal, position) in self.selected_owners.items()},
                    1, "recovered durable owner missing or changed")
            require(m.journal == {tuple(entry) for entry in self.journal},
                    6, "recovered deletion journal changed")
            require(m.next_ordinal == self.next_ordinal, 1, "recovered ordinal changed")
        require(m.epochs == self.lease_epochs, 1, "lease epochs differ from transition history")
        require(m.next_attempt_id == self.next_attempt_id, 1, "attempt allocator differs from admission history")
        require(m.incarnation == self.target_incarnation, 1, "write target incarnation differs from history")
        if blocked == "privacy":
            require(bool(self.restrictions and self.privacy_probes)
                    and (self.restoring or self.pending_corrections
                         or self.candidates.keys() - self.finished.keys()), 6,
                    "privacy block did not leave restricted work unavailable")
            self.coverage.add("privacy-fail-closed")
        require(m.frontiers == self.frontiers, 2, "incorrect snapshot frontier")
        require(m.loader_snapshot == self.loader_snapshot, 2, "snapshot refresh changed rejected pin")
        if self.hard_cap is not None:
            require(sum(sum(amounts.values()) for amounts in m.ledger.values()) <= self.hard_cap,
                    3, "meter exceeds organization hard cap")
        require(m.hard_cap == self.hard_cap and m.ledger == self.ledger, 3, "meter differs from first eligible finish")
        require(m.objects.keys() == self.landed.keys() - self.retired
                and m.retired_slots == self.retired, 1,
                "landed payload retired early or retained past janitor disposition")
        for segment in self.landed.values():
            if segment.key not in self.segment_done:
                require(segment.flush >= m.watermarks[segment.shard],
                        4, f"watermark overshot object {segment.key}")
        for segment in self.pending_puts.values():
            require(segment.flush >= m.watermarks[segment.shard],
                    4, f"watermark overshot in-flight PUT {segment.key}")
        require(m.watermarks == self.watermarks, 4, "watermark differs from independent stream bounds")

        if not self.restoring:
            self.check_rollups(m, logs, events, settled)
        for keys in self.pending_writes.values():
            require(keys <= m.dirty, 5, "admitted write lacks dirty intent")
        require(self.expiry_keys <= m.dirty, 5, "log expiry lacks dirty intent")
        self.previous_logs = logs
        self.previous_events = events
        self.previous_clean_rollups = m.rollups.keys() - m.dirty
        if self.generation_probe:
            self.check_generation_probe(m)
        # Probe the actual read path at every checkpoint, even when a
        # generated schedule has no explicit cache-read action. Only explicit
        # reads earn coverage; a stale response fails at first exposure.
        for project in self.cached_projects - self.restrictions:
            self.check_cache_read(project, m.read_cached_result(project), credit=False)
        if settled:
            require(not self.restoring and not m.restore and not m.active and not m.writes
                    and not self.pending_writes, 1, "work did not settle")
            require(self.landed.keys() == self.segment_done.keys(), 1, "unloaded input at drain")
            require(all(s.done is not None for s in m.objects.values()), 1, "unloaded object at drain")
            require(not self.pending_puts and all(s.pending is None for s in m.streams.values()),
                    1, "unresolved gateway PUT")
            require(self.candidates.keys() == self.finished.keys(), 1, "unfinished claimed input")
            require(self.corrupt_inputs | self.bad_records <= m.quarantine, 1, "missing quarantine disposition")
            for project, batch in self.accepted:
                if (project, batch) not in self.first_copy:
                    require(any(s.corrupt and any(b.project == project and b.id == batch for b in s.batches)
                                for s in self.landed.values()), 1, "acknowledged batch has no disposition")
            expected = {
                (project, batch, idx)
                for rows in self.finished.values()
                for _, project, batch, idx, record, _ in rows
                if record.ts >= self.log_ttl_cut and not self.hidden(project, record) and not self.restricted(project)
            }
            require(log_ids == expected, 1, "unexpected logs after drain")
            expected_events = {
                (project, batch, idx)
                for rows in self.finished.values()
                for _, project, batch, idx, record, _ in rows
                if record.ts >= self.event_ttl_cut and not self.hidden(project, record) and not self.restricted(project)
            }
            require(event_ids == expected_events, 2, "unexpected events after drain")
            require(not self.pending_corrections and not any(g.pending for g in m.generations.values()),
                    2, "unfinished generation")

    @staticmethod
    def rollup_key(table, row):
        dimension = row.record.template if table == "logs" else (row.record.template, row.version)
        return table, row.project, dimension, row.record.ts

    def check_generation_probe(self, m):
        action, chunk, result, previously_marked = self.generation_probe
        generation, day = chunk
        expected = Counter(row for row in self.pinned_chunks[generation].get(day, ())
                           if not self.hidden(row[1], row[4]) and row[4].ts >= self.event_ttl_cut)
        exact = (chunk in m.generated and day in self.pinned_chunks[generation]
                 and Counter(map(tuple, m.generated[chunk])) == expected)
        if action == "fill_generation" and result:
            require(exact, 2, "hidden generation fill differs from pinned membership")
        elif action == "mark_generation":
            require(result is exact, 2, "generation mark lacks exact pinned membership")
            require((day in m.generations[generation].marks) is (previously_marked or result),
                    2, "generation mark disagrees with receipt")
            if not exact and chunk in m.generated:
                self.coverage.add("invalid-generation-membership-rejected")

    def check_rollups(self, m, logs, events, settled):
        if not m.rollups and not any(self.watermarks.values()):
            return
        counts = Counter()
        sizes = Counter()
        actors = defaultdict(set)
        for row in logs:
            key = ("logs", row.project, row.record.template, row.record.ts)
            counts[key] += 1
            sizes[key] += row.record.size
        for row in events:
            key = ("events", row.project, (row.record.template, row.version), row.record.ts)
            counts[key] += 1
            actors[key].add(row.record.actor)
        for key in sorted(counts.keys() | m.rollups.keys() | m.dirty):
            # Independent eligibility, not Model.mature or Model.bucket.
            if key[-1] + ROLLUP_DELAY >= self.watermarks[self.project_shards[key[1]]]:
                continue
            if key in m.dirty:
                require(not settled, 5, f"dirty mature bucket at drain {key}")
                continue
            expected = (counts[key], sizes[key], frozenset(actors[key])) if counts[key] else None
            require(m.rollups.get(key) == expected, 5, f"rollup differs from base {key}")
