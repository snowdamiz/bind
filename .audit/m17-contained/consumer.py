"""Disposable M17 diagnostic supervisor: reviewed first-party producers only."""
import importlib.util
import json
import os
import platform
import re
import resource
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import containment as common
from containment import Budget, atom, bounded_read, digest, encode, inventory, require, Refusal
from preflight import CGROOT, Owner, mount_at, run_admin, fs_state
import relay_adapter as relay

K = 1024
M = K * K
G = K * M
STREAM, COMMAND, WORKFLOW, QUALIFICATION = 2*M, 3*M, 4*M, 12*M
PROOF_FILE, PROOF_LIVE, PROOF_INODES, PROOF_TOTAL = 30*K, 8*M, 256, 8*M
BUILD_FILE, BUILD_LIVE, BUILD_INODES = 2*G, 12*G, 262144
SOURCE_TOTAL = 64*M
UPLOAD, META, STATUS, MANIFEST, FAILURE = 32*M, 8*K, 128*K, 512*K, 4*K
# Exact audited selector implementation, with the diagnostic's own stream limit.
common.STREAM = STREAM
HERE = Path(__file__).resolve().parent
PACKAGE_COUNTS = json.loads(bounded_read(HERE / "packages.json", 16*K))
PACKAGE_COUNTS["candidate"] = PACKAGE_COUNTS["return"]
MESH = "7f01784b67fc1ea219af716d6d199bbb67f1b11d"
TREE = "7599e4acf1f9abf73154c08bd7a4500694700624"
BIND = "8547edcf6454c323333dd6625b074ee864e523cc"
MESH_BASE = "ebd49fece6a0d000604eb2c4c7e4b1b20c587469"
LLVM_VERSION = "21.1.8"
LLVM_SHA = "b3b7f2801d15d50736acea3c73982994d025b01c2f035b91ae3b49d1b575732b"
RUST = "1.99.0"
RELAY_CONTRACT_SHA256 = "e1d15ce9e5f1626444f6e99df537e237b3bff925e2fe1dc47df1be4e0854e63b"
RELAY_PLAN = json.loads(bounded_read(HERE / "relay-plan.json", 32*K))
RELAY_STREAM = PROOF_FILE
RELAY_RESERVED = len(RELAY_PLAN)*2*RELAY_STREAM
# These are deliberately unbound. No workflow input or environment override
# can enable the producer. A new exact protected review must bind both.
SHARED_RELAY_SOURCE = relay.AUTHORITY["qualified_successor"]
SCALED_LIMITS_ACTUAL_AUDIT = relay.AUTHORITY["consumer_storage_audit"]
# Exact outer receipt work-mount/export source is a separate consumer-size
# prerequisite. Current flat root-only seal is logically bounded, but its
# host filesystem is not a kernel allocation/inode quota.
OUTER_STORAGE_SOURCE = None


def schema():
    """Closed ledger built from review-pinned source counts, never from raw files."""
    commands = {}
    caps = {}
    slots = {}
    def command(label, rc=0, proof=0):
        require(label not in commands, "duplicate-command")
        commands[label] = rc
        slots[label] = proof
        for suffix, cap in (("json", META), ("stdout", STREAM), ("stderr", STREAM)):
            caps[f"{label}.{suffix}"] = cap
    for label in ("build-limits", "proof-limits", "prerequisites", "locked-fetch", "contracts", "rustc", "cargo", "llvm"):
        command(label)
    for stage, packages in PACKAGE_COUNTS.items():
        for label in ("clone", "checkout", "build", "version"):
            command(f"{stage}-{label}")
        caps[f"{stage}-identity.json"] = META
        caps[f"{stage}-active-summary.json"] = META
        for index, (_, _, count) in enumerate(packages):
            label = f"{stage}-active-{index:02d}"
            command(label + "-inventory", 0 if count else 1)
            if count:
                command(label + "-verify", proof=count)
                for i in range(count):
                    command(f"{label}-replay-{i:02d}")
                    caps[f"{label}-{i:02d}.mesh-proof.json"] = PROOF_FILE
    for group, names in {
        "typeck": ("mesh_typeck", "context_derived_eq", "traits", "edge_cases"),
        "eq-unit": ("meshc",), "unused-unit": ("meshc",),
        "eq-e2e": ("e2e_context_derived_eq",),
    }.items():
        command(f"candidate-{group}-compile")
        for name in names:
            command(f"candidate-{group}-{name}", proof={"eq-unit": 16, "eq-e2e": 8}.get(group, 0))
    for name in ("first-route", "prefer", "fit", "timestamps", "whitespace"):
        for stage in ("baseline", "return", "inventory"):
            command(f"{name}-{stage}", 1 if name == "first-route" and stage != "inventory" else 0)
        if name == "whitespace":
            continue
        for backend in ("native", "reference"):
            for mode in ("ordinary", "verdict"):
                label = f"{name}-{backend}-{mode}"
                command(label, 1, proof=2)
                caps[label + "-refusal.json"] = META
    # Normalized projection for the shared relay, not a second relay.
    # Future integration must validate its exact executable, nested ledger and
    # raw bytes before projecting these mandatory files.
    require(len(RELAY_PLAN) == 10 and sum(v["proof_slots"] for v in RELAY_PLAN.values()) == 8,
            "relay-expected-inventory")
    for invocation in RELAY_PLAN:
        caps.update({f"relay-{invocation}.{suffix}": cap for suffix, cap in (
            ("json", META), ("stdout", RELAY_STREAM), ("stderr", RELAY_STREAM))})
    caps["relay-identity.json"] = META
    caps.update({f"{name}.json": META for name in (
        "context", "identity", "capabilities", "first-route-baseline-span",
        "source-reads", "qualification-result", "cleanup",
    )})
    require(sum(slots.values()) == 268 and sum(slots.values()) * PROOF_FILE <= PROOF_TOTAL,
            "proof-reservation-envelope")
    require(len(caps) <= 1800, "receipt-inventory-cap")
    return commands, caps, slots


COMMANDS, CAPS, SLOTS = schema()


WORKFLOW_COMMANDS = {"build-limits", "proof-limits", "prerequisites", "locked-fetch", "contracts"}
BUILD_COMMANDS = {"build-limits", "prerequisites", "locked-fetch", "contracts"} | {
    label for label in COMMANDS if label.endswith(("-clone", "-checkout", "-build", "-compile"))
}


def verify_relay_receipts(raw):
    pin, audit = relay.qualified_authority()
    relay.verify_projection(raw, pin, audit, MESH, TREE)
    info = json.loads(bounded_read(raw/"relay-identity.json", META))
    candidate = json.loads(bounded_read(raw/"candidate-identity.json", META))
    require(candidate["commit"] == MESH and candidate["tree"] == TREE
            and candidate["cargo_lock_sha256"] == info["source_record"]["cargo_lock_sha256"],
            "relay-candidate-lock-binding")


def verify_ledger(raw):
    """Cross-bind each command row and its streams, not merely its filename."""
    ordered = []
    for label, rc in COMMANDS.items():
        data = json.loads(bounded_read(raw / (label + ".json"), META))
        require(data["returncode"] == data["rc_before_cleanup"] == rc and
                data["reason"] == "exit" and data["cleanup"]["removed"] is True and
                data["cleanup"]["events_after_kill"]["populated"] == "0" and
                data["cleanup"]["members_after_kill"] == [] and
                data["proof_slots"] == SLOTS[label], "command-evidence")
        require(data["build"] is (label in BUILD_COMMANDS), "build-vs-proof-boundary")
        fsize = BUILD_FILE if data["build"] else PROOF_FILE
        require(data["fsize_soft_hard"] == [fsize, fsize] and data["core_soft_hard"] == [0, 0],
                "command-limits")
        count = 0
        for kind in ("stdout", "stderr"):
            content = bounded_read(raw / (label + "." + kind), STREAM)
            require(len(content) == data[kind + "_bytes"] and
                    digest(content) == data[kind + "_sha256"], "stream-binding")
            count += len(content)
        require(count <= COMMAND, "command-total-limit")
        ordered.append((data["sequence"], label, count, data["lane_used"], data["proof_reserved"]))
    require(sorted(x[0] for x in ordered) == list(range(1, len(COMMANDS)+1)), "command-sequence")
    lanes = {"workflow": Budget(WORKFLOW), "qualification": Budget(QUALIFICATION-RELAY_RESERVED)}
    proof = Budget(PROOF_TOTAL)
    for _, label, count, used, reserved in sorted(ordered):
        lane = lanes["workflow" if label in WORKFLOW_COMMANDS else "qualification"]
        lane.reserve(count)
        proof.reserve(SLOTS[label]*PROOF_FILE)
        require(lane.used == used and proof.used == reserved, "cumulative-receipt-binding")
    retained = Budget(PROOF_TOTAL)
    for name in CAPS:
        if name.endswith(".mesh-proof.json"):
            data = bounded_read(raw / name, PROOF_FILE)
            require(bool(data) and isinstance(json.loads(data), dict), "proof-receipt")
            retained.reserve(len(data))
        elif name.endswith(".json") and not name.startswith("relay-"):
            require(isinstance(json.loads(bounded_read(raw / name, CAPS[name])), dict),
                    "metadata-object")
    # These records cannot be accepted merely by naming them. The exact shared
    # relay's source-bound result verification is part of the future adapter.
    verify_relay_receipts(raw)
    result = json.loads(bounded_read(raw / "qualification-result.json", META))
    require(result == {"status": "qualified-hypothetical", "candidate": MESH,
                       "actual_base_trusted_active": 68, "return_only_active": 72,
                       "composed_active": 72, "precise_eq_refusal_both_backends_both_modes": True},
            "qualification-summary")
    for stage, counts in {"base": (13,68,0), "return": (14,72,68), "candidate": (14,72,72)}.items():
        value = json.loads(bounded_read(raw / (stage+"-active-summary.json"), META))
        require(value == dict(zip(("packages","verified_replayed","preserved"), counts)), "active-summary")
    for label, rc in COMMANDS.items():
        if label+"-refusal.json" not in CAPS:
            continue
        law, backend, mode = label.rsplit("-",2)
        receipt = json.loads(bounded_read(raw / (label+"-refusal.json"), META))
        require(receipt["backend_requested"] == backend and receipt["mode"] == mode and
                receipt["proof_entries"] == 0 and receipt["code"] == ("V0002" if law=="first-route" else "V0003")
                and receipt["target"]["package"] == "bind-miner"
                and re.fullmatch(r"[0-9a-f]{64}", receipt["requirement_digest"])
                and isinstance(receipt["reason"],str) and bool(receipt["reason"]), "refusal-summary")
    cleanup = json.loads(bounded_read(raw / "cleanup.json", META))
    require(cleanup["proof_unmounted"] is True and cleanup["build_unmounted"] is True and
            cleanup["relay_target_unmounted"] is True and cleanup["relay_receipts_unmounted"] is True and
            cleanup["relay_journal_unmounted"] is True and
            cleanup["proof_before"]["allocated"] == 0 and
            cleanup["proof_before"]["inodes_free"] == PROOF_INODES-1, "cleanup-summary")



class Mount:
    """Same checked tmpfs primitive as preflight, separate consumer capacities."""
    def __init__(self, path, uid, gid, live, inodes, file, executable, mode=0o700):
        self.path, self.uid, self.gid = path, uid, gid
        self.live, self.inodes, self.file, self.executable = live, inodes, file, executable
        self.created, self.identity = False, None
        self.mode = mode

    def open(self):
        self.path.mkdir(mode=0o700)
        self.created = True
        require(mount_at(self.path) is None, "preexisting-mount")
        prior = self.path.stat().st_dev
        run_admin("/usr/bin/mount", "-t", "tmpfs", "-o",
                  f"size={self.live},nr_inodes={self.inodes},mode={self.mode:04o},uid={self.uid},gid={self.gid},nosuid,nodev,"
                  + ("exec" if self.executable else "noexec"), "tmpfs", str(self.path))
        entry = mount_at(self.path)
        st = self.path.stat()
        v = fs_state(self.path)
        require(entry is not None and entry["type"] == "tmpfs" and entry["root"] == "/"
                and {"rw", "nosuid", "nodev"} <= set(entry["options"].split(","))
                and ("noexec" in entry["options"].split(",")) == (not self.executable)
                and st.st_dev != prior
                and entry["device"] == f"{os.major(st.st_dev)}:{os.minor(st.st_dev)}"
                and st.st_uid == self.uid and st.st_gid == self.gid and stat.S_IMODE(st.st_mode) == self.mode
                and v["capacity"] == v["available"] == self.live and v["allocated"] == 0
                and v["inodes"] == self.inodes and v["inodes_free"] == self.inodes - 1
                and v["block"] == 4096, "scratch-capability")
        self.identity = entry
        return {"mount": entry, "statvfs": v, "file_limit": self.file,
                "logical_live_upper_bound": self.file * self.inodes if self.file is not None else None}

    def readonly(self):
        require(self.executable and self.uid == self.gid == 0, "readonly-target-role")
        previous = self.identity
        run_admin("/usr/bin/mount","-o","remount,ro,nosuid,nodev",str(self.path))
        now = mount_at(self.path)
        require(now["id"] == previous["id"] and now["device"] == previous["device"]
                and {"ro","nosuid","nodev"} <= set(now["options"].split(","))
                and "noexec" not in now["options"].split(",")
                and os.statvfs(self.path).f_flag & os.ST_RDONLY, "readonly-target-mount")
        self.identity = now
        return self.snapshot()

    def snapshot(self):
        require(self.identity is not None and mount_at(self.path) == self.identity, "mount-identity")
        v = fs_state(self.path)
        require(v["capacity"] == self.live and v["inodes"] == self.inodes
                and 0 <= v["allocated"] <= self.live and 0 <= v["inodes_free"] <= self.inodes,
                "mount-capacity")
        return v

    def close(self):
        if not self.created:
            return
        entry = mount_at(self.path)
        if entry is not None:
            require(entry["type"] == "tmpfs" and entry["root"] == "/"
                    and (self.identity is None or entry == self.identity), "unexpected-mount")
            run_admin("/usr/bin/umount", str(self.path))
        require(mount_at(self.path) is None, "mount-remains")
        self.path.rmdir()
        self.created = False


class Producer(Owner):
    """Preflight's fresh cgroup lifecycle with fixed real producer launch settings."""
    def kernel_text(self, name):
        with (self.path / name).open("rb") as fd:
            raw = fd.read(64*K+1)
        require(len(raw) <= 64*K, "cgroup-metadata-limit")
        return raw.decode()

    def members(self):
        pids = self.kernel_text("cgroup.procs").split()
        require(len(pids) <= 4096 and all(re.fullmatch(r"[1-9][0-9]{0,9}", p) for p in pids),
                "cgroup-members")
        return sorted(set(map(int, pids)))

    def launch_command(self, argv, cwd, env, fsize):
        blocked = {signal.SIGINT, signal.SIGTERM}
        old_mask = signal.pthread_sigmask(signal.SIG_BLOCK, blocked)
        def enroll():
            (self.path / "cgroup.procs").write_text(str(os.getpid()))
            resource.setrlimit(resource.RLIMIT_FSIZE, (fsize, fsize))
            resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
            os.setgroups([])
            os.setgid(self.scratch.gid)
            os.setuid(self.scratch.uid)
            os.umask(0o022)
            signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)
        try:
            child = subprocess.Popen(list(map(str, argv)), cwd=cwd, env=env,
                                     stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, start_new_session=True, preexec_fn=enroll)
            self.children.append(child)
            return child
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)

    def close(self):
        if not self.created:
            return None
        # Kill first even when the pre-kill accounting failed (e.g. too many
        # members). Never let a reporting error skip the owned kill.
        before = None
        try:
            before = self.events()
        finally:
            (self.path / "cgroup.kill").write_text("1")
            end = time.monotonic() + 5
            try:
                for child in self.children:
                    child.wait(timeout=max(0.1, end-time.monotonic()))
                while self.populated() and time.monotonic() < end:
                    time.sleep(.01)
                after = self.events()
                require(after["populated"] == "0" and not self.members(), "owned-processes-remain")
                self.path.rmdir()
                self.created = False
            finally:
                for child in self.children:
                    child.stdout.close()
                    child.stderr.close()
        return {"cgroup": str(self.path), "events_before_kill": before, "events_after_kill": after,
                "members_after_kill": [], "removed": not self.path.exists()}


def seal(raw, rows, staging, sealed, *, after_copy=None, before_publish=None):
    """Expanded closed ledger, same audited bounded-read/atom/inventory primitives."""
    require(set(rows) == set(COMMANDS)
            and all(rows[k] == {"expected": v, "executed": True, "state": "successful",
                                "observed": v, "cleanup": "verified", "reason": None}
                    for k, v in COMMANDS.items()), "incomplete-phase")
    inventory(raw, CAPS)
    verify_ledger(raw)
    _seal_members(raw, CAPS, {"schema": 1, "qualification": "hypothetical-only",
                              "status": "complete", "phases": rows},
                 staging, sealed, after_copy=after_copy, before_publish=before_publish)


def seal_inert_profile(raw, caps, result_status, staging, sealed, *, after_copy=None, before_publish=None):
    """Separate synthetic caller; never a qualifying result."""
    require(caps == CAPS and result_status.get("qualification") is False
            and result_status.get("scope")=="inert-consumer-scale-only", "inert-only-seal")
    inventory(raw, caps)
    for name, cap in caps.items():
        if name.endswith(".json") and not name.endswith(".mesh-proof.json"):
            data = bounded_read(raw/name, META)
            value = json.loads(data)
            require(len(data)==META and value.get("qualification") is False
                    and value.get("scope")=="inert-consumer-scale-only"
                    and value.get("name")==name, "inert-only-metadata")
    _seal_members(raw,caps,result_status,staging,sealed,after_copy=after_copy,before_publish=before_publish)


def _seal_members(raw, caps, result_status, staging, sealed, *, after_copy=None, before_publish=None):
    """Mechanical bounded publication; callers own their independent semantic gate.

    This extracted mechanism does not authorize a compiler result. The
    consumer's seal above still requires exact qualified rows/relay/ledger.
    The separate harmless scale profile verifies inert fixtures instead.
    """
    require(caps == CAPS, "seal-closed-consumer-profile")
    inventory(raw, caps)
    require(not os.path.lexists(staging) and not os.path.lexists(sealed), "publication-exists")
    staging.mkdir(mode=0o700)
    files = {}
    used = 0
    for name, cap in sorted(caps.items()):
        data = bounded_read(raw / name, min(cap, UPLOAD-MANIFEST-STATUS-FAILURE-used))
        used += len(data)
        atom(staging / name, data)
        files[name] = {"bytes": len(data), "sha256": digest(data)}
        if after_copy:
            after_copy()
    status = encode(result_status, STATUS)
    atom(staging / "status.json", status)
    files["status.json"] = {"bytes": len(status), "sha256": digest(status)}
    manifest = encode({"schema": 1, "files": files, "payload_bytes": used+len(status)}, MANIFEST)
    atom(staging / "manifest.json", manifest)
    require(used+len(status)+len(manifest)+FAILURE <= UPLOAD, "upload-limit")
    inventory(staging, set(caps) | {"status.json", "manifest.json"})
    for name, item in files.items():
        require(digest(bounded_read(staging / name, item["bytes"])) == item["sha256"], "staged-hash")
    if before_publish:
        before_publish()
    for path in staging.iterdir():
        path.chmod(0o644)
    staging.chmod(0o755)
    staging.rename(sealed)


class Diagnostic:
    package_counts = PACKAGE_COUNTS
    proof_file_limit = PROOF_FILE

    def __init__(self, base, uid, gid, bind, mesh, context):
        self.base, self.uid, self.gid, self.bind, self.mesh, self.context = base, uid, gid, bind, mesh, context
        self.raw = base / "raw"
        self.raw.mkdir(mode=0o755)
        self.prefix = "bind-m17-" + context["run_id"]
        self.build_root, self.proof_root = base / "build", base / "proof"
        self.build_fs = Mount(self.build_root, uid, gid, BUILD_LIVE, BUILD_INODES, BUILD_FILE, True)
        self.proof_fs = Mount(self.proof_root, uid, gid, PROOF_LIVE, PROOF_INODES, PROOF_FILE, False)
        profile = relay.STORAGE_PROFILE
        self.relay_target_fs = Mount(base/"relay-target", 0, 0, profile["target_live"],
                                     profile["target_inodes"], None, True, 0o755)
        self.relay_receipt_fs = Mount(base/"relay-receipts", uid, gid, profile["nested_receipts_live"],
                                      profile["nested_receipts_inodes"], PROOF_FILE, False)
        require(re.fullmatch(r"[1-9][0-9]{0,19}",context["run_id"]), "relay-run-id")
        # Shared external authority requires protected root ancestry. The
        # runner-owned RUNNER_TEMP path cannot be used for this journal.
        self.relay_journal_fs = Mount(Path("/run")/("bind-m17-derived-eq-journal-"+context["run_id"]),
                                     0,0,profile["journal_live"],profile["journal_inodes"],None,False,0o755)
        self.bound_relay = None
        self.workflow = Budget(WORKFLOW)
        # Reserve the entire nested stream envelope before any test launch;
        # outer forwarded bytes remain charged against the separate remainder.
        self.qualification = Budget(QUALIFICATION - RELAY_RESERVED)
        self.sources = Budget(SOURCE_TOTAL)
        self.command_count = 0
        self.source_count = 0
        self.source_chain = "0"*64
        self.produced_proofs = Budget(PROOF_TOTAL)
        self.retained_proofs = Budget(PROOF_TOTAL)
        self.rows = {name: {"expected": rc, "executed": False, "state": "missing",
                           "observed": None, "cleanup": "not-run", "reason": "not-executed"}
                     for name, rc in COMMANDS.items()}
        self.active = None
        self.phase = "capabilities"
        self.build_env = {
            "PATH": "/home/runner/.cargo/bin:/usr/local/bin:/usr/bin:/bin",
            "HOME": str(self.build_root / "home"),
            "CARGO_HOME": str(self.build_root / "cargo"),
            "RUSTUP_HOME": str(self.build_root / "rustup"),
            "LLVM_SYS_211_PREFIX": str(self.build_root / "llvm"),
            "RUSTUP_TOOLCHAIN": RUST,
            "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER": str(mesh / "scripts/ci-x86_64-linux-gnu-clang"),
            "LD_LIBRARY_PATH": str(self.build_root / "llvm/lib"),
            "CARGO_BUILD_JOBS": "2", "CARGO_INCREMENTAL": "0",
            "RUSTC_WRAPPER": "", "RUSTC_WORKSPACE_WRAPPER": "", "GIT_OPTIONAL_LOCKS": "0",
            "GIT_CONFIG_NOSYSTEM": "1", "PYTHONDONTWRITEBYTECODE": "1",
            "LANG": "C.UTF-8",
        }

    def make_writable(self, path):
        os.chown(path, self.uid, self.gid)

    def record(self, name, value):
        require(name+".json" in CAPS, "unplanned-receipt")
        atom(self.raw / (name+".json"), encode(value, CAPS[name+".json"]))

    def capture(self, argv, root, label, timeout, env, build, lane):
        mount = self.build_fs if build else self.proof_fs
        mount.snapshot()
        argv = list(map(str, argv))
        if label == relay.E2E:
            require(self.bound_relay is not None and not build, "nested-relay-required")
            owner = Producer("bind-nested-relay-"+self.context["run_id"], "derived-eq", mount)
        else:
            owner = Producer(self.prefix, label, mount)
        self.active = owner
        with tempfile.TemporaryDirectory(prefix="tmp-", dir=mount.path) as tmp:
            temp = Path(tmp)
            self.make_writable(temp)
            child_env = dict(self.build_env if env is None else env)
            child_env.update({key: str(temp) for key in ("TMPDIR", "TMP", "TEMP")})
            if not build:
                child_env["M17_E2E_TMP"] = str(temp)
            # No PATH or secrets inherited from the privileged process.
            try:
                owner.open()
                if label == relay.E2E:
                    child_env.update(self.bound_relay.prepare(owner, temp))
                child = owner.launch_command(argv, root, child_env, mount.file)
                reason, streams = common.collect(owner.children, lane, COMMAND, timeout)
                rc_before = child.poll()
            finally:
                cleanup = owner.close()
                self.active = None
            require(cleanup is not None and cleanup["removed"], "owner-cleanup")
            result = subprocess.CompletedProcess(argv, child.returncode, streams[0, "stdout"], streams[0, "stderr"])
            data = {"argv": argv, "cwd": str(root), "timeout_seconds": timeout,
                    "reason": reason, "returncode": child.returncode, "rc_before_cleanup": rc_before,
                    "cleanup": cleanup, "scratch": mount.snapshot(), "tmp_root": str(temp),
                    "mount_namespace": os.readlink("/proc/self/ns/mnt"), "scratch_device": mount.path.stat().st_dev,
                    "fsize_soft_hard": [mount.file, mount.file], "core_soft_hard": [0, 0],
                    "lane_used": lane.used, "stdout_bytes": len(result.stdout), "stderr_bytes": len(result.stderr),
                    "stdout_sha256": digest(result.stdout), "stderr_sha256": digest(result.stderr)}
        require(reason == "exit" and rc_before is not None, "capture-incomplete")
        return result, data

    def command(self, argv, root, receipts, label, *, timeout, env=None, build=False, proof_slots=0):
        require(receipts == self.raw and label in COMMANDS and not self.rows[label]["executed"]
                and proof_slots == SLOTS[label] and build is (label in BUILD_COMMANDS),
                "unexpected-command")
        self.phase = label
        self.rows[label].update(executed=True, state="failed", reason="not-complete")
        # No refund on removal, on zero emitted proofs, or on failed execution.
        self.produced_proofs.reserve(proof_slots*PROOF_FILE)
        lane = self.workflow if label in WORKFLOW_COMMANDS else self.qualification
        result, data = self.capture(argv, root, label, timeout, env, build, lane)
        self.command_count += 1
        data.update(proof_slots=proof_slots, proof_reserved=self.produced_proofs.used,
                    sequence=self.command_count, build=build)
        require(result.returncode == COMMANDS[label], "unexpected-command-exit")
        for k in ("stdout", "stderr"):
            atom(receipts / f"{label}.{k}", getattr(result, k))
        self.record(label, data)
        self.rows[label] = {"expected": COMMANDS[label], "executed": True, "state": "successful",
                            "observed": result.returncode, "cleanup": "verified", "reason": None}
        return result

    def source_command(self, argv, root, timeout):
        # Immutable Git object reads have their own bounded lane, not proof
        # production or receipt bytes. Chain all command/cleanup observations.
        require(argv[:2] == ["git", "-C"] and argv[3] in
                ("show", "rev-parse", "status", "ls-tree", "diff", "diff-tree"), "source-command")
        result, evidence = self.capture(argv, root, "source", timeout, None, True, self.sources)
        require(result.returncode == 0, "source-read")
        self.source_count += 1
        require(self.source_count <= 3000, "source-read-count")
        self.source_chain = digest(encode([self.source_chain, evidence], 32*K))
        return result

    def relay_environment(self, target, test_binary, revision, tree, project, env):
        require(self.bound_relay is None and (revision,tree) == (MESH,TREE), "relay-candidate-identity")
        self.bound_relay = relay.BoundRelay(self, target, test_binary, revision, tree, project, env)
        # The capture boundary creates the actual shared session only after
        # the fresh enclosing cgroup and temp directory are known.
        return env

    def reconcile_relay(self, target, test_binary, revision, tree):
        require(self.bound_relay is not None, "shared-relay-required")
        self.bound_relay.reconcile(target,test_binary,revision,tree)

    def do(self):
        require(SHARED_RELAY_SOURCE is not None and SCALED_LIMITS_ACTUAL_AUDIT is not None,
                "HOLD: exact shared relay and larger consumer limits not independently qualified")
        relay.qualified_authority()
        require(OUTER_STORAGE_SOURCE is not None, "consumer-size-outer-storage-seal-source-unbound")
        require(platform.system() == "Linux" and platform.machine() == "x86_64"
                and os.geteuid() == 0 and self.uid > 0 and self.gid > 0
                and os.sysconf("SC_PAGE_SIZE") == 4096, "host-capability")
        require(os.readlink("/proc/self/ns/mnt") != os.readlink("/proc/1/ns/mnt"), "private-mount-namespace")
        cg = mount_at(CGROOT)
        require(cg is not None and cg["type"] == "cgroup2" and cg["root"] == "/"
                and "rw" in cg["options"].split(",") and hasattr(os, "pidfd_open"), "cgroup-v2")
        self.record("context", self.context)
        build = self.build_fs.open()
        proof = self.proof_fs.open()
        self.record("capabilities", {"build": build, "proof": proof, "cgroup": cg,
            "platform": platform.uname()._asdict(), "proof_reservation_total": sum(SLOTS.values())*PROOF_FILE,
            "workflow_streams": WORKFLOW, "qualification_streams": QUALIFICATION,
            "relay_reserved": RELAY_RESERVED, "relay_contract": RELAY_CONTRACT_SHA256,
            "source_reads": SOURCE_TOTAL, "proof_retention": PROOF_TOTAL, "upload": UPLOAD,
            "metadata": META, "status": STATUS, "manifest": MANIFEST, "failure_reserve": FAILURE})
        for name in ("home", "cargo", "rustup"):
            path = self.build_root / name
            path.mkdir()
            self.make_writable(path)
        limit_probe = (
            "import json,os,resource; "
            "print(json.dumps({'uid':os.getuid(),'gid':os.getgid(),'groups':os.getgroups(),"
            "'fsize':resource.getrlimit(resource.RLIMIT_FSIZE),'core':resource.getrlimit(resource.RLIMIT_CORE),"
            "'temp':os.environ['TMPDIR'],'device':os.stat(os.environ['TMPDIR']).st_dev}))")
        for label, mount, is_build in (("build-limits", self.build_fs, True), ("proof-limits", self.proof_fs, False)):
            result = self.command(["/usr/bin/python3", "-I", "-B", "-c", limit_probe],
                                  self.mesh, self.raw, label, timeout=8, build=is_build)
            seen = json.loads(result.stdout)
            require(not result.stderr and seen == {"uid": self.uid, "gid": self.gid, "groups": [],
                "fsize": [mount.file, mount.file], "core": [0, 0],
                "temp": seen["temp"], "device": mount.path.stat().st_dev}
                and Path(seen["temp"]).parent == mount.path, "actual-child-limits")
        # Exact reviewed network prerequisites from previous draft, now all
        # writing in separate bounded build mount; no apt or shared cache.
        prereq = r'''
set -euo pipefail
timeout 10m rustup toolchain install "$RUSTUP_TOOLCHAIN" --profile minimal --no-self-update
rust=$(rustc -vV)
test "$(sed -n "s/^release: //p" <<< "$rust")" = "$RUSTUP_TOOLCHAIN"
test "$(sed -n "s/^host: //p" <<< "$rust")" = x86_64-unknown-linux-gnu
archive=LLVM-21.1.8-Linux-X64.tar.xz
cd "$TMPDIR"
timeout 10m curl -fsSL --retry 3 --connect-timeout 20 "https://github.com/llvm/llvm-project/releases/download/llvmorg-21.1.8/$archive" -o "$archive"
printf "%s  %s\n" b3b7f2801d15d50736acea3c73982994d025b01c2f035b91ae3b49d1b575732b "$archive" | sha256sum -c -
mkdir "$LLVM_SYS_211_PREFIX"
distribution=${archive%.tar.xz}
timeout 10m tar -I "xz -T2" -xf "$archive" --strip-components=1 -C "$LLVM_SYS_211_PREFIX" --wildcards "$distribution/bin/llvm-config" "$distribution/bin/clang" "$distribution/bin/clang-21" "$distribution/bin/ld.lld" "$distribution/bin/lld" "$distribution/include" "$distribution/lib/libLLVM*" "$distribution/lib/libPolly*"
rm "$archive"
test "$("$LLVM_SYS_211_PREFIX/bin/llvm-config" --version)" = 21.1.8
printf "%s\n" "$rust"
"$LLVM_SYS_211_PREFIX/bin/llvm-config" --version
'''
        self.command(["/bin/bash", "-c", prereq], self.mesh, self.raw, "prerequisites", timeout=1800, build=True)
        self.command(["cargo", "fetch", "--locked", "--target", "x86_64-unknown-linux-gnu"],
                     self.mesh, self.raw, "locked-fetch", timeout=600, build=True)
        self.build_env["CARGO_NET_OFFLINE"] = "true"
        script = self.mesh / "scripts/tests/m17-derived-eq-bind.py"
        self.command(["/usr/bin/python3", "-B", str(script.with_name("m17-derived-eq-bind.test.py")), "QualificationContract", "-v"],
                     self.mesh, self.raw, "contracts", timeout=120, build=True)
        sys.path.insert(0, str(script.parent))
        spec = importlib.util.spec_from_file_location("derived_eq", script)
        harness = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(harness)
        harness.SUPERVISOR = self
        harness.qualification(self.bind, MESH, TREE, self.raw)
        require(self.produced_proofs.used == sum(SLOTS.values())*PROOF_FILE, "reservation-mismatch")
        require(sum((self.raw / name).stat().st_size for name in CAPS if name.endswith(".mesh-proof.json"))
                == self.retained_proofs.used, "retention-mismatch")
        self.record("source-reads", {"count": self.source_count, "bytes": self.sources.used,
            "chain_sha256": self.source_chain, "all_owned_groups_removed": True})

    def cleanup(self):
        if self.active:
            self.active.close()
            self.active = None
        require(not self.relay_target_fs.created and not self.relay_receipt_fs.created
                and not self.relay_journal_fs.created, "relay-mount-cleanup")
        proof_before = self.proof_fs.snapshot()
        build_before = self.build_fs.snapshot()
        require(proof_before["inodes_free"] == PROOF_INODES-1 and proof_before["allocated"] == 0,
                "proof-scratch-not-empty")
        self.proof_fs.close()
        self.build_fs.close()
        self.record("cleanup", {"proof_before": proof_before, "build_before": build_before,
            "proof_unmounted": not self.proof_fs.created, "build_unmounted": not self.build_fs.created,
            "relay_target_unmounted": not self.relay_target_fs.created,
            "relay_receipts_unmounted": not self.relay_receipt_fs.created,
            "relay_journal_unmounted": not self.relay_journal_fs.created})


def main():
    require(len(sys.argv) == 6 and __debug__, "supervisor-args")
    base, bind, mesh = map(Path, sys.argv[1:4])
    uid, gid = map(int, sys.argv[4:6])
    context = json.loads(bounded_read(base / "context.json", META))
    lane = Diagnostic(base, uid, gid, bind, mesh, context)
    def interrupt(_signal, _frame):
        raise Refusal("interrupted")
    signal.signal(signal.SIGTERM, interrupt)
    signal.signal(signal.SIGINT, interrupt)
    try:
        lane.do()
        lane.phase = "cleanup"
        lane.cleanup()
        lane.phase = "seal"
        seal(lane.raw, lane.rows, base/"stage", base/"sealed")
    except BaseException as err:
        no_producer = not lane.active and not lane.build_fs.created and not lane.proof_fs.created and lane.command_count == 0
        cleanup_errors = []
        # Attempt every owned teardown independently. A failed cgroup or
        # proof unmount must not suppress the separate build unmount attempt.
        operations = [("relay-journal-mount", lane.relay_journal_fs.close),
                      ("relay-target-mount", lane.relay_target_fs.close),
                      ("relay-receipt-mount", lane.relay_receipt_fs.close),
                      ("proof-mount", lane.proof_fs.close), ("build-mount", lane.build_fs.close)]
        if lane.active:
            operations.insert(0, ("cgroup", lane.active.close))
        for name, close in operations:
            try:
                close()
            except BaseException:
                cleanup_errors.append(name)
        cleanup = "unverified" if cleanup_errors else ("never-started" if no_producer else "mounts-removed")
        # Original independent marker remains uploadable if replacement fails.
        marker = {"schema": 1, "qualification": False, "status": "hold",
                  "reason": type(err).__name__, "detail": str(err)[:512], "phase": lane.phase,
                  "head": context["head"], "run_id": context["run_id"], "cleanup": cleanup,
                  "cleanup_errors": cleanup_errors,
                  "expected_commands": len(COMMANDS), "executed": lane.command_count,
                  "successful": sum(r["state"] == "successful" for r in lane.rows.values()),
                  "failed": sum(r["state"] == "failed" for r in lane.rows.values()),
                  "missing": sum(r["state"] == "missing" for r in lane.rows.values())}
        try:
            atom(base/"failure/status.json", encode(marker, FAILURE), mode=0o644)
        except BaseException:
            pass
        print("HOLD: " + lane.phase + ": " + type(err).__name__, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
