"""Replayable interleavings against the model and its independent oracle."""
import random

from model import Batch, DAY, Model, Record, TOKEN_AGE, WEEK, WriteTicket
from oracle import Oracle


class Run:
    def __init__(self, *, seed=None, defect="", chunk_size=2, trace=False):
        self.m = Model(chunk_size=chunk_size, defect=defect)
        self.oracle = Oracle(chunk_size=chunk_size)
        self.rng = random.Random(seed) if seed is not None else None
        self.trace = [] if trace else None
        self.boundaries = set()
        self.interruptions = set()
        self.checkpoint = 0
        self.blocked = None

    def call(self, action, *args, **kwargs):
        self.checkpoint += 1
        if self.trace is not None:
            self.trace.append((action, args, kwargs))
        self.boundaries.add(action)
        self.oracle.before(self.m, action)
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
        write = self.call("submit", write)
        assert write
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
        self.oracle.check(self.m, settled=self.blocked is None, blocked=self.blocked)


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
    if attempt := r.call("submit", stale):
        r.call("settle_write", attempt)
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
    assert competing is None
    # A distinct physical part must still wait for shard-wide predecessor
    # settlement. This isolates that fence from same-part exclusion.
    other = next(candidate for candidate in unit.plan if candidate != part)
    assert r.call("inspect", unit.id, other, epoch) is None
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


def fail_metadata(r, image, *, known=True, complete=False, effects=True):
    r.call("rollback_metadata", image, boundary_known=known, suffix_complete=complete,
           effects_verified=effects)


def metadata_registration(r):
    r.call("register", "a")
    image = r.call("checkpoint_metadata")
    # No object or in-flight append witnesses this registration.
    r.call("register", "invisible-stream")
    fail_metadata(r, image)
    assert not r.call("register", "competitor")
    assert not r.call("publish_watermark", 0)
    assert not r.call("discover")
    assert not r.call("claim")
    assert not r.call("recover_metadata")
    r.blocked = "metadata"


def metadata_unknown_boundary(r):
    r.call("register", "a")
    image = r.call("checkpoint_metadata")
    # A fully consistent image is still not independent proof of completeness.
    fail_metadata(r, image, known=False)
    assert not r.call("recover_metadata")
    r.blocked = "metadata"


def metadata_external_unverified(r, *, damage=False):
    r.call("register", "a")
    r.put("a", r.batch("current"))
    r.load()
    image = r.call("checkpoint_metadata")
    fail_metadata(r, image, complete=True, effects=damage)
    if damage:
        unit, part = next(iter(r.m.parts))
        r.call("remove_part_row", unit, part)
    assert not r.call("recover_metadata")
    r.blocked = "metadata"


def metadata_external_mismatch(r):
    metadata_external_unverified(r, damage=True)


def metadata_late_put(r):
    r.call("register", "a")
    image = r.call("checkpoint_metadata")
    r.call("register", "late")
    key = r.call("begin_put", "late", (r.batch("late"),))
    fail_metadata(r, image)
    assert not r.call("recover_metadata")
    r.call("settle_put", "late")
    assert not r.call("ack", key)
    assert not r.call("recover_metadata")
    r.blocked = "metadata"


def metadata_retired_owner(r, *, complete=False):
    r.call("register", "a")
    image = r.call("checkpoint_metadata")
    original = r.put("a", r.batch("original"))
    r.load()
    r.call("advance", WEEK + 1)
    r.call("expire_logs", r.m.now)
    r.call("delete", 1)
    assert r.call("purge", 1)
    r.call("janitor")
    assert original not in r.m.objects
    assert not any(r.m.parts.values())
    # The old owner has no payload or row. The later retry is a real
    # surviving R2 object, but cannot be given a new ordinal/owner.
    r.put("a", r.batch("original"))
    fail_metadata(r, image, complete=complete)
    assert not r.call("discover")
    assert not r.call("claim")
    if complete:
        assert r.call("recover_metadata")
        r.load()
    else:
        assert not r.call("recover_metadata")
        r.blocked = "metadata"


def metadata_recovered_retired_owner(r):
    metadata_retired_owner(r, complete=True)


def metadata_current_image(r):
    r.call("register", "a")
    r.put("a", r.batch("current"))
    r.load()
    image = r.call("checkpoint_metadata")
    fail_metadata(r, image, known=True)
    assert r.call("recover_metadata")


def metadata_admitted(r, *, complete=False):
    r.call("register", "a")
    r.put("a", r.batch("admitted"))
    unit = r.ready()
    part = next(iter(unit.plan))
    image = r.call("checkpoint_metadata")
    write = r.write(unit, part, settle=False)
    fail_metadata(r, image, complete=complete)
    assert not r.call("submit", write.ticket)
    assert not r.call("mark", unit.id, (part.table, part.chunk), 1)
    assert not r.call("recover_metadata")
    # The already admitted attempt can still land after promotion.
    r.call("settle_write", write)
    if complete:
        assert r.call("recover_metadata")
        r.load()
    else:
        assert not r.call("recover_metadata")
        r.blocked = "metadata"


def metadata_recovered_admission(r):
    metadata_admitted(r, complete=True)


def metadata_atomic_finish_abort(r):
    r.call("register", "a")
    r.put("a", r.batch("transaction"))
    unit = r.ready()
    for part in unit.plan:
        r.write(unit, part)
        assert r.call("mark", unit.id, (part.table, part.chunk), 1)
    image = r.call("checkpoint_metadata")
    assert not r.call("finish", unit.id, 1, commit=False)
    # The abort has no effect and does not require reconstructing a missing
    # suffix. A known-complete promotion can resume the same prepared unit.
    fail_metadata(r, image)
    assert r.call("recover_metadata")
    r.load()


def metadata_finish(r):
    r.call("register", "a")
    r.put("a", r.batch("finished"))
    unit = r.ready()
    for part in unit.plan:
        r.write(unit, part)
        assert r.call("mark", unit.id, (part.table, part.chunk), 1)
    image = r.call("checkpoint_metadata")
    assert r.call("finish", unit.id, 1)
    fail_metadata(r, image)
    assert not r.call("finish", unit.id, 1)
    assert not r.call("janitor")
    assert not r.call("recover_metadata")
    assert r.call("read_ledger") is None
    assert r.call("read_watermark", 0) is None
    r.blocked = "metadata"


def metadata_rollup_revision(r):
    r.call("register", "a")
    r.put("a", r.batch("history"))
    r.load()
    r.mature()
    packet = r.call("read_rollups")
    assert packet
    image = r.call("checkpoint_metadata")
    assert r.call("install_rollups", packet)
    r.call("delete", 1)
    fail_metadata(r, image)
    # The stale packet matches the rolled-back revision. It is still
    # unauthorized with a missing committed journal/revision suffix.
    assert not r.call("install_rollups", packet)
    assert not r.call("recover_metadata")
    r.blocked = "metadata"


def metadata_visibility(r, *, complete=False, restrict=True):
    r.call("register", "a")
    r.put("a", r.batch("history", Record(r.m.now, "alice"), Record(r.m.now, "bob")))
    r.load()
    r.call("advance", 10)
    version = r.call("publish")
    r.put("a")
    r.load()
    backup = r.call("backup")
    r.drain_rollups()
    assert r.call("cache_result", 1)
    image = r.call("checkpoint_metadata")
    r.generation(version=version)
    r.call("delete", 1, "alice")
    r.call("delete", 2, "no-surviving-record")
    if restrict:
        r.call("restrict_privacy", 1)
    r.call("begin_restore", backup)
    fail_metadata(r, image, complete=complete)
    assert r.call("read_cached_result", 1) is None
    assert r.call("read_rollups") is None
    assert not r.call("install_restore")
    assert not r.call("reopen")
    if complete:
        assert r.call("recover_metadata")
        assert r.call("install_restore")
        if restrict:
            assert not r.call("restore_generations")
            assert not r.call("reopen")
            r.blocked = "privacy"
        else:
            r.call("restore_generations")
            assert r.call("reopen")
            assert [row.record.actor for row in r.m.visible("events")] == ["bob"]
    else:
        assert not r.call("recover_metadata")
        r.blocked = "metadata"


def metadata_recovered_publication(r):
    metadata_visibility(r, complete=True, restrict=False)


def metadata_recovered_visibility(r):
    metadata_visibility(r, complete=True)


def privacy_history(r):
    r.call("register", "a")
    now = r.m.now
    r.put("a", r.batch("history", Record(now - 2 * DAY, "expired"),
        Record(now - DAY, "hosted"), Record(now, "hosted"),
        Record(now, "edge", edge=True), Record(now, "unknown", provenance_known=False)),
        r.batch("other-project", project=2))
    r.load()
    r.call("expire_logs", now - DAY)
    r.call("advance", 5)
    version = r.call("publish")
    r.put("a")
    r.load()
    r.drain_rollups()
    assert r.call("cache_result", 1)
    generation = r.call("begin_generation", 1, 0, version, 0)
    assert generation is not None
    return generation


def privacy_pending(r):
    generation = privacy_history(r)
    day = min(r.m.generations[generation].chunks)
    r.call("fill_generation", generation, day)
    r.call("mark_generation", generation, day)
    r.put("a", r.batch("old-policy"))
    unit = r.ready()
    logs, events = tuple(unit.plan)
    write = r.write(unit, logs, settle=False)
    stale = r.call("inspect", unit.id, events, r.m.epochs[0])
    r.call("expire_logs", r.m.now - 1)
    packet = r.call("read_rollups")
    assert packet is not None
    cached_key = next(key for key in r.m.rollups if key[1] == 1 and key not in r.m.dirty)
    r.call("restrict_privacy", 1)
    assert r.call("read_cached_rollup", cached_key) is None
    assert not r.call("install_rollups", packet)
    r.call("settle_write", write)
    assert not r.call("submit", stale)
    assert not r.call("mark", unit.id, (logs.table, logs.chunk), 1)
    assert not r.call("finish", unit.id, 1)
    for day in r.m.generations[generation].chunks:
        assert not r.call("fill_generation", generation, day)
        assert not r.call("mark_generation", generation, day)
    assert not r.call("cutover", generation)
    assert r.call("read_cached_result", 1) is None
    assert not r.call("begin_put", "a", (r.batch("new-unsafe"),))
    assert r.call("begin_generation", 1, 0, r.m.snapshot, 0) is None
    assert r.m.visible("events") and all(row.project == 2 for row in r.m.visible("events"))
    r.blocked = "privacy"


def privacy_cutover(r):
    generation = privacy_history(r)
    for day in r.m.generations[generation].chunks:
        r.call("fill_generation", generation, day)
        r.call("mark_generation", generation, day)
    r.call("restrict_privacy", 1)
    assert not r.call("cutover", generation)
    r.blocked = "privacy"


def privacy_prepare(r):
    r.call("register", "a")
    r.put("a", r.batch("old-policy"))
    r.call("discover")
    r.call("claim")
    r.call("read", 0, 1)
    r.call("select", 0, 1)
    r.call("restrict_privacy", 1)
    assert not r.call("prepare", 0, 1)
    r.blocked = "privacy"


def privacy_current_pin(r):
    r.call("register", "a")
    r.put("a", r.batch("unverified"))
    r.call("restrict_privacy", 1)
    r.call("discover")
    unit = r.call("claim")
    assert unit.policies == {1: 2}
    r.call("read", 0, 1)
    r.call("select", 0, 1)
    assert not r.call("prepare", 0, 1)
    r.blocked = "privacy"


def privacy_unknown_origin(r):
    r.call("register", "a")
    r.put("a", r.batch("unknown", Record(r.m.now, provenance_known=False)))
    r.load()
    r.call("expire_logs", r.m.now + 1)
    assert r.call("cache_result", 1)
    r.call("restrict_privacy", 1)
    assert r.call("read_cached_result", 1) is None
    # Both the old unknown-origin event and its externally retained result
    # remain unqualified even with no surviving source log.
    assert not r.m.visible("events")


def privacy_restore_replay(r):
    r.call("register", "a")
    backup = r.call("backup")
    r.put("a", r.batch("old-policy", Record(r.m.now, provenance_known=False)))
    unit = r.ready()
    r.load()
    r.call("restrict_privacy", 1)
    r.call("begin_restore", backup)
    assert r.call("install_restore")
    part = next(iter(r.m.units[unit.id].plan))
    assert r.call("inspect", unit.id, part, r.m.epochs[0]) is None
    # Even a replay request with current target/epoch and exact old
    # prepared bytes cannot supersede the independent policy restriction.
    replay = WriteTicket(r.m.epochs[0], unit.id, part, r.m.incarnation, unit.plan[part])
    assert not r.call("submit", replay)
    assert not r.call("finish", unit.id, r.m.epochs[0])
    assert not r.call("reopen")
    r.blocked = "privacy"


def privacy_restore_retired_source(r):
    r.call("register", "a")
    backup = r.call("backup")
    key = r.put("a", r.batch("retired", Record(r.m.now, provenance_known=False)))
    r.load()
    r.call("advance", WEEK + 1)
    r.call("janitor")
    assert key in r.m.retired_slots and key not in r.m.objects
    r.call("expire_logs", r.m.now)
    r.call("restrict_privacy", 1)
    r.call("begin_restore", backup)
    assert not r.call("install_restore")
    assert not r.call("reopen")
    r.blocked = "privacy"


def privacy_restore_generation(r):
    generation = privacy_history(r)
    for day in r.m.generations[generation].chunks:
        r.call("fill_generation", generation, day)
        r.call("mark_generation", generation, day)
    assert r.call("cutover", generation)
    backup = r.call("backup")
    r.call("restrict_privacy", 1)
    r.call("begin_restore", backup)
    assert r.call("install_restore")
    assert not r.call("restore_generations")
    assert not r.call("reopen")
    r.blocked = "privacy"


def metadata_load_interleaving(r):
    # Lose any suffix across load transaction boundaries, not just at an
    # atomic finish. Some schedules qualify exact reconstruction and drain;
    # the rest intentionally keep the service unavailable.
    rng, m = r.rng, r.m
    image = r.call("checkpoint_metadata")
    r.call("register", "a")
    last = rng.randrange(14)
    batch = r.batch("fuzz", Record(m.now, "alice"), Record(m.now - DAY, "bob"))
    if last >= 1:
        r.call("begin_put", "a", (batch,))
    if last >= 2:
        key = r.call("settle_put", "a")
        r.call("ack", key)
    if last >= 3:
        r.call("discover")
        r.call("claim")
    if last >= 4:
        # Choose a prefix of the normal load state machine. The last
        # boundary can be prepare, admission, terminal write or mark.
        for _ in range(last - 3):
            if m.active:
                r.load_action()
    if last == 13:
        r.load(fuzz=True)
    complete = bool(rng.randrange(2))
    fail_metadata(r, image, known=complete or bool(rng.randrange(2)), complete=complete)
    if m.recovery["puts"] or m.recovery["writes"]:
        assert not r.call("recover_metadata")
    for name in tuple(m.recovery["puts"]):
        r.call("settle_put", name, bool(rng.randrange(2)))
    for write in sorted(m.externally_pending_writes):
        r.call("settle_write", write, bool(rng.randrange(2)))
    if complete:
        assert r.call("recover_metadata")
        r.load(fuzz=False)
    else:
        assert not r.call("recover_metadata")
        r.blocked = "metadata"


def metadata_visibility_interleaving(r):
    rng = r.rng
    r.call("register", "a")
    r.put("a", r.batch("history"))
    r.load()
    r.call("advance", 10)
    version = r.call("publish")
    r.put("a")
    r.load()
    backup = r.call("backup")
    image = r.call("checkpoint_metadata")
    stop = rng.randrange(10)
    gen = r.call("begin_generation", 1, 0, version, 0)
    day = next(iter(r.m.generations[gen].chunks))
    if stop >= 1:
        r.call("fill_generation", gen, day)
    if stop >= 2:
        r.call("mark_generation", gen, day)
    if stop >= 3:
        assert r.call("cutover", gen)
    if stop >= 4:
        r.call("delete", 1, rng.choice(("alice", "no-reference")))
    if stop >= 5:
        r.call("expire_logs", r.m.now)
    if stop >= 6:
        r.drain_rollups()
    if stop >= 7:
        r.call("restrict_privacy", 1)
    if stop >= 8:
        r.call("begin_restore", backup)
    if stop >= 9:
        assert r.call("install_restore")
    fail_metadata(r, image, known=bool(rng.randrange(2)))
    assert not r.call("recover_metadata")
    assert not r.call("reopen")
    assert not r.call("janitor")
    r.blocked = "metadata"


def privacy_interleaving(r):
    rng, m = r.rng, r.m
    gen = privacy_history(r)
    days = list(m.generations[gen].chunks)
    rng.shuffle(days)
    for day in days[:rng.randrange(len(days) + 1)]:
        r.call("fill_generation", gen, day)
        if rng.randrange(2):
            r.call("mark_generation", gen, day)
    if rng.randrange(2):
        r.call("expire_logs", m.now - 1)
    if rng.randrange(2):
        r.call("delete", 1, rng.choice(("hosted", "unknown", "absent")))
    backup = r.call("backup")
    r.put("a", r.batch("admitted", Record(m.now, "random")))
    r.call("discover")
    unit = r.call("claim")
    for _ in range(rng.randrange(8)):
        if m.active:
            r.load_action()
    stale = None
    if unit.phase == "write" and not unit.done:
        stale = r.call("inspect", unit.id, next(iter(unit.plan)), m.epochs[0])
    r.call("restrict_privacy", 1)
    for pending in sorted(m.writes):
        r.call("settle_write", pending, bool(rng.randrange(2)))
    if stale:
        assert not r.call("submit", stale)
    if not unit.done:
        if unit.phase == "read":
            r.call("read", 0, m.epochs[0])
        if unit.phase == "select":
            r.call("select", 0, m.epochs[0])
        if unit.phase == "parse":
            assert not r.call("prepare", 0, m.epochs[0])
        else:
            assert not r.call("finish", unit.id, m.epochs[0])
    for day in days:
        assert not r.call("fill_generation", gen, day)
        assert not r.call("mark_generation", gen, day)
    assert not r.call("cutover", gen)
    if rng.randrange(2):
        r.call("begin_restore", backup)
        assert r.call("install_restore")
        if unit.plan:
            assert r.call("inspect", unit.id, next(iter(unit.plan)), m.epochs[0]) is None
        assert not r.call("reopen")
    assert r.call("read_cached_result", 1) is None
    r.blocked = "privacy"



def base_mark_exact(r):
    r.call("register", "a")
    r.put("a", r.batch("two", Record(r.m.now, "alice"), Record(r.m.now, "bob")))
    unit = r.ready()
    logs, events = tuple(unit.plan)
    for part in (logs, events):
        r.write(unit, part)
    r.call("delete", 1, "alice")
    for part in (logs, events):
        group = part.table, part.chunk
        good = unit.plan[part]
        wrong = part._replace(partition=part.partition + 1)
        # The journal makes the extra physical copy invisible. Neither a
        # visible count nor iterating only manifest keys detects it.
        r.call("replace_part_rows", unit.id, wrong, good[:1])
        assert not r.call("mark", unit.id, group, r.m.epochs[0])
        r.call("replace_part_rows", unit.id, wrong, None)
        r.call("replace_part_rows", unit.id, part, good + good[:1])
        assert not r.call("mark", unit.id, group, r.m.epochs[0])
        r.call("replace_part_rows", unit.id, part, good)
        assert r.call("mark", unit.id, group, r.m.epochs[0])
    assert r.call("finish", unit.id, r.m.epochs[0])


def base_finish_exact(r):
    r.call("register", "a")
    r.put("a", r.batch("two", Record(r.m.now, "alice"), Record(r.m.now, "bob")))
    unit = r.ready()
    for part in unit.plan:
        r.write(unit, part)
        assert r.call("mark", unit.id, (part.table, part.chunk), r.m.epochs[0])
    r.call("delete", 1, "alice")
    # Move a marked, journal-hidden event to an unexpected week. The
    # visible event set is identical, as are physical totals.
    part = next(p for p in unit.plan if p.table == "events")
    good = unit.plan[part]
    wrong = part._replace(partition=part.partition + 1)
    r.call("replace_part_rows", unit.id, part, good[1:])
    r.call("replace_part_rows", unit.id, wrong, good[:1])
    assert r.call("inspect", unit.id, part, r.m.epochs[0]) is None
    assert not r.call("finish", unit.id, r.m.epochs[0])
    r.call("replace_part_rows", unit.id, wrong, None)
    r.call("replace_part_rows", unit.id, part, good)
    assert r.call("finish", unit.id, r.m.epochs[0])


def metadata_preexisting_damage(r, *, move=False):
    r.call("register", "a")
    image = r.call("checkpoint_metadata")
    r.put("a", r.batch("history", Record(r.m.now, "alice"), Record(r.m.now, "bob")))
    r.load()
    r.call("delete", 1, "alice")
    unit = next(iter(r.m.units.values()))
    part = next(p for p in unit.plan if p.table == ("events" if move else "logs"))
    good = unit.plan[part]
    uid = unit.id
    if move:
        r.call("replace_part_rows", uid, part, good[1:])
    r.call("replace_part_rows", uid, part._replace(partition=part.partition + 1), good[:1])
    # Even supplied complete suffix/effect qualification cannot certify a
    # physically inconsistent target by taking a new snapshot of it.
    fail_metadata(r, image, complete=True, effects=True)
    assert not r.call("recover_metadata")
    if move:
        # An unqualified physical edit during the frozen interval cannot
        # erase the previously observed reconciliation error.
        r.call("replace_part_rows", uid, part._replace(partition=part.partition + 1), None)
        r.call("replace_part_rows", uid, part, good)
        assert not r.call("recover_metadata")
    assert r.call("read_ledger") is None
    assert r.call("read_watermark", 0) is None
    r.blocked = "metadata"


def metadata_preexisting_move(r):
    metadata_preexisting_damage(r, move=True)


def metadata_frozen_damage(r):
    r.call("register", "a")
    r.put("a", r.batch("history"))
    r.load()
    image = r.call("checkpoint_metadata")
    uid, part = next(iter(r.m.parts))
    good = r.m.parts[uid, part]
    fail_metadata(r, image, complete=True)
    r.call("remove_part_row", uid, part)
    r.call("replace_part_rows", uid, part, good)
    # Back to exact membership without independent repair qualification.
    assert not r.call("recover_metadata")
    assert not r.call("recover_metadata")
    assert r.call("read_watermark", 0) is None
    r.blocked = "metadata"


def metadata_frozen_generation_damage(r):
    r.call("register", "a")
    r.put("a", r.batch("history"))
    r.load()
    image = r.call("checkpoint_metadata")
    version = r.call("publish")
    r.put("a")
    r.load()
    gen = r.call("begin_generation", 1, 0, version, 0)
    day = next(iter(r.m.generations[gen].chunks))
    assert r.call("fill_generation", gen, day)
    good = r.m.generated[gen, day]
    # An admitted late PUT has genuine terminal evidence; it cannot erase
    # earlier uncertainty about unrelated physical effects.
    r.call("begin_put", "a", (r.batch("late"),))
    fail_metadata(r, image, complete=True)
    r.call("replace_generation_rows", gen, day, good + good)
    assert not r.call("recover_metadata")
    r.call("settle_put", "a")
    r.call("replace_generation_rows", gen, day, good)
    assert not r.call("recover_metadata")
    r.blocked = "metadata"


def metadata_exact_observation(r):
    r.call("register", "a")
    r.put("a", r.batch("history"))
    r.load()
    image = r.call("checkpoint_metadata")
    uid, part = next(iter(r.m.parts))
    good = r.m.parts[uid, part]
    fail_metadata(r, image, complete=True)
    # An identical observation is not a discrepancy on a qualified target.
    r.call("replace_part_rows", uid, part, good)
    assert r.call("recover_metadata")


def metadata_slot_payload_mismatch(r):
    r.call("register", "a")
    r.put("a", r.batch("history"))
    r.load()
    image = r.call("checkpoint_metadata")
    key = ("a", 1)
    original = r.m.objects[key].batches
    r.call("replace_slot_batches", key, (r.batch("different"),))
    fail_metadata(r, image, complete=True)
    assert not r.call("recover_metadata")
    r.call("replace_slot_batches", key, original)
    assert not r.call("recover_metadata")
    r.blocked = "metadata"


def cache_history(r):
    r.call("register", "a")
    r.put("a", r.batch("history"))
    r.load()
    backup = r.call("backup")
    assert r.call("cache_result", 1)
    return backup


def cache_publication_authority(r):
    backup = cache_history(r)
    assert [(row.version, row.generation) for row in r.call("read_cached_result", 1)] == [(1, 0)]
    version = r.call("publish")
    r.put("a")
    r.load()
    gen = r.call("begin_generation", 1, 0, version, 0)
    for day in r.m.generations[gen].chunks:
        assert r.call("fill_generation", gen, day)
        assert r.call("mark_generation", gen, day)
    assert [(row.version, row.generation) for row in r.call("read_cached_result", 1)] == [(1, 0)]
    assert r.call("cutover", gen)
    assert r.call("read_cached_result", 1) is None
    r.restore_from(backup)
    assert r.call("read_cached_result", 1) is None
    assert r.call("cache_result", 1)
    assert [(row.version, row.generation) for row in r.call("read_cached_result", 1)] == [(2, gen)]


def cache_restore_authority(r):
    backup = cache_history(r)
    version = r.call("publish")
    r.put("a")
    r.load()
    gen = r.generation(version=version)
    assert r.call("cache_result", 1)
    assert [(row.version, row.generation) for row in r.call("read_cached_result", 1)] == [(2, gen)]
    r.restore_from(backup)
    # Same published membership but a different recovery incarnation.
    assert r.call("read_cached_result", 1) is None
    assert r.call("cache_result", 1)
    assert [(row.version, row.generation) for row in r.call("read_cached_result", 1)] == [(2, gen)]


def cache_metadata_authority(r):
    cache_history(r)
    image = r.call("checkpoint_metadata")
    assert r.call("read_cached_result", 1)
    fail_metadata(r, image, complete=True)
    assert r.call("read_cached_result", 1) is None
    assert r.call("recover_metadata")
    assert r.call("read_cached_result", 1) is None
    assert r.call("cache_result", 1)
    assert r.call("read_cached_result", 1)


def cache_deletion_authority(r):
    cache_history(r)
    assert r.call("read_cached_result", 1)
    # Even a deletion with no surviving row advances the project's epoch.
    r.call("delete", 1, "absent")
    assert r.call("read_cached_result", 1) is None
    assert r.call("cache_result", 1)
    assert r.call("read_cached_result", 1)
    r.call("delete", 1)
    assert r.call("read_cached_result", 1) is None


def cache_late_range_authority(r):
    """A closed bucket gains a late row; neither dirty nor cleaned state
    can reauthorize the captured one-row result."""
    rng = r.rng
    r.call("register", "a")
    t = r.m.now
    r.put("a", r.batch("first", Record(t)), r.batch("other", Record(t), project=2))
    r.load()
    r.call("advance", 5 if rng is None else rng.randrange(5, 15))
    r.put("a")
    r.load()
    r.drain_rollups()
    for project in (1, 2):
        assert r.call("cache_result", project)
        assert len(r.call("read_cached_result", project)) == 1
    r.put("a", r.batch("late", Record(t, "bob")))
    unit = r.ready()
    logs = next(part for part in unit.plan if part.table == "logs")
    events = next(part for part in unit.plan if part.table == "events")
    write = r.write(unit, logs, settle=False)
    assert r.call("read_cached_result", 1) is None
    assert not r.call("cache_result", 1)
    assert len(r.call("read_cached_result", 2)) == 1
    if rng is None or rng.randrange(2):
        # Terminal failure without an effect cannot revive a superseded
        # capture; a fresh base capture and a later retry are distinct.
        r.call("settle_write", write, False)
        assert r.call("read_cached_result", 1) is None
        assert r.call("cache_result", 1)
        write = r.write(unit, logs, settle=False)
    r.call("settle_write", write)
    assert r.call("read_cached_result", 1) is None
    assert r.call("cache_result", 1)
    assert len(r.call("read_cached_result", 1)) == 1
    pending = r.write(unit, events, settle=False)
    if rng is not None and rng.randrange(2):
        r.call("lose_lease")
    assert r.call("read_cached_result", 1) is None
    assert not r.call("cache_result", 1)
    r.call("settle_write", pending)
    assert r.call("read_cached_result", 1) is None
    r.load()
    # A fresh base read over dirty ranges is allowed when writes are terminal.
    assert r.call("cache_result", 1)
    assert len(r.call("read_cached_result", 1)) == 2
    r.drain_rollups()
    assert r.call("read_cached_result", 1) is None
    assert len(r.call("read_cached_result", 2)) == 1
    assert r.m.rollups["events", 1, (1, 1), t][0] == 2
    assert r.call("cache_result", 1)
    assert len(r.call("read_cached_result", 1)) == 2
    # Expiring logs invalidates this project's query/range authority without
    # changing its event rows; event expiry then changes those rows directly.
    r.call("expire_logs", t + 1)
    assert r.call("read_cached_result", 1) is None
    assert r.call("cache_result", 1)
    assert len(r.call("read_cached_result", 1)) == 2
    r.call("expire_events", t + 1)
    assert r.call("read_cached_result", 1) is None
    assert r.call("cache_result", 1)
    assert r.call("read_cached_result", 1) == ()


def unresolved_part_authority(r):
    """Different missing-identity tickets still name one physical part."""
    rng = r.rng
    r.call("register", "a")
    t = r.m.now
    r.put("a", r.batch("two", Record(t), Record(t, "bob")))
    unit = r.ready()
    part = next(iter(unit.plan))
    if rng is not None and rng.randrange(2):
        part = next(p for p in unit.plan if p.table == "events")
    old = r.write(unit, part, settle=False)
    assert len(old.rows) == 2
    # External observation alone does not establish terminal settlement.
    r.call("replace_part_rows", unit.id, part, old.rows[:1])
    assert r.call("inspect", unit.id, part, old.epoch) is None
    # Independently try a different-subset ticket even though the probe was
    # refused. Submit must enforce the physical-part lock itself as well.
    proposed = old.ticket._replace(rows=old.rows[1:])
    assert not r.call("submit", proposed)
    assert not r.call("submit", old.ticket)
    if rng is None or rng.randrange(2):
        epoch = r.call("lose_lease")
        assert r.call("inspect", unit.id, part, epoch) is None
        assert not r.call("submit", proposed._replace(epoch=epoch))
    elif rng.randrange(2):
        other = next(candidate for candidate in unit.plan if candidate != part)
        # Same epoch, distinct part: the part lock is not a whole-unit lock.
        assert r.call("inspect", unit.id, other, old.epoch) is not None
    r.call("token_eviction")
    assert r.call("inspect", unit.id, part, r.m.epochs[unit.shard]) is None
    # Remove the synthetic observation; no trusted receipt recorded that
    # injected row as a committed effect. Settle, then exercise exact repair.
    r.call("replace_part_rows", unit.id, part, None)
    r.call("settle_write", old)
    r.call("remove_part_row", unit.id, part)
    repair = r.call("inspect", unit.id, part, r.m.epochs[unit.shard])
    assert repair is not None and repair.rows == old.rows[1:]
    attempt = r.call("submit", repair)
    assert attempt
    r.call("settle_write", attempt)
    r.load()
    assert len(r.m.visible("logs")) == len(r.m.visible("events")) == 2


def unique_admission(r, *, table="logs"):
    r.call("register", "a")
    r.put("a", r.batch("retry"))
    unit = r.ready()
    part = next(p for p in unit.plan if p.table == table)
    first = r.write(unit, part, settle=False)
    assert r.call("settle_write", first, False) is False
    second = r.write(unit, part, settle=False)
    # Same epoch, target, physical part, membership and deterministic token.
    # Neither the failed receipt nor a conflicting duplicate authorizes it.
    assert first.ticket == second.ticket and first.attempt_id != second.attempt_id
    assert r.call("settle_write", first, False) is None
    assert r.call("inspect", unit.id, part, first.epoch) is None
    assert not r.call("submit", first.ticket)
    assert r.call("settle_write", first, True) is None
    assert r.call("settle_write", second._replace(epoch=second.epoch + 1), True) is None
    assert r.call("settle_write", second) is True
    assert r.call("settle_write", second) is None
    r.call("token_eviction")
    assert r.call("settle_write", second) is None
    r.load()


def unique_event_admission(r):
    unique_admission(r, table="events")


def stale_epoch_without_duplicate(r):
    r.call("register", "a")
    r.put("a", r.batch("new"))
    unit = r.ready()
    part = next(iter(unit.plan))
    stale = r.call("inspect", unit.id, part, 1)
    current = r.call("lose_lease")
    # No other admission or existing row. Accepting this would be unsafe
    # even though settling that one request could leave a perfectly exact part.
    assert not r.call("submit", stale)
    assert r.call("inspect", unit.id, part, 1) is None
    assert not r.call("mark", unit.id, (part.table, part.chunk), 1)
    assert not r.call("finish", unit.id, 1)
    ticket = r.call("inspect", unit.id, part, current)
    attempt = r.call("submit", ticket)
    assert attempt and r.call("settle_write", attempt)
    r.load()


def attempt_dedup_window(r):
    r.call("register", "a")
    r.put("a", r.batch("token-window-repair"))
    unit = r.ready()
    part = next(iter(unit.plan))
    first = r.write(unit, part)
    # A lost physical row isn't proof its previous token disappeared.
    r.call("remove_part_row", unit.id, part)
    second = r.write(unit, part, settle=False)
    assert first.ticket.token == second.ticket.token
    assert r.call("settle_write", first) is None
    assert r.call("settle_write", second)
    assert not r.call("mark", unit.id, (part.table, part.chunk), second.epoch)
    r.call("advance", TOKEN_AGE + 1)
    third = r.write(unit, part, settle=False)
    assert third.ticket.token == first.ticket.token
    # Neither a retained successful response nor a superseded failed
    # response conveys authority to the outstanding retry after eviction.
    assert r.call("settle_write", first) is None
    assert r.call("settle_write", second, False) is None
    assert r.call("settle_write", third._replace(rows=()), True) is None
    assert r.call("settle_write", third._replace(attempt_id=third.attempt_id + 100), False) is None
    assert r.call("settle_write", third)
    r.load()


def attempt_parallel_parts(r):
    r.call("register", "a")
    r.call("register", "b", 1)
    r.put("a", r.batch("a"))
    r.put("b", r.batch("b", project=2))
    u0 = r.ready()
    r.call("discover", 1)
    u1 = r.call("claim", 1)
    for phase in ("read", "select", "prepare"):
        assert r.call(phase, 1, 1)
    logs, events = u0.plan
    first = r.write(u0, logs, settle=False)
    second = r.write(u0, events, settle=False)
    other = r.write(u1, next(iter(u1.plan)), settle=False)
    assert r.call("lose_lease", 0) == 2
    assert r.call("settle_write", second)
    assert r.call("settle_write", second) is None
    assert r.call("inspect", u0.id, events, 2) is None  # other predecessor still unresolved
    assert r.call("settle_write", other)  # unrelated shard's lease is unchanged
    assert r.call("settle_write", first)
    r.load(0)
    r.load(1)


def attempt_across_recovery(r):
    r.call("register", "a")
    r.put("a", r.batch("recovered"))
    unit = r.ready()
    part = next(iter(unit.plan))
    first = r.write(unit, part, settle=False)
    image = r.call("checkpoint_metadata")
    assert r.call("settle_write", first, False) is False
    second = r.write(unit, part, settle=False)
    r.call("lose_lease")
    fail_metadata(r, image, complete=True)
    # Restored image has first still admitted, independently retained
    # external authority has only second. Old terminal evidence must not drain it.
    assert r.call("settle_write", first, False) is None
    assert not r.call("recover_metadata")
    assert r.call("settle_write", second, False) is False
    assert r.call("settle_write", second, True) is None
    assert r.call("recover_metadata")
    assert not r.call("submit", second.ticket)
    third = r.write(r.m.units[unit.id], part, settle=False)
    assert len({a.attempt_id for a in (first, second, third)}) == 3
    assert r.call("settle_write", first, True) is None
    assert r.call("settle_write", second, False) is None
    assert r.call("settle_write", third)
    r.load()


def attempt_across_restore(r):
    r.call("register", "a")
    backup = r.call("backup")
    r.put("a", r.batch("restored"))
    unit = r.ready()
    part = next(iter(unit.plan))
    first = r.write(unit, part, settle=False)
    r.call("begin_restore", backup)
    assert not r.call("install_restore")
    assert r.call("settle_write", first)
    assert r.call("install_restore")
    # Isolate target incarnation from epoch: even a current epoch cannot
    # authorize a proposal for the retired physical target.
    assert not r.call("submit", first.ticket._replace(epoch=r.m.epochs[0]))
    second = r.write(unit, part, settle=False)
    assert second.incarnation != first.incarnation and second.attempt_id != first.attempt_id
    assert r.call("settle_write", first, False) is None
    assert r.call("settle_write", first, True) is None
    assert r.call("settle_write", second)
    r.load()
    assert r.call("restore_generations")
    assert r.call("reopen")
    assert r.call("settle_write", first) is None


def attempt_across_restore_recovery(r):
    r.call("register", "a")
    backup = r.call("backup")
    r.put("a", r.batch("restored-recovered"))
    unit = r.ready()
    part = next(iter(unit.plan))
    first = r.write(unit, part, settle=False)
    image = r.call("checkpoint_metadata")
    r.call("begin_restore", backup)
    assert r.call("settle_write", first)
    assert r.call("install_restore")
    second = r.write(unit, part, settle=False)
    fail_metadata(r, image, complete=True)
    # PG has rolled back to the old target and attempt, but the actual
    # external write remains on the installed replacement target.
    assert r.call("settle_write", first) is None
    assert not r.call("recover_metadata")
    assert r.call("settle_write", second)
    assert r.call("settle_write", second, False) is None
    assert r.call("recover_metadata")
    r.load()
    assert r.call("restore_generations")
    assert r.call("reopen")


def randomized_authority(r):
    rng = r.rng
    if rng.randrange(2):
        # Use independently chosen target/table, fault timing, exact probes
        # and terminal append outcomes, not a selected seed or witness count.
        r.call("register", "a")
        r.put("a", r.batch("history", *(Record(r.m.now - i * DAY) for i in range(1 + rng.randrange(4)))))
        r.load()
        image = r.call("checkpoint_metadata")
        uid, part = rng.choice(tuple(r.m.parts))
        good = r.m.parts[uid, part]
        damage = rng.choice(((), good + good, good))
        before_freeze = bool(rng.randrange(2))
        if before_freeze:
            # Before the freeze, make the damaged physical rows journal-hidden
            # so this tests reconciliation rather than an already visible error.
            r.call("delete", 1, "alice")
            r.call("replace_part_rows", uid, part, damage)
        if rng.randrange(2):
            r.call("begin_put", "a", (r.batch("late"),))
        fail_metadata(r, image, complete=True)
        if not before_freeze:
            r.call("replace_part_rows", uid, part, damage)
        if rng.randrange(2):
            r.call("replace_part_rows", uid, part, good)
        if r.oracle.pending_puts:
            r.call("settle_put", "a", bool(rng.randrange(2)))
        r.call("replace_part_rows", uid, part, good)
        if damage == good:
            assert r.call("recover_metadata")
            r.load()
        else:
            assert not r.call("recover_metadata")
            r.blocked = "metadata"
    else:
        r.call("register", "a")
        now = r.m.now
        r.put("a", r.batch("history", Record(now - DAY), Record(now), Record(now, edge=True)),
              r.batch("other", project=2))
        r.load()
        backup = r.call("backup")
        for project in (1, 2):
            assert r.call("cache_result", project)
            assert r.call("read_cached_result", project)
        image = r.call("checkpoint_metadata")
        version = r.call("publish")
        r.put("a")
        r.load()
        gen = r.call("begin_generation", 1, 0, version, 0)
        days = list(r.m.generations[gen].chunks)
        rng.shuffle(days)
        for day in days:
            assert r.call("fill_generation", gen, day)
            if rng.randrange(2):
                assert r.call("read_cached_result", 1)
            assert r.call("mark_generation", gen, day)
        assert r.call("cutover", gen)
        assert r.call("read_cached_result", 1) is None
        assert r.call("read_cached_result", 2)
        assert r.call("cache_result", 1)
        if rng.randrange(2):
            fail_metadata(r, image, complete=True)
            assert r.call("recover_metadata")
            assert r.call("read_cached_result", 1) is None
            assert r.call("read_cached_result", 2) is None
        else:
            r.restore_from(backup)
            assert r.call("read_cached_result", 1) is None
            assert r.call("read_cached_result", 2) is None
        assert r.call("cache_result", 1)
        assert r.call("read_cached_result", 1)
        if rng.randrange(2):
            r.call("delete", 1, rng.choice(("alice", "absent")))
            assert r.call("read_cached_result", 1) is None


def corrupt_backup_prefix(r):
    r.call("register", "a")
    r.put("a", r.batch("history", Record(r.m.now, "alice"), Record(r.m.now, "bob")))
    r.load()
    r.call("delete", 1, "alice")
    unit = next(iter(r.m.units.values()))
    part = next(p for p in unit.plan if p.table == "logs")
    good = unit.plan[part]
    wrong = part._replace(partition=part.partition + 1)
    r.call("replace_part_rows", unit.id, wrong, good[:1])
    backup = r.call("backup")
    r.call("replace_part_rows", unit.id, wrong, None)
    r.call("begin_restore", backup)
    assert not r.call("install_restore")
    assert not r.call("reopen")
    # Explicit repair of the synthetic backing image using the preserved
    # original membership, not a second snapshot of the bad target.
    r.call("replace_backup_part_rows", backup, unit.id, wrong, None)
    assert r.call("install_restore")
    assert r.call("restore_generations")
    assert r.call("reopen")


def corrupt_restore_target(r):
    r.call("register", "a")
    r.put("a", r.batch("history", Record(r.m.now, "alice"), Record(r.m.now, "bob")))
    r.load()
    backup = r.call("backup")
    unit = next(iter(r.m.units.values()))
    part = next(p for p in unit.plan if p.table == "events")
    good = unit.plan[part]
    r.call("delete", 1, "alice")
    r.call("begin_restore", backup)
    assert r.call("install_restore")
    assert r.call("restore_generations")
    wrong = part._replace(partition=part.partition + 1)
    r.call("replace_part_rows", unit.id, wrong, good[:1])
    assert not r.call("reopen")
    r.call("replace_part_rows", unit.id, wrong, None)
    assert r.call("reopen")


def settled_hidden_physical(r):
    r.call("register", "a")
    r.put("a", r.batch("history", Record(r.m.now, "alice"), Record(r.m.now, "bob")))
    r.load()
    r.call("delete", 1, "alice")
    unit = next(iter(r.m.units.values()))
    part = next(p for p in unit.plan if p.table == "logs")
    r.call("replace_part_rows", unit.id, part._replace(partition=part.partition + 1), unit.plan[part][:1])
    assert r.call("purge", 1, "alice")


def ordinary_events_expire(r):
    r.call("register", "a")
    now = r.m.now
    r.put("a", r.batch("history", Record(now - DAY), Record(now)))
    r.load()
    backup = r.call("backup")
    assert r.call("cache_result", 1)
    version = r.call("publish")
    r.put("a")
    r.load()
    gen = r.call("begin_generation", 1, 0, version, 0)
    days = sorted(r.m.generations[gen].chunks)
    for day in days:
        assert r.call("fill_generation", gen, day)
        assert r.call("mark_generation", gen, day)
    r.call("expire_logs", now)
    r.call("expire_events", now)
    assert r.call("read_cached_result", 1) is None
    assert r.call("cutover", gen)
    # Cleanup of published expired events must not resurrect the prior
    # generation, including after an older backup is restored.
    r.call("expire_events", now)
    r.restore_from(backup)
    assert {row.record.ts for row in r.m.visible("events")} == {now}
    assert all(row.record.ts >= now for rows in r.m.generated.values() for row in rows)
    # A late historical event can be physically admitted before its
    # unit settles, but the event TTL still hides it and dirties the bucket.
    r.put("a", r.batch("late", Record(now - 1)))
    unit = r.ready()
    for part in unit.plan:
        r.write(unit, part)
        assert r.call("mark", unit.id, (part.table, part.chunk), r.m.epochs[0])
    assert r.call("finish", unit.id, r.m.epochs[0])
    r.call("expire_events", now)
    assert {row.record.ts for row in r.m.visible("events")} == {now}

    # Expiry must also invalidate an eligible, independently clean bucket
    # containing a visible write of a unit that has not finished.
    r.call("advance", 10)
    r.put("a")
    r.load()
    r.put("a", r.batch("unfinished", Record(now + 1)))
    unit = r.ready()
    for part in unit.plan:
        r.write(unit, part)
    r.drain_rollups()
    r.call("expire_events", now + 2)
    assert not r.m.visible("events")
    for part in unit.plan:
        assert r.call("mark", unit.id, (part.table, part.chunk), r.m.epochs[0])
    assert r.call("finish", unit.id, r.m.epochs[0])
    r.call("expire_events", now + 2)


def organization_hard_cap(r):
    r.call("set_hard_cap", 450)
    r.call("register", "a")
    r.call("register", "b", 1)
    r.put("a", r.batch("first", Record(r.m.now, size=300)))
    r.load()
    backup = r.call("backup")
    image = r.call("checkpoint_metadata")
    second = r.batch("second", Record(r.m.now, size=200), Record(r.m.now, size=200), project=2)
    r.put("b", second)
    r.load(1)
    assert sum(sum(c.values()) for c in r.m.ledger.values()) == 450
    fail_metadata(r, image, complete=True)
    assert r.call("recover_metadata")
    r.restore_from(backup)
    original = r.call("read_ledger")
    r.put("b", second)
    r.load(1)
    r.put("a", r.batch("over-the-cap"))
    r.load()
    assert r.call("read_ledger") == original
    assert len(r.m.visible("logs")) == 4


CASES = {
    "unique-admission-logs": (unique_admission, 8),
    "unique-admission-events": (unique_event_admission, 8),
    "attempt-identity-independent-of-dedup-window": (attempt_dedup_window, 8),
    "attempt-exclusion-per-physical-part-and-lease-per-shard": (attempt_parallel_parts, 8),
    "stale-epoch-without-duplicate": (stale_epoch_without_duplicate, 8),
    "attempt-authority-across-metadata-recovery": (attempt_across_recovery, 8),
    "attempt-authority-across-target-restore": (attempt_across_restore, 8),
    "attempt-authority-across-target-restore-and-metadata-rollback": (attempt_across_restore_recovery, 8),
    "cache-late-closed-bucket-authority": (cache_late_range_authority, 8),
    "physical-part-authority-over-repair-subsets": (unresolved_part_authority, 8),
    "metadata-mismatch-during-freeze-is-monotone": (metadata_frozen_damage, 8),
    "metadata-frozen-generation-mismatch": (metadata_frozen_generation_damage, 8),
    "metadata-exact-observation-is-not-damage": (metadata_exact_observation, 8),
    "metadata-slot-payload-mismatch": (metadata_slot_payload_mismatch, 8),
    "cache-publication-authority": (cache_publication_authority, 8),
    "cache-restore-incarnation": (cache_restore_authority, 8),
    "cache-metadata-incarnation": (cache_metadata_authority, 8),
    "cache-deletion-epoch": (cache_deletion_authority, 8),
    "base-mark-requires-exact-physical-membership": (base_mark_exact, 8),
    "base-finish-rechecks-marked-physical-membership": (base_finish_exact, 8),
    "metadata-preexisting-hidden-duplicate": (metadata_preexisting_damage, 8),
    "metadata-preexisting-hidden-move": (metadata_preexisting_move, 8),
    "restore-rejects-corrupt-retained-prefix": (corrupt_backup_prefix, 8),
    "restore-reopen-requires-exact-target": (corrupt_restore_target, 8),
    "settled-physical-membership-includes-hidden-rows": (settled_hidden_physical, 8),
    "ordinary-event-expiry-and-restore": (ordinary_events_expire, 8),
    "organization-hard-cap-across-finish-and-replay": (organization_hard_cap, 8),
    "metadata-registration": (metadata_registration, 8),
    "metadata-unknown-boundary": (metadata_unknown_boundary, 8),
    "metadata-external-unverified": (metadata_external_unverified, 8),
    "metadata-external-mismatch": (metadata_external_mismatch, 8),
    "metadata-late-put": (metadata_late_put, 8),
    "metadata-retired-owner": (metadata_retired_owner, 8),
    "metadata-recovered-retired-owner": (metadata_recovered_retired_owner, 8),
    "metadata-current-image": (metadata_current_image, 8),
    "metadata-admitted": (metadata_admitted, 8),
    "metadata-recovered-admission": (metadata_recovered_admission, 8),
    "metadata-finish": (metadata_finish, 8),
    "metadata-atomic-finish-abort": (metadata_atomic_finish_abort, 8),
    "metadata-visibility": (metadata_visibility, 8),
    "metadata-rollup-revision": (metadata_rollup_revision, 8),
    "metadata-recovered-publication": (metadata_recovered_publication, 8),
    "metadata-recovered-visibility": (metadata_recovered_visibility, 8),
    "privacy-pending": (privacy_pending, 8),
    "privacy-cutover": (privacy_cutover, 8),
    "privacy-prepare": (privacy_prepare, 8),
    "privacy-unknown-origin": (privacy_unknown_origin, 8),
    "privacy-current-pin": (privacy_current_pin, 8),
    "privacy-restore-replay": (privacy_restore_replay, 8),
    "privacy-restore-generation": (privacy_restore_generation, 8),
    "privacy-restore-retired-source": (privacy_restore_retired_source, 8),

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

# An unavailable checkpoint is a safety outcome, not a drained/no-loss run.
BLOCKED_CASES = {
    "metadata-mismatch-during-freeze-is-monotone": "metadata",
    "metadata-frozen-generation-mismatch": "metadata",
    "metadata-slot-payload-mismatch": "metadata",
    "metadata-preexisting-hidden-duplicate": "metadata",
    "metadata-preexisting-hidden-move": "metadata",
    "metadata-registration": "metadata",
    "metadata-unknown-boundary": "metadata",
    "metadata-external-unverified": "metadata",
    "metadata-external-mismatch": "metadata",
    "metadata-late-put": "metadata",
    "metadata-retired-owner": "metadata",
    "metadata-admitted": "metadata",
    "metadata-finish": "metadata",
    "metadata-visibility": "metadata",
    "metadata-rollup-revision": "metadata",
    "metadata-recovered-visibility": "privacy",
    "privacy-pending": "privacy",
    "privacy-cutover": "privacy",
    "privacy-prepare": "privacy",
    "privacy-current-pin": "privacy",
    "privacy-restore-replay": "privacy",
    "privacy-restore-generation": "privacy",
    "privacy-restore-retired-source": "privacy",
}


# Each control runs an actual named schedule with exactly one safeguard disabled.
# The tuple is (case, invariant, diagnostic prefix, exact checkpoint).
# All four identify the intended violation rather than an unrelated failure.
CONTROLS = {
    "ignore-dedup-token": ("attempt-identity-independent-of-dedup-window", 1, "terminal receipt produced different physical effects", 17),
    "terminal-by-ticket-frozen": ("attempt-authority-across-metadata-recovery", 1, "terminal receipt lacks exact outstanding attempt authority", 18),
    "terminal-cross-incarnation": ("attempt-authority-across-target-restore", 1, "terminal receipt lacks exact outstanding attempt authority", 20),
    "terminal-by-ticket": ("unique-admission-logs", 1, "terminal receipt lacks exact outstanding attempt authority", 15),
    "terminal-by-ticket-events": ("unique-admission-events", 2, "terminal receipt lacks exact outstanding attempt authority", 15),
    "reuse-attempt-id": ("unique-admission-logs", 1, "physical attempt identity reused or not freshly allocated", 14),
    "accept-duplicate-receipt": ("unique-admission-logs", 1, "terminal receipt lacks exact outstanding attempt authority", 21),
    "terminal-by-id": ("unique-admission-logs", 1, "terminal receipt lacks exact outstanding attempt authority", 19),
    "no-admission-epoch-fence": ("stale-epoch-without-duplicate", 1, "stale epoch admitted", 12),
    "reuse-cache-after-dirty-range": ("cache-late-closed-bucket-authority", 2, "invalidated cached result authority reused", 50),
    "cache-capture-over-unresolved": ("cache-late-closed-bucket-authority", 5, "cache captured with unresolved write", 48),
    "probe-unresolved-part": ("physical-part-authority-over-repair-subsets", 1, "physical part probed before terminal settlement", 13),
    "admit-unresolved-part": ("physical-part-authority-over-repair-subsets", 1, "physical part admitted before terminal settlement", 14),
    "reuse-cache-after-deletion": ("cache-deletion-epoch", 2, "invalidated cached result authority reused", 24),
    "forget-frozen-mismatch": ("metadata-mismatch-during-freeze-is-monotone", 4, "metadata reopened without complete recovery qualification", 25),
    "snapshot-slot-recovery": ("metadata-slot-payload-mismatch", 4, "metadata reopened without complete recovery qualification", 24),
    "reuse-cache-after-publication": ("cache-publication-authority", 2, "superseded cached event visible", 38),
    "reuse-cache-after-restore": ("cache-restore-incarnation", 2, "invalidated cached result authority reused", 43),
    "reuse-cache-after-metadata-recovery": ("cache-metadata-incarnation", 2, "invalidated cached result authority reused", 27),
    "inspect-enumerated-part-only": ("base-finish-rechecks-marked-physical-membership", 2, "base repair admitted with misplaced or extra physical rows", 21),
    "set-base-mark": ("base-mark-requires-exact-physical-membership", 1, "base mark lacks exact physical membership", 21),
    "enumerated-base-mark": ("base-mark-requires-exact-physical-membership", 1, "base mark lacks exact physical membership", 18),
    "marks-only-base-finish": ("base-finish-rechecks-marked-physical-membership", 2, "base finish lacks exact physical membership", 22),
    "forget-preexisting-mismatch": ("metadata-preexisting-hidden-move", 4, "metadata reopened without complete recovery qualification", 29),
    "snapshot-corrupt-recovery": ("metadata-preexisting-hidden-duplicate", 4, "metadata reopened without complete recovery qualification", 25),
    "trust-corrupt-backup": ("restore-rejects-corrupt-retained-prefix", 1, "restore installed corrupt retained base prefix", 26),
    "unchecked-restore-reopen": ("restore-reopen-requires-exact-target", 2, "base target lacks exact physical effects", 27),
    "retain-hidden-purged-copy": ("settled-physical-membership-includes-hidden-rows", 1, "base target lacks exact physical effects", 26),
    "expire-only-finished-events": ("ordinary-event-expiry-and-restore", 5, "rollup differs from base", 97),
    "ignore-event-expiry": ("ordinary-event-expiry-and-restore", 2, "expired event visible", 44),
    "ignore-hard-cap": ("organization-hard-cap-across-finish-and-replay", 3, "meter exceeds organization hard cap", 43),
    "unqualified-install_rollups": ("metadata-rollup-revision", 4, "metadata-unqualified operation install_rollups", 37),
    "trust-rolled-back-image": ("metadata-registration", 4, "metadata reopened without complete recovery qualification", 9),
    "infer-metadata-boundary": ("metadata-unknown-boundary", 4, "metadata reopened without complete recovery qualification", 4),
    "ignore-external-reconciliation": ("metadata-external-mismatch", 4, "metadata reopened without complete recovery qualification", 24),
    "unqualified-register": ("metadata-registration", 4, "metadata-unqualified operation register", 5),
    "unqualified-ack": ("metadata-late-put", 4, "metadata-unqualified operation ack", 8),
    "unqualified-discover": ("metadata-retired-owner", 4, "metadata-unqualified operation discover", 31),
    "unqualified-submit": ("metadata-admitted", 4, "metadata-unqualified operation submit", 14),
    "ignore-recovery-drain": ("metadata-recovered-admission", 4, "metadata reopened without complete recovery qualification", 16),
    "unqualified-finish": ("metadata-finish", 4, "metadata-unqualified operation finish", 21),
    "metadata-consumer-leak": ("metadata-finish", 3, "metadata-unqualified consumer read_ledger", 24),
    "partial-finish-on-abort": ("metadata-atomic-finish-abort", 3, "meter differs from first eligible finish", 19),
    "metadata-visible": ("metadata-visibility", 6, "metadata-unqualified target exposed rows", 45),
    "metadata-cache-leak": ("metadata-visibility", 6, "metadata-unqualified cached result exposed", 45),
    "privacy-prepare": ("privacy-prepare", 6, "privacy-unqualified prepare", 10),
    "privacy-stale-admission": ("privacy-pending", 6, "privacy-unqualified submit", 67),
    "privacy-unsafe-generation": ("privacy-pending", 6, "privacy-unqualified fill_generation", 72),
    "privacy-old-cutover": ("privacy-cutover", 6, "privacy-unqualified cutover", 53),
    "privacy-unsafe-replay": ("privacy-restore-replay", 6, "privacy-unqualified inspect", 25),
    "privacy-unsafe-replay-admission": ("privacy-restore-replay", 6, "privacy-unqualified submit", 26),
    "privacy-restore-generation": ("privacy-restore-generation", 6, "privacy-unqualified restore_generations", 57),
    "privacy-cache-leak": ("privacy-unknown-origin", 6, "privacy-restricted cached result exposed", 23),
    "privacy-visible": ("privacy-unknown-origin", 6, "privacy-restricted row visible", 23),
    "privacy-no-invalidation": ("privacy-cutover", 5, "privacy restriction did not invalidate clean rollup", 52),
    "select-unknown-origin": ("privacy-cutover", 2, "hidden generation fill differs from pinned membership", 50),
    "idle-means-ended": ("out-of-order-stream-and-late-put-after-idle", 4, "watermark overshot in-flight PUT", 24),
    "expire-batch-owner": ("retry-discovered-after-batch-owner-expiry", 1, "write ticket differs from exact missing membership", 33),
    "no-admission-fence": ("paused-holder-resumes-after-token-expiry", 1, "stale epoch admitted", 24),
    "no-predecessor-drain": ("old-server-write-completes-during-takeover", 1, "shard probed before predecessor settlement", 14),
    "any-row-is-part": ("partition-probe-must-check-membership", 1, "base mark lacks exact physical membership", 16),
    "repin-on-replay": ("crash-then-new-snapshot-and-skipped-version", 1, "write ticket differs from exact missing membership", 14),
    "bill-skipped": ("delete-during-in-flight-insert", 3, "meter differs from first eligible finish", 22),
    "delete-only-physical": ("delete-during-in-flight-insert", 6, "deleted row visible", 14),
    "append-backfill-retry": ("backfill-live-late-strict-and-expired-source", 2, "hidden generation fill differs from pinned membership", 64),
    "supersede-by-time": ("backfill-live-late-strict-and-expired-source", 2, "missing committed event", 66),
    "clean-cutover": ("reparse-1000-and-drain-rollups", 5, "rollup differs from base", 39),
    "stale-rollup": ("dirty-rollup-cannot-lose-newer-invalidation", 5, "rollup differs from base", 34),
    "open-restore": ("restore-older-clickhouse-with-deletion-and-cutover", 6, "restore exposed a partial target", 47),
    "keep-restore-marks": ("restore-older-clickhouse-with-deletion-and-cutover", 1, "base finish lacks exact physical membership", 49),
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
    profile = rng.randrange(16)
    if profile == 15:
        choice = rng.randrange(12)
        if choice >= 6:
            rng.choice((unique_admission, unique_event_admission, attempt_dedup_window,
                        attempt_parallel_parts, stale_epoch_without_duplicate,
                        attempt_across_recovery, attempt_across_restore, attempt_across_restore_recovery))(r)
            r.done()
            return profile
        if choice == 0:
            rng.choice((metadata_frozen_generation_damage, metadata_slot_payload_mismatch))(r)
        elif choice == 1:
            cache_late_range_authority(r)
        elif choice == 2:
            unresolved_part_authority(r)
        else:
            randomized_authority(r)
        r.done()
        return profile
    if profile == 14:
        rng.choice((base_mark_exact, base_finish_exact, metadata_preexisting_damage,
                    metadata_preexisting_move, corrupt_backup_prefix, corrupt_restore_target,
                    settled_hidden_physical, ordinary_events_expire, organization_hard_cap))(r)
        r.done()
        return profile
    if profile >= 9:
        if profile == 9:
            metadata_load_interleaving(r)
        elif profile == 10:
            rng.choice((metadata_registration, metadata_unknown_boundary, metadata_late_put,
                        metadata_retired_owner, metadata_admitted, metadata_recovered_admission,
                        metadata_finish, metadata_atomic_finish_abort, metadata_visibility, metadata_recovered_visibility,
                        metadata_rollup_revision, metadata_recovered_publication,
                        metadata_recovered_retired_owner, metadata_current_image,
                        metadata_external_unverified, metadata_external_mismatch))(r)
        elif profile == 11:
            rng.choice((privacy_pending, privacy_cutover, privacy_prepare,
                        privacy_restore_replay, privacy_restore_generation, privacy_unknown_origin,
                        privacy_current_pin, privacy_restore_retired_source))(r)
        elif profile == 12:
            metadata_visibility_interleaving(r)
        else:
            privacy_interleaving(r)
        r.done()
        return profile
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
