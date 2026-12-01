"""Independent action journal and expectations, not a second storage engine."""
from collections import Counter, defaultdict
from dataclasses import dataclass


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


class Oracle:
    def __init__(self):
        self.now = 100 * MINUTES_PER_DAY
        self.snapshot = 1
        self.retention = 30
        self.loader_snapshot = {}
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
        self.project_shards = {}
        self.first_copy = set()
        self.accepted = set()
        self.candidates = {}
        self.finished = {}
        self.corrupt_inputs = set()
        self.bad_records = set()
        self.ledger = {}
        self.watermarks = {}
        self.journal = set()
        self.pending_corrections = {}
        self.expired_pins = defaultdict(set)
        self.corrections = {}
        self.frontiers = {}
        self.log_ttl_cut = 0
        self.restoring = False
        self.observed = 0
        self.coverage = set()
        self.filled_chunks = set()
        self.marked_chunks = set()

    def hidden(self, project, record):
        return (project, None) in self.journal or (project, record.actor) in self.journal

    def publish_watermark(self, shard):
        if self.restoring:
            return
        bounds = [loaded for stream, loaded in self.stream_loaded.items()
                  if self.stream_shards[stream] == shard and stream not in self.closed_streams]
        if bounds:
            self.watermarks[shard] = max(self.watermarks[shard], min(bounds))

    def observe(self, action, args, kwargs, result):
        # Only action inputs and success receipts cross this boundary. A claim
        # receipt is checked against independently assigned ordinals and pins;
        # the oracle never uses a model-owned manifest, membership, clock,
        # snapshot, owner index, or TTL floor to compute expected rows.
        if action == "advance":
            self.now += args[0]
        elif action == "change_retention":
            self.retention = args[0]
        elif action == "publish":
            self.snapshot += args[0] if args else kwargs.get("versions", 1)
            require(result == self.snapshot, 2, "incorrect published snapshot")
        elif action == "refresh_snapshot":
            shard, version = args
            self.loader_snapshot[shard] = version
        elif action == "register":
            name = args[0]
            shard = args[1] if len(args) > 1 else kwargs.get("shard", 0)
            self.stream_shards[name] = shard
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
            require(result.snapshot == version and result.retention == self.retention,
                    1, "incorrect claim policy pin")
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
        elif action == "finish" and result:
            unit_id = args[0]
            if unit_id not in self.finished:
                if self.pending_corrections:
                    self.coverage.add("live-finish-while-generation-pending")
                self.finished[unit_id] = self.candidates[unit_id]
                for seq, project, batch, _, record, _ in self.finished[unit_id]:
                    if not self.hidden(project, record):
                        key = seq // ORDINAL_STRIDE, project
                        self.ledger.setdefault(key, Counter())[batch] += record.size
            for key in self.unit_segments[unit_id]:
                segment = self.landed[key]
                self.segment_done.setdefault(key, self.now)
                self.stream_loaded[key[0]] = max(self.stream_loaded[key[0]], segment.flush)
                self.publish_watermark(segment.shard)
        elif action == "delete":
            project, *actor = args
            entry = (project, actor[0] if actor else kwargs.get("actor"))
            self.journal.add(entry)
            pinned = set().union(*(identities for _, identities in self.pending_corrections.values()))
            if any(seq in pinned and row_project == project
                   and (entry[1] is None or record.actor == entry[1])
                   for rows in self.finished.values()
                   for seq, row_project, _, _, record, _ in rows):
                self.coverage.add("delete-pinned-generation-input")
        elif action == "expire_logs":
            previous = self.log_ttl_cut
            self.log_ttl_cut = max(previous, args[0])
            newly_expired = {
                seq for rows in self.finished.values()
                for seq, project, _, _, record, _ in rows
                if previous <= record.ts < self.log_ttl_cut and not self.hidden(project, record)
            }
            if newly_expired:
                self.coverage.add("committed-log-expiry")
            for generation, (_, identities) in self.pending_corrections.items():
                if newly_expired & identities:
                    self.expired_pins[generation].update(newly_expired & identities)
                    self.coverage.add("pinned-input-expires-while-pending")
                    self.coverage.add("pinned-expiry-after-fill" if any(
                        gen == generation for gen, _ in self.filled_chunks
                    ) else "pinned-expiry-before-first-fill")
                    if any(gen == generation for gen, _ in self.marked_chunks):
                        self.coverage.add("pinned-expiry-after-mark")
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
                    and record.ts >= lower_bound and seq < frontier
                    and not self.hidden(project, record))
            }
            if any(start <= record.ts < self.log_ttl_cut and seq < frontier
                   and row_project == project and record.template == 1 and not record.edge
                   and not self.hidden(project, record)
                   for rows in self.finished.values()
                   for seq, row_project, _, _, record, _ in rows):
                self.coverage.add("expired-before-generation-open")
            if identities:
                self.coverage.add("nonempty-generation")
            if identities & self.corrections.keys():
                self.coverage.add("successive-correction-of-same-record")
            self.pending_corrections[result] = version, identities
        elif action == "fill_generation" and result:
            chunk = tuple(args)
            if chunk in self.filled_chunks:
                self.coverage.add("generation-chunk-refilled")
            self.filled_chunks.add(chunk)
        elif action == "mark_generation" and result:
            self.marked_chunks.add(tuple(args))
        elif action == "cutover" and result:
            version, identities = self.pending_corrections.pop(args[0])
            expired = self.expired_pins.pop(args[0], set())
            if any(seq in expired and not self.hidden(project, record)
                   for rows in self.finished.values()
                   for seq, project, _, _, record, _ in rows):
                self.coverage.add("expired-pinned-input-published")
            for seq in identities:
                self.corrections[seq] = version, args[0]
        elif action == "begin_restore":
            if self.pending_corrections:
                self.coverage.add("restore-with-pending-generation")
            self.restoring = True
        elif action == "reopen" and result:
            self.restoring = False
            for shard in self.watermarks:
                self.publish_watermark(shard)

    def check(self, m, *, settled=False):
        self.observed += 1
        logs = m.visible("logs")
        events = m.visible("events")

        for row in (*logs, *events):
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
                expected = candidates.get(row.seq)
                require(expected is not None and expected[:4] == (
                    row.project, row.batch, row.index, row.record),
                    2, f"unexpected or changed visible event payload {row.seq}")
                require((row.version, row.generation) == self.corrections.get(row.seq, (expected[4], 0)),
                        2, f"incorrect visible event version or generation {row.seq}")

            for rows in self.finished.values():
                for seq, project, _, _, record, _ in rows:
                    if self.hidden(project, record):
                        continue
                    if record.ts >= self.log_ttl_cut:
                        require(seq in log_by_seq, 1, f"missing committed log {seq}")
                    require(seq in event_by_seq, 2, f"missing committed event {seq}")

        require(m.frontiers == self.frontiers, 2, "incorrect snapshot frontier")
        require(m.ledger == self.ledger, 3, "meter differs from first eligible finish")
        require(m.objects.keys() == self.landed.keys() - self.retired, 1,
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
        if settled:
            require(not self.restoring and not m.restore and not m.active and not m.writes, 1, "work did not settle")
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
                if record.ts >= self.log_ttl_cut and not self.hidden(project, record)
            }
            require(log_ids == expected, 1, "unexpected logs after drain")
            expected_events = {
                (project, batch, idx)
                for rows in self.finished.values()
                for _, project, batch, idx, record, _ in rows if not self.hidden(project, record)
            }
            require(event_ids == expected_events, 2, "unexpected events after drain")
            require(not self.pending_corrections and not any(g.pending for g in m.generations.values()),
                    2, "unfinished generation")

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
