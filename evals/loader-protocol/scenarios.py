"""Replayable interleavings against the model and its independent oracle."""
import random

from model import Batch, DAY, Model, Record, TOKEN_AGE, WEEK
from oracle import Oracle


class Run:
    def __init__(self, *, seed=None, defect="", chunk_size=2, trace=False):
        self.m = Model(chunk_size=chunk_size, defect=defect)
        self.oracle = Oracle()
        self.rng = random.Random(seed) if seed is not None else None
        self.trace = [] if trace else None
        self.boundaries = set()
        self.interruptions = set()
        self.checkpoint = 0

    def call(self, action, *args, **kwargs):
        self.checkpoint += 1
        if self.trace is not None:
            self.trace.append((action, args, kwargs))
        self.boundaries.add(action)
        result = getattr(self.m, action)(*args, **kwargs)
        self.oracle.observe(action, args, kwargs, result)
        self.oracle.check(self.m)
        return result

    def put(self, name, *batches, ack=True, corrupt=False, closed=False):
        self.call("begin_put", name, batches, corrupt=corrupt, closed=closed)
        key = self.call("settle_put", name)
        if ack:
            self.call("ack", key)
        return key

    def batch(self, label, *records, project=1):
        return Batch(project, label, records or (Record(self.m.now),))

    def load_action(self, shard=0):
        m = self.m
        unit = m.active.get(shard)
        epoch = m.epochs[shard]
        if any(m.units[write.unit].shard == shard for write in m.writes):
            writes = [write for write in m.writes if m.units[write.unit].shard == shard]
            self.call("settle_write", min(writes))
            return "settle_write"
        if not unit:
            if not m.restore:
                self.call("discover", shard)
                self.call("claim", shard)
                return "claim"
            return None
        if unit.phase != "write":
            action = {"read": "read", "select": "select", "parse": "prepare"}[unit.phase]
            self.call(action, shard, epoch)
            return action
        checked = set()
        for part in unit.plan:
            group = part.table, part.chunk
            if group in unit.marks or group in checked:
                continue
            checked.add(group)
            for candidate in unit.plan:
                if (candidate.table, candidate.chunk) != group:
                    continue
                ticket = self.call("inspect", unit.id, candidate, epoch)
                if ticket:
                    self.call("submit", ticket)
                    return "submit"
            if self.call("mark", unit.id, group, epoch):
                return "mark"
        if self.call("finish", unit.id, epoch):
            return "finish"
        raise AssertionError("loader made no progress")

    def interrupt(self, boundary, shard, budget):
        if not budget or self.rng.randrange(7):
            return budget
        write = min(self.m.writes, default=None)
        faults = ["crash", "pause", "token-eviction"]
        if write:
            faults.append("write-lost")
        fault = self.rng.choice(faults)
        self.interruptions.add((boundary, fault))
        if fault in ("crash", "pause"):
            self.call("lose_lease", shard, crash=fault == "crash")
        elif fault == "write-lost":
            self.call("settle_write", write, False)
        else:
            self.call("token_eviction")
        return budget - 1

    def load(self, shard=0, *, fuzz=False):
        m = self.m
        budget = 3 if fuzz else 0
        if not m.restore and shard not in m.active:
            self.call("discover", shard)
            budget = self.interrupt("discover", shard, budget)
            self.call("claim", shard)
            budget = self.interrupt("claim", shard, budget)
        while shard in m.active:
            boundary = self.load_action(shard)
            budget = self.interrupt(boundary, shard, budget)

    def ready(self):
        self.call("discover")
        unit = self.call("claim")
        epoch = self.m.epochs[0]
        for phase in ("read", "select", "prepare"):
            self.call(phase, 0, epoch)
        return unit

    def write(self, unit, part, *, settle=True):
        write = self.call("inspect", unit.id, part, self.m.epochs[unit.shard])
        assert self.call("submit", write)
        if settle:
            self.call("settle_write", write)
        return write

    def generation(self, *, retry=False, project=1, version=None):
        generation = self.call("begin_generation", project, 0, version or self.m.snapshot, 0)
        assert generation is not None
        for day in self.m.generations[generation].chunks:
            self.call("fill_generation", generation, day)
            if retry:
                self.call("fill_generation", generation, day)
            self.call("mark_generation", generation, day)
        assert self.call("cutover", generation)
        return generation

    def restore_from(self, backup, *, fuzz=False):
        self.call("begin_restore", backup)
        for write in sorted(self.m.writes):
            self.call("settle_write", write)
        assert self.call("install_restore")
        for shard in self.m.epochs:
            self.load(shard, fuzz=fuzz)
        self.call("restore_generations")
        assert self.call("reopen")

    def mature(self, stream="a", shard=0):
        self.call("advance", 5)
        self.put(stream, closed=True)
        self.load(shard)
        self.call("close_stream", stream)

    def drain_rollups(self):
        self.call("install_rollups", self.call("read_rollups"))

    def done(self):
        self.drain_rollups()
        self.checkpoint += 1
        self.oracle.check(self.m, settled=True)


def outage(r):
    r.call("register", "a")
    r.put("a", r.batch("a"))
    r.call("discover")
    assert r.call("claim")
    # The object outlives both the outage and the batch/token timers.
    r.call("advance", TOKEN_AGE + 1)
    r.call("janitor")
    r.load()
    assert len(r.m.visible("logs")) == 1


def gateway_failures(r):
    r.call("register", "a")
    r.call("begin_put", "a", (r.batch("never-acked"),))
    r.call("settle_put", "a", False)
    assert not r.oracle.accepted
    r.call("close_stream", "a")
    r.call("register", "b")
    r.put("b", r.batch("never-acked"))
    r.load()
    assert r.oracle.accepted == {(1, "never-acked")}


def timed_out_put(r):
    r.call("register", "a")
    r.call("register", "b")
    batch = r.batch("retry", Record(r.m.now, size=271))
    r.call("begin_put", "a", (batch, batch))
    r.call("close_stream", "a")  # repeated timeouts, outcome still unknown
    r.put("b", batch)
    r.load()
    r.call("settle_put", "a")
    r.load()
    r.call("close_stream", "a")
    assert len(r.m.visible("logs")) == 1


def late_put(r):
    r.call("register", "a")
    r.call("register", "b")
    r.call("begin_put", "a", (r.batch("late"),))
    r.call("close_stream", "a")
    r.call("advance", 10)
    r.put("b", r.batch("fast"))
    r.load()
    r.call("settle_put", "a")
    r.call("ack", ("a", 1))
    r.load()
    r.call("close_stream", "a")
    assert len(r.m.visible("logs")) == 2


def inside_insert(r):
    r.call("register", "a")
    r.put("a", r.batch("twenty-days", *(Record(r.m.now - day * DAY) for day in range(20))))
    unit = r.ready()
    parts = [part for part in unit.plan if part.table == "logs"]
    assert len(parts) == 20
    for part in parts[:8]:
        r.write(unit, part)
    write = r.write(unit, parts[8], settle=False)
    r.call("lose_lease", crash=True)
    r.call("settle_write", write)
    r.load()
    assert len(r.m.visible("logs")) == len(r.m.visible("events")) == 20


def between_tables(r):
    r.call("register", "a")
    r.put("a", r.batch("one"))
    unit = r.ready()
    part = next(iter(unit.plan))
    r.write(unit, part)
    assert r.call("mark", unit.id, ("logs", 0), 1)
    r.call("lose_lease", crash=True)
    r.load()


def stale_writer(r):
    r.call("register", "a")
    r.put("a", r.batch("one"))
    unit = r.ready()
    part = next(iter(unit.plan))
    stale = r.call("inspect", unit.id, part, 1)
    r.call("lose_lease")
    r.load()
    r.call("advance", TOKEN_AGE + 1)
    if r.call("submit", stale):
        r.call("settle_write", stale)
    assert not r.call("mark", unit.id, ("logs", 0), 1)
    assert not r.call("finish", unit.id, 1)


def drain_writes(r):
    r.call("register", "a")
    r.put("a", r.batch("one"))
    unit = r.ready()
    part = next(iter(unit.plan))
    old = r.write(unit, part, settle=False)
    epoch = r.call("lose_lease")
    competing = r.call("inspect", unit.id, part, epoch)
    if competing and r.call("submit", competing):
        r.call("settle_write", competing)
        r.call("token_eviction")
    r.call("settle_write", old)
    r.load()


def aged_retry(r):
    r.call("register", "a")
    r.call("register", "b")
    batch = r.batch("repeat")
    r.put("a", batch)
    r.load()
    r.call("advance", WEEK - 1)
    r.put("b", batch)  # Durably accepted inside seven days; read later.
    r.call("advance", 2)
    r.call("janitor")
    r.load()


def token_window(r):
    r.call("register", "a")
    r.put("a", r.batch("one"))
    unit = r.ready()
    r.write(unit, next(iter(unit.plan)))
    r.call("lose_lease", crash=True)
    r.call("token_eviction")
    r.call("advance", TOKEN_AGE + 1)
    r.load()


def repin(r):
    r.call("register", "a")
    r.put("a", r.batch("one"))
    r.call("discover")
    r.call("claim")
    r.call("read", 0, 1)
    r.call("select", 0, 1)
    r.call("lose_lease", crash=True)
    version = r.call("publish", 2)
    r.load()
    r.put("a")
    r.load()
    assert r.m.frontiers[0, version - 1] == r.m.frontiers[0, version]
    r.generation(version=version)


def poison(r):
    r.call("register", "a")
    key = r.put("a", r.batch("unreadable"), corrupt=True)
    r.put("a", r.batch("poison", Record(r.m.now, fault="insert"), *(
        Record(r.m.now) for _ in range(1000)
    )))
    r.load()
    r.call("advance", WEEK)
    r.call("janitor")
    assert key in r.m.objects and key in r.m.quarantine
    assert len(r.m.visible("logs")) == 1000


def crash_loop(r):
    r.call("register", "a")
    r.put("a", r.batch("poison", Record(r.m.now, fault="crash"), Record(r.m.now)))
    r.load()
    unit = next(iter(r.m.units.values()))
    assert unit.crashes == 3 and len(r.m.quarantine) == 1


def deleted_during_writes(r):
    r.call("register", "a")
    r.put("a", r.batch("one", Record(r.m.now), Record(r.m.now, "bob")))
    unit = r.ready()
    pending = r.write(unit, next(iter(unit.plan)), settle=False)
    r.call("delete", 1, "alice")
    assert not r.call("purge", 1, "alice")
    r.call("settle_write", pending)
    r.load()
    r.call("purge", 1, "alice")
    assert [row.record.actor for row in r.m.visible("logs")] == ["bob"]


def stale_rollup(r):
    r.call("register", "a")
    r.put("a", r.batch("one"))
    r.load()
    r.mature()
    packet = r.call("read_rollups")
    assert packet
    r.call("delete", 1)
    r.call("install_rollups", packet)


def late_rollup(r):
    r.call("register", "a")
    original = r.m.now
    r.put("a", r.batch("first", Record(original)))
    r.load()
    r.call("advance", 5)
    r.put("a")
    r.load()
    r.drain_rollups()
    assert sorted(value[0] for value in r.m.rollups.values()) == [1, 1]

    r.put("a", r.batch("late", Record(original, "bob")))
    r.load()
    assert len(r.m.dirty) == 2
    r.drain_rollups()
    assert sorted(value[0] for value in r.m.rollups.values()) == [2, 2]


def expire_unfinished_late_write(r):
    """R2's original unmutated I5 counterexample, plus the admission fence."""
    r.call("register", "a")
    t = r.m.now - 10
    r.put("a", r.batch("first"))
    r.load()
    r.put("a", r.batch("late", Record(t)))
    unit = r.ready()
    write = r.write(unit, next(iter(unit.plan)), settle=False)
    packet = r.call("read_rollups")
    assert packet and not r.call("install_rollups", packet)
    r.call("settle_write", write)
    assert not r.call("install_rollups", packet)
    r.drain_rollups()
    assert not unit.done
    assert ("logs", 1, 1, t) in r.m.rollups
    r.call("expire_logs", t + 1)
    assert not unit.done
    assert "unfinished-log-expiry-after-clean-rollup" in r.oracle.coverage
    r.load()


def random_late_write_expiry(r):
    rng, m = r.rng, r.m
    t = m.now - rng.randrange(5, 30)
    r.put("a", r.batch("late-expiry", Record(t, "late")))
    unit = r.ready()
    part = next(iter(unit.plan))
    write = r.write(unit, part, settle=False)
    if rng.randrange(2):
        r.call("lose_lease", crash=bool(rng.randrange(2)))
    packet = r.call("read_rollups")
    assert packet and not r.call("install_rollups", packet)
    if rng.randrange(3) == 0:
        r.call("settle_write", write, False)
        write = r.write(unit, part, settle=False)
    expire_early = rng.randrange(3) == 0
    if expire_early:
        r.call("expire_logs", t + 1)
    r.call("settle_write", write)
    assert not r.call("install_rollups", packet)
    r.drain_rollups()
    if not expire_early:
        r.call("expire_logs", t + 1)
    r.load(fuzz=True)


def backfill(r):
    r.call("register", "a")
    now = r.m.now
    r.put("a", r.batch("older", Record(now - DAY)))
    r.load()
    r.call("expire_logs", now)
    r.put("a", r.batch("pre-frontier", Record(now), Record(now, edge=True), Record(now, template=2)))
    r.load()
    r.call("publish")
    r.call("advance", 1)
    r.put("a", r.batch("late-device", Record(now)))
    r.load()
    r.generation(retry=True)
    assert len(r.m.visible("events")) == 5


def backfill_deletion(r):
    r.call("register", "a")
    r.put("a", r.batch("history", Record(r.m.now), Record(r.m.now, "bob")))
    r.load()
    version = r.call("publish")
    r.put("a")
    r.load()
    gen = r.call("begin_generation", 1, 0, version, 0)
    day = next(iter(r.m.generations[gen].chunks))
    r.call("fill_generation", gen, day)
    r.call("delete", 1, "alice")
    assert not r.call("purge", 1, "alice")
    r.call("fill_generation", gen, day)
    r.call("mark_generation", gen, day)
    r.call("cutover", gen)
    r.call("purge", 1, "alice")


def backfill_ttl(r):
    r.call("register", "a")
    now = r.m.now
    r.put("a", r.batch("history", Record(now - DAY), Record(now - 1), Record(now)))
    r.load()
    r.call("expire_logs", now - 1)
    version = r.call("publish")
    r.put("a")
    r.load()

    generation = r.call("begin_generation", 1, 0, version, 0)
    assert generation is not None
    r.call("expire_logs", now)
    for day in r.m.generations[generation].chunks:
        r.call("fill_generation", generation, day)
        r.call("mark_generation", generation, day)
    assert r.call("cutover", generation)
    assert {row.index: row.version for row in r.m.visible("events")} == {
        0: 1,
        1: version,
        2: version,
    }


def restore(r):
    r.call("register", "a")
    older = r.batch("older", Record(r.m.now), Record(r.m.now, "bob"))
    r.put("a", older)
    r.load()
    backup = r.call("backup")
    version = r.call("publish")
    r.put("a", r.batch("after-backup", Record(r.m.now, "bob")))
    r.load()
    r.generation(version=version)
    r.call("delete", 1, "alice")
    r.restore_from(backup)
    r.put("a", older)
    r.load()
    assert len(r.m.visible("logs")) == len(r.m.visible("events")) == 2


def backfill_rollups(r):
    r.call("register", "a")
    r.put("a", r.batch("one-thousand", *(Record(r.m.now) for _ in range(1000))))
    r.load()
    r.call("publish")
    r.mature()
    r.drain_rollups()
    for total in ("logs", "events"):
        assert sum(value[0] for key, value in r.m.rollups.items() if key[0] == total) == 1000
    r.generation(retry=True)
    r.drain_rollups()
    assert sum(value[0] for key, value in r.m.rollups.items() if key[0] == "events") == 1000



def restore_pending(r):
    r.call("register", "a")
    r.put("a", r.batch("before"))
    r.load()
    version = r.call("publish")
    r.put("a")
    r.load()
    gen = r.call("begin_generation", 1, 0, version, 0)
    day = next(iter(r.m.generations[gen].chunks))
    r.call("fill_generation", gen, day)
    r.call("mark_generation", gen, day)
    r.put("a", r.batch("in-progress"))
    unit = r.ready()
    first, second = tuple(unit.plan)
    r.write(unit, first)
    backup = r.call("backup")
    pending = r.write(unit, second, settle=False)

    r.call("begin_restore", backup)
    assert not r.call("install_restore")
    r.call("settle_write", pending)
    assert r.call("install_restore")
    assert not r.call("reopen")
    r.load()
    r.call("restore_generations")
    assert r.call("reopen")
    assert not r.call("cutover", gen)
    r.call("fill_generation", gen, day)
    r.call("mark_generation", gen, day)
    assert r.call("cutover", gen)


def snapshot_refresh(r):
    r.call("register", "a")
    r.call("refresh_snapshot", 0, 1)
    version = r.call("publish", 2)
    r.put("a", r.batch("older"))
    r.load()
    assert r.call("begin_generation", 1, 0, version, 0) is None
    r.call("refresh_snapshot", 0, version)
    r.put("a")
    r.load()
    assert r.m.frontiers[0, version - 1] == r.m.frontiers[0, version]
    r.generation(version=version)


def snapshot_downgrade(r):
    r.call("register", "a")
    version = r.call("publish", 2)
    r.put("a", r.batch("new-pin"))
    r.load()
    # The first version was pinned implicitly (no explicit refresh).
    assert not r.call("refresh_snapshot", 0, 1)
    r.put("a", r.batch("cannot-revert"))
    r.load()
    assert [u.snapshot for u in r.m.units.values()] == [version, version]
    assert r.call("refresh_snapshot", 0, version)
    assert not r.call("refresh_snapshot", 0, version - 1)
    assert not r.call("refresh_snapshot", 0, version + 1)
    assert r.call("publish") == version + 1
    assert r.call("refresh_snapshot", 0, version + 1)
    r.put("a")
    r.load()
    assert list(r.m.units.values())[-1].snapshot == version + 1


def generation_mark_membership(r):
    r.call("register", "a")
    now = r.m.now
    r.put("a", r.batch("history", Record(now - DAY, "alice"),
                       Record(now - DAY, "bob"), Record(now, "carol")))
    r.load()
    version = r.call("publish")
    r.put("a")
    r.load()
    gen = r.call("begin_generation", 1, 0, version, 0)
    day, other = sorted(r.m.generations[gen].chunks)
    assert not r.call("mark_generation", gen, day)
    assert r.call("fill_generation", gen, day)
    assert r.call("fill_generation", gen, other)
    assert r.call("mark_generation", gen, other)
    good = r.m.generated[gen, day]
    misplaced = r.m.generated[gen, other][0]
    changed = good[0]._replace(record=good[0].record._replace(size=good[0].record.size + 1))
    for bad in (good + good[:1], good + (misplaced,), good[:1],
                good[:1] + (misplaced,), good[:1] * len(good), (changed, good[1])):
        r.call("replace_generation_rows", gen, day, bad)
        assert not r.call("mark_generation", gen, day)
        assert not r.call("cutover", gen)
    assert r.call("fill_generation", gen, day)
    # A new journal match also changes exact expected membership at mark.
    r.call("delete", 1, "alice")
    assert not r.call("mark_generation", gen, day)
    assert r.call("fill_generation", gen, day)
    assert r.call("mark_generation", gen, day)
    assert r.call("cutover", gen)


def generation_cutover_membership(r):
    r.call("register", "a")
    r.put("a", r.batch("history", Record(r.m.now, "alice"), Record(r.m.now, "bob")))
    r.load()
    version = r.call("publish")
    r.put("a")
    r.load()
    gen = r.call("begin_generation", 1, 0, version, 0)
    day, = r.m.generations[gen].chunks
    assert day == 100
    assert r.call("fill_generation", gen, day)
    good = r.m.generated[gen, day]
    # R3: a valid row copied into unexpected day 101 cannot earn a
    # mark there, but the old cutover gate accepted day 100's mark alone.
    r.call("replace_generation_rows", gen, day + 1, good[:1])
    assert not r.call("mark_generation", gen, day + 1)
    assert r.call("mark_generation", gen, day)
    assert not r.call("cutover", gen)
    r.call("replace_generation_rows", gen, day + 1, None)
    # Even a previously verified chunk can be damaged before publication.
    changed = good[0]._replace(record=good[0].record._replace(size=good[0].record.size + 1))
    for bad in (good + good[:1], good[:1], (changed, good[1])):
        r.call("replace_generation_rows", gen, day, bad)
        assert not r.call("cutover", gen)
    r.call("replace_generation_rows", gen, day, good)
    # A deletion after mark hides the row but cannot purge this pending
    # target. Its legitimate retained copy is allowed; a stray copy of
    # that now-hidden row must still prevent publication.
    r.call("delete", 1, "alice")
    assert not r.call("purge", 1, "alice")
    r.call("replace_generation_rows", gen, day + 1, good[:1])
    assert not r.call("cutover", gen)
    r.call("replace_generation_rows", gen, day + 1, None)
    assert r.m.generated[gen, day] == good
    assert r.call("cutover", gen)
    assert r.call("purge", 1, "alice")
    assert len(r.m.visible("events")) == 1


def expiry_coverage_affected_chunk(r):
    r.call("register", "a")
    now = r.m.now
    r.put("a", r.batch("history", Record(now - DAY), Record(now)))
    r.load()
    version = r.call("publish")
    r.put("a")
    r.load()
    gen = r.call("begin_generation", 1, 0, version, 0)
    early, late = sorted(r.m.generations[gen].chunks)
    r.call("fill_generation", gen, late)
    r.call("mark_generation", gen, late)
    # Reproduces seed 74's false positive: only a different day is marked.
    r.call("expire_logs", now)
    assert "pinned-expiry-before-first-fill" in r.oracle.coverage
    assert "pinned-expiry-after-fill" not in r.oracle.coverage
    assert "pinned-expiry-after-mark" not in r.oracle.coverage
    r.call("fill_generation", gen, early)
    r.call("mark_generation", gen, early)
    r.call("expire_logs", now + 1)
    assert "pinned-expiry-after-mark" in r.oracle.coverage
    assert "pinned-expiry-after-fill" in r.oracle.coverage
    assert r.call("cutover", gen)

def partial_membership(r):
    r.call("register", "a")
    r.put("a", r.batch("two", Record(r.m.now), Record(r.m.now)))
    unit = r.ready()
    part = next(iter(unit.plan))
    r.write(unit, part)
    r.call("remove_part_row", unit.id, part)
    r.call("lose_lease", crash=True)
    r.load()


def shards(r):
    r.call("register", "a", 0)
    r.call("register", "b", 1)
    r.put("a", r.batch("same"))
    r.put("b", r.batch("same", project=2))
    r.load(1)
    r.load(0)
    assert [row.seq >> 24 for row in r.m.visible("logs")] == [1, 2]


def window_and_pinned_policy(r):
    r.call("register", "a")
    now = r.m.now
    r.put("a", r.batch("limits", Record(now - 30 * DAY), Record(now - 30 * DAY - 1),
                       Record(now + DAY), Record(now + DAY + 1)))
    r.call("discover")
    r.call("claim")
    r.call("change_retention", 1)
    r.call("advance", 2 * DAY)
    r.load()
    assert len(r.m.visible("logs")) == 2


def rollup_maturity(r):
    r.call("register", "a")
    r.put("a", r.batch("one"))
    r.load()
    r.mature()
    # No assertion on the implementation's maturity or dirty flag: the
    # oracle's independent maturity calculation must reject a missed bucket.


def expiry_interleaving(r):
    """Randomly interleave live load, TTL, hidden fills, deletion and restore.

    A deliberate fixture guarantees eligible records on both sides of the
    expiry boundary; chance alone would mostly sample empty generations.
    """
    rng, m = r.rng, r.m
    now = m.now
    r.put("a", r.batch("ttl-history",
        Record(now - 2 * DAY, "alice"),
        Record(now - DAY, "bob"),
        Record(now - 1, "carol"),
        Record(now, "dave"),
        Record(now, "edge", edge=True),
        Record(now, "other", template=2),
        *(Record(now - rng.randrange(2 * DAY), "extra", rng.randrange(200, 250))
          for _ in range(rng.randrange(4)))))
    r.load(fuzz=True)
    backup = r.call("backup")
    r.call("expire_logs", now - DAY)
    version = r.call("publish", rng.randrange(1, 4))
    r.call("advance", rng.randrange(1, 10))
    r.put("a")
    r.load(fuzz=True)
    start = rng.choice((0, now - 3 * DAY))
    gen = r.call("begin_generation", 1, 0, version, start)
    assert gen is not None
    days = list(m.generations[gen].chunks)
    rng.shuffle(days)
    # Some fills/marks may precede the TTL advance, others must follow it.
    split = rng.randrange(len(days) + 1)
    for day in days[:split]:
        r.call("fill_generation", gen, day)
        if rng.randrange(2):
            r.call("mark_generation", gen, day)
    r.call("expire_logs", rng.choice((now - 1, now)))
    # A lower cutoff is a no-op, not resurrection.
    if rng.randrange(2):
        r.call("expire_logs", now - 2 * DAY)
    r.put("a", r.batch("ttl-late", Record(now, "late"), Record(now - DAY, "late")))
    r.load(fuzz=True)
    if rng.randrange(2):
        r.call("delete", 1, rng.choice(("alice", "bob", "carol", "extra", "late")))
    if rng.randrange(2):
        r.restore_from(backup, fuzz=True)
    for day in days:
        if day not in m.generations[gen].marks:
            r.call("fill_generation", gen, day)
            if rng.randrange(2):
                r.call("fill_generation", gen, day)
            current = m.generated[gen, day]
            if current and rng.randrange(2):
                r.call("replace_generation_rows", gen, day, current + current[:1])
                assert not r.call("mark_generation", gen, day)
                r.call("fill_generation", gen, day)
            r.call("mark_generation", gen, day)
    assert r.call("cutover", gen)
    if rng.randrange(2):
        version = r.call("publish")
        r.put("a")
        r.load(fuzz=True)
        r.generation(version=version, retry=bool(rng.randrange(2)))
    if rng.randrange(2):
        r.restore_from(backup, fuzz=True)
    r.mature()


CASES = {
    "clickhouse-postgres-or-disk-unavailable": (outage, 8),
    "r2-down-or-gateway-crash-before-ack": (gateway_failures, 8),
    "timed-out-put-lost-response-and-retry": (timed_out_put, 8),
    "out-of-order-stream-and-late-put-after-idle": (late_put, 8),
    "crash-inside-insert-across-20-partitions": (inside_insert, 50_000),
    "crash-between-logs-and-events": (between_tables, 8),
    "paused-holder-resumes-after-token-expiry": (stale_writer, 8),
    "old-server-write-completes-during-takeover": (drain_writes, 8),
    "retry-discovered-after-batch-owner-expiry": (aged_retry, 8),
    "unmarked-part-after-dedup-window": (token_window, 8),
    "crash-then-new-snapshot-and-skipped-version": (repin, 8),
    "corrupt-object-and-one-bad-record-among-1000": (poison, 50_000),
    "isolate-record-after-three-crashes": (crash_loop, 8),
    "delete-during-in-flight-insert": (deleted_during_writes, 8),
    "delete-during-hidden-generation-retry": (backfill_deletion, 8),
    "late-record-invalidates-closed-rollup-bucket": (late_rollup, 8),
    "expiry-of-visible-unfinished-late-write": (expire_unfinished_late_write, 8),
    "dirty-rollup-cannot-lose-newer-invalidation": (stale_rollup, 8),
    "backfill-live-late-strict-and-expired-source": (backfill, 8),
    "logs-expire-during-pending-backfill": (backfill_ttl, 8),
    "reparse-1000-and-drain-rollups": (backfill_rollups, 50_000),
    "restore-older-clickhouse-with-deletion-and-cutover": (restore, 8),
    "restore-drains-old-writes-and-resets-pending-backfill": (restore_pending, 8),
    "heartbeat-records-frontier-after-registry-refresh": (snapshot_refresh, 8),
    "snapshot-refresh-cannot-downgrade-an-implicit-pin": (snapshot_downgrade, 8),
    "generation-mark-requires-exact-membership-and-multiplicity": (generation_mark_membership, 8),
    "generation-cutover-requires-exact-physical-target": (generation_cutover_membership, 8),
    "expiry-coverage-must-match-affected-day-chunk": (expiry_coverage_affected_chunk, 8),
    "partition-probe-must-check-membership": (partial_membership, 8),
    "global-ordinals-and-project-scoped-batches": (shards, 8),
    "event-time-bounds-and-retention-pin": (window_and_pinned_policy, 8),
    "independent-rollup-maturity-at-drain": (rollup_maturity, 8),
}

# Each control runs an actual named schedule with exactly one safeguard disabled.
# The tuple is (case, invariant, diagnostic prefix, exact checkpoint).
# All four identify the intended violation rather than an unrelated failure.
CONTROLS = {
    "idle-means-ended": ("out-of-order-stream-and-late-put-after-idle", 4, "watermark overshot in-flight PUT", 24),
    "expire-batch-owner": ("retry-discovered-after-batch-owner-expiry", 1, "duplicate log record", 35),
    "no-admission-fence": ("paused-holder-resumes-after-token-expiry", 1, "duplicate log record", 25),
    "no-predecessor-drain": ("old-server-write-completes-during-takeover", 1, "duplicate log record", 17),
    "any-row-is-part": ("partition-probe-must-check-membership", 1, "missing committed log", 22),
    "repin-on-replay": ("crash-then-new-snapshot-and-skipped-version", 1, "unexpected or changed visible log", 16),
    "bill-skipped": ("delete-during-in-flight-insert", 3, "meter differs from first eligible finish", 22),
    "delete-only-physical": ("delete-during-in-flight-insert", 6, "deleted row visible", 14),
    "append-backfill-retry": ("backfill-live-late-strict-and-expired-source", 2, "hidden generation fill differs from pinned membership", 64),
    "supersede-by-time": ("backfill-live-late-strict-and-expired-source", 2, "missing committed event", 66),
    "clean-cutover": ("reparse-1000-and-drain-rollups", 5, "rollup differs from base", 39),
    "stale-rollup": ("dirty-rollup-cannot-lose-newer-invalidation", 5, "rollup differs from base", 34),
    "open-restore": ("restore-older-clickhouse-with-deletion-and-cutover", 6, "restore exposed a partial target", 47),
    "keep-restore-marks": ("restore-older-clickhouse-with-deletion-and-cutover", 1, "missing committed log", 51),
    "rebill-on-restore": ("restore-older-clickhouse-with-deletion-and-cutover", 3, "meter differs from first eligible finish", 59),
    "forget-restore-generation": ("restore-older-clickhouse-with-deletion-and-cutover", 2, "missing committed event", 61),
    "omit-ack-input": ("r2-down-or-gateway-crash-before-ack", 1, "acknowledgement differs from landed input", 8),
    "ignore-log-expiry": ("logs-expire-during-pending-backfill", 1, "unexpected or changed visible log", 26),
    "reselect-expired-input": ("logs-expire-during-pending-backfill", 2, "hidden generation fill differs from pinned membership", 39),
    "show-pending-generation": ("logs-expire-during-pending-backfill", 2, "duplicate visible event", 39),
    "change-event-payload": ("crash-between-logs-and-events", 2, "unexpected or changed visible event payload", 17),
    "late-rollup-maturity": ("independent-rollup-maturity-at-drain", 5, "dirty mature bucket at drain", 34),
    "wrong-retention-pin": ("event-time-bounds-and-retention-pin", 1, "incorrect claim policy pin", 6),
    "expire-only-finished": ("expiry-of-visible-unfinished-late-write", 5, "rollup differs from base", 37),
    "late-dirty-intent": ("expiry-of-visible-unfinished-late-write", 5, "admitted write lacks dirty intent", 30),
    "install-with-unsettled-write": ("expiry-of-visible-unfinished-late-write", 5, "rollup installed with unresolved write", 32),
    "downgrade-snapshot-pin": ("snapshot-refresh-cannot-downgrade-an-implicit-pin", 2, "invalid snapshot refresh receipt", 22),
    "subset-generation-mark": ("generation-mark-requires-exact-membership-and-multiplicity", 2, "generation mark lacks exact pinned membership", 42),
    "marks-only-generation-cutover": ("generation-cutover-requires-exact-physical-target", 2, "generation cutover lacks exact physical target membership", 36),
    "set-generation-cutover": ("generation-cutover-requires-exact-physical-target", 2, "generation cutover lacks exact physical target membership", 39),
}


def random_schedule(r):
    rng, m = r.rng, r.m
    profile = rng.randrange(9)
    r.call("register", "a")
    if profile == 8:
        expiry_interleaving(r)
        r.done()
        return profile
    if profile in (1, 2):
        r.call("register", "b")

    now = m.now
    records = [Record(now + rng.choice((0, 0, -DAY, DAY + 1)),
                      rng.choice(("alice", "bob")), rng.randrange(200, 250),
                      edge=rng.randrange(5) == 0, fault="insert" if rng.randrange(13) == 0 else "")
               for _ in range(rng.randrange(1, 4))]
    batch = r.batch("initial", *records)
    first = r.call("begin_put", "a", (batch,) * rng.randrange(1, 3))
    landing = rng.randrange(2)
    if profile in (1, 2):
        if landing:
            r.call("settle_put", "a")
            r.call("ack", first)
        else:
            r.call("close_stream", "a")
        r.call("advance", rng.randrange(1, 10))
        r.put("b", batch if profile == 1 else r.batch("competing", project=2))
        if rng.randrange(2):
            r.load(fuzz=True)
        if not landing:
            r.call("settle_put", "a")
            if rng.randrange(2):
                r.call("ack", first)
        r.load(fuzz=True)
        r.load(fuzz=True)
        if not landing:
            r.call("close_stream", "a")
        r.mature("b")
    else:
        r.call("settle_put", "a")
        if landing:
            r.call("ack", first)
        if profile == 3:
            r.call("discover")
            r.call("claim")
            for _ in range(rng.randrange(3, 9)):
                if m.active:
                    r.load_action()
            if not m.restore:
                r.call("delete", 1, rng.choice((None, "alice", "bob")))
        r.load(fuzz=True)
        if profile == 0:
            random_late_write_expiry(r)
        if profile == 4:
            r.call("advance", rng.choice((WEEK - 1, TOKEN_AGE + 1)))
            r.call("janitor")
            r.put("a", batch)
            r.load(fuzz=True)
        if profile in (5, 6, 7):
            backup = r.call("backup") if profile >= 6 else None
            version = r.call("publish", rng.randrange(1, 4))
            r.call("advance", 1)
            r.put("a", r.batch("late", Record(now, "bob")) if rng.randrange(2) else r.batch("second"))
            if profile == 7 and rng.randrange(2):
                r.call("discover")
                r.call("claim")
                for _ in range(rng.randrange(1, 7)):
                    if m.active:
                        r.load_action()
                r.restore_from(backup, fuzz=True)
            else:
                r.load(fuzz=True)
                if profile == 5:
                    assert not r.call("refresh_snapshot", 0, version - 1)
                    assert not r.call("refresh_snapshot", 0, version + 1)
                    assert r.call("refresh_snapshot", 0, version)
                if rng.randrange(2):
                    r.drain_rollups()
                r.generation(retry=bool(rng.randrange(2)), version=version)
                if profile >= 6:
                    if rng.randrange(2):
                        r.call("delete", 1, rng.choice(("alice", "bob")))
                    r.restore_from(backup, fuzz=True)
        r.mature()
    r.done()
    return profile
