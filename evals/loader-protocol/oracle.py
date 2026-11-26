"""Independent expectations from admitted inputs and transaction boundaries."""
from collections import Counter, defaultdict

from model import DAY


class Violation(Exception):
    def __init__(self, invariant, detail):
        self.invariant = invariant
        super().__init__(f"I{invariant} {detail}")


def require(ok, invariant, detail):
    if not ok:
        raise Violation(invariant, detail)


class Oracle:
    def __init__(self):
        self.first_copy = set()
        self.accepted = set()
        self.candidates = {}
        self.finished = {}
        self.ledger = {}
        self.watermarks = {}
        self.journal = set()
        self.pending_corrections = {}
        self.corrections = {}
        self.frontiers = {}
        self.log_ttl_cut = 0
        self.observed = 0

    def hidden(self, project, record):
        return (project, None) in self.journal or (project, record.actor) in self.journal

    def observe(self, m, action, args, result):
        if action == "ack":
            for batch in result:
                self.accepted.add((batch.project, batch.id))
        elif action == "claim" and result:
            unit = result
            version = m.loader_snapshot.get(unit.shard, m.snapshot)
            for v in range(1, version + 1):
                self.frontiers.setdefault((unit.shard, v), unit.id * 16777216)
            expected = []
            for segment in unit.segments:
                if segment.corrupt:
                    continue
                offset = 0
                for batch in segment.batches:
                    identity = batch.project, batch.id
                    if identity not in self.first_copy:
                        self.first_copy.add(identity)
                        for index, record in enumerate(batch.records):
                            age = segment.flush - record.ts
                            if not record.fault and -DAY <= age <= min(m.retention, 90) * DAY:
                                seq = segment.ordinal * 16777216 + offset + index
                                expected.append((seq, batch.project, batch.id, index,
                                                 record, 1 if record.edge else version))
                    offset += len(batch.records)
            self.candidates[unit.id] = expected
        elif action == "finish" and result:
            unit_id = args[0]
            if unit_id not in self.finished:
                self.finished[unit_id] = self.candidates[unit_id]
                for seq, project, batch, _, record, _ in self.finished[unit_id]:
                    if not self.hidden(project, record):
                        key = seq // 16777216, project
                        self.ledger.setdefault(key, Counter())[batch] += record.size
        elif action == "delete":
            project, *actor = args
            self.journal.add((project, actor[0] if actor else None))
        elif action == "expire_logs":
            self.log_ttl_cut = max(self.log_ttl_cut, args[0])
        elif action == "begin_generation" and result is not None:
            project, shard, version, start = args
            frontier = self.frontiers[shard, version]
            lower_bound = max(start, self.log_ttl_cut)
            identities = {
                seq
                for rows in self.finished.values()
                for seq, row_project, _, _, record, _ in rows
                if (row_project == project and record.template == 1 and not record.edge
                    and record.ts >= lower_bound and seq < frontier
                    and not self.hidden(project, record))
            }
            self.pending_corrections[result] = version, identities
        elif action == "cutover" and result:
            version, identities = self.pending_corrections.pop(args[0])
            for seq in identities:
                self.corrections[seq] = version

    def check(self, m, *, settled=False):
        self.observed += 1
        logs = m.visible("logs")
        events = m.visible("events")

        for row in (*logs, *events):
            require(not self.hidden(row.project, row.record), 6, f"deleted row visible {row.logical_id}")
        require(not m.restore or not (logs or events), 6, "restore exposed a partial target")

        log_ids = {row.logical_id for row in logs}
        log_by_seq = {row.seq: row for row in logs}
        require(len(logs) == len(log_ids) == len(log_by_seq), 1, "duplicate log record")
        event_by_seq = {row.seq: row for row in events}
        event_ids = {row.logical_id for row in events}
        require(len(events) == len(event_by_seq) == len(event_ids), 2, "duplicate visible event")

        if not m.restore:
            eligible = self.finished.values()
            for rows in eligible:
                for seq, project, batch, idx, record, version in rows:
                    if self.hidden(project, record):
                        continue
                    if record.ts >= self.log_ttl_cut:
                        log = log_by_seq.get(seq)
                        require(log and log.logical_id == (project, batch, idx)
                                and log.record == record and log.version == version,
                                1, f"missing or changed committed log {seq}")
                    event = event_by_seq.get(seq)
                    require(event and event.logical_id == (project, batch, idx)
                            and event.version == self.corrections.get(seq, version),
                            2, f"missing or wrong-version committed event {seq}")

        require(m.ledger == self.ledger, 3, "meter differs from first eligible finish")
        for shard, value in m.watermarks.items():
            require(value >= self.watermarks.get(shard, 0), 4, "watermark moved back")
            self.watermarks[shard] = value
        for segment in m.objects.values():
            if segment.done is None:
                require(segment.flush >= m.watermarks[m.streams[segment.stream].shard],
                        4, f"watermark overshot object {segment.key}")
        for stream in m.streams.values():
            if stream.pending:
                require(stream.pending.flush >= m.watermarks[stream.shard],
                        4, f"watermark overshot in-flight PUT {stream.pending.key}")

        if not m.restore:
            self.check_rollups(m, logs, events, settled)
        if settled:
            require(not m.restore and not m.active and not m.writes, 1, "work did not settle")
            require(all(s.done is not None for s in m.objects.values()), 1, "unloaded object at drain")
            require(all(s.pending is None for s in m.streams.values()), 1, "unresolved gateway PUT")
            for project, batch in self.accepted:
                if (project, batch) not in self.first_copy:
                    require(any(s.corrupt and any(b.project == project and b.id == batch for b in s.batches)
                                for s in m.objects.values()), 1, "acknowledged batch has no disposition")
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
            require(not any(g.pending for g in m.generations.values()), 2, "unfinished generation")

    def check_rollups(self, m, logs, events, settled):
        if not m.rollups and not any(m.watermarks.values()):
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
        for key in counts.keys() | m.rollups.keys():
            if not m.mature(key):
                continue
            if key in m.dirty:
                require(not settled, 5, f"dirty mature bucket at drain {key}")
                continue
            expected = (counts[key], sizes[key], frozenset(actors[key])) if counts[key] else None
            require(m.rollups.get(key) == expected, 5, f"rollup differs from base {key}")
