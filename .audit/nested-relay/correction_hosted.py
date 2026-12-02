"""One separately guarded Linux outer-boundary correction, fixed synthetic only."""
import os
import platform
import re
import signal
import stat
import sys
import time
from pathlib import Path

from relay import (K, STREAM, META, PLAN, MANIFEST, STATUS, Refusal, Session, atom, bounded_read,
                   capture, digest, encode, git_source_identity, hash_file, identity, inventory, require,
                   seal_files, strict)
from relay_controls import HERE, plan_for, command, emit, source_identity
from outer_boundary import OuterAuthority, MARKER, CLEAR_TRIP
from hosted import OwnedMount, launch_control, Owner, Scratch, mount_at, fs_state, CGROOT, TARGET_SIZE, interrupt

JOURNAL = 4 * 1024 * K
JOURNAL_INODES = 1024
RECEIPTS = 8 * 1024 * K
RECEIPT_INODES = 2048
UPLOAD = 12 * 1024 * K
MEMBERS = 1024
ATTEMPT_CAP = 2 * K
FINALIZER_CAP = 64 * K
PAGE = 4096
BRANCH = "diagnostic/nested-relay-outer-linux-v3"
BASE = "bind-nested-relay-outer-linux-v3"
WORKFLOW_REF = "snowdamiz/bind/.github/workflows/mesh-toolchain.yml@refs/heads/" + BRANCH


def root_identity(path, limit):
    path = path.resolve(strict=True)
    for parent in path.parents:
        st = parent.lstat()
        require(stat.S_ISDIR(st.st_mode) and st.st_uid == 0 and not st.st_mode & 0o022,
                "interpreter-ancestry")
    st = path.lstat()
    require(stat.S_ISREG(st.st_mode) and st.st_uid == 0 and not st.st_mode & 0o022
            and os.access(path, os.X_OK), "interpreter-owner")
    return {"path": str(path), "file": hash_file(path, limit), "uid": st.st_uid,
            "gid": st.st_gid, "mode": stat.S_IMODE(st.st_mode)}


def specs(scratch):
    gate = scratch / "capacity-gate"
    calls = {f"c{i:03}": emit(7, 9, total=16) for i in range(130)}
    calls["c001"] = emit(11, 13, 17, total=24)
    calls["c002"] = emit(1, 2, 125, total=3)
    calls["c003"] = command(["signal"], exit=-15, total=8)
    calls.update({"c130": command(["gate", gate]), "c131": command(["gate", gate])})
    sizes = {label: (7, 9, 0) for label in calls}
    sizes.update({"c001": (11, 13, 17), "c002": (1, 2, 125), "c003": (3, 5, -15),
                  "c130": (STREAM, STREAM, 0), "c131": (STREAM, STREAM, 0)})
    result = [{"name": "capacity", "calls": calls, "sizes": sizes, "validation": "complete",
               "start": tuple(calls), "done": tuple(calls), "raw": tuple(calls), "trip": "clear",
               "mutate": None}]
    # Fixed expected failures; never derive required members from observed success.
    for name, reason, final, mutate in (
            ("missing-config", "startup-config", "outer-fault", None),
            ("bad-sha", "startup-identity", "outer-fault", None),
            ("wrong-cwd", "ack-failed", "outer-fault", None),
            ("missing-plan", "ack-failed", "outer-fault", "missing-plan"),
            ("malformed-plan", "ack-failed", "outer-fault", "malformed-plan"),
            ("missing-python", "run-spawn", "outer-fault", None),
            ("missing-relay", "ack-failed", "outer-fault", None),
            ("missing-state", "ack-failed", "outer-fault", "missing-state"),
            ("missing-anchor", "anchor-missing", "outer-root-inventory", "missing-anchor"),
            ("malformed-anchor", "anchor-schema", "outer-anchor-identity", "malformed-anchor")):
        result.append({"name": name, "calls": {"only": emit(7, 9, total=16)}, "sizes": {}, "reason": reason,
                       "validation": final, "start": () if name.endswith("anchor") else ("only",),
                       "done": (), "raw": (), "trip": "fault", "mutate": mutate})
    for name, reason, final, trip, start, done in (
            ("duplicate", "outer-duplicate", "outer-fault", "fault", ("only",), ("only",)),
            ("extra", "outer-unexpected", "outer-fault", "fault", ("only",), ("only",)),
            ("incomplete", None, "missing-receipt", "clear", (), ()),
            ("partial-trip", None, "outer-fault", "partial", ("only",), ("only",)),
            ("fatal-trip", "fatal", "missing-file", "missing", ("only",), ("only",))):
        result.append({"name": name, "calls": {"only": emit(7, 9, total=16)}, "sizes": {"only": (7, 9, 0)},
                       "reason": reason, "validation": final, "start": start, "done": done, "raw": ("only",),
                       "trip": trip, "mutate": None})
    result.append({"name": "detached", "calls": {"only": command(["owner", scratch / "detached.json"])},
                   "sizes": {"only": (STREAM, 0, -9)}, "reason": "ack-failed", "validation": "outer-fault",
                   "start": ("only",), "done": (), "raw": ("only",), "trip": "fault", "mutate": None})
    return result


def reservation(cases):
    # Conservative per-authority maximum: anchor <=64 KiB, trip and each
    # exclusive start/done <=256 B. Two directory pages additionally reserved.
    counts = {case["name"]: len(case["calls"]) for case in cases}
    return {"calls": counts, "logical": sum(PLAN + MARKER * (1 + 2*n) for n in counts.values()),
            "files": sum(2 + 2*n for n in counts.values()),
            "allocated": sum(PAGE * (PLAN // PAGE + 1 + 2*n + 2) for n in counts.values()),
            "inodes": sum(4 + 2*n for n in counts.values()),
            "capacity_case": {"calls": 132, "logical": PLAN + MARKER * 265,
                              "files": 266, "allocated": PAGE * (PLAN // PAGE + 265 + 2),
                              "inodes": 268}}


def closed_directory(path, files, directories=()):
    expected = set(files) | set(directories)
    found = set()
    for entry in path.iterdir():
        require(entry.name in expected and not entry.is_symlink(), "closed-directory")
        require(entry.is_dir() if entry.name in directories else entry.is_file(), "closed-kind")
        found.add(entry.name)
    require(found == expected, "closed-members")


class Case:
    def __init__(self, supervisor, spec, owner, descriptor):
        self.h, self.spec, self.owner = supervisor, spec, owner
        self.name = spec["name"]
        self.attempts = []
        plan = plan_for(supervisor.binary, supervisor.provenance, supervisor.project,
                        supervisor.scratch.path, spec["calls"], owner=descriptor)
        self.session = Session.create(supervisor.receipts.path / self.name, plan)
        self.original_plan = bounded_read(self.session.root / "plan.json", PLAN)
        # Owner creates trusted authority outside the writer-owned session.
        sha = digest(b"{\n") if spec["mutate"] == "malformed-plan" else self.session.sha
        self.python = str(supervisor.absent / "python") if self.name == "missing-python" else str(supervisor.python)
        self.relay = str(supervisor.absent / "relay.py") if self.name == "missing-relay" else str(supervisor.relay)
        self.authority = OuterAuthority(supervisor.journal.path / self.name, self.session.root,
                                        sha, self.python, self.relay, spec["calls"],
                                        writer=(supervisor.uid, supervisor.gid)).create()
        self.initial_anchor = self.authority.anchor
        # Session state/lock/raw are owned by this exact runtime uid; plan
        # bytes remain root-owned read-only, externally bound by SHA.
        for path in (self.session.root, self.session.raw, self.session.root / "state.json",
                     self.session.root / "lock"):
            os.chown(path, supervisor.uid, supervisor.gid)
        (self.session.root / "plan.json").chmod(0o444)
        mutate = spec["mutate"]
        if mutate in ("missing-plan", "malformed-plan"):
            (self.session.root / "plan.json").unlink()
            if mutate == "malformed-plan":
                atom(self.session.root / "plan.json", b"{\n", mode=0o444)
        if mutate == "missing-state":
            (self.session.root / "state.json").unlink()
        if mutate in ("missing-anchor", "malformed-anchor"):
            (self.authority.root / "anchor").unlink()
            if mutate == "malformed-anchor":
                atom(self.authority.root / "anchor", b"malformed\n", mode=0o444)

    def config(self, label):
        call = self.spec["calls"].get(label, emit(7, 9))
        return [self.python, self.relay, str(self.session.root), self.authority.sha,
                str(self.h.binary), str(self.h.project), *call["args"]]

    def launch(self, label, expected="complete", config=None, legacy=False):
        h = self.h
        require(time.monotonic() < h.deadline, "global-correction-deadline")
        if legacy:
            call = self.spec["calls"][label]
            argv = [str(h.binary), "caller", str(h.python), str(h.relay), str(self.session.root),
                    self.session.sha, label, "complete", str(h.binary), *call["args"]]
            cwd = h.project
        else:
            argv = [str(h.binary), "guarded", str(self.authority.root), label, expected,
                    *(self.config(label) if config is None else config)]
            # Distinct harness cwd proves the explicit Startup.cwd path.
            cwd = h.scratch.path
        child = launch_control(self.owner, argv, h.uid, h.gid, h.scratch, cwd=cwd)
        return child, argv, str(cwd), label, expected, legacy

    def finish(self, started):
        child, argv, cwd, label, expected, legacy = started
        try:
            reason, streams = capture(child, 2048, min(15, max(0, self.h.deadline - time.monotonic())))
        finally:
            if child.poll() is None:
                child.kill()
            child.wait(timeout=3)
            child.stdout.close(); child.stderr.close()
        if expected == "fatal":
            wanted, rc = b"", 126
        elif expected == "complete":
            out, err, code = self.spec["sizes"][label]
            prefix = "complete" if legacy else "guarded"
            wanted, rc = f"{label} {prefix} {code} {out} {err}\n".encode(), 0
        else:
            wanted, rc = f"{label} guarded-refused {expected} outer=0\n".encode(), 0
        require(reason == "exit" and child.returncode == rc and streams["stdout"] == wanted
                and streams["stderr"] == b"", "actual-caller-result")
        result = {"attempt": len(self.attempts), "id": label, "argv": argv, "cwd": cwd,
                  "pid": child.pid, "expected": expected, "legacy": legacy, "rc": child.returncode,
                  "stdout": streams["stdout"].decode(), "stderr": streams["stderr"].decode(),
                  "stdout_sha256": digest(streams["stdout"]), "stderr_sha256": digest(streams["stderr"])}
        encode(result, ATTEMPT_CAP)
        self.attempts.append(result)

    def running(self, labels):
        end = time.monotonic() + 5
        while time.monotonic() < end:
            state = strict(bounded_read(self.session.root / "state.json", PLAN))
            if all(state["rows"][label]["state"] == "running" for label in labels):
                return state
            time.sleep(.01)
        raise Refusal("concurrent-not-reserved")

    def work(self):
        name = self.name
        if name == "capacity":
            for i in range(130):
                self.finish(self.launch(f"c{i:03}"))
            labels = ("c130", "c131")
            children = [self.launch(label) for label in labels]
            live = self.running(labels)
            records = self.authority.root / "records"
            require(all((records / (label + ".start")).is_file() and not (records / (label + ".done")).exists()
                        for label in labels) and all(item[0].poll() is None for item in children),
                    "actual-concurrent-start")
            membership = self.owner.members()
            pids = [item[0].pid for item in children]
            require(set(pids) <= set(membership), "actual-concurrent-member")
            self.concurrent = {"labels": list(labels), "pids": pids, "members": membership,
                               "reserved": [live["rows"][label]["raw"] for label in labels],
                               "start_sha256": {label: digest(bounded_read(records / (label + ".start"), MARKER))
                                                for label in labels}}
            gate = self.h.scratch.path / "capacity-gate"
            gate.touch(exist_ok=False)
            for child in children:
                self.finish(child)
            gate.unlink()
        elif name in ("duplicate", "extra", "incomplete", "partial-trip", "fatal-trip"):
            self.finish(self.launch("only", legacy=name == "incomplete"))
            if name in ("duplicate", "extra"):
                self.finish(self.launch("only" if name == "duplicate" else "extra",
                                        self.spec["reason"], config=[]))
            elif name == "partial-trip":
                with (self.authority.root / "records/trip").open("r+b") as fd:
                    fd.write(b"F"); fd.flush(); os.fsync(fd.fileno())
            elif name == "fatal-trip":
                (self.authority.root / "records/trip").unlink()
                self.finish(self.launch("extra", "fatal", config=[]))
        else:
            config = self.config("only")
            if name == "missing-config":
                config = []
            elif name == "bad-sha":
                config[3] = "malformed"
            elif name == "wrong-cwd":
                config[5] = str(self.h.scratch.path)
            self.finish(self.launch("only", self.spec["reason"], config=config))

    def expected_attempts(self):
        if self.name == "capacity":
            return [(f"c{i:03}", "complete", False) for i in range(132)]
        if self.name in ("duplicate", "extra", "fatal-trip"):
            label = "only" if self.name == "duplicate" else "extra"
            return [("only", "complete", False), (label, self.spec["reason"], False)]
        if self.name in ("incomplete", "partial-trip"):
            return [("only", "complete", self.name == "incomplete")]
        return [("only", self.spec["reason"], False)]

    def finalize(self):
        # Called by the root supervisor ONLY after exact owned group removal.
        require(not self.owner.path.exists(), "owner-still-live")
        require([(r["id"], r["expected"], r["legacy"]) for r in self.attempts] == self.expected_attempts(),
                "outer-attempt-inventory")
        a, s, spec = self.authority, self.session, self.spec
        try:
            result = a.validate_session()
            require(spec["validation"] == "complete", "unexpected-outer-qualification")
            require(result["outer"]["authority_scope"] == "externally-owned", "authority-scope")
        except Refusal as exc:
            require(spec["validation"] != "complete" and str(exc) == spec["validation"],
                    "wrong-finalization-refusal")
            result = {"refused": str(exc)}
        except FileNotFoundError:
            require(spec["validation"] == "missing-file", "unexpected-finalization-io")
            result = {"refused": "missing-file"}
        if self.name in ("duplicate", "extra", "incomplete", "partial-trip", "fatal-trip"):
            require(len(s.validate_inner()) == 3, "inner-counterexample")
            result["inner_still_complete"] = True
        elif self.name == "wrong-cwd":
            current = strict(bounded_read(s.root / "state.json", PLAN))
            require(current["fault"] == "call-identity" and current["rows"]["only"]["state"] == "refused",
                    "explicit-cwd-refusal")
        elif self.name == "detached":
            current = strict(bounded_read(s.root / "state.json", PLAN))
            require(current["fault"] == "stream-limit" and current["rows"]["only"]["state"] == "failed",
                    "detached-refusal")
        elif self.name != "capacity" and spec["mutate"] != "missing-state":
            current = strict(bounded_read(s.root / "state.json", PLAN))
            require(current["fault"] is None and current["rows"]["only"]["state"] == "pending",
                    "preledger-admitted")

        session_files = {"plan.json": PLAN, "state.json": PLAN, "hold.json": META, "lock": 0}
        if spec["mutate"] == "missing-plan":
            del session_files["plan.json"]
        if spec["mutate"] == "missing-state":
            del session_files["state.json"]
        closed_directory(s.root, session_files, ("raw",))
        raw_caps = {}
        for label in spec["raw"]:
            out, err, code = spec["sizes"][label]
            streams = {"stdout": b"\xff" * out, "stderr": b"\0" * err}
            record = strict(bounded_read(s.raw / (label + ".json"), META))
            require(record["reason"] == ("stream-limit" if self.name == "detached" else "exit")
                    and record["target_exit"] == code, "inner-observed-exit")
            call = s.plan["calls"][label]
            context = s.plan["contexts"][call["context"]]
            require(record["argv"] == [s.plan["target"]["path"], *call["args"]]
                    and record["cwd"] == context["cwd"] and record["env"] == context["env"]
                    and record["identity_before"] == record["identity_after"] == identity(s.plan, call)
                    and record["owner_before"] == record["owner_after"] == s.plan["owner"],
                    "inner-observed-identity")
            raw_caps[label + ".json"] = META
            for stream, data in streams.items():
                require(bounded_read(s.raw / (label + "." + stream), len(data)) == data
                        and record["streams"][stream] == {"bytes": len(data), "sha256": digest(data)},
                        "inner-observed-bytes")
                raw_caps[label + "." + stream] = len(data)
        inventory(s.raw, raw_caps)
        if spec["validation"] == "complete":
            require(set(result["inner_members"]) == set(raw_caps), "validated-raw-inventory")

        anchor_present = spec["mutate"] != "missing-anchor"
        closed_directory(a.root, {"anchor"} if anchor_present else set(), ("records",))
        records = a.root / "records"
        marker_names = {label + ".start" for label in spec["start"]} | {label + ".done" for label in spec["done"]}
        if spec["trip"] != "missing":
            marker_names.add("trip")
        inventory(records, marker_names)
        for name in marker_names - {"trip"}:
            label, phase = name.rsplit(".", 1)
            require(bounded_read(records / name, MARKER) == a.marker(label, phase), "actual-marker-bytes")
        if "trip" in marker_names:
            trip = bounded_read(records / "trip", MARKER)
            if spec["trip"] == "clear":
                require(trip == CLEAR_TRIP, "unexpected-trip")
            elif spec["trip"] == "partial":
                require(trip == b"F" + CLEAR_TRIP[1:], "partial-trip-bytes")
            else:
                label = "extra" if self.name == "extra" else "only"
                expected_trip = f"FAULT-outer-v1\n{label}\n{spec['reason']}\n".encode().ljust(MARKER, b"\0")
                require(trip == expected_trip, "unsticky-trip")
        if anchor_present:
            expected_anchor = b"malformed\n" if spec["mutate"] == "malformed-anchor" else self.initial_anchor
            require(bounded_read(a.root / "anchor", PLAN) == expected_anchor, "actual-anchor-bytes")

        sources = {}
        def add(name, path, cap):
            require(name not in sources, "duplicate-export")
            sources[name] = (path, cap)
        for name, cap in session_files.items():
            add("inner-" + name, s.root / name, cap)
        for name, cap in raw_caps.items():
            add("raw-" + name, s.raw / name, cap)
        if anchor_present:
            add("actual-anchor", a.root / "anchor", PLAN)
        for name in sorted(marker_names):
            add("marker-" + name, records / name, MARKER)
        journal_files = ([(a.root / "anchor")] if anchor_present else []) + [records / n for n in sorted(marker_names)]
        sizes = {"files": len(journal_files), "logical": sum(p.stat().st_size for p in journal_files),
                 "allocated": sum(p.stat().st_blocks * 512 for p in journal_files),
                 "inodes_including_dirs": len(journal_files) + 2}
        require(sizes["files"] <= 2 + 2 * len(spec["calls"])
                and sizes["logical"] <= PLAN + MARKER * (1 + 2 * len(spec["calls"])), "journal-case-bound")
        result.update({"observed_attempts": len(self.attempts), "journal": sizes,
                       "anchor_sha256": digest(self.initial_anchor), "expected_plan_sha256": digest(self.original_plan),
                       "concurrent": getattr(self, "concurrent", None)})
        return sources, result


class Correction:
    def __init__(self, base, uid, gid, context):
        self.base, self.uid, self.gid, self.context = base, uid, gid, context
        self.scratch = Scratch(base, uid, gid)
        self.target = OwnedMount(base / "target", TARGET_SIZE, 16, 0, 0, executable=True)
        self.receipts = OwnedMount(base / "receipts", RECEIPTS, RECEIPT_INODES, uid, gid)
        # Root-owned ancestry DIFFERENT from the runner-owned receipt root.
        self.journal = OwnedMount(Path("/run") / ("bind-relay-correction-" + context["run_id"]),
                                  JOURNAL, JOURNAL_INODES, 0, 0, mode="0755")
        self.active = None
        self.phase = "capabilities"

    def privilege_probe(self, owner, descriptor, authority):
        code = """import json, os, resource, sys
from pathlib import Path
root = Path(sys.argv[1])
try:
    fd = os.open(root / "anchor", os.O_WRONLY)
except PermissionError:
    refused = True
else:
    os.close(fd)
    refused = False
with open("/proc/self/cgroup", "rb") as fp:
    membership = fp.read(1025).decode().strip()
print(json.dumps({"uid": os.getuid(), "gid": os.getgid(), "groups": os.getgroups(),
 "fsize": resource.getrlimit(resource.RLIMIT_FSIZE), "core": resource.getrlimit(resource.RLIMIT_CORE),
 "cgroup": membership, "namespace": os.readlink("/proc/self/ns/mnt"),
 "anchor_write_refused": refused, "authority_writable": os.access(root, os.W_OK),
 "journal_writable": os.access(root.parent, os.W_OK), "records_writable": os.access(root / "records", os.W_OK)},
 sort_keys=True))"""
        argv = [str(self.python), "-I", "-B", "-c", code, str(authority.root)]
        child = launch_control(owner, argv, self.uid, self.gid, self.scratch)
        try:
            reason, streams = capture(child, 2048, 8)
        finally:
            if child.poll() is None:
                child.kill()
            child.wait(timeout=3)
            child.stdout.close(); child.stderr.close()
        observed = strict(streams["stdout"])
        expected = {"uid": self.uid, "gid": self.gid, "groups": [], "fsize": [STREAM, STREAM],
                    "core": [0, 0], "cgroup": descriptor["cgroup"], "namespace": descriptor["mount_ns"],
                    "anchor_write_refused": True, "authority_writable": False, "journal_writable": False,
                    "records_writable": True}
        require(reason == "exit" and child.returncode == 0 and streams["stderr"] == b""
                and observed == expected, "actual-runtime-authority")
        return {"argv": argv, "pid": child.pid, "rc": child.returncode,
                "stdout": streams["stdout"].decode(), "stdout_sha256": digest(streams["stdout"]),
                "stderr": "", "observed": observed}


    def group(self, name, specifications):
        self.phase = name
        owner = Owner("bind-nested-relay-" + self.context["run_id"], name, self.scratch)
        self.active = owner
        descriptor = {"cgroup": "0::/" + owner.path.name, "mount_ns": os.readlink("/proc/self/ns/mnt"),
                      "scratch_dev": self.scratch.path.stat().st_dev, "target_dev": self.binary.stat().st_dev,
                      "receipt_dev": self.receipts.path.stat().st_dev}
        cases, detached_fd, detached = [], None, None
        try:
            owner.open()
            cases = [Case(self, spec, owner, descriptor) for spec in specifications]
            probe = self.privilege_probe(owner, descriptor, cases[0].authority)
            for case in cases:
                case.work()
            if name == "detached":
                detached, detached_fd = owner.detached_identity()
        finally:
            cleanup = owner.close(detached_fd)
            self.active = None
        require(cleanup is not None and cleanup["removed"] and not owner.path.exists(), "group-cleanup")
        if name == "detached":
            require(detached is not None and cleanup["populated_before_kill"] and cleanup["detached_pidfd_exit"],
                    "detached-cleanup")
        results = [(case, *case.finalize()) for case in cases]
        return results, {"descriptor": descriptor, "cleanup": cleanup, "detached": detached,
                         "scratch": self.scratch.snapshot(), "privilege_probe": probe}

    def work(self):
        self.deadline = time.monotonic() + 200
        ns = os.readlink("/proc/self/ns/mnt")
        cg = mount_at(CGROOT)
        require(ns != os.readlink("/proc/1/ns/mnt") and cg is not None and cg["type"] == "cgroup2"
                and cg["root"] == "/" and "rw" in cg["options"].split(",")
                and hasattr(os, "pidfd_open") and os.sysconf("SC_PAGE_SIZE") == PAGE, "linux-capability")
        source = strict(bounded_read(self.base / "source-git.json", META))
        require(source == {"commit": self.context["head"], "tree": source["tree"],
                           "source": git_source_identity(self.context["head"], source["tree"])}, "source-git-identity")
        python_before = root_identity(Path("/usr/bin/python3"), 64 * 1024 * K)
        self.python = Path(python_before["path"])
        scratch, target, receipts, journal = self.scratch.open(), self.target.open(), self.receipts.open(), self.journal.open()
        require(len({path.stat().st_dev for path in (self.scratch.path, self.target.path,
                         self.receipts.path, self.journal.path)}) == 4, "mount-device-separation")
        b = self.base / "build/fixture"
        p = self.base / "build/provenance.json"
        provenance = strict(bounded_read(p, META))
        require(provenance["synthetic"] is True and (provenance["source"], provenance["source_files"]) == source_identity()
                and provenance["binary"] == hash_file(b, TARGET_SIZE), "fixture-build-identity")
        self.binary = self.target.path / "fixture"
        self.provenance = self.target.path / "provenance.json"
        atom(self.binary, bounded_read(b, TARGET_SIZE), mode=0o555)
        atom(self.provenance, bounded_read(p, META), mode=0o444)
        # Copy the exact reviewed relay and its sole local imported helper.
        helpers = {HERE / "relay.py": self.target.path / "nested-relay/relay.py",
                   HERE.parent / "diagnostic-containment/containment.py":
                       self.target.path / "diagnostic-containment/containment.py"}
        helper_receipts = {}
        for original, destination in helpers.items():
            destination.parent.mkdir(mode=0o755)
            destination.parent.chmod(0o755)
            raw = bounded_read(original, PLAN)
            atom(destination, raw, mode=0o444)
            helper_receipts[str(destination)] = {"source": str(original), "sha256": digest(raw), "bytes": len(raw)}
        self.relay = self.target.path / "nested-relay/relay.py"
        self.absent = self.target.path / "deliberately-absent"
        require(not self.absent.exists(), "missing-startup-fixture")
        frozen = self.target.readonly()
        self.project = self.receipts.path / "project"
        self.project.mkdir(mode=0o755); self.project.chmod(0o755)
        atom(self.project / "input.txt", b"exact-project\n", mode=0o444)
        cases = specs(self.scratch.path)
        expected_caps = export_caps(cases)
        reserved = reservation(cases)
        declared = declared_profile(cases)
        require(declared["members"] == len(expected_caps) == 998
                and declared["payload_cap"] == sum(expected_caps.values())
                and declared["members"] <= MEMBERS and declared["payload_cap"] <= UPLOAD - MANIFEST - STATUS
                and declared["live_receipt_allocated"] <= receipts["statvfs"]["available"]
                and declared["live_receipt_inodes"] <= receipts["statvfs"]["inodes_free"], "receipt-reservation")
        require(reserved["allocated"] <= journal["statvfs"]["available"]
                and reserved["inodes"] <= journal["statvfs"]["inodes_free"]
                and reserved["capacity_case"]["logical"] == 133376
                and reserved["capacity_case"]["files"] == 266, "journal-reservation")
        main, main_cleanup = self.group("correction", cases[:-1])
        self.scratch.clear()
        detached, detached_cleanup = self.group("detached", cases[-1:])
        all_results = main + detached
        # Root independent actual finalization complete, both Cgroups absent.
        require([case.name for case, _, _ in all_results] == [spec["name"] for spec in cases],
                "case-inventory")
        journal_final = fs_state(self.journal.path)
        total = {key: sum(result["journal"][key] for _, _, result in all_results)
                 for key in ("files", "logical", "allocated", "inodes_including_dirs")}
        require(total["files"] == 313 and total["files"] <= reserved["files"]
                and total["logical"] <= reserved["logical"]
                and total["allocated"] <= reserved["allocated"]
                and journal_final["allocated"] <= reserved["allocated"]
                and journal["statvfs"]["inodes_free"] - journal_final["inodes_free"] == total["inodes_including_dirs"]
                and total["inodes_including_dirs"] <= reserved["inodes"], "actual-journal-bound")
        capcase = all_results[0][2]["journal"]
        require(capcase["files"] == 266 and capcase["inodes_including_dirs"] == 268,
                "actual-capacity-journal")
        python_after = root_identity(Path("/usr/bin/python3"), 64 * 1024 * K)
        require(python_before == python_after and hash_file(self.binary, TARGET_SIZE) == provenance["binary"]
                and (provenance["source"], provenance["source_files"]) == source_identity()
                and all(digest(bounded_read(Path(dest), PLAN)) == record["sha256"]
                        and digest(bounded_read(Path(record["source"]), PLAN)) == record["sha256"]
                        for dest, record in helper_receipts.items()), "final-executable-identity")

        # Exact external export plan, generated from declared case members.
        # Each new outer attempt/finalization record is individually bounded.
        self.phase = "export-cleanup"
        export = self.base / "export-private"
        export.mkdir(mode=0o700)
        copied, spent, planned = {}, 0, 0
        def save(name, data, cap):
            nonlocal spent, planned
            require(name not in copied and name in expected_caps and expected_caps[name] == cap
                    and len(data) <= cap, "export-member")
            planned += cap
            spent += len(data)
            require(planned <= UPLOAD - MANIFEST - STATUS and len(copied) < MEMBERS, "export-profile")
            atom(export / name, data)
            copied[name] = (export / name, cap)
        for case, sources, result in all_results:
            for name, (path, cap) in sorted(sources.items()):
                save(case.name + "-" + name, bounded_read(path, cap), cap)
            save(case.name + "-expected-anchor", case.initial_anchor, PLAN)
            save(case.name + "-expected-plan.json", case.original_plan, PLAN)
            for i, attempt in enumerate(case.attempts):
                save(f"{case.name}-attempt-{i:03}.json", encode(attempt, ATTEMPT_CAP), ATTEMPT_CAP)
            save(case.name + "-finalization.json", encode(result, FINALIZER_CAP), FINALIZER_CAP)
        save("build-provenance.json", bounded_read(self.provenance, META), META)
        save("source-git.json", encode(source, META), META)
        receipt_final = fs_state(self.receipts.path)
        require(receipt_final["capacity"] == RECEIPTS and receipt_final["inodes"] == RECEIPT_INODES
                and receipt_final["allocated"] <= declared["live_receipt_allocated"]
                and receipts["statvfs"]["inodes_free"] - receipt_final["inodes_free"] <= declared["live_receipt_inodes"],
                "actual-receipt-volume")
        # All raw and journal data already bound in private export.
        self.scratch.clear()
        for volume in (self.scratch, self.target, self.receipts, self.journal):
            volume.close()
        require(all(mount_at(volume.path) is None and not volume.path.exists()
                    for volume in (self.scratch, self.target, self.receipts, self.journal)), "all-mounts-clean")
        cleanup = {"context": self.context, "kernel": platform.uname()._asdict(), "namespace": ns,
                   "cgroup": cg, "python_before": python_before, "python_after": python_after,
                   "helpers": helper_receipts, "target": target, "readonly": frozen, "scratch": scratch,
                   "receipt_mount": receipts, "receipt_final": receipt_final, "journal_mount": journal,
                   "journal_final": journal_final, "reservation": reserved, "declared_receipt_profile": declared,
                   "actual_journal": total,
                   "capacity_journal": capcase, "main_cleanup": main_cleanup, "detached_cleanup": detached_cleanup,
                   "all_mounts_absent": True, "payload_before_cleanup": spent, "planned_before_cleanup": planned}
        save("hosted-cleanup.json", encode(cleanup, FINALIZER_CAP), FINALIZER_CAP)
        exact = expected_member_count(cases)
        require(set(copied) == set(expected_caps) and len(copied) == exact
                and planned == declared["payload_cap"], "exact-export-inventory")
        self.phase = "seal"
        seal_files(copied, {"schema": 1, "qualification": False, "status": "outer-correction-synthetic-only",
                           "source_head": source["commit"], "source_tree": source["tree"],
                           "expected_members": exact, "cases": [c["name"] for c in cases]},
                   self.base / "staging", self.base / "sealed", members_cap=MEMBERS, upload_cap=UPLOAD)
        print("Synthetic outer correction only; actual consumer qualification remains HOLD.", flush=True)

    def run(self):
        try:
            self.work()
            return 0
        except BaseException as exc:
            code = str(exc) if isinstance(exc, Refusal) and re.fullmatch(r"[a-zA-Z0-9-]{1,80}", str(exc)) else type(exc).__name__
            cleanup = "verified"
            actions = ([self.active.close] if self.active else []) + [self.scratch.close, self.target.close,
                                                                     self.receipts.close, self.journal.close]
            for action in actions:
                try:
                    action()
                except BaseException:
                    cleanup = "unverified"
            atom(self.base / "failure/status.json", encode({"schema": 1, "qualification": False, "status": "hold",
                 "phase": self.phase, "reason": code, "cleanup": cleanup, "head": self.context["head"],
                 "run_id": self.context["run_id"]}, META), mode=0o644)
            print("HOLD:", self.phase, code, cleanup, flush=True)
            return 1


def export_caps(cases):
    """Closed flat inventory predeclared before runtime, never derived from success."""
    caps = {"build-provenance.json": META, "source-git.json": META, "hosted-cleanup.json": FINALIZER_CAP}
    for case in cases:
        name = case["name"]
        entries = {"inner-plan.json": PLAN, "inner-state.json": PLAN,
                   "inner-hold.json": META, "inner-lock": 0, "expected-anchor": PLAN,
                   "expected-plan.json": PLAN, "finalization.json": FINALIZER_CAP}
        if case["mutate"] == "missing-plan":
            del entries["inner-plan.json"]
        if case["mutate"] == "missing-state":
            del entries["inner-state.json"]
        if case["mutate"] != "missing-anchor":
            entries["actual-anchor"] = PLAN
        if case["trip"] != "missing":
            entries["marker-trip"] = MARKER
        for phase in ("start", "done"):
            entries.update({"marker-" + label + "." + phase: MARKER for label in case[phase]})
        for label in case["raw"]:
            out, err, _ = case["sizes"][label]
            entries.update({"raw-" + label + ".json": META, "raw-" + label + ".stdout": out,
                            "raw-" + label + ".stderr": err})
        count = 132 if name == "capacity" else 2 if name in ("duplicate", "extra", "fatal-trip") else 1
        entries.update({f"attempt-{i:03}.json": ATTEMPT_CAP for i in range(count)})
        for key, cap in entries.items():
            full = name + "-" + key
            require(full not in caps, "export-schema")
            caps[full] = cap
    return caps


def declared_profile(cases):
    payload, live, inodes = 3 * 0, PAGE * 3, 2
    members = expected_member_count(cases)
    # Root fixture project plus bounded session files. Reserve the state
    # replacement concurrently with its old file and two extra temp inodes.
    for case in cases:
        omitted = int(case["mutate"] in ("missing-plan", "missing-state"))
        session_cap = 2 * PLAN + META - omitted * PLAN
        raw_caps = [cap for label in case["raw"] for cap in
                    (META, case["sizes"][label][0], case["sizes"][label][1])]
        marker_count = len(case["start"]) + len(case["done"]) + int(case["trip"] != "missing")
        anchor_cap = PLAN if case["mutate"] != "missing-anchor" else 0
        attempt_count = 132 if case["name"] == "capacity" else 2 if case["name"] in ("duplicate", "extra", "fatal-trip") else 1
        payload += session_cap + sum(raw_caps) + anchor_cap + marker_count * MARKER
        payload += 2 * PLAN + attempt_count * ATTEMPT_CAP + FINALIZER_CAP
        # A full per-command reservation bounds raw generation; fixed known
        # producer sizes are the exact acceptance caps. Reserve allocated pages
        # for each raw member plus the planned total allowances and metadata.
        live += 3 * PLAN + META + 2 * PAGE
        live += sum(((cap + PAGE - 1) // PAGE) * PAGE for cap in raw_caps)
        live += sum(PAGE * ((call["total"] + PAGE - 1) // PAGE + 1)
                    for call in case["calls"].values())
        inodes += 4 + 2 + len(raw_caps) + 2
    payload += 2 * META + FINALIZER_CAP
    return {"members": members, "payload_cap": payload, "live_receipt_allocated": live,
            "live_receipt_inodes": inodes, "upload_cap": UPLOAD}


def expected_member_count(cases):
    total = 3  # build provenance, source identity, cleanup
    for case in cases:
        session = 4 - int(case["mutate"] in ("missing-plan", "missing-state"))
        anchor = int(case["mutate"] != "missing-anchor")
        markers = len(case["start"]) + len(case["done"]) + int(case["trip"] != "missing")
        attempts = 132 if case["name"] == "capacity" else 2 if case["name"] in ("duplicate", "extra", "fatal-trip") else 1
        total += session + 3 * len(case["raw"]) + anchor + markers + attempts + 3
    return total



def require_context(context):
    # Pure exact scope guard, also exercised without a Linux runner.
    require(context["repository"] == "snowdamiz/bind" and context["repository_id"] == "1473591843"
            and context["head"] == context["workflow_sha"] and re.fullmatch(r"[0-9a-f]{40}", context["head"])
            and context["attempt"] == "1" and context["runner"] == "github-hosted"
            and context["runner_os"] == "Linux" and context["runner_arch"] == "X64"
            and context["image_os"] == "ubuntu24" and re.fullmatch(r"[1-9][0-9]{0,19}", context["run_id"])
            and context["ref"] == "refs/heads/" + BRANCH and context["workflow_ref"] == WORKFLOW_REF,
            "hosted-context")

if __name__ == "__main__":
    require(sys.platform == "linux" and platform.machine() == "x86_64" and os.getuid() == 0, "linux-hosted-only")
    base, uid, gid = Path(sys.argv[1]).resolve(), int(sys.argv[2]), int(sys.argv[3])
    require(base.name == BASE and re.fullmatch(r"/[a-zA-Z0-9_./-]+", str(base))
            and uid > 0 and gid > 0, "scope")
    context = strict(bounded_read(base / "context.json", META))
    require_context(context)
    os.umask(0o077)
    signal.signal(signal.SIGTERM, interrupt); signal.signal(signal.SIGINT, interrupt)
    sys.exit(Correction(base, uid, gid, context).run())
