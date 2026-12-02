"""Opt-in test-only relay. A reviewed supervisor owns the immutable plan and cgroup.

No transparent compiler replacement, shell, install, network, or task build.
Only invoke a plan-bound executable with exact strings/cwd/env/identity.
"""
import contextlib
import fcntl
import hashlib
import json
import os
import re
import selectors
import signal
import stat
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "diagnostic-containment"))
from containment import Budget, Refusal, atom, bounded_read, digest, encode, inventory, require

K = 1024
STREAM = 64 * K
COMMAND = 2 * STREAM
LANE = 16 * 1024 * K
PLAN = STATE = 64 * K
META = 4 * K
PROOF = 64 * K
MANIFEST = 256 * K
STATUS = 64 * K
UPLOAD = 24 * 1024 * K
MAX_CALLS = 132
MAX_MEMBERS = 620
REFUSED = 125
HEX = re.compile(r"[0-9a-f]{64}")
LABEL = re.compile(r"[a-zA-Z0-9_-]{1,48}")


def strict(raw):
    def pairs(items):
        result = {}
        for k, v in items:
            require(k not in result, "duplicate-key")
            result[k] = v
        return result
    return json.loads(raw, object_pairs_hook=pairs, parse_constant=lambda _: (_ for _ in ()).throw(Refusal("json-constant")))


def hash_file(path, maximum):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        before = os.fstat(stream.fileno())
        require(stat.S_ISREG(before.st_mode) and 0 <= before.st_size <= maximum, "identity-file-bound")
        sha = hashlib.sha256()
        left = before.st_size
        while left:
            raw = stream.read(min(1024 * K, left))
            require(bool(raw), "identity-short-read")
            sha.update(raw)
            left -= len(raw)
        require(not stream.read(1), "identity-growth")
        after = os.fstat(stream.fileno())
        identity = lambda s: (s.st_dev, s.st_ino, s.st_mode, s.st_size, s.st_mtime_ns, s.st_ctime_ns)
        require(identity(before) == identity(after), "identity-changed")
        return {"bytes": before.st_size, "sha256": sha.hexdigest()}


def absolute(value):
    require(isinstance(value, str) and len(value) <= 4096 and "\x00" not in value, "path-schema")
    p = Path(value)
    require(p.is_absolute() and p.resolve(strict=True) == p, "noncanonical-path")
    return p


def project_digest(path):
    # Immutable input projection only. Declared output paths must be separate.
    root = absolute(str(path))
    require(root.is_dir(), "project-kind")
    entries, spent = {}, 0
    def scan(directory):
        nonlocal spent
        for p in directory.iterdir():
            name = p.relative_to(root).as_posix()
            require(len(entries) < 128 and len(name) <= 256 and not p.is_symlink(), "project-inventory")
            if p.is_dir():
                entries[name] = {"kind": "directory"}
                scan(p)
            else:
                record = hash_file(p, 8 * 1024 * K - spent)
                spent += record["bytes"]
                entries[name] = {"kind": "file", **record}
    scan(root)
    return digest(encode(entries, PLAN))


def schema(plan):
    require(set(plan) == {"schema", "target", "contexts", "owner", "scratch", "raw_cap", "proof_cap", "calls"} and plan["schema"] == 1, "plan-schema")
    target = plan["target"]
    require(set(target) == {"path", "sha256", "source", "toolchain", "provenance", "provenance_sha256"}
            and all(HEX.fullmatch(target[x]) for x in ("sha256", "source", "toolchain", "provenance_sha256")),
            "target-schema")
    for p in (target["path"], target["provenance"], plan["scratch"]):
        absolute(p)
    require(type(plan["raw_cap"]) is int and 0 < plan["raw_cap"] <= LANE
            and type(plan["proof_cap"]) is int and 0 <= plan["proof_cap"] <= PROOF, "plan-limits")
    require(1 <= len(plan["contexts"]) <= MAX_CALLS, "contexts")
    for name, context in plan["contexts"].items():
        require(LABEL.fullmatch(name) and set(context) == {"cwd", "project", "project_sha256", "env"}
                and HEX.fullmatch(context["project_sha256"]), "context-schema")
        absolute(context["cwd"]); absolute(context["project"])
        env = context["env"]
        require(isinstance(env, dict) and len(env) <= 32 and all(re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]{0,63}", k)
                and isinstance(v, str) and "\x00" not in v and len(v) <= 1024 for k, v in env.items()), "env-schema")
    owner = plan["owner"]
    require(owner is None or (set(owner) == {"cgroup", "mount_ns", "scratch_dev", "target_dev", "receipt_dev"}
            and re.fullmatch(r"0::/bind-nested-relay-[a-zA-Z0-9-]{1,80}", owner["cgroup"])
            and re.fullmatch(r"mnt:\[[0-9]+\]", owner["mount_ns"])
            and all(type(owner[x]) is int and owner[x] > 0 for x in ("scratch_dev", "target_dev", "receipt_dev"))),
            "owner-schema")
    calls = plan["calls"]
    require(1 <= len(calls) <= MAX_CALLS and plan["raw_cap"] + plan["proof_cap"] + len(calls) * META
            + MANIFEST + STATUS + 2 * PLAN + META <= UPLOAD, "receipt-reserve")
    proofs = set()
    for key, row in calls.items():
        require(LABEL.fullmatch(key) and set(row) == {"args", "context", "total", "seconds", "exit", "proof"},
                "call-schema")
        require(row["context"] in plan["contexts"] and isinstance(row["args"], list) and len(row["args"]) <= 32 and all(isinstance(v, str)
                and len(v) <= 4096 and "\x00" not in v for v in row["args"])
                and type(row["total"]) is int and 0 < row["total"] <= COMMAND
                and type(row["seconds"]) is int and 1 <= row["seconds"] <= 20
                and type(row["exit"]) is int and -31 <= row["exit"] <= 255, "call-bounds")
        proof = row["proof"]
        if proof is not None:
            require(set(proof) == {"name", "cap"} and LABEL.fullmatch(proof["name"])
                    and proof["name"] not in proofs and type(proof["cap"]) is int
                    and 0 < proof["cap"] <= PROOF, "proof-schema")
            proofs.add(proof["name"])


def git_source_identity(commit, tree):
    """Exact reviewed Git SHA-1 commit AND tree; separate from binary/project."""
    require(isinstance(commit, str) and isinstance(tree, str)
            and re.fullmatch(r"[0-9a-f]{40}", commit) and re.fullmatch(r"[0-9a-f]{40}", tree),
            "git-source-identity")
    return digest(b"bind.mesh.source.v1\0" + commit.encode("ascii") + b"\0" + tree.encode("ascii") + b"\0")


def target_identity(plan):
    target = plan["target"]
    executable = absolute(target["path"])
    raw = hash_file(executable, 512 * 1024 * K)
    require(os.access(executable, os.X_OK) and raw["sha256"] == target["sha256"], "binary-identity")
    provenance = bounded_read(absolute(target["provenance"]), META)
    require(digest(provenance) == target["provenance_sha256"], "provenance-identity")
    p = strict(provenance)
    require(p["source"] == target["source"] and p["toolchain"] == target["toolchain"], "source-toolchain-identity")
    if p.get("synthetic") is not True:
        require(p["source"] == git_source_identity(p["source_commit"], p["source_tree"]),
                "git-source-provenance")
    return {"target": raw, "source": p["source"], "toolchain": p["toolchain"],
            "provenance_sha256": digest(provenance)}


def identity(plan, call):
    context = plan["contexts"][call["context"]]
    require(project_digest(context["project"]) == context["project_sha256"], "project-identity")
    return {**target_identity(plan), "project_sha256": context["project_sha256"]}


def owner_identity(plan, root):
    owner = plan["owner"]
    if owner is None:
        p = strict(bounded_read(Path(plan["target"]["provenance"]), META))
        require(sys.platform == "darwin" and p.get("synthetic") is True, "external-owner-required")
        return None
    require(sys.platform == "linux", "linux-owner-required")
    with open("/proc/self/cgroup", "rb") as fd:
        raw = fd.read(1025)
    actual = {"cgroup": raw.decode().strip(), "mount_ns": os.readlink("/proc/self/ns/mnt"),
              "scratch_dev": Path(plan["scratch"]).stat().st_dev,
              "target_dev": Path(plan["target"]["path"]).stat().st_dev, "receipt_dev": root.stat().st_dev}
    require(len(raw) <= 1024 and actual == owner and os.statvfs(plan["target"]["path"]).f_flag & os.ST_RDONLY,
            "external-owner-identity")
    return actual


def capture(child, total, seconds):
    # Same single-selector remaining-allowance+sentinel primitive as a91cb81b,
    # explicitly parameterized for this separate 64 KiB/128 KiB tier.
    budget = Budget(total)
    streams = {"stdout": bytearray(), "stderr": bytearray()}
    end = time.monotonic() + seconds
    reason = "exit"
    with selectors.DefaultSelector() as sel:
        for name in streams:
            pipe = getattr(child, name)
            os.set_blocking(pipe.fileno(), False)
            sel.register(pipe, selectors.EVENT_READ, name)
        while sel.get_map() or child.poll() is None:
            left = end - time.monotonic()
            if left <= 0:
                reason = "timeout"
                break
            for key, _ in sel.select(min(left, 0.05)):
                dest = streams[key.data]
                allowance = min(STREAM - len(dest), budget.cap - budget.used)
                try:
                    raw = os.read(key.fileobj.fileno(), min(4096, allowance + 1))
                except BlockingIOError:
                    continue
                if not raw:
                    sel.unregister(key.fileobj)
                    continue
                kept = budget.prefix(raw, allowance)
                dest.extend(kept)
                if len(raw) != len(kept):
                    reason = "stream-limit" if len(dest) == STREAM else "command-limit"
                    break
            if reason != "exit":
                break
    require(sum(map(len, streams.values())) == budget.used, "capture-accounting")
    return reason, {name: bytes(data) for name, data in streams.items()}


class Session:
    def __init__(self, root, plan_sha):
        self.root = absolute(str(root))
        self.raw = self.root / "raw"
        self.sha = plan_sha
        raw = bounded_read(self.root / "plan.json", PLAN)
        require(HEX.fullmatch(plan_sha) and digest(raw) == plan_sha, "plan-identity")
        self.plan = strict(raw)
        schema(self.plan)

    @classmethod
    def create(cls, root, plan):
        schema(plan)
        root.mkdir(mode=0o700)
        (root / "raw").mkdir(mode=0o700)
        (root / "lock").touch(exist_ok=False)
        data = encode(plan, PLAN)
        atom(root / "plan.json", data)
        rows = {label: {"state": "pending", "raw": 0, "proof": 0} for label in plan["calls"]}
        atom(root / "state.json", encode({"schema": 1, "fault": None, "rows": rows}, STATE))
        # Independently reserved failure status (not an upload path for raw files).
        atom(root / "hold.json", encode({"schema": 1, "status": "hold", "plan": digest(data)}, META))
        return cls(root, digest(data))

    @contextlib.contextmanager
    def locked(self):
        with (self.root / "lock").open("rb") as fd:
            fcntl.flock(fd, fcntl.LOCK_EX)
            state = strict(bounded_read(self.root / "state.json", STATE))
            require(set(state) == {"schema", "fault", "rows"} and state["schema"] == 1
                    and set(state["rows"]) == set(self.plan["calls"]), "state-schema")
            require(not (self.root / "state.json.tmp").exists(), "interrupted-state")
            require(state["fault"] is None or isinstance(state["fault"], str) and LABEL.fullmatch(state["fault"]),
                    "fault-schema")
            for label, row in state["rows"].items():
                require(set(row) == {"state", "raw", "proof"} and row["state"] in
                        {"pending", "running", "delivered", "complete", "refused", "failed"}
                        and type(row["raw"]) is int and 0 <= row["raw"] <= self.plan["calls"][label]["total"]
                        and type(row["proof"]) is int and 0 <= row["proof"] <= PROOF, "row-schema")
            yield state
            fcntl.flock(fd, fcntl.LOCK_UN)

    def save(self, state):
        atom(self.root / "state.json", encode(state, STATE))

    def fault(self, state, code):
        if state["fault"] is None:
            state["fault"] = code
        self.save(state)

    def admit(self, label, argv):
        with self.locked() as state:
            if state["fault"] is not None:
                raise Refusal("prior-fault")
            if label not in self.plan["calls"]:
                self.fault(state, "unexpected-call")
                raise Refusal("unexpected-call")
            row = state["rows"][label]
            if row["state"] != "pending":
                self.fault(state, "duplicate-call")
                raise Refusal("duplicate-call")
            call = self.plan["calls"][label]
            if argv != [self.plan["target"]["path"], *call["args"]] or str(Path.cwd().resolve()) != self.plan["contexts"][call["context"]]["cwd"]:
                row["state"] = "refused"
                self.fault(state, "call-identity")
                raise Refusal("call-identity")
            raw, proof = call["total"], call["proof"]["cap"] if call["proof"] else 0
            if (sum(r["raw"] for r in state["rows"].values()) + raw > self.plan["raw_cap"]
                    or sum(r["proof"] for r in state["rows"].values()) + proof > self.plan["proof_cap"]):
                row["state"] = "refused"
                self.fault(state, "aggregate-reservation")
                raise Refusal("aggregate-reservation")
            row.update(state="running", raw=raw, proof=proof)
            self.save(state)
        return call

    def fail(self, label, code):
        with self.locked() as state:
            if label in state["rows"] and state["rows"][label]["state"] in ("running", "delivered"):
                state["rows"][label]["state"] = "failed"
            self.fault(state, code)

    def run(self, label, argv):
        call = self.admit(label, argv)
        context = self.plan["contexts"][call["context"]]
        child = None
        streams = {"stdout": b"", "stderr": b""}
        reason = "relay-failure"
        before = after = proof = owned_before = owned_after = None
        rc = None
        try:
            owned_before = owner_identity(self.plan, self.root)
            before = identity(self.plan, call)
            if call["proof"]:
                require(not os.path.lexists(Path(self.plan["scratch"]) / call["proof"]["name"]), "proof-preexists")
            child = subprocess.Popen(argv, cwd=context["cwd"], env=context["env"], stdin=subprocess.DEVNULL,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                reason, streams = capture(child, call["total"], call["seconds"])
            finally:
                # Direct child only. Independently owned external cgroup must
                # kill/reap all residual descendants before any final seal.
                if child.poll() is None:
                    child.kill()
                rc = child.wait(timeout=3)
                child.stdout.close()
                child.stderr.close()
            after = identity(self.plan, call)
            owned_after = owner_identity(self.plan, self.root)
            if call["proof"] and reason == "exit":
                info = call["proof"]
                raw = bounded_read(Path(self.plan["scratch"]) / info["name"], info["cap"])
                proof = {"name": info["name"], "bytes": len(raw), "sha256": digest(raw)}
                atom(self.raw / (label + ".proof"), raw)
            if reason == "exit" and rc != call["exit"]:
                reason = "unexpected-exit"
        except BaseException as exc:
            reason = str(exc) if isinstance(exc, Refusal) and LABEL.fullmatch(str(exc)) else "relay-failure"

        try:
            for name, data in streams.items():
                atom(self.raw / (label + "." + name), data)
            record = {"label": label, "argv": argv, "cwd": context["cwd"], "env": context["env"],
                      "identity_before": before, "identity_after": after,
                      "owner_before": owned_before, "owner_after": owned_after, "target_exit": rc,
                      "reason": reason, "proof": proof,
                      "streams": {k: {"bytes": len(v), "sha256": digest(v)} for k, v in streams.items()},
                      "reserved": call["total"], "proof_reserved": call["proof"]["cap"] if call["proof"] else 0}
            atom(self.raw / (label + ".json"), encode(record, META))
            if reason != "exit":
                self.fail(label, reason)
                raise Refusal(reason)
            # Deliver only after bounded actual completion. Ack later confirms
            # the Rust caller itself received these exact bytes and exit.
            for fd, name in ((1, "stdout"), (2, "stderr")):
                remaining = memoryview(streams[name])
                while remaining:
                    count = os.write(fd, remaining)
                    require(count > 0, "forward-write")
                    remaining = remaining[count:]
            with self.locked() as state:
                row = state["rows"][label]
                require(row["state"] == "running", "delivery-state")
                row["state"] = "delivered"
                self.save(state)
            return rc
        except BaseException as exc:
            code = str(exc) if isinstance(exc, Refusal) and LABEL.fullmatch(str(exc)) else "delivery-failure"
            self.fail(label, code)
            raise Refusal(code) from None

    def ack(self, label, observed, outlen, errlen, stream):
        with self.locked() as state:
            if label not in state["rows"] or state["rows"][label]["state"] != "delivered":
                self.fault(state, "unexpected-ack")
                raise Refusal("unexpected-ack")
            try:
                owner_identity(self.plan, self.root)
                record = strict(bounded_read(self.raw / (label + ".json"), META))
                require(record["reason"] == "exit" and record["target_exit"] == observed, "ack-exit")
                total = 0
                for name, size in (("stdout", outlen), ("stderr", errlen)):
                    expected = record["streams"][name]
                    require(0 <= size <= STREAM and size == expected["bytes"], "ack-size")
                    data = stream.read(size)
                    require(len(data) == size and data == bounded_read(self.raw / (label + "." + name), STREAM)
                            and digest(data) == expected["sha256"], "ack-bytes")
                    total += size
                require(total <= record["reserved"] and not stream.read(1), "ack-trailing")
                # Refund only unspent raw reservation, never committed bytes or
                # proof allowance. A concurrently admitted call saw full reserve.
                state["rows"][label].update(state="complete", raw=total)
                self.save(state)
            except BaseException:
                state["rows"][label]["state"] = "failed"
                self.fault(state, "ack-mismatch")
                raise Refusal("ack-mismatch") from None

    def validate_inner(self):
        """Inner mechanical evidence only; consumer seal requires outer boundary."""
        with self.locked() as state:
            require(state["fault"] is None and all(row["state"] == "complete" for row in state["rows"].values()),
                    "incomplete-ledger")
            expected = {}
            current_target = target_identity(self.plan)
            for label, row in state["rows"].items():
                record = strict(bounded_read(self.raw / (label + ".json"), META))
                call = self.plan["calls"][label]
                context = self.plan["contexts"][call["context"]]
                require(set(record) == {"label", "argv", "cwd", "env", "identity_before", "identity_after",
                        "owner_before", "owner_after", "target_exit", "reason", "proof", "streams",
                        "reserved", "proof_reserved"} and set(record["streams"]) == {"stdout", "stderr"}
                        and record["reserved"] == call["total"]
                        and record["label"] == label and record["argv"] == [self.plan["target"]["path"], *call["args"]]
                        and record["cwd"] == context["cwd"] and record["env"] == context["env"]
                        and record["reason"] == "exit" and record["target_exit"] == call["exit"]
                        and record["identity_before"] == record["identity_after"] ==
                        {**current_target, "project_sha256": context["project_sha256"]}
                        and record["owner_before"] == record["owner_after"] == self.plan["owner"],
                        "receipt-identity")
                count = 0
                expected[label + ".json"] = META
                for name in ("stdout", "stderr"):
                    data = bounded_read(self.raw / (label + "." + name), STREAM)
                    require(record["streams"][name] == {"bytes": len(data), "sha256": digest(data)}, "receipt-raw")
                    count += len(data)
                    expected[label + "." + name] = STREAM
                require(row["raw"] == count <= call["total"] and row["proof"] == record["proof_reserved"] == (call["proof"]["cap"] if call["proof"] else 0),
                        "receipt-accounting")
                if call["proof"]:
                    data = bounded_read(self.raw / (label + ".proof"), call["proof"]["cap"])
                    require(record["proof"] == {"name": call["proof"]["name"], "bytes": len(data), "sha256": digest(data)},
                            "receipt-proof")
                    expected[label + ".proof"] = call["proof"]["cap"]
                else:
                    require(record["proof"] is None and row["proof"] == 0, "unexpected-proof")
            require(sum(r["raw"] for r in state["rows"].values()) <= self.plan["raw_cap"]
                    and sum(r["proof"] for r in state["rows"].values()) <= self.plan["proof_cap"], "ledger-cap")
            inventory(self.raw, expected)
            return expected


def seal_files(sources, status, staging, published, *, hook=None,
               members_cap=MAX_MEMBERS, upload_cap=UPLOAD, status_cap=STATUS, manifest_cap=MANIFEST):
    """Scaled counterpart of a91cb81b's private staging + single rename."""
    require(0 < members_cap <= 1200 and 0 < upload_cap <= UPLOAD
            and 0 < status_cap <= STATUS and 0 < manifest_cap <= MANIFEST
            and status_cap + manifest_cap <= upload_cap, "seal-profile")
    require(len(sources) <= members_cap and not {"manifest.json", "status.json"} & set(sources)
            and not os.path.lexists(staging) and not os.path.lexists(published), "seal-schema")
    staging.mkdir(mode=0o700)
    files = {}
    used = 0
    for name, (path, cap) in sorted(sources.items()):
        require(re.fullmatch(r"[A-Za-z0-9_.-]{1,120}", name) and not name.startswith("."), "receipt-name")
        raw = bounded_read(path, min(cap, upload_cap - manifest_cap - status_cap - used))
        used += len(raw)
        atom(staging / name, raw)
        files[name] = {"bytes": len(raw), "sha256": digest(raw)}
        if hook:
            hook()
    data = encode(status, status_cap)
    atom(staging / "status.json", data)
    files["status.json"] = {"bytes": len(data), "sha256": digest(data)}
    manifest = encode({"schema": 1, "files": files, "payload_bytes": used + len(data)}, manifest_cap)
    atom(staging / "manifest.json", manifest)
    require(used + len(data) + len(manifest) <= upload_cap, "seal-limit")
    inventory(staging, set(files) | {"manifest.json"})
    for name, record in files.items():
        data = bounded_read(staging / name, record["bytes"])
        require(len(data) == record["bytes"] and digest(data) == record["sha256"], "seal-hash")
    for p in staging.iterdir():
        p.chmod(0o644)
    staging.chmod(0o755)
    staging.rename(published)


def main():
    if len(sys.argv) < 5:
        raise Refusal("relay-arguments")
    mode, root, sha, label, *args = sys.argv[1:]
    session = Session(Path(root), sha)
    if mode == "run":
        code = session.run(label, args)
        if code < 0:
            sig = -code
            if sig not in (signal.SIGKILL, signal.SIGSTOP):
                signal.signal(sig, signal.SIG_DFL)
            os.kill(os.getpid(), sig)
            raise Refusal("signal-forward")
        return code
    if mode == "ack" and len(args) == 3:
        session.ack(label, *map(int, args), sys.stdin.buffer)
        return 0
    session.fail(label, "relay-mode")
    raise Refusal("relay-mode")


if __name__ == "__main__":
    try:
        sys.exit(main())
    except BaseException as exc:
        if isinstance(exc, SystemExit):
            raise
        code = str(exc) if isinstance(exc, Refusal) and LABEL.fullmatch(str(exc)) else "relay-error"
        # Not a compiler diagnostic, and the external ledger is authoritative.
        os.write(2, ("NESTED_RELAY_REFUSED:" + code + "\n").encode())
        sys.exit(REFUSED)
