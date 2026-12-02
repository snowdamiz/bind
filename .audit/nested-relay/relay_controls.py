"""Actual small Rust Command::output consumer and deterministic fixture controls."""
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from relay import (COMMAND, LANE, K, META, PLAN, PROOF, STREAM, Session, Refusal,
                   absolute, atom, bounded_read, capture, digest, encode, hash_file,
                   identity, inventory, project_digest, require, seal_files, strict)

HERE = Path(__file__).resolve().parent
PYTHON = str(Path(sys.executable).resolve())
RELAY = HERE / "relay.py"
SOURCE = HERE / "fixture.rs"
ADAPTER = HERE / "outer_adapter.rs"
COMMON = {"close_fds": True, "stdin": subprocess.DEVNULL, "stdout": subprocess.PIPE, "stderr": subprocess.PIPE}


def refused(fn, expected):
    try:
        fn()
    except Refusal as exc:
        require(str(exc) == expected, "wrong-refusal")
        return str(exc)
    raise Refusal("negative-accepted")


def wait_child(child, seconds=15):
    try:
        reason, streams = capture(child, COMMAND, seconds)
    finally:
        if child.poll() is None:
            child.kill()
        rc = child.wait(timeout=3)
        child.stdout.close()
        child.stderr.close()
    require(reason == "exit" and rc == 0 and streams["stderr"] == b"", "fixture-caller")
    return streams["stdout"]


def source_identity():
    files = {path.name: hash_file(path, META * 4) for path in (SOURCE, ADAPTER)}
    return digest(encode(files, META)), files


def build(rustc, output):
    rustc = absolute(str(rustc.resolve(strict=True)))
    require(os.access(rustc, os.X_OK) and rustc.name == "rustc" and ".rustup/toolchains" in str(rustc),
            "preinstalled-rustc-required")
    output.mkdir(mode=0o700)
    binary = output / "fixture"
    before = hash_file(rustc, 512 * 1024 * K)
    source, source_files = source_identity()
    build_env = {"PATH": "/usr/bin:/bin", "HOME": str(output.parent), "LC_ALL": "C"}
    version = wait_child(subprocess.Popen([rustc, "--version", "--verbose"], env=build_env, **COMMON), seconds=8)
    require(version.startswith(b"rustc ") and len(version) < META, "rust-version")
    argv = [str(rustc), "--edition=2021", "-C", "opt-level=0", "-C", "debuginfo=0",
            str(SOURCE), "-o", str(binary)]
    require(wait_child(subprocess.Popen(argv, env=build_env, **COMMON), seconds=30) == b"", "unexpected-build-output")
    require(hash_file(rustc, 512 * 1024 * K) == before and source_identity() == (source, source_files),
            "build-identity-changed")
    target = hash_file(binary, 8 * 1024 * K)
    provenance = {"schema": 1, "source": source, "source_files": source_files, "toolchain": digest(encode(
                  {"path": str(rustc), "identity": before, "version": version.decode()}, META)),
                  "rustc": {"path": str(rustc), "identity": before, "version": version.decode()},
                  "argv": argv, "binary": target, "synthetic": True}
    atom(output / "provenance.json", encode(provenance, META))
    binary.chmod(0o555)
    (output / "provenance.json").chmod(0o444)
    return binary, output / "provenance.json"


def command(args, *, total=COMMAND, exit=0, seconds=8, proof=None):
    return {"args": ["target", *map(str, args)], "context": "fixed", "total": total, "exit": exit, "seconds": seconds, "proof": proof}


def emit(out, err, exit=0, **kw):
    return command(["emit", out, err, exit], exit=exit, **kw)


def plan_for(binary, provenance, project, scratch, calls, cap=LANE, proof_cap=0, owner=None):
    raw = bounded_read(provenance, META)
    p = strict(raw)
    require(p["synthetic"] is True and p["binary"] == hash_file(binary, 8 * 1024 * K)
            and (p["source"], p["source_files"]) == source_identity(), "synthetic-target")
    return {"schema": 1, "target": {"path": str(binary), "sha256": p["binary"]["sha256"],
                "source": p["source"], "toolchain": p["toolchain"], "provenance": str(provenance),
                "provenance_sha256": digest(raw)},
            "contexts": {"fixed": {"cwd": str(project), "project": str(project),
            "project_sha256": project_digest(project),
            "env": {"RELAY_TEST_MARKER": "fixed-synthetic", "HOME": str(scratch), "TMPDIR": str(scratch),
                    "TMP": str(scratch), "TEMP": str(scratch)}}}, "scratch": str(scratch), "owner": owner,
            "raw_cap": cap, "proof_cap": proof_cap, "calls": calls}


def state(session):
    return strict(bounded_read(session.root / "state.json", PLAN))


def wait_state(session, labels):
    end = time.monotonic() + 5
    while time.monotonic() < end:
        s = state(session)
        if all(s["rows"][label]["state"] == "running" for label in labels):
            return s
        time.sleep(0.01)
    raise Refusal("concurrent-reservation-not-observed")


def caller(session, label, expectation="complete", args=None, wait=True):
    p = session.plan
    call = p["calls"].get(label, emit(1, 0))
    argv = [p["target"]["path"], "caller", PYTHON, str(RELAY), str(session.root), session.sha, label,
            expectation, p["target"]["path"], *(call["args"] if args is None else args)]
    proc = subprocess.Popen(argv, cwd=p["contexts"][call["context"]]["cwd"], env={}, **COMMON)
    return wait_child(proc) if wait else proc


def raw(session, label, out, err):
    require(bounded_read(session.raw / (label + ".stdout"), STREAM) == b"\xff" * out
            and bounded_read(session.raw / (label + ".stderr"), STREAM) == b"\0" * err, "target-pattern")
    record = strict(bounded_read(session.raw / (label + ".json"), META))
    require(record["streams"] == {"stdout": {"bytes": out, "sha256": digest(b"\xff" * out)},
                                  "stderr": {"bytes": err, "sha256": digest(b"\0" * err)}}, "target-stream-hash")
    return record


def complete(session, label, out, err, rc=0):
    message = caller(session, label)
    require(message == f"{label} complete {rc} {out} {err}\n".encode(), "rust-observed-output")
    return raw(session, label, out, err)


def negative(session, label, reason, prefix=None):
    message = caller(session, label, reason)
    require(message == f"{label} refused {reason} outer=0\n".encode()
            and state(session)["fault"] == reason, "rust-refusal-observed")
    refused(session.validate_inner, "incomplete-ledger")
    if prefix is not None:
        record = raw(session, label, *prefix)
        require(record["reason"] == reason, "refusal-receipt")
    return {"outer": 0, "fault": reason, "seal_refused": True}


def sources(session, caps):
    result = {session.root.name + "-" + name: (session.raw / name, cap) for name, cap in caps.items()}
    for name, cap in (("plan.json", PLAN), ("state.json", PLAN), ("hold.json", META)):
        result[session.root.name + "-" + name] = (session.root / name, cap)
    return result


def expected_members(labels, *, proof=None, omit=None, extra=None):
    caps = {label + "." + name: (META if name == "json" else STREAM)
            for label in labels for name in ("json", "stdout", "stderr")}
    if proof:
        caps[proof + ".proof"] = 4096
    if omit:
        del caps[omit]
    if extra:
        caps[extra] = META
    return caps


SUMMARY_MAIN = {
    "positive", "out-over", "err-over", "cmd-over", "timeout", "cumulative", "race",
    "proof-budget", "duplicate", "unexpected", "missing", "missing-file", "extra-file",
    "unacknowledged", "identity-refusal", "binary-refusal", "project-refusal", "interruption",
}


def expected_suite(detached=False):
    if detached:
        return {"detached": expected_members(["only"])}
    result = {name: expected_members(["only"]) for name in
              ("out-over", "err-over", "cmd-over", "timeout", "duplicate", "unexpected",
               "extra-file", "unacknowledged", "binary-refusal", "project-refusal")}
    result["extra-file"] = expected_members(["only"], extra="extra.raw")
    result.update({
        "positive": expected_members(["normal", "nonzero", "true125", "signal", "exact", "proof"], proof="proof"),
        "cumulative": expected_members([f"c{i:03}" for i in range(126)] + ["concurrent-a", "concurrent-b"]),
        "race": expected_members(["first"]),
        "proof-budget": expected_members(["first"], proof="first"),
        "missing": expected_members(["first"]),
        "missing-file": expected_members(["only"], omit="only.stderr"),
        "identity-refusal": {},
        "interruption": None,
    })
    require(set(result) == SUMMARY_MAIN, "expected-suite")
    return result


class Suite:
    def __init__(self, base, binary, provenance, scratch, owner=None):
        self.base, self.binary, self.provenance, self.scratch = base, binary, provenance, scratch
        self.owner = owner
        self.project = base / "project"
        self.project.mkdir()
        (self.project / "input.txt").write_bytes(b"exact-project\n")
        self.results = {}
        self.members = {}

    def session(self, name, calls, cap=LANE, proof_cap=0):
        return Session.create(self.base / name, plan_for(self.binary, self.provenance, self.project,
                              self.scratch, calls, cap, proof_cap, self.owner))

    def record(self, session, caps, result):
        inventory(session.raw, caps)
        self.members[session.root.name] = caps
        self.results[session.root.name] = result

    def main_cases(self):
        proof_path = self.scratch / "proof-positive"
        positive = self.session("positive", {
            "normal": emit(7, 9), "nonzero": emit(11, 13, 17), "true125": emit(1, 2, 125),
            "signal": command(["signal"], exit=-15), "exact": emit(STREAM, STREAM),
            "proof": command(["proof", proof_path], proof={"name": proof_path.name, "cap": 4096})},
            proof_cap=4096)
        for label, out, err, rc in (("normal", 7, 9, 0), ("nonzero", 11, 13, 17), ("true125", 1, 2, 125),
                                    ("signal", 3, 5, -15), ("exact", STREAM, STREAM, 0), ("proof", 16, 0, 0)):
            complete(positive, label, out, err, rc)
        require(bounded_read(positive.raw / "proof.proof", 4096) == b"p" * 4096, "canonical-proof")
        caps = positive.validate_inner()
        self.record(positive, caps, {"complete": 6, "proof_bytes": 4096, "exit_codes": [0, 17, 125, -15, 0, 0]})

        for name, call, reason, prefix in (
                ("out-over", emit(STREAM + 1, 0), "stream-limit", (STREAM, 0)),
                ("err-over", emit(0, STREAM + 1), "stream-limit", (0, STREAM)),
                ("cmd-over", emit(STREAM, 0, total=STREAM - 1), "command-limit", (STREAM - 1, 0)),
                ("timeout", command(["timeout"], seconds=1), "timeout", (0, 0))):
            session = self.session(name, {"only": call})
            self.record(session, expected_members(["only"]), negative(session, "only", reason, prefix))

        # 126 sequential completed calls, then two simultaneously reserved
        # full calls reach exactly 16 MiB; an additional one-byte reservation
        # is refused before target launch, even though outer Rust returns 0.
        gate = self.scratch / "gate-full"
        calls = {f"c{i:03}": emit(STREAM, STREAM) for i in range(126)}
        calls.update({"concurrent-a": command(["gate", gate]), "concurrent-b": command(["gate", gate]),
                      "plus-one": emit(1, 0, total=1)})
        lane = self.session("cumulative", calls)
        for i in range(126):
            complete(lane, f"c{i:03}", STREAM, STREAM)
        children = [caller(lane, label, wait=False) for label in ("concurrent-a", "concurrent-b")]
        try:
            active = wait_state(lane, ["concurrent-a", "concurrent-b"])
            require(sum(r["raw"] for r in active["rows"].values()) == LANE, "active-lane-reservation")
            gate.touch(exist_ok=False)
            for label, child in zip(("concurrent-a", "concurrent-b"), children):
                require(wait_child(child) == f"{label} complete 0 {STREAM} {STREAM}\n".encode(), "concurrent-rust")
                raw(lane, label, STREAM, STREAM)
        finally:
            for child in children:
                if child.poll() is None:
                    child.kill(); child.wait(timeout=3)
        gate.unlink()
        final = state(lane)
        require(sum(r["raw"] for r in final["rows"].values()) == LANE
                and sum(r["state"] == "complete" for r in final["rows"].values()) == 128, "exact-lane")
        result = negative(lane, "plus-one", "aggregate-reservation")
        require(state(lane)["rows"]["plus-one"]["state"] == "refused", "plus-one-admission")
        self.record(lane, expected_members(list(calls)[:-1]), {**result, "bytes": LANE,
                    "sequential": 126, "simultaneous_reserved": 2, "plus_one_launches": 0})

        gate = self.scratch / "gate-race"
        race = self.session("race", {"first": command(["gate", gate]), "second": emit(1, 0, total=1)}, cap=COMMAND)
        child = caller(race, "first", wait=False)
        try:
            live = wait_state(race, ["first"])
            require(live["rows"]["first"]["raw"] == COMMAND, "race-reserved")
            result = negative(race, "second", "aggregate-reservation")
            gate.touch(exist_ok=False)
            require(wait_child(child) == f"first complete 0 {STREAM} {STREAM}\n".encode(), "race-first")
            raw(race, "first", STREAM, STREAM)
        finally:
            if child.poll() is None:
                child.kill(); child.wait(timeout=3)
        gate.unlink()
        self.record(race, expected_members(["first"]), {**result, "simultaneous_refusal": True})

        p1, p2 = self.scratch / "proof-first", self.scratch / "proof-second"
        proofs = self.session("proof-budget", {"first": command(["proof", p1], proof={"name": p1.name, "cap": 4096}),
                    "second": command(["proof", p2], proof={"name": p2.name, "cap": 1})}, proof_cap=4096)
        complete(proofs, "first", 16, 0)
        result = negative(proofs, "second", "aggregate-reservation")
        require(not p2.exists() and state(proofs)["rows"]["first"]["proof"] == 4096, "proof-budget")
        self.record(proofs, expected_members(["first"], proof="first"), {**result, "proof_reserved": 4096})

        for name, label, reason in (("duplicate", "only", "duplicate-call"), ("unexpected", "extra", "unexpected-call")):
            session = self.session(name, {"only": emit(7, 9)})
            complete(session, "only", 7, 9)
            self.record(session, expected_members(["only"]), negative(session, label, reason))
        missing = self.session("missing", {"first": emit(7, 9), "second": emit(7, 9)})
        complete(missing, "first", 7, 9)
        self.record(missing, expected_members(["first"]), {"seal_refused": refused(missing.validate_inner, "incomplete-ledger")})
        for name in ("missing-file", "extra-file"):
            session = self.session(name, {"only": emit(7, 9)})
            complete(session, "only", 7, 9)
            if name == "missing-file":
                (session.raw / "only.stderr").unlink()
                try:
                    session.validate_inner()
                except (Refusal, FileNotFoundError):
                    pass
                else:
                    raise Refusal("missing-file-accepted")
                caps = expected_members(["only"], omit="only.stderr")
            else:
                (session.raw / "extra.raw").write_bytes(b"extra")
                refused(session.validate_inner, "unexpected-receipt")
                caps = expected_members(["only"], extra="extra.raw")
            self.record(session, caps, {"seal_refused": True})
        interrupted = self.session("unacknowledged", {"only": emit(7, 9)})
        require(caller(interrupted, "only", "unacknowledged") == b"only unacknowledged outer=0\n"
                and state(interrupted)["rows"]["only"]["state"] == "delivered", "unacknowledged-control")
        self.record(interrupted, expected_members(["only"]), {"seal_refused": refused(interrupted.validate_inner,
                    "incomplete-ledger"), "outer": 0})
        bad = self.session("identity-refusal", {"only": emit(7, 9)})
        require(caller(bad, "only", "call-identity", ["target", "emit", "8", "9", "0"])
                == b"only refused call-identity outer=0\n", "argv-refusal")
        self.record(bad, {}, {"seal_refused": refused(bad.validate_inner, "incomplete-ledger"), "launches": 0})

        for name, reason in (("binary-refusal", "binary-identity"), ("project-refusal", "project-identity")):
            p = plan_for(self.binary, self.provenance, self.project, self.scratch, {"only": emit(7, 9)},
                         owner=self.owner)
            if name == "binary-refusal":
                p["target"]["sha256"] = "0" * 64
            else:
                p["contexts"]["fixed"]["project_sha256"] = "0" * 64
            session = Session.create(self.base / name, p)
            self.record(session, expected_members(["only"]), negative(session, "only", reason, (0, 0)))
            require(strict(bounded_read(session.raw / "only.json", META))["target_exit"] is None,
                    "identity-launched-target")

        # Actual interruption after first staged copy; independent HOLD intact,
        # exact published directory absent. Positive complete seal separately.
        stage, final = self.base / "interrupt-stage", self.base / "interrupt-published"
        members = sources(positive, positive.validate_inner())
        pid = os.fork()
        if pid == 0:
            try:
                seal_files(members, {"synthetic": True}, stage, final, hook=lambda: os._exit(21))
            finally:
                os._exit(22)
        _, status = os.waitpid(pid, 0)
        require(os.waitstatus_to_exitcode(status) == 21 and not final.exists()
                and len(list(stage.iterdir())) == 1 and (positive.root / "hold.json").is_file(), "atomic-interruption")
        # External final success would require owned cgroup cleanup first;
        # this local standalone seal is only a synthetic atomicity control.
        sealed = self.base / "control-sealed"
        seal_files(members, {"synthetic": True, "qualification": False}, self.base / "control-stage", sealed)
        manifest = strict(bounded_read(sealed / "manifest.json", 256 * K))
        require(set(manifest["files"]) == set(members) | {"status.json"}, "control-seal")
        self.results["interruption"] = {"rc": 21, "published": False, "positive_seal_files": len(manifest["files"])}
        self.members["interruption"] = None
        require(set(self.results) == SUMMARY_MAIN, "suite-inventory")

    def detached_case(self):
        ready = self.scratch / "detached.json"
        session = self.session("detached", {"only": command(["owner", ready])})
        self.record(session, expected_members(["only"]), negative(session, "only", "stream-limit", (STREAM, 0)))
        require(ready.is_file(), "detached-ready")

    def run(self, detached=False):
        if detached:
            self.detached_case()
        else:
            self.main_cases()
        require(self.members == expected_suite(detached), "expected-member-inventory")
        atom(self.base / "summary.json", encode({"schema": 1, "cases": self.results, "members": self.members}, PLAN))
        return self.results


def main():
    mode = sys.argv[1]
    if mode == "local":
        rustc = Path(sys.argv[2])
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            binary, provenance = build(rustc, root / "build")
            scratch = root / "scratch"; scratch.mkdir()
            base = root / "suite"; base.mkdir()
            result = Suite(base, binary, provenance, scratch).run()
            print(json.dumps({"schema": 1, "cases": result, "rust": "actual Command::output",
                              "linux_mount_cgroup_qualified": False,
                              "provenance": strict(bounded_read(provenance, META))}, sort_keys=True))
    elif mode == "build":
        build(Path(sys.argv[2]), Path(sys.argv[3]).resolve())
    elif mode == "suite":
        base, binary, provenance, scratch = map(lambda p: Path(p).resolve(), sys.argv[2:6])
        base.mkdir()
        owner = strict(bounded_read(Path(sys.argv[7]), META))
        results = Suite(base, binary, provenance, scratch, owner).run(detached=sys.argv[6] == "detached")
        import resource
        print(json.dumps({"cases": sorted(results), "status": "actual-rust-synthetic",
                          "uid": os.getuid(), "gid": os.getgid(), "groups": os.getgroups(),
                          "fsize": resource.getrlimit(resource.RLIMIT_FSIZE),
                          "core": resource.getrlimit(resource.RLIMIT_CORE)}, sort_keys=True))
    else:
        raise Refusal("control-mode")


if __name__ == "__main__":
    main()
