"""Linux hosted synthetic-only preflight; no compiler, service, or installs."""
import io
import json
import os
import platform
import re
import resource
import selectors
import signal
import stat
import subprocess
import sys
import time
from pathlib import Path

from containment import (Budget, FILE, INODES, K, LIVE, MANIFEST, META, RAW_TOTAL, STATUS, STREAM, UPLOAD,
                         Refusal, atom, bounded_read, collect, digest, encode, require, seal, terminal_row, read_boundary)
from controls import ledger_controls, rejected

SOURCE = Path(__file__).resolve().parent
FIXTURE = SOURCE / "fixture.py"
CGROOT = Path("/sys/fs/cgroup")
EXPECTED = {
    "capabilities": "exact-mounted-owner",
    "limits": "inherited",
    "nested-exact": "exact",
    "nested-out": "EFBIG",
    "nested-err": "EFBIG",
    "dense": "ENOSPC-bytes",
    "sparse": "EFBIG-logical-retention-refused",
    "inodes": "ENOSPC-inodes",
    "direct-exact": "exact",
    "direct-out": "stream-limit",
    "direct-err": "stream-limit",
    "concurrent-exact": "exact",
    "concurrent": "command-total-limit",
    "lane-first": "exact",
    "lane-second": "lane-total-limit",
    "owner-overflow": "stream-limit",
    "owner-timeout": "timeout",
    "owner-failure": "nonzero",
    "reader-boundary": "stream-limit",
    "proof-first": "retained",
    "proof-second": "cumulative-refused-before-launch",
    "receipt-controls": "negative-controls",
    "unmount": "verified",
}
COMMANDS = set(EXPECTED) - {"capabilities", "proof-second", "receipt-controls", "unmount", "reader-boundary"}
CAPS = {name + ".json": META for name in EXPECTED}
CAPS.update({name + "." + kind: 2 * STREAM for name in COMMANDS for kind in ("stdout", "stderr")})
CAPS["proof.raw"] = FILE
CAPS["body.raw"] = STREAM


def mount_table():
    with open("/proc/self/mountinfo", "rb") as fd:
        data = fd.read(128 * K + 1)
    require(len(data) <= 128 * K, "mountinfo-limit")
    entries = {}
    for line in data.decode().splitlines():
        left, right = line.split(" - ", 1)
        fields, fs = left.split(), right.split()
        entries.setdefault(fields[4], []).append({"id": fields[0], "device": fields[2],
                                                   "root": fields[3], "type": fs[0],
                                                   "options": fields[5], "super": fs[2]})
    return entries


def mount_at(path):
    entries = mount_table().get(str(path), [])
    require(len(entries) <= 1, "ambiguous-mount")
    return entries[0] if entries else None


def run_admin(*argv):
    # Exact preinstalled mount/umount only; no output/credential propagation.
    result = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, timeout=8, check=False, env={"PATH": "/usr/bin:/bin"})
    require(result.returncode == 0, "mount-command-refused")


def fs_state(path):
    v = os.statvfs(path)
    return {"capacity": v.f_blocks * v.f_frsize, "available": v.f_bavail * v.f_frsize,
            "allocated": (v.f_blocks - v.f_bfree) * v.f_frsize,
            "block": v.f_frsize, "inodes": v.f_files, "inodes_free": v.f_ffree}


class Scratch:
    def __init__(self, base, uid, gid):
        self.path, self.uid, self.gid = base / "scratch", uid, gid
        self.created = False

    def open(self):
        self.path.mkdir(mode=0o700)
        self.created = True
        require(mount_at(self.path) is None, "preexisting-mount")
        parent_device = self.path.stat().st_dev
        def exact_tmpfs(entry):
            require(entry is not None and entry["type"] == "tmpfs" and entry["root"] == "/",
                    "scratch-mount-unavailable")
        missing = rejected(lambda: exact_tmpfs(mount_at(self.path)), "scratch-mount-unavailable")
        run_admin("/usr/bin/mount", "-t", "tmpfs", "-o",
                  f"size={LIVE},nr_inodes={INODES},mode=0700,uid={self.uid},gid={self.gid},nosuid,nodev,noexec",
                  "tmpfs", str(self.path))
        entry = mount_at(self.path)
        st = self.path.stat()
        v = fs_state(self.path)
        exact_tmpfs(entry)
        require({"rw", "nosuid", "nodev", "noexec"} <= set(entry["options"].split(","))
                and st.st_dev != parent_device
                and entry["device"] == f"{os.major(st.st_dev)}:{os.minor(st.st_dev)}"
                and st.st_uid == self.uid and st.st_gid == self.gid and stat.S_IMODE(st.st_mode) == 0o700
                and v["capacity"] == v["available"] == LIVE and v["allocated"] == 0
                and v["inodes"] == INODES and 0 < v["inodes_free"] < INODES
                and v["block"] == 4096, "scratch-capability")
        self.identity = entry
        self.initial = v
        return {"mount": entry, "statvfs": v, "uid": st.st_uid, "gid": st.st_gid,
                "ordinary_directory_refused": missing}

    def snapshot(self):
        require(mount_at(self.path) == self.identity, "scratch-mount-changed")
        state = fs_state(self.path)
        require(state["capacity"] == LIVE and state["inodes"] == INODES
                and 0 <= state["allocated"] <= LIVE, "scratch-capacity-changed")
        files = {}
        with os.scandir(self.path) as entries:
            for entry in entries:
                require(len(files) < INODES and re.fullmatch(r"[a-zA-Z0-9_-]+(?:\.json)?", entry.name),
                        "scratch-inventory")
                s = entry.stat(follow_symlinks=False)
                require(stat.S_ISREG(s.st_mode) and s.st_dev == self.path.stat().st_dev
                        and s.st_size <= FILE and s.st_nlink == 1, "scratch-entry")
                files[entry.name] = {"logical": s.st_size, "allocated": s.st_blocks * 512}
        return {"fs": state, "files": files,
                "logical": sum(f["logical"] for f in files.values()),
                "allocated": sum(f["allocated"] for f in files.values())}

    def clear(self):
        for name in self.snapshot()["files"]:
            (self.path / name).unlink()
        require(self.snapshot()["fs"] == self.initial, "scratch-not-empty")

    def close(self):
        if not self.created:
            return
        entry = mount_at(self.path)
        if entry is not None:
            # Never lazy-unmount or touch any mount other than the private
            # mountpoint created by this supervisor.
            require(entry["type"] == "tmpfs" and entry["root"] == "/", "unexpected-mount")
            run_admin("/usr/bin/umount", str(self.path))
        require(mount_at(self.path) is None, "mount-remains")
        self.path.rmdir()
        self.created = False


class Owner:
    def __init__(self, prefix, name, scratch):
        self.path = CGROOT / (prefix + "-" + name)
        self.scratch = scratch
        self.children = []
        self.created = False

    def open(self):
        self.path.mkdir(mode=0o700)
        self.created = True
        require((self.path / "cgroup.type").read_text().strip() == "domain"
                and all((self.path / f).stat().st_uid == 0
                        for f in ("cgroup.procs", "cgroup.events", "cgroup.kill"))
                and (self.path / "cgroup.kill").is_file()
                and not self.populated(), "cgroup-capability")
        # Neither child nor detached descendants are privileged. No controllers
        # or system-wide cgroup settings are changed.
        require(not ((self.path / "cgroup.procs").stat().st_mode & 0o022), "cgroup-write-permission")
        (self.path / "cgroup.kill").write_text("1")

    def kernel_text(self, name):
        with (self.path / name).open("rb") as fd:
            raw = fd.read(1025)
        require(len(raw) <= 1024, "cgroup-metadata-limit")
        return raw.decode()

    def events(self):
        values = dict(line.split() for line in self.kernel_text("cgroup.events").splitlines())
        require(values.get("populated") in ("0", "1"), "cgroup-events")
        return values

    def populated(self):
        return self.events()["populated"] == "1"

    def members(self):
        pids = self.kernel_text("cgroup.procs").split()
        require(len(pids) <= 8 and all(re.fullmatch(r"[1-9][0-9]{0,9}", p) for p in pids),
                "cgroup-members")
        return sorted(set(map(int, pids)))

    def launch(self, args):
        scratch = self.scratch
        blocked = {signal.SIGINT, signal.SIGTERM}
        old_mask = signal.pthread_sigmask(signal.SIG_BLOCK, blocked)
        def enroll():
            # Supervisor is single-threaded. Enrollment happens before exec and
            # before any fixture can spawn. No child can change its hard limit.
            (self.path / "cgroup.procs").write_text(str(os.getpid()))
            resource.setrlimit(resource.RLIMIT_FSIZE, (FILE, FILE))
            resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
            os.setgroups([])
            os.setgid(scratch.gid)
            os.setuid(scratch.uid)
            os.umask(0o077)
            signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)
        try:
            child = subprocess.Popen(["/usr/bin/python3", "-I", "-B", str(FIXTURE), *args],
                                     cwd=scratch.path, env={k: str(scratch.path) for k in ("TMPDIR", "TEMP", "TMP", "HOME")},
                                     stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     start_new_session=True, preexec_fn=enroll)
            self.children.append(child)
            return child
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)

    def detached_identity(self):
        raw = bounded_read(self.scratch.path / "detached.json", 512)
        entry = json.loads(raw)
        require(set(entry) == {"pid", "sid", "pgrp"}
                and all(type(v) is int and v > 1 for v in entry.values()), "detached-schema")
        pid = entry["pid"]
        with (Path("/proc") / str(pid) / "cgroup").open("rb") as fd:
            membership = fd.read(1025)
        require(len(membership) <= 1024, "cgroup-membership-limit")
        membership = membership.decode().strip()
        members = self.members()
        require(entry["sid"] == entry["pgrp"] == pid == os.getsid(pid) == os.getpgid(pid)
                and all(pid != child.pid for child in self.children)
                and membership == "0::/" + self.path.name and pid in members, "detached-not-owned")
        return {**entry, "membership": membership, "members": members}, os.pidfd_open(pid)

    def close(self, detached_fd=None):
        if not self.created:
            return None
        # All enrolled processes including independent sessions are owned by
        # this fresh group. No PID based kill of descendants or unrelated jobs.
        before = self.events()
        before_members = self.members()
        (self.path / "cgroup.kill").write_text("1")
        end = time.monotonic() + 5
        try:
            for child in self.children:
                child.wait(timeout=max(0.1, end - time.monotonic()))
            while self.populated() and time.monotonic() < end:
                time.sleep(0.01)
            after = self.events()
            after_members = self.members()
            require(after["populated"] == "0" and not after_members, "owned-processes-remain")
            if detached_fd is not None:
                with selectors.DefaultSelector() as sel:
                    sel.register(detached_fd, selectors.EVENT_READ)
                    require(bool(sel.select(max(0, end - time.monotonic()))), "detached-not-exited")
            self.path.rmdir()
            self.created = False
            return {"cgroup": str(self.path), "children": [p.pid for p in self.children],
                    "events_before_kill": before, "members_before_kill": before_members,
                    "events_after_kill": after, "members_after_kill": after_members,
                    "populated_before_kill": before["populated"] == "1", "populated_after_kill": False,
                    "removed": not self.path.exists(), "detached_pidfd_exit": detached_fd is not None}
        finally:
            for child in self.children:
                child.stdout.close()
                child.stderr.close()
            if detached_fd is not None:
                os.close(detached_fd)


class Preflight:
    def __init__(self, base, uid, gid, context):
        self.base, self.context = base, context
        self.scratch = Scratch(base, uid, gid)
        self.prefix = "bind-containment-" + context["run_id"]
        self.raw = base / "raw"
        self.raw.mkdir(mode=0o700)
        self.rows = {name: {"expected": result, "executed": False, "state": "missing",
                            "observed": None, "cleanup": "not-run", "reason": "not-executed"} for name, result in EXPECTED.items()}
        self.lane = Budget(RAW_TOTAL)
        self.sub_lane = Budget(20 * K)
        self.proofs = Budget(24 * K)
        self.active = None
        self.phase = "capabilities"

    def enter(self, name):
        self.phase = name
        self.rows[name]["executed"] = True
        self.rows[name]["state"] = "failed"

    def finish(self, name, observed, evidence):
        require(EXPECTED[name] == observed, "unexpected-observation")
        atom(self.raw / (name + ".json"), encode(evidence, META))
        self.rows[name] = terminal_row(observed)

    def command(self, name, args, *, total=2 * FILE, seconds=4, barrier=None, detached=False, sub=False):
        self.enter(name)
        self.scratch.clear()
        owner = Owner(self.prefix, name, self.scratch)
        self.active = owner
        detached_fd = None
        identity = None
        initial = self.lane.used
        sub_initial = self.sub_lane.used
        try:
            owner.open()
            for arg in args:
                owner.launch(arg)
            concurrent_ready = None
            if barrier:
                # All children live in the group before releasing the start gate.
                count = len(owner.children)
                end = time.monotonic() + 3
                while time.monotonic() < end and len(list(self.scratch.path.glob(barrier + "-*"))) < count:
                    time.sleep(0.01)
                require(len(list(self.scratch.path.glob(barrier + "-*"))) == count
                        and all(child.poll() is None for child in owner.children), "not-concurrent")
                concurrent_ready = count
                (self.scratch.path / "go").touch(exist_ok=False)
            reason, streams = collect(owner.children, self.lane, total, seconds,
                                      self.sub_lane if sub else None)
            if detached:
                identity, detached_fd = owner.detached_identity()
            rcs_before = [child.poll() for child in owner.children]
        finally:
            cleanup = owner.close(detached_fd)
            self.active = None
        require(cleanup is not None and cleanup["removed"], "owner-cleanup")
        if detached:
            require(cleanup["populated_before_kill"] and cleanup["detached_pidfd_exit"], "detached-cleanup")
        snap = self.scratch.snapshot()
        byte_count = sum(map(len, streams.values()))
        require(self.lane.used - initial == byte_count, "lane-accounting")
        require(self.sub_lane.used - sub_initial == (byte_count if sub else 0), "sub-lane-accounting")
        raw = {}
        for kind in ("stdout", "stderr"):
            data = b"".join(streams[(i, kind)] for i in range(len(args)))
            atom(self.raw / (name + "." + kind), data)
            raw[kind] = [{"bytes": len(streams[(i, kind)]), "sha256": digest(streams[(i, kind)])}
                         for i in range(len(args))]
        result = {"arguments": args, "reason": reason, "rc_before_cleanup": rcs_before,
                  "rc": [child.returncode for child in owner.children], "cleanup": cleanup,
                  "detached": identity, "concurrent_ready": concurrent_ready, "scratch": snap, "raw": raw,
                  "command_bytes": byte_count, "lane_used": self.lane.used,
                  "sub_lane_used": self.sub_lane.used,
                  "limits": {"stream": STREAM, "total": total, "seconds": seconds}}
        return result, streams

    def cases(self):
        self.enter("capabilities")
        mount = mount_at(CGROOT)
        require(mount is not None and mount["type"] == "cgroup2" and mount["root"] == "/"
                and "rw" in mount["options"].split(",") and hasattr(os, "pidfd_open"), "cgroup-v2-unavailable")
        require(os.sysconf("SC_PAGE_SIZE") == 4096, "page-size")
        require(all(Path(p).is_file() and os.access(p, os.X_OK)
                    for p in ("/usr/bin/python3", "/usr/bin/mount", "/usr/bin/umount")), "preinstalled-tools")
        os_release = bounded_read(Path("/usr/lib/os-release"), META).decode()
        require('ID=ubuntu' in os_release.splitlines() and 'VERSION_ID="24.04"' in os_release.splitlines(),
                "ubuntu-version")
        scratch = self.scratch.open()
        self.finish("capabilities", "exact-mounted-owner",
                    {"context": self.context, "kernel": platform.uname()._asdict(),
                     "python": platform.python_version(), "os_release": os_release,
                     "cgroup": mount, "scratch": scratch, "bounds": {"file": FILE, "live": LIVE,
                     "inodes": INODES, "stream": STREAM, "raw_lane": RAW_TOTAL,
                     "proof_cumulative": self.proofs.cap, "metadata": META, "manifest": MANIFEST,
                     "status": STATUS, "upload": UPLOAD}})
        r, streams = self.command("limits", [["limits"]])
        limits = json.loads(streams[(0, "stdout")])
        require(r["reason"] == "exit" and r["rc"] == [0] and streams[(0, "stderr")] == b""
                and limits == {"uid": self.scratch.uid, "gid": self.scratch.gid, "groups": [],
                               "fsize": [FILE, FILE], "core": [0, 0],
                               "tmpdir": str(self.scratch.path), "cwd": str(self.scratch.path)}, "inherited-limits")
        self.finish("limits", "inherited", r)

        for name, mode, rc in (("nested-exact", "exact", 0), ("nested-out", "stdout-over", 42),
                               ("nested-err", "stderr-over", 42)):
            r, streams = self.command(name, [["nested", mode]])
            files = r["scratch"]["files"]
            require(r["reason"] == "exit" and r["rc"] == [rc] and len(files) == 2
                    and {k.split("-")[1] for k in files} == {"out", "err"}
                    and all(f == {"logical": FILE, "allocated": FILE} for f in files.values())
                    and streams == {(0, "stdout"): b"o" * FILE, (0, "stderr"): b"e" * FILE},
                    "nested-fsize")
            self.finish(name, "exact" if rc == 0 else "EFBIG", r)

        r, streams = self.command("dense", [["dense", f"dense-{i}"] for i in range(5)], barrier="dense")
        require(r["reason"] == "exit" and set(r["rc"]) <= {0, 43} and 43 in r["rc"]
                and r["command_bytes"] == 0 and len(r["scratch"]["files"]) == 6
                and r["scratch"]["fs"]["available"] == 0
                and r["scratch"]["logical"] == r["scratch"]["allocated"] == LIVE,
                "dense-byte-limit")
        self.finish("dense", "ENOSPC-bytes", r)

        r, _ = self.command("sparse", [["sparse"]])
        require(r["reason"] == "exit" and r["rc"] == [42] and r["command_bytes"] == 0
                and len(r["scratch"]["files"]) == 5 and r["scratch"]["logical"] == 5 * FILE > LIVE
                and r["scratch"]["allocated"] == r["scratch"]["fs"]["allocated"] == 0, "sparse-logical")
        r["retention_refusal"] = rejected(lambda: Budget(LIVE).reserve(r["scratch"]["logical"]), "cumulative-limit")
        self.finish("sparse", "EFBIG-logical-retention-refused", r)

        r, _ = self.command("inodes", [["inodes"]])
        require(r["reason"] == "exit" and r["rc"] == [43] and r["command_bytes"] == 0
                and r["scratch"]["fs"]["inodes_free"] == 0
                and len(r["scratch"]["files"]) == self.scratch.initial["inodes_free"]
                and r["scratch"]["allocated"] == 0, "inode-limit")
        self.finish("inodes", "ENOSPC-inodes", r)

        r, streams = self.command("direct-exact", [["direct", "1", str(FILE)]])
        require(r["reason"] == "exit" and r["rc"] == [0]
                and streams == {(0, "stdout"): b"x" * FILE, (0, "stderr"): b""}, "direct-exact")
        self.finish("direct-exact", "exact", r)

        for name, fd in (("direct-out", 1), ("direct-err", 2)):
            r, streams = self.command(name, [["direct", str(fd), str(FILE + 1)]])
            require(r["reason"] == "stream-limit" and streams[(0, "stdout" if fd == 1 else "stderr")] == b"x" * FILE
                    and r["command_bytes"] == FILE, "direct-prefix")
            self.finish(name, "stream-limit", r)
        r, streams = self.command("concurrent-exact", [["pair", "pair-0", "1", str(10 * K)], ["pair", "pair-1", "2", str(10 * K)]],
                                  total=20 * K, barrier="pair")
        require(r["reason"] == "exit" and r["rc"] == [0, 0]
                and streams == {(0, "stdout"): b"x" * (10 * K), (0, "stderr"): b"",
                                (1, "stdout"): b"", (1, "stderr"): b"x" * (10 * K)}, "concurrent-exact")
        self.finish("concurrent-exact", "exact", r)
        r, streams = self.command("concurrent", [["pair", "pair-0", "1", str(12 * K)], ["pair", "pair-1", "2", str(12 * K)]],
                                  total=20 * K, barrier="pair")
        require(r["reason"] == "command-total-limit" and r["command_bytes"] == 20 * K
                and all(data == b"x" * len(data) and len(data) <= 12 * K for data in streams.values())
                and streams[(0, "stderr")] == streams[(1, "stdout")] == b"", "concurrent-prefix")
        self.finish("concurrent", "command-total-limit", r)

        for name, reason, size in (("lane-first", "exit", 12 * K), ("lane-second", "lane-total-limit", 8 * K)):
            r, streams = self.command(name, [["direct", "1", str(12 * K)]], sub=True)
            require(r["reason"] == reason and r["command_bytes"] == size
                    and streams[(0, "stdout")] == b"x" * size and streams[(0, "stderr")] == b"",
                    "sub-lane-prefix")
            self.finish(name, "exact" if reason == "exit" else reason, r)

        for mode, reason in (("overflow", "stream-limit"), ("timeout", "timeout"), ("failure", "exit")):
            name = "owner-" + mode
            r, streams = self.command(name, [["owner", mode]], detached=True, seconds=4)
            require(r["reason"] == reason and r["command_bytes"] == (FILE if mode == "overflow" else 0)
                    and (mode != "failure" or r["rc_before_cleanup"] == [17]), "owner-terminal")
            self.finish(name, "nonzero" if mode == "failure" else reason, r)

        self.enter("reader-boundary")
        # Fixed in-memory mock of a streaming response. No network activity.
        before = self.lane.used
        body = io.BytesIO(b"b" * (STREAM + 1))
        reason, prefix = read_boundary(body, self.lane, STREAM)
        require(reason == "stream-limit" and prefix == b"b" * STREAM
                and body.tell() == STREAM + 1 and self.lane.used - before == STREAM, "reader-boundary")
        atom(self.raw / "body.raw", prefix)
        self.finish("reader-boundary", reason, {"read": body.tell(), "retained": len(prefix),
                    "sha256": digest(prefix), "lane_used": self.lane.used, "cap": STREAM})

        self.proofs.reserve(FILE)
        r, _ = self.command("proof-first", [["proof"]])
        require(r["reason"] == "exit" and r["rc"] == [0] and r["command_bytes"] == 0
                and r["scratch"]["files"] == {"proof": {"logical": FILE, "allocated": FILE}}, "proof-fixture")
        proof = bounded_read(self.scratch.path / "proof", FILE)
        require(proof == b"p" * FILE, "proof-bytes")
        atom(self.raw / "proof.raw", proof)
        r["reserved"] = self.proofs.used
        self.finish("proof-first", "retained", r)
        self.enter("proof-second")
        self.scratch.clear()
        refusal = rejected(lambda: self.proofs.reserve(FILE), "cumulative-limit")
        self.finish("proof-second", "cumulative-refused-before-launch",
                    {"launches": 0, "refusal": refusal, "reserved": self.proofs.used,
                     "requested": FILE, "cap": self.proofs.cap, "scratch": self.scratch.snapshot()})

        self.enter("receipt-controls")
        control_dir = self.base / "controls"
        control_dir.mkdir(mode=0o700)
        results = ledger_controls(control_dir)
        require(self.lane.used == sum((self.raw / (name + "." + kind)).stat().st_size
                                     for name in COMMANDS for kind in ("stdout", "stderr"))
                + (self.raw / "body.raw").stat().st_size, "final-raw-accounting")
        self.finish("receipt-controls", "negative-controls",
                    {"controls": results, "lane_used": self.lane.used, "lane_cap": RAW_TOTAL})
        self.enter("unmount")
        self.scratch.clear()
        self.scratch.close()
        self.finish("unmount", "verified", {"mount_absent": mount_at(self.scratch.path) is None,
                                            "path_absent": not self.scratch.path.exists()})

    def run(self):
        try:
            self.cases()
            self.phase = "seal"
            seal(self.raw, CAPS, self.rows, EXPECTED, self.base / "staging", self.base / "sealed")
        except BaseException as exc:
            code = str(exc) if isinstance(exc, Refusal) else type(exc).__name__
            if not re.fullmatch(r"[a-zA-Z0-9-]{1,80}", code):
                code = "unclassified"
            cleanup = "verified"
            try:
                if self.active is not None:
                    self.active.close()
                self.scratch.close()
            except BaseException:
                cleanup = "unverified"
            for row in self.rows.values():
                if row["state"] == "missing":
                    row["state"] = "skipped"
                    row["reason"] = "earlier-phase-failed"
                elif row["state"] == "failed":
                    row["reason"] = code
                    row["cleanup"] = cleanup
            # Failure marker is independent of the raw or staging tree.
            marker = {"schema": 1, "qualification": False, "status": "hold",
                      "phase": self.phase, "reason": code, "cleanup": cleanup,
                      "run_id": self.context["run_id"], "head": self.context["head"], "phases": self.rows}
            atom(self.base / "failure" / "status.json", encode(marker, STATUS), mode=0o644)
            print("Synthetic preflight HOLD:", self.phase, code, cleanup, flush=True)
            return 1
        print("Synthetic resource mechanisms only; all held diagnostics remain HOLD.", flush=True)
        return 0


def interrupt(_signum, _frame):
    raise Refusal("interrupted")


if __name__ == "__main__":
    # Scope before any privileged operation. Workflow guard independently
    # authenticates the exact branch, commit, runner and first attempt.
    if sys.platform != "linux" or platform.machine() != "x86_64" or os.getuid() != 0:
        sys.exit("HOLD: Linux hosted root supervisor required")
    base, uid, gid = Path(sys.argv[1]).resolve(), int(sys.argv[2]), int(sys.argv[3])
    require(uid > 0 and gid > 0 and re.fullmatch(r"/[a-zA-Z0-9_./-]+", str(base))
            and base.name == "bind-containment-preflight", "supervisor-scope")
    context = json.loads(bounded_read(base / "context.json", META))
    require(set(context) == {"head", "workflow_sha", "run_id", "attempt", "image_os", "image_version",
                             "runner", "runner_name", "runner_os", "runner_arch", "repository", "repository_id", "workflow_ref"}
            and context["repository"] == "snowdamiz/bind" and context["repository_id"] == "1473591843"
            and context["workflow_ref"] == "snowdamiz/bind/.github/workflows/mesh-toolchain.yml@refs/heads/diagnostic/containment-preflight-v1"
            and context["head"] == context["workflow_sha"] and context["runner_os"] == "Linux"
            and context["runner_arch"] == "X64" and 0 < len(context["runner_name"]) <= 128
            and re.fullmatch(r"[0-9a-f]{40}", context["head"])
            and re.fullmatch(r"[1-9][0-9]{0,19}", context["run_id"])
            and context["attempt"] == "1" and context["image_os"] == "ubuntu24"
            and context["runner"] == "github-hosted"
            and re.fullmatch(r"[0-9.]{1,60}", context["image_version"]), "runner-context")
    require(len(CAPS) <= 64, "receipt-schema")
    os.umask(0o077)
    signal.signal(signal.SIGTERM, interrupt)
    signal.signal(signal.SIGINT, interrupt)
    sys.exit(Preflight(base, uid, gid, context).run())
