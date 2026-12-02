"""Small, executable storage protocol. Time is in integer minutes."""
from collections import Counter, defaultdict
from copy import deepcopy
from functools import wraps
from dataclasses import dataclass, field, replace
from itertools import chain
from typing import NamedTuple

import decisions as d

DAY = 24 * 60
WEEK = 7 * DAY
TOKEN_AGE = 8 * DAY
INDEX_BITS = 24


class Record(NamedTuple):
    ts: int
    actor: str = "alice"
    size: int = 200
    edge: bool = False
    fault: str = ""
    template: int = 1
    provenance_known: bool = True


class Batch(NamedTuple):
    project: int
    id: str
    records: tuple[Record, ...]


class Row(NamedTuple):
    seq: int
    project: int
    batch: str
    index: int
    record: Record
    version: int
    generation: int = 0

    @property
    def logical_id(self):
        return self.project, self.batch, self.index


class Part(NamedTuple):
    table: str
    chunk: int
    partition: int


@dataclass
class Segment:
    stream: str
    number: int
    flush: int
    batches: tuple[Batch, ...]
    corrupt: bool = False
    closed: bool = False
    ordinal: int = 0
    done: int | None = None
    claimed: bool = False

    @property
    def key(self):
        return self.stream, self.number


@dataclass
class Stream:
    shard: int
    loaded: int
    closing: bool = False
    ended: bool = False
    number: int = 0
    pending: Segment | None = None


@dataclass
class Unit:
    shard: int
    segments: tuple[Segment, ...]
    snapshot: int
    retention: int
    policies: dict[int, int] = field(default_factory=dict)
    phase: str = "read"
    plan: dict[Part, tuple[Row, ...]] = field(default_factory=dict)
    marks: set[tuple[str, int]] = field(default_factory=set)
    crashes: int = 0
    done: bool = False
    billed: bool = False

    @property
    def id(self):
        return self.segments[0].ordinal


class DedupToken(NamedTuple):
    incarnation: int
    unit: int
    part: Part
    identities: tuple[int, ...]


class WriteTicket(NamedTuple):
    epoch: int
    unit: int
    part: Part
    incarnation: int
    rows: tuple[Row, ...]

    @property
    def token(self):
        return DedupToken(self.incarnation, self.unit, self.part, tuple(row.seq for row in self.rows))


class Attempt(NamedTuple):
    # IDs are allocated only at admission, never when probing or deriving
    # the deterministic deduplication token. A retry can have the same
    # proposal and token, but must never have the same physical attempt ID.
    attempt_id: int
    epoch: int
    unit: int
    part: Part
    incarnation: int
    rows: tuple[Row, ...]

    @property
    def ticket(self):
        return WriteTicket(self.epoch, self.unit, self.part, self.incarnation, self.rows)


class PhysicalPart(NamedTuple):
    incarnation: int
    unit: int
    part: Part


class Delete(NamedTuple):
    project: int
    actor: str | None

    def matches(self, row):
        return row.project == self.project and (
            self.actor is None or row.record.actor == self.actor
        )


@dataclass
class Generation:
    project: int
    version: int
    start: int
    frontier: int
    chunks: dict[int, tuple[Row, ...]]
    marks: set[int] = field(default_factory=set)
    marked_rows: dict[int, tuple[Row, ...]] = field(default_factory=dict)
    pending: bool = True
    policy: int = 1


class Backup(NamedTuple):
    cuts: dict[int, int]
    parts: dict[tuple[int, Part], tuple[Row, ...]]
    expected_parts: dict[tuple[int, Part], tuple[Row, ...]]


class ResultAuthority(NamedTuple):
    publication: int
    deletion: int
    recovery_incarnation: int
    dirty_range: int


class CachedResult(NamedTuple):
    authority: ResultAuthority
    rows: tuple[Row, ...]


@dataclass
class RecoveryQualification:
    effects: dict | None
    uncertain: bool = False

    def observe(self, exact):
        self.uncertain = d.recovery_uncertain(self.uncertain, exact)


class MetadataImage(NamedTuple):
    position: int
    state: dict


def metadata_operation(fn):
    """Fence authoritative operations at the metadata boundary, not at each caller."""
    @wraps(fn)
    def guarded(self, *args, **kwargs):
        if not d.metadata_operation_allowed(self.metadata_frozen):
            if (self.defect != f"unqualified-{fn.__name__}"
                    and not (self.defect == "unqualified-submit" and fn.__name__ == "inspect")):
                return False
        outermost = self._metadata_depth == 0
        self._metadata_depth += 1
        try:
            result = fn(self, *args, **kwargs)
        finally:
            self._metadata_depth -= 1
        # A checked no-op can still commit a transaction; only an explicit
        # abort below leaves the commit position unchanged. Discovery and
        # admission probes are cache/read operations, not durable authority.
        if outermost and fn.__name__ not in ("ack", "inspect", "discover") and kwargs.get("commit", True):
            self.metadata_position += 1
        return result
    return guarded


class Model:
    def __init__(self, *, chunk_size=2, defect=""):
        self.now = 100 * DAY
        self.chunk_size = chunk_size
        self.defect = defect
        self.streams = {}
        self.objects = {}
        self.retired_slots = set()
        # Fixtures retain admitted payload/retirement effects independently
        # of the observed namespace (not a real R2 durability mechanism).
        self.expected_slots = {}
        self.expected_retired = set()
        self.discovery = {}
        self.project_shards = {}
        self.units = {}
        self.active = {}
        self.epochs = {}
        self.next_ordinal = 1
        self.snapshot = 1
        self.loader_snapshot = {}
        self.last_pin = {}
        self.retention = 30
        self.watermarks = {}
        self.frontiers = {}
        self.owners = {}
        self.seen = {}
        self.quarantine = set()
        self.ledger = {}
        self.hard_cap = None
        self.journal = set()
        # A physical part owns admission until terminal settlement. Epoch and
        # the exact missing subset belong to the attempt, not the lock key.
        self._writes_by_part: dict[PhysicalPart, Attempt] = {}
        self.next_attempt_id = 1
        self.parts = {}
        # Independently retained effect evidence, not a copy of a probed
        # target. Only admitted terminal writes and qualified removals/rebuilds
        # change these expectations; synthetic damage never changes them.
        self.expected_parts = {}
        self.expected_generated = {}
        self.tokens = {}
        self.generations = {}
        self.generated = {}
        self.rollups = {}
        self.dirty = set()
        self.revision = 0
        self.incarnation = 0
        self.restore = None
        self.installed = False
        self.restored_generations = False
        self.log_ttl_cut = 0
        self.event_ttl_cut = 0
        self.policies = {}
        self.restrictions = set()
        self.cached_results = {}
        self.publication_revision = {}
        self.deletion_revision = {}
        self.range_revision = {}
        # A retained cache is outside the rollback image. So is its
        # recovery fence: installing an older image cannot reuse authority.
        self.cache_incarnation = 0
        self.metadata_position = 0
        self._metadata_depth = 0
        self.metadata_frozen = False
        self.recovery = None

    # These are the atomically committed Postgres fields. Neither physical
    # store, retained result cache nor external in-flight effect is rolled back.
    METADATA = ("streams", "discovery", "project_shards", "units", "active",
                "epochs", "next_ordinal", "snapshot", "loader_snapshot", "last_pin",
                "retention", "watermarks", "frontiers", "owners", "quarantine",
                "ledger", "hard_cap", "journal", "_writes_by_part", "next_attempt_id", "generations", "dirty", "revision",
                "log_ttl_cut", "event_ttl_cut", "policies", "restrictions", "incarnation", "restore",
                "publication_revision", "deletion_revision", "range_revision",
                "installed", "restored_generations", "restore_journal", "restore_ttl")

    @property
    def writes(self):
        return frozenset(self._writes_by_part.values())

    @property
    def externally_pending_writes(self):
        if self.metadata_frozen:
            return frozenset(self.recovery["writes"].values())
        return self.writes

    @staticmethod
    def physical_part(write):
        return PhysicalPart(write.incarnation, write.unit, write.part)

    def release_write(self, write):
        key = self.physical_part(write)
        assert self._writes_by_part[key] == write
        del self._writes_by_part[key]

    def project_write_pending(self, project):
        return any(row.project == project for write in self.writes for row in write.rows)

    def checkpoint_metadata(self):
        state = {key: getattr(self, key) for key in self.METADATA if hasattr(self, key)}
        state["slot_metadata"] = {key: (obj.claimed, obj.ordinal, obj.done)
                                  for key, obj in self.objects.items()}
        return MetadataImage(self.metadata_position, deepcopy(state))

    def _install_metadata(self, image):
        # Preserve aliasing between units/active and reattach the durable
        # segment annotations to surviving R2 payloads. An orphan slot is
        # still present, but has no authority to invent its lost ordinal.
        state = deepcopy(image.state)
        slots = state.pop("slot_metadata")
        for key in self.METADATA:
            if key in state:
                setattr(self, key, state[key])
            elif hasattr(self, key):
                delattr(self, key)
        for key, obj in self.objects.items():
            obj.claimed, obj.ordinal, obj.done = slots.get(key, (False, 0, None))
        for unit in self.units.values():
            unit.segments = tuple(self.objects.get(obj.key, obj) for obj in unit.segments)
        for discovered in self.discovery.values():
            for key in discovered:
                if key in self.objects:
                    discovered[key] = self.objects[key]
        self.metadata_position = image.position
        self.seen.clear()

    @staticmethod
    def payload(segment):
        return segment.flush, segment.batches, segment.corrupt, segment.closed

    def external_state(self, *, expected_physical=False):
        # Physical payloads, occupied retired slots, target rows and retained
        # results are outside PostgreSQL. Their presence alone is not a certificate.
        return {"slots": (self.expected_slots.copy() if expected_physical
                          else {key: self.payload(obj) for key, obj in self.objects.items()}),
                "retired": set(self.expected_retired if expected_physical else self.retired_slots),
                "parts": (self.expected_parts if expected_physical else self.parts).copy(),
                "generations": (self.expected_generated if expected_physical else self.generated).copy(),
                "rollups": self.rollups.copy(), "cached_results": self.cached_results.copy()}

    @staticmethod
    def physical_membership(store):
        # Empty backing containers hold no physical rows. Key *and* full row
        # (project, identity, generation and payload) are part of membership.
        return Counter((key, row) for key, rows in store.items() for row in rows)

    def physical_target_exact(self):
        return (self.physical_membership(self.parts) == self.physical_membership(self.expected_parts)
                and self.physical_membership(self.generated) == self.physical_membership(self.expected_generated))

    def external_matches(self, actual, expected):
        return all(self.physical_membership(actual[key]) == self.physical_membership(expected[key])
                   if key in ("parts", "generations") else actual[key] == expected[key]
                   for key in actual)

    def observe_recovery(self):
        if not self.metadata_frozen:
            return
        qualification = self.recovery["qualification"]
        expected = qualification.effects
        if expected is None:
            expected = self.external_state(expected_physical=True)
        exact = self.external_matches(self.external_state(), expected)
        # The negative controls retain only the old start-time or current
        # probe semantics. Normal recovery never resets the latch.
        if self.defect not in ("forget-preexisting-mismatch", "forget-frozen-mismatch"):
            qualification.observe(exact)

    def rollback_metadata(self, image, *, boundary_known, suffix_complete, effects_verified):
        assert not self.metadata_frozen
        # The trusted position and suffix are abstract *qualification inputs*,
        # not values derived from the promoted primary. Missing evidence stays
        # missing. Retaining pending effects is an environmental fact.
        current = self.checkpoint_metadata()
        effects = (self.external_state(expected_physical=self.defect != "snapshot-corrupt-recovery")
                   if effects_verified else None)
        if effects is not None and self.defect == "snapshot-slot-recovery":
            observed = self.external_state()
            effects["slots"] = observed["slots"]
            effects["retired"] = observed["retired"]
        qualification = RecoveryQualification(effects)
        if self.defect not in ("snapshot-corrupt-recovery", "snapshot-slot-recovery", "forget-preexisting-mismatch"):
            qualification.observe(self.external_matches(
                self.external_state(), self.external_state(expected_physical=True)))
        self.recovery = {
            "position": current.position if boundary_known else None,
            "suffix": current if suffix_complete else None,
            # Exact external reconciliation evidence is an independent fault
            # input, not synthesized from the promoted database or row counts.
            "qualification": qualification,
            "puts": {name: stream.pending for name, stream in self.streams.items()
                     if stream.pending is not None},
            "writes": self._writes_by_part.copy(), "put_outcomes": [], "write_outcomes": [],
        }
        self._install_metadata(image)
        self.metadata_frozen = True

    def recover_metadata(self):
        assert self.metadata_frozen
        recovery = self.recovery
        expected = recovery["position"]
        suffix = recovery["suffix"]
        drained = not recovery["puts"] and not recovery["writes"]
        qualification = recovery["qualification"]
        self.observe_recovery()
        effects = qualification.effects
        reconciled = (effects is not None and not qualification.uncertain
                      and self.external_matches(self.external_state(), effects))
        # Each negative control removes just one qualification predicate.
        boundary_known = expected is not None or self.defect == "infer-metadata-boundary"
        complete = suffix is not None or self.defect == "trust-rolled-back-image"
        drained = drained or self.defect == "ignore-recovery-drain"
        reconciled = reconciled or self.defect == "ignore-external-reconciliation"
        if not d.metadata_recovery_allowed(
                boundary_known, self.metadata_position,
                self.metadata_position if expected is None else expected,
                complete, drained, reconciled):
            return False
        if suffix is not None:
            self._install_metadata(suffix)
        # Terminal outcomes reconcile with the original authority, not with
        # a replay guessed from the surviving physical parts.
        for name, segment, landed in recovery["put_outcomes"]:
            stream = self.streams[name]
            stream.pending = None
            if segment.closed or not landed:
                stream.closing = True
        for write, landed in recovery["write_outcomes"]:
            self.release_write(write)
            if landed:
                self.touch(write.part.table, write.rows)
        for shard in self.epochs:
            self.epochs[shard] += 1
            unit = self.active.get(shard)
            if unit and unit.phase != "write":
                unit.phase = "read"
        self.metadata_frozen = False
        self.recovery = None
        if self.defect != "reuse-cache-after-metadata-recovery":
            self.cache_incarnation += 1
        self.metadata_position += 1
        return True

    def _privacy_allowed(self, project, pin=1, provenance_known=False):
        # No qualified historical remedy or verified compliant output exists
        # in this model. Conservatively restrict the whole affected project.
        return d.privacy_allowed(project in self.restrictions, pin,
                                 self.policies.get(project, 1), provenance_known, False)

    def _unit_privacy_allowed(self, unit):
        return not self.restrictions or all(self._privacy_allowed(project, policy)
                                            for project, policy in unit.policies.items())

    @metadata_operation
    def restrict_privacy(self, project):
        self.policies[project] = self.policies.get(project, 1) + 1
        self.restrictions.add(project)
        if self.defect == "privacy-no-invalidation":
            return True
        # Restriction and invalidation are one metadata transition. Include
        # prior aggregate keys, pending outputs and all existing base rows.
        self.revision += 1
        self.dirty.update(key for key in self.rollups if key[1] == project)
        self.touch_matching(Delete(project, None))
        return True

    def result_authority(self, project):
        return ResultAuthority(self.publication_revision.get(project, 0),
                               self.deletion_revision.get(project, 0),
                               self.cache_incarnation, self.range_revision.get(project, 0))

    def cache_result(self, project):
        if self.metadata_frozen or self.restore or not self._privacy_allowed(project):
            return False
        if self.defect != "cache-capture-over-unresolved" and self.project_write_pending(project):
            return False
        self.cached_results[project] = CachedResult(
            self.result_authority(project),
            tuple(row for row in self.visible("events") if row.project == project))
        return True

    def read_cached_result(self, project):
        if (self.metadata_frozen and self.defect != "metadata-cache-leak") or self.restore:
            return None
        if self.defect != "privacy-cache-leak" and not self._privacy_allowed(project):
            return None
        entry = self.cached_results.get(project)
        if entry is None:
            return None
        current = self.result_authority(project)
        publication = (current.publication if self.defect == "reuse-cache-after-publication"
                       else entry.authority.publication)
        deletion = (current.deletion if self.defect == "reuse-cache-after-deletion"
                    else entry.authority.deletion)
        if not d.cache_authority_current(publication, current.publication,
                                         deletion, current.deletion,
                                         entry.authority.recovery_incarnation, current.recovery_incarnation):
            return None
        revision = (current.dirty_range if self.defect == "reuse-cache-after-dirty-range"
                    else entry.authority.dirty_range)
        if not d.cache_range_current(revision, current.dirty_range, self.project_write_pending(project)):
            return None
        # Expiry and restrictions remain live predicates even with a current
        # authority tag; the tag does not authorize restricted bytes.
        if any(self.deleted(row) or row.record.ts < self.event_ttl_cut for row in entry.rows):
            return None
        return entry.rows

    def read_watermark(self, shard):
        if self.metadata_frozen or self.restore:
            return None
        return self.watermarks.get(shard)

    def read_ledger(self):
        if (self.metadata_frozen and self.defect != "metadata-consumer-leak") or self.restore:
            return None
        return deepcopy(self.ledger)

    def read_cached_rollup(self, bucket):
        if self.metadata_frozen or self.restore or not self._privacy_allowed(bucket[1]):
            return None
        if bucket in self.dirty or not self.mature(bucket):
            return None
        return self.rollups.get(bucket)

    def advance(self, minutes):
        self.now += minutes
        self.tokens = {key: at for key, at in self.tokens.items() if self.now - at < TOKEN_AGE}
        self.seen = {key: at for key, at in self.seen.items() if self.now - at < WEEK}
        if self.defect == "expire-batch-owner":
            self.owners = {key: owner for key, owner in self.owners.items() if key in self.seen}

    @metadata_operation
    def set_hard_cap(self, byte_limit):
        # Bounded one-organization, one-billing-period fixture. Configure
        # before accepting work; no billing-policy changes are modeled.
        assert not self.objects and not self.ledger and byte_limit >= 0
        self.hard_cap = byte_limit

    @metadata_operation
    def change_retention(self, days):
        self.retention = days

    def remove_part_row(self, unit_id, part):
        key = unit_id, part
        self.parts[key] = self.parts[key][:-1]
        self.observe_recovery()

    def replace_part_rows(self, unit_id, part, rows):
        # Fault injection only: no manifest, mark or effect evidence changes.
        key = unit_id, part
        if rows is None:
            self.parts.pop(key, None)
        else:
            self.parts[key] = tuple(rows)
        self.observe_recovery()

    def replace_slot_batches(self, key, batches):
        # Synthetic payload corruption; it never amends the append evidence
        # or assigns new slot/ordinal authority.
        self.objects[key] = replace(self.objects[key], batches=tuple(batches))
        self.observe_recovery()

    def token_eviction(self):
        self.tokens.clear()

    @metadata_operation
    def register(self, name, shard=0):
        assert name not in self.streams
        self.epochs.setdefault(shard, 1)
        self.watermarks.setdefault(shard, 0)
        self.streams[name] = Stream(shard, max(self.now, self.watermarks[shard]))

    @metadata_operation
    def begin_put(self, name, batches=(), *, corrupt=False, closed=False):
        if any(not self._privacy_allowed(batch.project) for batch in batches):
            return False
        stream = self.streams[name]
        assert stream.pending is None and not stream.closing
        for batch in batches:
            self.project_shards.setdefault(batch.project, stream.shard)
        stream.number += 1
        stream.pending = Segment(name, stream.number, self.now, batches, corrupt, closed)
        return stream.pending.key

    def settle_put(self, name, landed=True):
        self.observe_recovery()
        if self.metadata_frozen:
            segment = self.recovery["puts"].pop(name)
            if landed:
                self.objects[segment.key] = segment
                self.expected_slots[segment.key] = self.payload(segment)
                effects = self.recovery["qualification"].effects
                if effects is not None:
                    effects["slots"][segment.key] = self.expected_slots[segment.key]
            self.recovery["put_outcomes"].append((name, segment, landed))
            self.observe_recovery()
            return segment.key
        self.metadata_position += 1
        stream = self.streams[name]
        segment = stream.pending
        assert segment is not None
        if landed:
            self.objects[segment.key] = segment
            self.expected_slots[segment.key] = self.payload(segment)
        stream.pending = None
        if segment.closed or not landed:
            stream.closing = True
        return segment.key

    @metadata_operation
    def ack(self, key):
        if any(not self._privacy_allowed(batch.project) for batch in self.objects[key].batches):
            return False
        return () if self.defect == "omit-ack-input" else self.objects[key].batches

    @metadata_operation
    def close_stream(self, name):
        stream = self.streams[name]
        stream.closing = True
        if self.defect != "idle-means-ended":
            if not d.stream_can_end(stream.pending is not None, any(
                segment.done is None
                for segment in self.objects.values() if segment.stream == name
            )):
                return False
        stream.ended = True
        self.publish_watermark(stream.shard)
        return True

    @metadata_operation
    def discover(self, shard=0, newest_stream_first=False):
        # A listing is a snapshot. It cannot include a PUT that has not landed.
        found = self.discovery.setdefault(shard, {})
        names = sorted(self.streams, reverse=newest_stream_first)
        for name in names:
            stream = self.streams[name]
            if stream.shard != shard or stream.ended:
                continue
            for key, segment in self.objects.items():
                if segment.stream == name and not segment.claimed:
                    found[key] = segment

    @metadata_operation
    def claim(self, shard=0, limit=2, epoch=None):
        if epoch is not None and epoch != self.epochs[shard]:
            return None
        if shard in self.active or (self.restore and not self.installed):
            return None
        found = self.discovery.get(shard, {})
        segments = tuple(list(found.values())[:limit])
        if not segments:
            return None
        for segment in segments:
            del found[segment.key]
            segment.claimed = True
            segment.ordinal = self.next_ordinal
            self.next_ordinal += 1
        snapshot = self.loader_snapshot.get(shard, self.snapshot)
        self.last_pin[shard] = snapshot
        unit = Unit(shard, segments, snapshot,
                    self.retention - 1 if self.defect == "wrong-retention-pin" else self.retention)
        unit.policies = {batch.project: self.policies.get(batch.project, 1)
                         for obj in segments for batch in obj.batches}
        self.units[unit.id] = self.active[shard] = unit
        for version in range(1, snapshot + 1):
            self.frontiers.setdefault((shard, version), unit.id << INDEX_BITS)
        return unit

    @metadata_operation
    def refresh_snapshot(self, shard, version):
        previous = self.loader_snapshot.get(shard, 1)
        if self.defect != "downgrade-snapshot-pin":
            previous = max(previous, self.last_pin.get(shard, 1))
        if not d.snapshot_refresh_allowed(previous, version, self.snapshot):
            return False
        self.loader_snapshot[shard] = version
        return True

    @metadata_operation
    def publish(self, versions=1):
        self.snapshot += versions
        return self.snapshot

    @metadata_operation
    def lose_lease(self, shard=0, *, crash=False):
        self.epochs[shard] += 1
        unit = self.active.get(shard)
        if unit and unit.phase != "write":
            unit.phase = "read"
        if unit and crash:
            unit.crashes += 1
        return self.epochs[shard]

    @metadata_operation
    def read(self, shard, epoch):
        unit = self.active[shard]
        if epoch != self.epochs[shard]:
            return False
        assert unit.phase == "read"
        assert all(segment.key in self.objects for segment in unit.segments)
        unit.phase = "select"
        return True

    @metadata_operation
    def select(self, shard, epoch):
        unit = self.active[shard]
        if epoch != self.epochs[shard]:
            return False
        assert unit.phase == "select"
        for segment in unit.segments:
            if segment.corrupt:
                continue
            for position, batch in enumerate(segment.batches):
                key = batch.project, batch.id
                self.owners.setdefault(key, (segment.ordinal, position))
                self.seen[key] = self.now
        unit.phase = "parse"
        return True

    def deleted(self, row):
        return any(entry.matches(row) for entry in self.journal)

    @metadata_operation
    def prepare(self, shard, epoch):
        unit = self.active[shard]
        if epoch != self.epochs[shard]:
            return False
        if self.defect != "privacy-prepare" and not self._unit_privacy_allowed(unit):
            return False
        assert unit.phase == "parse"
        plan = defaultdict(list)
        snapshot = self.snapshot if self.defect == "repin-on-replay" else unit.snapshot
        position_in_unit = 0
        for segment in unit.segments:
            if segment.corrupt:
                self.quarantine.add(segment.key)
                continue
            index_in_segment = 0
            for position, batch in enumerate(segment.batches):
                owner = self.owners[batch.project, batch.id] == (segment.ordinal, position)
                for index, record in enumerate(batch.records):
                    seq = (segment.ordinal << INDEX_BITS) | index_in_segment
                    chunk = position_in_unit // self.chunk_size
                    index_in_segment += 1
                    position_in_unit += 1
                    if not owner:
                        continue
                    row = Row(seq, batch.project, batch.id, index, record, 1 if record.edge else snapshot)
                    if record.fault == "crash" and unit.crashes < 3:
                        self.lose_lease(shard, crash=True)
                        return False
                    if record.fault:
                        self.quarantine.add(seq)
                        continue
                    if not segment.flush - min(unit.retention, 90) * DAY <= record.ts <= segment.flush + DAY:
                        continue
                    if self.deleted(row):
                        continue
                    day = record.ts // DAY
                    plan[Part("logs", chunk, day)].append(row)
                    plan[Part("events", chunk, (day + 3) // 7)].append(row)
        ordered = sorted(plan, key=lambda part: (part.chunk, part.table != "logs", part.partition))
        unit.plan = {part: tuple(plan[part]) for part in ordered}
        unit.phase = "write"
        return True

    def wanted(self, unit, part):
        # Restore targets a fresh write incarnation. The manifest and original
        # charge persist. A journal match can be omitted from a rebuilt part.
        rows = unit.plan[part]
        if self.restore:
            return tuple(
                row for row in rows if not any(entry.matches(row) for entry in self.restore_journal)
                and row.record.ts >= self.restore_ttl[part.table]
            )
        return rows

    def base_membership(self, unit, group=None):
        # Scan all rows belonging to the unit, including unexpected partition
        # keys and rows in another unit's container bearing its ordinals.
        ordinals = {segment.ordinal for segment in unit.segments}
        expected = Counter(
            ((unit.id, part), row) for part in unit.plan
            if group is None or (part.table, part.chunk) == group
            for row in self.wanted(unit, part)
        )
        expected_ids = {row.seq for _, row in expected}
        actual = Counter(
            (key, row) for key, rows in self.parts.items() for row in rows
            if (key[0] == unit.id or row.seq >> INDEX_BITS in ordinals)
            and (group is None or (key[1].table, key[1].chunk) == group
                 or (key[1].table == group[0] and row.seq in expected_ids))
        )
        return actual, expected

    def exact_base_membership(self, unit, group=None):
        actual, expected = self.base_membership(unit, group)
        return actual == expected

    def groups(self, unit):
        return {(part.table, part.chunk) for part in unit.plan}

    def fenced(self, unit, epoch):
        predecessor_writes = self.defect != "no-predecessor-drain" and any(
            self.units[write.unit].shard == unit.shard and write.epoch != epoch
            for write in self.writes
        )
        return d.writer_fenced(epoch, self.epochs[unit.shard],
                               bool(self.restore) and not self.installed, predecessor_writes)

    @metadata_operation
    def inspect(self, unit_id, part, epoch):
        unit = self.units[unit_id]
        if self.fenced(unit, epoch) or unit.done or unit.phase != "write" or part not in unit.plan:
            return None
        key = PhysicalPart(self.incarnation, unit.id, part)
        if self.defect != "probe-unresolved-part" and not d.part_available(key in self._writes_by_part):
            return None
        bypass = self.defect == "privacy-unsafe-replay" or (
            self.defect == "privacy-unsafe-replay-admission" and self._metadata_depth > 1)
        if not bypass and not self._unit_privacy_allowed(unit):
            return None
        actual, expected = self.base_membership(unit, (part.table, part.chunk))
        if actual - expected and self.defect != "inspect-enumerated-part-only":
            return None
        rows = self.parts.get((unit.id, part), ())
        wanted = self.wanted(unit, part)
        if rows == wanted or (rows and self.defect == "any-row-is-part"):
            return None
        present = set(rows)
        return WriteTicket(epoch, unit.id, part, self.incarnation, tuple(row for row in wanted if row not in present))

    @metadata_operation
    def submit(self, write: WriteTicket):
        unit = self.units[write.unit]
        if (self.defect not in ("privacy-stale-admission", "privacy-unsafe-replay", "privacy-unsafe-replay-admission")
                and not self._unit_privacy_allowed(unit)):
            return False
        checked_epoch = self.epochs[unit.shard] if self.defect == "no-admission-epoch-fence" else write.epoch
        if self.defect != "no-admission-fence" and (
            self.fenced(unit, checked_epoch) or unit.done or write.incarnation != self.incarnation
        ):
            return False
        key = self.physical_part(write)
        overlapping = key in self._writes_by_part
        if self.defect != "admit-unresolved-part" and not d.part_available(overlapping):
            return False
        if (self.defect != "no-admission-fence"
                and not (self.defect == "admit-unresolved-part" and overlapping)
                and not (self.defect == "privacy-stale-admission" and not self._unit_privacy_allowed(unit))
                and self.inspect(unit.id, write.part, checked_epoch) != write._replace(epoch=checked_epoch)):
            return False
        # Admission and dirty intent share a linearization point. A rebuild
        # must not clear these ranges while the external write is unresolved.
        intent_rows = write.rows
        if self.defect == "late-dirty-intent":
            intent_rows = tuple(row for row in write.rows
                                if not self.mature(self.bucket(write.part.table, row)))
        self.touch(write.part.table, intent_rows)
        identity = self.next_attempt_id
        if self.defect == "reuse-attempt-id" and identity > 1:
            identity -= 1
        self.next_attempt_id += 1
        attempt = Attempt(identity, *write)
        self._writes_by_part[key] = attempt
        return attempt

    def settle_write(self, receipt: Attempt, landed=True):
        # The physical part is an exclusion scope, not terminal authority.
        # Match the exact admitted attempt, even in a frozen interval when
        # the installed metadata image can contain older admissions.
        self.observe_recovery()
        outstanding = self.recovery["writes"] if self.metadata_frozen else self._writes_by_part
        key = self.physical_part(receipt)
        if self.defect == "terminal-cross-incarnation":
            key = PhysicalPart(self.incarnation, receipt.unit, receipt.part)
        write = outstanding.get(key)
        if write is None:
            return landed if self.defect == "accept-duplicate-receipt" else None
        if not d.terminal_receipt_current(
                receipt.attempt_id, write.attempt_id, receipt.ticket == write.ticket):
            if not ((self.defect in ("terminal-by-ticket", "terminal-by-ticket-events")
                     and receipt.ticket == write.ticket)
                    or (self.defect == "terminal-by-ticket-frozen" and self.metadata_frozen
                        and receipt.ticket == write.ticket)
                    or (self.defect == "terminal-cross-incarnation" and receipt.incarnation != write.incarnation)
                    or (self.defect == "terminal-by-id" and receipt.attempt_id == write.attempt_id)):
                return None
        if self.metadata_frozen:
            del outstanding[key]
            self.recovery["write_outcomes"].append((write, landed))
        else:
            self.release_write(write)
            self.metadata_position += 1
        token = write.ticket.token
        if landed and (token not in self.tokens or self.defect == "ignore-dedup-token"):
            key = write.unit, write.part
            current = self.parts.get(key, ())
            self.parts[key] = tuple(sorted(current + write.rows))
            # Repair may resend an identity missing from a partial part. The
            # authoritative expected effect is one copy, never an extra one.
            self.expected_parts[key] = tuple(sorted(set(self.expected_parts.get(key, ())) | set(write.rows)))
            if self.metadata_frozen and self.recovery["qualification"].effects is not None:
                expected = self.recovery["qualification"].effects["parts"]
                if self.defect == "snapshot-corrupt-recovery":
                    expected[key] = tuple(sorted(expected.get(key, ()) + write.rows))
                else:
                    expected[key] = self.expected_parts[key]
            self.tokens[token] = self.now
            if not self.metadata_frozen:
                self.touch(write.part.table, write.rows)
        self.observe_recovery()
        return landed

    @metadata_operation
    def mark(self, unit_id, group, epoch):
        unit = self.units[unit_id]
        if self.fenced(unit, epoch) or unit.done or not self._unit_privacy_allowed(unit):
            return False
        if group not in self.groups(unit) or any(
                w.unit == unit.id and (w.part.table, w.part.chunk) == group for w in self.writes):
            return False
        if self.defect in ("enumerated-base-mark", "any-row-is-part"):
            for part in unit.plan:
                if (part.table, part.chunk) != group:
                    continue
                rows = self.parts.get((unit.id, part), ())
                wanted = self.wanted(unit, part)
                if Counter(rows) != Counter(wanted) and not (rows and self.defect == "any-row-is-part"):
                    return False
        else:
            actual, expected = self.base_membership(unit, group)
            if self.defect == "set-base-mark":
                if set(actual) != set(expected):
                    return False
            elif actual != expected:
                return False
        unit.marks.add(group)
        return True

    @metadata_operation
    def finish(self, unit_id, epoch, *, commit=True):
        unit = self.units[unit_id]
        if not self._unit_privacy_allowed(unit):
            return False
        if not d.finish_allowed(
            self.fenced(unit, epoch), unit.done, unit.phase == "write",
            any(write.unit == unit.id for write in self.writes),
            unit.marks == self.groups(unit)
        ):
            return False
        if self.defect not in ("marks-only-base-finish", "any-row-is-part", "keep-restore-marks") and not self.exact_base_membership(unit):
            return False
        if not commit and self.defect != "partial-finish-on-abort":
            return False
        already_billed = unit.billed and self.defect != "rebill-on-restore"
        if d.first_charge(already_billed, False):
            charges = defaultdict(Counter)
            remaining = None if self.hard_cap is None else self.hard_cap - sum(
                sum(amounts.values()) for amounts in self.ledger.values())
            # Order within a finish by original identity, not partition.
            # The fixture checks the invoice ceiling, not a production
            # allocation policy across competing organizations or periods.
            rows = sorted(row for part, rows in unit.plan.items() if part.table == "logs" for row in rows)
            for row in rows:
                if d.first_charge(already_billed, self.deleted(row) and self.defect != "bill-skipped"):
                    amount = row.record.size
                    if remaining is not None and self.defect != "ignore-hard-cap":
                        amount = d.capped_charge(amount, remaining)
                        remaining -= amount
                    if amount:
                        charges[row.seq >> INDEX_BITS, row.project][row.batch] += amount
            for key, amounts in charges.items():
                if key in self.ledger:
                    self.ledger[key].update(amounts)
                else:
                    self.ledger[key] = amounts
            unit.billed = True
        if not commit:
            return False
        for segment in unit.segments:
            if segment.done is None:
                segment.done = self.now
            self.streams[segment.stream].loaded = max(
                self.streams[segment.stream].loaded, segment.flush
            )
        unit.done = True
        del self.active[unit.shard]
        self.publish_watermark(unit.shard)
        if self.restore:
            self.activate_replay()
        return True

    @metadata_operation
    def publish_watermark(self, shard):
        bounds = [s.loaded for s in self.streams.values() if s.shard == shard and not s.ended]
        self.watermarks[shard] = d.watermark_after(
            self.watermarks[shard], min(bounds, default=0), bool(bounds), bool(self.restore)
        )

    @metadata_operation
    def janitor(self):
        if self.restore:
            return
        for key, segment in tuple(self.objects.items()):
            if segment.done is not None and self.now - segment.done >= WEEK and key not in self.quarantine:
                del self.objects[key]
                self.retired_slots.add(key)
                self.expected_slots.pop(key)
                self.expected_retired.add(key)

    @metadata_operation
    def delete(self, project, actor=None):
        entry = Delete(project, actor)
        self.journal.add(entry)
        self.deletion_revision[project] = self.deletion_revision.get(project, 0) + 1
        self.touch_matching(entry)

    def touch_matching(self, entry):
        for (unit_id, part), rows in self.parts.items():
            self.touch(part.table, (row for row in rows if entry.matches(row)), visibility_commit=True)
        for rows in self.generated.values():
            self.touch("events", (row for row in rows if entry.matches(row)), visibility_commit=True)

    @metadata_operation
    def purge(self, project, actor=None):
        entry = Delete(project, actor)
        assert entry in self.journal
        if self.active or self.writes or self.restore or any(g.pending for g in self.generations.values()):
            return False
        for store in (self.parts, self.generated, self.expected_parts, self.expected_generated):
            for key, rows in store.items():
                if (self.defect == "retain-hidden-purged-copy" and store is self.parts
                        and key not in self.expected_parts):
                    continue
                store[key] = tuple(row for row in rows if not entry.matches(row))
        return True

    @metadata_operation
    def expire_logs(self, before):
        if self.defect == "ignore-log-expiry":
            return
        previous = self.log_ttl_cut
        self.log_ttl_cut = max(previous, before)
        if self.defect == "reselect-expired-input":
            for job in self.generations.values():
                if job.pending:
                    job.chunks = {day: tuple(row for row in rows if row.record.ts >= before)
                                  for day, rows in job.chunks.items()}
        for (unit_id, part), rows in self.parts.items():
            if part.table == "logs":
                # The TTL floor changes visibility even for an unfinished
                # unit. Keep its physical manifest intact until it settles,
                # but invalidate every logically expired visible bucket now.
                expired = tuple(row for row in rows if previous <= row.record.ts < self.log_ttl_cut)
                if self.units[unit_id].done or self.defect != "expire-only-finished":
                    self.touch("logs", expired)
                if self.units[unit_id].done:
                    self.parts[unit_id, part] = tuple(
                        row for row in rows if row.record.ts >= self.log_ttl_cut
                    )

        for (unit_id, part), rows in self.expected_parts.items():
            if part.table == "logs" and self.units[unit_id].done:
                self.expected_parts[unit_id, part] = tuple(
                    row for row in rows if row.record.ts >= self.log_ttl_cut)

    @metadata_operation
    def expire_events(self, before):
        if self.defect == "ignore-event-expiry":
            return
        previous = self.event_ttl_cut
        self.event_ttl_cut = max(previous, before)
        # Logical expiry includes admitted unfinished base writes and
        # published replacement rows. Preserve pending membership for probes.
        for store in (self.parts, self.generated):
            for key, rows in store.items():
                if store is self.parts:
                    uid, part = key
                    if part.table != "events":
                        continue
                    settled = self.units[uid].done
                else:
                    settled = not self.generations[key[0]].pending
                if settled or self.defect != "expire-only-finished-events":
                    self.touch("events", (row for row in rows if previous <= row.record.ts < self.event_ttl_cut))
                if settled:
                    store[key] = tuple(row for row in rows if row.record.ts >= self.event_ttl_cut)
        for store in (self.expected_parts, self.expected_generated):
            for key, rows in store.items():
                if store is self.expected_parts:
                    uid, part = key
                    settled = part.table == "events" and self.units[uid].done
                else:
                    settled = not self.generations[key[0]].pending
                if settled:
                    store[key] = tuple(row for row in rows if row.record.ts >= self.event_ttl_cut)

    @metadata_operation
    def begin_generation(self, project, shard, version, start):
        frontier = self.frontiers.get((shard, version))
        active = self.active.get(shard)
        if not frontier or self.restore or not self._privacy_allowed(project):
            return None
        if active and active.id << INDEX_BITS < frontier:
            return None
        if any(g.project == project and (g.pending or g.version >= version)
               for g in self.generations.values()):
            return None
        generation = len(self.generations) + 1
        chunks = defaultdict(list)
        for row in self.visible("logs"):
            if d.generation_member(row.project == project, row.record.template == 1,
                                   not d.known_hosted_origin(row.record.edge,
                                       row.record.provenance_known or self.defect == "select-unknown-origin"),
                                   row.record.ts, start, row.seq, frontier):
                chunks[row.record.ts // DAY].append(
                    row._replace(version=version, generation=generation)
                )
        self.generations[generation] = Generation(
            project, version, start, frontier, {day: tuple(rows) for day, rows in chunks.items()},
            policy=self.policies.get(project, 1)
        )
        return generation

    @metadata_operation
    def fill_generation(self, generation, day):
        job = self.generations[generation]
        assert job.pending and not self.restore
        if self.defect != "privacy-unsafe-generation" and not self._privacy_allowed(job.project, job.policy):
            return False
        if day in job.marks:
            return False
        key = generation, day
        previous = self.generated.get(key, ()) if self.defect == "append-backfill-retry" else ()
        expected = tuple(row for row in job.chunks[day] if not self.deleted(row) and row.record.ts >= self.event_ttl_cut)
        self.expected_generated[key] = expected
        self.generated[key] = previous + expected
        return True

    @metadata_operation
    def mark_generation(self, generation, day):
        job = self.generations[generation]
        assert job.pending and not self.restore
        if not self._privacy_allowed(job.project, job.policy):
            return False
        exists = self.generated.get((generation, day), ())
        if day not in job.chunks or (generation, day) not in self.generated:
            return False
        wanted = tuple(row for row in job.chunks[day] if not self.deleted(row) and row.record.ts >= self.event_ttl_cut)
        if self.defect == "subset-generation-mark":
            if not set(wanted) <= set(exists):
                return False
        elif Counter(exists) != Counter(wanted):
            return False
        job.marks.add(day)
        # Preserve the journal-adjusted expectation at verification time.
        # A later deletion hides a row immediately but physical purge is
        # fenced while any generation is pending.
        job.marked_rows[day] = wanted
        return True

    def replace_generation_rows(self, generation, day, rows):
        # Explicit fault injection, analogous to remove_part_row: pending
        # hidden storage may be damaged before mark or before publication,
        # including in a partition outside the pinned plan. None removes
        # the physical chunk; an empty tuple represents a settled empty fill.
        if not self.metadata_frozen:
            assert self.generations[generation].pending and not self.restore
        if rows is None:
            self.generated.pop((generation, day), None)
        else:
            self.generated[generation, day] = tuple(rows)
        self.observe_recovery()

    @metadata_operation
    def cutover(self, generation):
        job = self.generations[generation]
        if self.defect != "privacy-old-cutover" and not self._privacy_allowed(job.project, job.policy):
            return False
        if not d.cutover_allowed(bool(self.restore), job.pending, job.marks == job.chunks.keys()):
            return False
        # Marks prove past per-day probes, not current target membership.
        # Read every physical chunk, including unexpected days, without
        # filtering by the live journal or the visibility projection.
        if self.defect != "marks-only-generation-cutover":
            actual = {day: Counter(rows) for (gen, day), rows in self.generated.items()
                      if gen == generation}
            expected = {day: Counter(rows) for day, rows in job.marked_rows.items()}
            if self.defect == "set-generation-cutover":
                actual = {day: set(rows) for day, rows in actual.items()}
                expected = {day: set(rows) for day, rows in expected.items()}
            if expected.keys() != job.chunks.keys() or actual != expected:
                return False
        if self.defect != "clean-cutover":
            rewritten = {row.seq for row in chain.from_iterable(job.chunks.values())}
            self.touch("events", (row for row in self.visible("events") if row.seq in rewritten), visibility_commit=True)
            self.touch("events", chain.from_iterable(job.chunks.values()), visibility_commit=True)
        job.pending = False
        self.publication_revision[job.project] = self.publication_revision.get(job.project, 0) + 1
        return True

    def visible(self, table):
        if self.metadata_frozen and self.defect != "metadata-visible":
            return []
        if not d.read_allowed(bool(self.restore) and self.defect != "open-restore", False):
            return []
        rows = [
            row for (_, part), values in self.parts.items() if part.table == table for row in values
            if table != "logs" or d.source_live(row.record.ts, self.log_ttl_cut)
        ]
        if table == "events" and self.generations:
            replacement = {}
            for gen, job in self.generations.items():
                if job.pending:
                    continue
                for planned in job.chunks.values():
                    for row in planned:
                        replacement[row.seq] = gen
                rows.extend(row for (stored_gen, _), values in self.generated.items()
                            if stored_gen == gen for row in values)
            rows = [row for row in rows if d.generation_visible(row.generation, replacement.get(row.seq, 0))]
            if self.defect == "show-pending-generation":
                rows.extend(row for (gen, _), values in self.generated.items()
                            if self.generations[gen].pending for row in values)
            if self.defect == "supersede-by-time":
                rows = [
                    row for row in rows
                    if row.record.edge or not any(
                        not job.pending and job.project == row.project and row.record.template == 1
                        and row.version < job.version and row.record.ts >= job.start
                        for job in self.generations.values()
                    )
                ]
        if table == "events":
            rows = [row for row in rows if d.source_live(row.record.ts, self.event_ttl_cut)]
        if self.defect != "delete-only-physical":
            rows = [row for row in rows if d.read_allowed(False, self.deleted(row))]
        if self.restrictions and self.defect != "privacy-visible":
            rows = [row for row in rows if self._privacy_allowed(
                row.project, provenance_known=row.record.provenance_known)]
        if table == "events" and self.defect == "change-event-payload":
            rows = [row._replace(record=row.record._replace(size=row.record.size + 1)) for row in rows]
        return rows

    @staticmethod
    def bucket(table, row):
        # This fixture assigns a different event type to each parser version.
        dimension = row.record.template if table == "logs" else (row.record.template, row.version)
        return table, row.project, dimension, row.record.ts

    def advance_range_revision(self, projects):
        if self.restore:
            return
        for project in projects:
            self.range_revision[project] = self.range_revision.get(project, 0) + 1

    def touch(self, table, rows, *, visibility_commit=False):
        projects = set()
        for row in rows:
            self.dirty.add(self.bucket(table, row))
            self.revision += 1
            projects.add(row.project)
        # The composite key contains separate publication, deletion and
        # recovery authority. Their atomic dirty intent is covered by those
        # dimensions; ordinary admission, settlement, expiry and rebuild
        # advance this project-wide range history, even if already dirty.
        if not visibility_commit:
            self.advance_range_revision(projects)

    def mature(self, key):
        return key[-1] + (30 if self.defect == "late-rollup-maturity" else 3) < self.watermarks[self.project_shards[key[1]]]

    def read_rollups(self):
        if self.metadata_frozen or self.restore:
            return None
        ready = {key for key in self.dirty if self.mature(key)}
        if not ready:
            return None
        result = dict.fromkeys(ready)
        for table in ("logs", "events"):
            for row in self.visible(table):
                key = self.bucket(table, row)
                if key not in result:
                    continue
                count, size, actors = result[key] or (0, 0, frozenset())
                result[key] = (
                    count + 1,
                    size + (row.record.size if table == "logs" else 0),
                    actors | {row.record.actor} if table == "events" else actors,
                )
        return self.revision, result

    @metadata_operation
    def install_rollups(self, packet):
        version = packet[0] if packet else 0
        writes_pending = bool(packet) and any(
            self.bucket(write.part.table, row) in packet[1]
            for write in self.writes for row in write.rows
        )
        if not d.rollup_install_allowed(
            bool(self.restore), bool(packet),
            self.revision if self.defect == "stale-rollup" else version, self.revision,
            writes_pending and self.defect != "install-with-unsettled-write"
        ):
            return False
        _, result = packet
        for key, value in result.items():
            if value is None:
                self.rollups.pop(key, None)
            else:
                self.rollups[key] = value
        self.dirty.difference_update(result)
        self.advance_range_revision({key[1] for key in result})
        return True

    def backup(self):
        cuts = {shard: self.active[shard].id if shard in self.active else self.next_ordinal
                for shard in self.epochs}
        return Backup(cuts, self.parts.copy(), self.expected_parts.copy())

    def replace_backup_part_rows(self, backup, unit_id, part, rows):
        # Synthetic corruption/repair of backup storage, not its trusted
        # membership evidence. Exercises retained-prefix qualification.
        key = unit_id, part
        if rows is None:
            backup.parts.pop(key, None)
        else:
            backup.parts[key] = tuple(rows)

    @metadata_operation
    def begin_restore(self, backup):
        assert not self.restore
        self.restore = backup
        self.installed = self.restored_generations = False
        self.revision += 1
        for shard in self.epochs:
            self.lose_lease(shard)

    @metadata_operation
    def install_restore(self):
        if self.writes or self.installed:
            return False
        rewind = [unit for unit in self.units.values()
                  if unit.id >= self.restore.cuts.get(unit.shard, 0)]
        # This fixture requires the replay's original source evidence. It
        # has no qualified alternative when a required source has retired.
        if any(obj.key not in self.objects for unit in rewind for obj in unit.segments):
            return False
        # Old backup membership must itself be certified by the original
        # committed effects. Validate the retained prefix before filtering
        # any journal-hidden rows or installing a replacement target.
        if any(key[0] not in self.units for key in self.restore.parts):
            return False
        def prefix(store):
            return {key: rows for key, rows in store.items()
                    if key[0] < self.restore.cuts.get(self.units[key[0]].shard, 0)}
        if self.defect != "trust-corrupt-backup" and (
                self.physical_membership(prefix(self.restore.parts))
                != self.physical_membership(prefix(self.restore.expected_parts))):
            return False
        self.incarnation += 1
        self.restore_journal = frozenset(self.journal)
        self.restore_ttl = {"logs": self.log_ttl_cut, "events": self.event_ttl_cut}

        def retained(key, rows):
            return tuple(row for row in rows if not self.deleted(row) and self._privacy_allowed(row.project)
                         and row.record.ts >= self.restore_ttl[key[1].table])

        self.parts = {
            key: retained(key, rows)
            for key, rows in self.restore.parts.items()
            if key[0] < self.restore.cuts.get(self.units[key[0]].shard, 0)
        }
        self.expected_parts = {
            key: retained(key, rows)
            for key, rows in prefix(self.restore.expected_parts).items()
        }
        self.generated = {}
        self.expected_generated = {}
        for unit in rewind:
            unit.done = False
            if self.defect != "keep-restore-marks":
                unit.marks.clear()
        for job in self.generations.values():
            if job.pending:
                job.marks.clear()
                job.marked_rows.clear()
        self.active.clear()
        self.installed = True
        self.activate_replay()
        return True

    def activate_replay(self):
        for unit in self.units.values():
            if not unit.done:
                self.active.setdefault(unit.shard, unit)

    @metadata_operation
    def restore_generations(self):
        assert self.installed and not self.active
        if self.defect != "privacy-restore-generation" and any(
                not self._privacy_allowed(job.project, job.policy) for job in self.generations.values()):
            return False
        for gen, job in self.generations.items():
            if not job.pending:
                for day, rows in job.chunks.items():
                    expected = tuple(row for row in rows if not self.deleted(row) and row.record.ts >= self.event_ttl_cut)
                    self.expected_generated[gen, day] = expected
                    if self.defect != "forget-restore-generation":
                        self.generated[gen, day] = expected
        self.restored_generations = True
        return True

    @metadata_operation
    def reopen(self):
        if not (self.installed and not self.active and self.restored_generations):
            return False
        if self.defect not in ("forget-restore-generation", "trust-corrupt-backup", "unchecked-restore-reopen", "keep-restore-marks") and not self.physical_target_exact():
            return False
        self.restore = None
        self.installed = False
        if self.defect != "reuse-cache-after-restore":
            self.cache_incarnation += 1
        self.revision += 1
        self.dirty.update(self.rollups)
        for (unit_id, part), rows in self.parts.items():
            self.touch(part.table, rows, visibility_commit=True)
        for rows in self.generated.values():
            self.touch("events", rows, visibility_commit=True)
        for shard in self.epochs:
            self.publish_watermark(shard)
        return True
