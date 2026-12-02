"""Disposable Linux-only external supervisor for the real synthetic Rust relay.

Reuses exact a91cb81b Owner, Scratch, mount inspection and admin lifecycle.
New scaled target/receipt mounts and inherited file limit require hosted audit.
"""
import os
import platform
import re
import resource
import signal
import stat
import subprocess
import sys
import time
from pathlib import Path

from relay import (K, STREAM, PLAN, META, MANIFEST, STATUS, UPLOAD, Refusal, Session, atom,
                   bounded_read, digest, encode, hash_file, inventory, require, seal_files, strict)
from relay_controls import HERE, SOURCE, expected_suite, sources, source_identity

sys.path.insert(0, str(HERE.parent / "diagnostic-containment"))
from containment import Budget, collect
from preflight import Owner, Scratch, mount_at, run_admin, fs_state, CGROOT

TARGET_SIZE = 8 * 1024 * K
RECEIPT_SIZE = 24 * 1024 * K


class OwnedMount:
    def __init__(self, path, size, inodes, uid, gid, executable=False, mode=None):
        self.path, self.size, self.inodes = path, size, inodes
        self.uid, self.gid, self.executable = uid, gid, executable
        self.created = False
        self.mode = mode or ("0755" if executable else "0700")

    def open(self):
        self.path.mkdir(mode=0o700)
        self.created = True
        require(mount_at(self.path) is None, "preexisting-mount")
        device = self.path.stat().st_dev
        flags = "nosuid,nodev" + ("" if self.executable else ",noexec")
        mode = self.mode
        run_admin("/usr/bin/mount", "-t", "tmpfs", "-o",
                  f"size={self.size},nr_inodes={self.inodes},mode={mode},uid={self.uid},gid={self.gid},{flags}",
                  "tmpfs", str(self.path))
        entry, st, fs = mount_at(self.path), self.path.stat(), fs_state(self.path)
        require(entry is not None and entry["type"] == "tmpfs" and entry["root"] == "/"
                and st.st_dev != device and entry["device"] == f"{os.major(st.st_dev)}:{os.minor(st.st_dev)}"
                and st.st_uid == self.uid and st.st_gid == self.gid
                and stat.S_IMODE(st.st_mode) == int(mode, 8)
                and {"rw", "nosuid", "nodev"} <= set(entry["options"].split(","))
                and ("noexec" in entry["options"].split(",")) != self.executable
                and fs["capacity"] == fs["available"] == self.size and fs["inodes"] == self.inodes
                and fs["block"] == 4096, "scaled-mount-capability")
        self.entry = entry
        return {"mount": entry, "statvfs": fs, "namespace": os.readlink("/proc/self/ns/mnt")}

    def readonly(self):
        require(self.executable, "readonly-role")
        run_admin("/usr/bin/mount", "-o", "remount,ro,nosuid,nodev", str(self.path))
        entry = mount_at(self.path)
        require(entry["id"] == self.entry["id"] and entry["device"] == self.entry["device"]
                and {"ro", "nosuid", "nodev"} <= set(entry["options"].split(","))
                and "noexec" not in entry["options"].split(",")
                and os.statvfs(self.path).f_flag & os.ST_RDONLY, "readonly-target-mount")
        self.entry = entry
        return {"mount": entry, "statvfs": fs_state(self.path)}

    def close(self):
        if self.created:
            entry = mount_at(self.path)
            if entry is not None:
                require(entry["type"] == "tmpfs" and entry["root"] == "/", "owned-mount-type")
                run_admin("/usr/bin/umount", str(self.path))
            require(mount_at(self.path) is None, "mount-remains")
            self.path.rmdir()
            self.created = False


def launch_control(owner, argv, uid, gid, scratch, *, cwd=None):
    # a91cb81b Owner.launch enrollment/drop ordering, separate scaled 64 KiB
    # file profile and fixed first-party synthetic control executable.
    mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM, signal.SIGINT})
    def enroll():
        (owner.path / "cgroup.procs").write_text(str(os.getpid()))
        resource.setrlimit(resource.RLIMIT_FSIZE, (STREAM, STREAM))
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        os.setgroups([])
        os.setgid(gid)
        os.setuid(uid)
        os.umask(0o077)
        signal.pthread_sigmask(signal.SIG_SETMASK, mask)
    try:
        proc = subprocess.Popen(argv, cwd=cwd or scratch.path, env={k: str(scratch.path) for k in ("HOME", "TMPDIR", "TMP", "TEMP")},
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                start_new_session=True, preexec_fn=enroll)
        owner.children.append(proc)
        return proc
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, mask)


class Hosted:
    def __init__(self, base, uid, gid, context):
        self.base, self.uid, self.gid, self.context = base, uid, gid, context
        self.scratch = Scratch(base, uid, gid)
        self.target = OwnedMount(base / "target", TARGET_SIZE, 16, 0, 0, executable=True)
        self.receipts = OwnedMount(base / "receipts", RECEIPT_SIZE, 2048, uid, gid)
        self.active = None
        self.phase = "capabilities"

    def suite(self, name, binary, provenance, detached=False):
        self.phase = name
        self.scratch.clear()
        owner = Owner("bind-nested-relay-" + self.context["run_id"], name, self.scratch)
        self.active = owner
        fd = None
        identity = None
        root = self.receipts.path / name
        config = self.base / (name + "-owner.json")
        descriptor = {"cgroup": "0::/" + owner.path.name, "mount_ns": os.readlink("/proc/self/ns/mnt"),
                      "scratch_dev": self.scratch.path.stat().st_dev,
                      "target_dev": binary.stat().st_dev, "receipt_dev": self.receipts.path.stat().st_dev}
        atom(config, encode(descriptor, META), mode=0o644)
        try:
            owner.open()
            argv = ["/usr/bin/python3", "-B", "-E", "-s", str(HERE / "relay_controls.py"), "suite",
                    str(root), str(binary), str(provenance), str(self.scratch.path),
                    "detached" if detached else "main", str(config)]
            child = launch_control(owner, argv, self.uid, self.gid, self.scratch)
            reason, streams = collect([child], Budget(16 * K), 16 * K, 120)
            if detached and reason == "exit" and child.poll() == 0:
                identity, fd = owner.detached_identity()
        finally:
            cleanup = owner.close(fd)
            self.active = None
        require(reason == "exit" and child.returncode == 0 and streams[(0, "stderr")] == b""
                and cleanup is not None and cleanup["removed"], "suite-or-cleanup")
        if detached:
            require(identity is not None and cleanup["populated_before_kill"] and cleanup["detached_pidfd_exit"],
                    "detached-cleanup")
        observed = strict(streams[(0, "stdout")])
        expected = expected_suite(detached)
        require(observed == {"cases": sorted(expected), "status": "actual-rust-synthetic",
                             "uid": self.uid, "gid": self.gid, "groups": [],
                             "fsize": [STREAM, STREAM], "core": [0, 0]}, "suite-result")
        summary = strict(bounded_read(root / "summary.json", PLAN))
        require(summary["schema"] == 1 and set(summary["cases"]) == set(expected)
                and summary["members"] == expected, "suite-inventory")
        members = {name + "-summary.json": (root / "summary.json", PLAN),
                   name + "-owner.json": (config, META)}
        for case, caps in expected.items():
            if caps is None:
                continue
            path = root / case
            plan = bounded_read(path / "plan.json", PLAN)
            session = Session(path, digest(plan))
            require(session.plan["owner"] == descriptor, "suite-owner")
            inventory(session.raw, caps)
            if case == "positive":
                require(session.validate_inner() == caps, "positive-receipts")
            members.update(sources(session, caps))
        return members, {"observed": observed, "cleanup": cleanup, "detached": identity,
                         "owner": descriptor, "scratch": self.scratch.snapshot()}

    def work(self):
        ns = os.readlink("/proc/self/ns/mnt")
        require(ns != os.readlink("/proc/1/ns/mnt"), "private-mount-namespace")
        cg = mount_at(CGROOT)
        require(cg is not None and cg["root"] == "/" and cg["type"] == "cgroup2"
                and "rw" in cg["options"].split(",") and hasattr(os, "pidfd_open")
                and os.sysconf("SC_PAGE_SIZE") == 4096, "linux-capability")
        scratch = self.scratch.open()
        target = self.target.open()
        receipts = self.receipts.open()
        # Copy actual source-built synthetic artifact into owned exec-capable
        # volume, then freeze it read-only. No compiler path override.
        source_binary = self.base / "build" / "fixture"
        source_provenance = self.base / "build" / "provenance.json"
        binary, provenance = self.target.path / "fixture", self.target.path / "provenance.json"
        raw = bounded_read(source_provenance, META)
        p = strict(raw)
        require(p["synthetic"] is True and (p["source"], p["source_files"]) == source_identity()
                and p["binary"] == hash_file(source_binary, TARGET_SIZE), "built-fixture-identity")
        atom(binary, bounded_read(source_binary, TARGET_SIZE), mode=0o555)
        atom(provenance, raw, mode=0o444)
        frozen = self.target.readonly()
        require(hash_file(binary, TARGET_SIZE) == p["binary"], "mounted-target-identity")
        first, main = self.suite("main", binary, provenance)
        second, detached = self.suite("detached-owner", binary, provenance, detached=True)
        require(not set(first) & set(second), "export-name-conflict")
        members = {**first, **second, "build-provenance.json": (provenance, META)}
        self.phase = "export-and-cleanup"
        export = self.base / "export-private"
        export.mkdir(mode=0o700)
        copied = {}
        spent = 0
        for name, (path, cap) in sorted(members.items()):
            data = bounded_read(path, min(cap, UPLOAD - MANIFEST - STATUS - 2 * META - spent))
            atom(export / name, data)
            spent += len(data)
            copied[name] = (export / name, cap)
        receipt_final = fs_state(self.receipts.path)
        target_final = fs_state(self.target.path)
        require(receipt_final["capacity"] == RECEIPT_SIZE and target_final["capacity"] == TARGET_SIZE
                and hash_file(binary, TARGET_SIZE) == p["binary"], "final-mount-identity")
        self.scratch.clear()
        self.scratch.close()
        self.target.close()
        self.receipts.close()
        require(all(mount_at(path) is None and not path.exists()
                    for path in (self.scratch.path, self.target.path, self.receipts.path)), "final-mount-cleanup")
        evidence = {"schema": 1, "context": self.context, "kernel": platform.uname()._asdict(),
                    "python": platform.python_version(), "mount_namespace": ns, "cgroup": cg,
                    "scratch": scratch, "target_initial": target, "target_readonly": frozen,
                    "receipts_initial": receipts, "receipts_final": receipt_final,
                    "target_final": target_final, "main": main, "detached": detached,
                    "all_mounts_absent": True, "export_bytes": spent}
        atom(export / "hosted-cleanup.json", encode(evidence, 2 * META))
        copied["hosted-cleanup.json"] = (export / "hosted-cleanup.json", 2 * META)
        self.phase = "seal"
        seal_files(copied, {"schema": 1, "qualification": False, "status": "synthetic-relay-only",
                           "cases": sorted(expected_suite()) + ["detached"], "source_head": self.context["head"]},
                   self.base / "staging", self.base / "sealed")
        print("Synthetic Rust relay preflight only; consumers remain HOLD.", flush=True)

    def run(self):
        try:
            self.work()
            return 0
        except BaseException as exc:
            code = str(exc) if isinstance(exc, Refusal) and re.fullmatch(r"[a-zA-Z0-9-]{1,80}", str(exc)) else type(exc).__name__
            cleanup = "verified"
            for action in ([self.active.close] if self.active else []) + [self.scratch.close, self.target.close, self.receipts.close]:
                try:
                    action()
                except BaseException:
                    cleanup = "unverified"
            marker = {"schema": 1, "qualification": False, "status": "hold", "phase": self.phase,
                      "reason": code, "cleanup": cleanup, "head": self.context["head"], "run_id": self.context["run_id"]}
            atom(self.base / "failure" / "status.json", encode(marker, META), mode=0o644)
            print("HOLD:", self.phase, code, cleanup, flush=True)
            return 1


def interrupt(_sig, _frame):
    raise Refusal("interrupted")


if __name__ == "__main__":
    require(sys.platform == "linux" and platform.machine() == "x86_64" and os.getuid() == 0,
            "hosted-linux-required")
    base, uid, gid = Path(sys.argv[1]).resolve(), int(sys.argv[2]), int(sys.argv[3])
    require(base.name == "bind-nested-relay-preflight" and re.fullmatch(r"/[a-zA-Z0-9_./-]+", str(base))
            and uid > 0 and gid > 0, "scope")
    context = strict(bounded_read(base / "context.json", META))
    require(context["repository"] == "snowdamiz/bind" and context["repository_id"] == "1473591843"
            and context["head"] == context["workflow_sha"] and re.fullmatch(r"[0-9a-f]{40}", context["head"])
            and context["attempt"] == "1" and context["runner"] == "github-hosted"
            and context["runner_os"] == "Linux" and context["runner_arch"] == "X64"
            and context["image_os"] == "ubuntu24" and re.fullmatch(r"[1-9][0-9]{0,19}", context["run_id"])
            and context["workflow_ref"] == "snowdamiz/bind/.github/workflows/mesh-toolchain.yml@refs/heads/diagnostic/nested-relay-preflight-v1",
            "hosted-context")
    os.umask(0o077)
    signal.signal(signal.SIGTERM, interrupt)
    signal.signal(signal.SIGINT, interrupt)
    sys.exit(Hosted(base, uid, gid, context).run())
