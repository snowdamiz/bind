"""Bounded collection and publication for the reviewed synthetic preflight only."""
import hashlib
import json
import os
import selectors
import stat
import time
from pathlib import Path

K = 1024
FILE = STREAM = 16 * K
LIVE = 64 * K
INODES = 32
RAW_TOTAL = 256 * K
META = 8 * K
MANIFEST = 16 * K
STATUS = 4 * K
UPLOAD = 512 * K


class Refusal(Exception):
    pass


def require(condition, code):
    if not condition:
        raise Refusal(code)


def encode(value, cap):
    data = (json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False) + "\n").encode()
    require(len(data) <= cap, "metadata-limit")
    return data


def bounded_read(path, cap):
    # Reject before allocating/copying metadata or a sparse file's logical bytes.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as source:
        before = os.fstat(source.fileno())
        require(stat.S_ISREG(before.st_mode) and 0 <= before.st_size <= cap, "file-limit-or-kind")
        raw = source.read(cap + 1)
        after = os.fstat(source.fileno())
        identity = lambda st: (st.st_dev, st.st_ino, st.st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns)
        require(len(raw) == before.st_size <= cap and identity(before) == identity(after), "file-changed")
        return raw


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def atom(path, data, mode=None):
    tmp = path.with_name(path.name + ".tmp")
    with tmp.open("xb") as dest:
        dest.write(data)
        dest.flush()
        if mode is not None:
            os.fchmod(dest.fileno(), mode)
        os.fsync(dest.fileno())
    os.replace(tmp, path)


class Budget:
    """Single owner: selector serializes every reservation, including both streams."""
    def __init__(self, cap):
        self.cap, self.used = cap, 0

    def prefix(self, data, remaining):
        n = min(len(data), remaining, self.cap - self.used)
        require(n >= 0, "budget-underflow")
        self.used += n
        return data[:n]

    def reserve(self, count):
        require(0 <= count <= self.cap - self.used, "cumulative-limit")
        self.used += count


def collect(children, lane, total, seconds, sub_lane=None):
    """Children already launched under one owner. Caller always tears owner down."""
    streams = {(i, kind): bytearray() for i in range(len(children)) for kind in ("stdout", "stderr")}
    command = Budget(total)
    deadline = time.monotonic() + seconds
    reason = "exit"
    with selectors.DefaultSelector() as sel:
        for i, child in enumerate(children):
            for kind in ("stdout", "stderr"):
                pipe = getattr(child, kind)
                os.set_blocking(pipe.fileno(), False)
                sel.register(pipe, selectors.EVENT_READ, (i, kind))
        while sel.get_map() or any(p.poll() is None for p in children):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                reason = "timeout"
                break
            for key, _ in sel.select(min(remaining, 0.05)):
                dest = streams[key.data]
                n = min(STREAM - len(dest), command.cap - command.used)
                if sub_lane is not None:
                    n = min(n, sub_lane.cap - sub_lane.used)
                allowance = min(n, lane.cap - lane.used)
                require(allowance >= 0, "budget-underflow")
                try:
                    raw = os.read(key.fileobj.fileno(), min(4096, allowance + 1))
                except BlockingIOError:
                    continue
                if not raw:
                    sel.unregister(key.fileobj)
                    continue
                kept = lane.prefix(raw, n)
                command.reserve(len(kept))
                if sub_lane is not None:
                    sub_lane.reserve(len(kept))
                dest.extend(kept)
                if len(kept) < len(raw):
                    if len(dest) == STREAM:
                        reason = "stream-limit"
                    elif command.used == command.cap:
                        reason = "command-total-limit"
                    else:
                        reason = "lane-total-limit"
                    break
            if reason != "exit":
                break
    require(sum(map(len, streams.values())) == command.used, "capture-accounting")
    return reason, {key: bytes(value) for key, value in streams.items()}


def read_boundary(reader, lane, cap):
    """For an explicitly bounded streaming body reader; not a network client."""
    result = bytearray()
    while True:
        allowance = min(cap - len(result), lane.cap - lane.used)
        require(allowance >= 0, "budget-underflow")
        count = min(4096, allowance + 1)
        raw = reader.read(count)
        require(isinstance(raw, bytes) and len(raw) <= count, "reader-contract")
        if not raw:
            return "exit", bytes(result)
        kept = lane.prefix(raw, cap - len(result))
        result.extend(kept)
        if len(kept) < len(raw):
            return "stream-limit" if len(result) == cap else "lane-total-limit", bytes(result)


def inventory(directory, names):
    found = set()
    with os.scandir(directory) as entries:
        for entry in entries:
            require(entry.name in names and entry.name not in found, "unexpected-receipt")
            require(entry.is_file(follow_symlinks=False), "receipt-kind")
            found.add(entry.name)
    require(found == set(names), "missing-receipt")


def terminal_row(wanted):
    return {"expected": wanted, "executed": True,
            "state": "refused" if wanted == "cumulative-refused-before-launch" else "successful",
            "observed": wanted, "cleanup": "verified", "reason": None}


def seal(raw, caps, rows, expected, staging, published, *, before_publish=None, after_copy=None):
    """All required receipts must exist; stage is never an upload path.

    The before_publish callback is a deterministic interruption hook for the
    synthetic control. The caller owns both fresh paths on the same filesystem.
    """
    require(set(rows) == set(expected), "missing-phase")
    for name, wanted in expected.items():
        row = rows[name]
        require(row == terminal_row(wanted), "incomplete-phase")
    require(len(caps) <= 64 and not {"manifest.json", "status.json"} & set(caps)
            and all(Path(n).name == n and not n.startswith(".") and 0 <= cap <= UPLOAD
                    for n, cap in caps.items()), "receipt-schema")
    inventory(raw, caps)
    require(not os.path.lexists(published) and not os.path.lexists(staging), "publication-exists")
    staging.mkdir(mode=0o700)
    files = {}
    spent = 0
    for name, cap in sorted(caps.items()):
        require(Path(name).name == name and not name.startswith("."), "receipt-name")
        data = bounded_read(raw / name, min(cap, UPLOAD - MANIFEST - STATUS - spent))
        spent += len(data)
        atom(staging / name, data)
        files[name] = {"bytes": len(data), "sha256": digest(data)}
        if after_copy:
            after_copy()
    status = encode({"schema": 1, "qualification": False, "status": "synthetic-only",
                     "phases": rows}, STATUS)
    atom(staging / "status.json", status)
    files["status.json"] = {"bytes": len(status), "sha256": digest(status)}
    manifest = encode({"schema": 1, "files": files, "payload_bytes": spent + len(status)}, MANIFEST)
    atom(staging / "manifest.json", manifest)
    require(spent + len(status) + len(manifest) <= UPLOAD, "upload-limit")
    inventory(staging, set(caps) | {"status.json", "manifest.json"})
    for name, entry in files.items():
        require(digest(bounded_read(staging / name, entry["bytes"])) == entry["sha256"], "staged-hash")
    if before_publish:
        before_publish()
    # Nothing after rename is needed to complete the bundle.
    for path in staging.iterdir():
        path.chmod(0o644)
    staging.chmod(0o755)
    staging.rename(published)
