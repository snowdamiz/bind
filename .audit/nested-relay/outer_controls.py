"""Only benign local Rust startup/ledger controls, plus all historical controls."""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

from relay import META, PLAN, Refusal, Session, atom, bounded_read, capture, digest, require, strict
from relay_controls import (COMMON, PYTHON, RELAY, Suite, build, caller, command, complete,
                            emit, plan_for, state, wait_child, wait_state)
from outer_boundary import CLEAR_TRIP, MARKER, OuterAuthority


def denied(authority, reason):
    try:
        authority.validate_session()
    except Refusal as exc:
        require(str(exc) == reason, "wrong-outer-refusal")
    except (FileNotFoundError, OSError):
        require(reason == "missing-file", "unexpected-outer-io")
    else:
        raise Refusal("outer-accepted-incomplete")
    return reason


def status(authority):
    records = authority.root / "records"
    trip = records / "trip"
    names = sorted(p.name for p in records.iterdir())
    raw = bounded_read(trip, MARKER) if trip.exists() else None
    return {"records": names, "trip": None if raw is None else raw.rstrip(b"\0").decode(),
            "anchor_sha256": digest(authority.anchor)}


class Controls:
    def __init__(self, root, binary, provenance, scratch):
        self.suite = Suite(root, binary, provenance, scratch)
        self.root, self.binary, self.provenance, self.scratch = root, binary, provenance, scratch
        self.results = {}

    def case(self, name, calls=None, **kw):
        session = self.suite.session(name, calls or {"only": emit(7, 9)})
        authority = OuterAuthority(self.root / (name + "-authority"), session.root,
                                  kw.get("sha", session.sha), kw.get("python", PYTHON),
                                  kw.get("relay", RELAY), session.plan["calls"]).create()
        return session, authority

    def config(self, session, authority, label, *, python=PYTHON, relay=RELAY, sha=None):
        call = session.plan["calls"].get(label, emit(7, 9))
        return [str(python), str(relay), str(session.root), sha or authority.sha,
                str(self.binary), str(self.suite.project), *call["args"]]

    def guard(self, session, authority, label="only", expectation="complete", config=None, wait=True):
        argv = [str(self.binary), "guarded", str(authority.root), label, expectation,
                *(self.config(session, authority, label) if config is None else config)]
        child = subprocess.Popen(argv, cwd=self.scratch, env={}, **COMMON)
        return wait_child(child) if wait else child

    def ok(self, session, authority, label="only", rc=0, out=7, err=9):
        require(self.guard(session, authority, label) == f"{label} guarded {rc} {out} {err}\n".encode(),
                "guarded-output")

    def fail(self, name, session, authority, reason, *, label="only", config=None, validation="outer-fault"):
        observed = self.guard(session, authority, label, reason, config)
        require(observed == f"{label} guarded-refused {reason} outer=0\n".encode(), "guarded-refusal")
        self.results[name] = {"outer": 0, "reason": reason, "validation": denied(authority, validation),
                              **status(authority)}
        require((authority.root / "records/trip").exists()
                and bounded_read(authority.root / "records/trip", MARKER) != CLEAR_TRIP,
                "unsticky-startup-fault")

    def run(self):
        # Exact positive (including genuine target 125 and signal semantics).
        s, a = self.case("positive", {"normal": emit(7, 9), "true125": emit(1, 2, 125),
                                     "signal": command(["signal"], exit=-15)})
        self.ok(s, a, "normal")
        self.ok(s, a, "true125", 125, 1, 2)
        self.ok(s, a, "signal", -15, 3, 5)
        self.results["positive"] = a.validate_session()["outer"]

        # The former gap: even after the inner ledger is exactly complete, an
        # additional malformed startup cannot leave the outer journal clear.
        for name, label, reason in (("extra-after-complete", "extra", "outer-unexpected"),
                                    ("duplicate-after-complete", "only", "outer-duplicate")):
            s, a = self.case(name)
            self.ok(s, a)
            require(a.validate_session()["outer"]["complete"] == 1, "initial-positive")
            self.fail(name, s, a, reason, label=label, config=[])
            require(len(s.validate_inner()) == 3 and state(s)["fault"] is None, "inner-valid-counterexample")
            self.results[name]["inner_still_complete"] = True

        for name, config_kind, reason in (("missing-config", "missing", "startup-config"),
                                          ("bad-sha-config", "bad-sha", "startup-identity"),
                                          ("wrong-session-config", "wrong-session", "startup-identity")):
            s, a = self.case(name)
            config = self.config(s, a, "only")
            if config_kind == "missing":
                config = []
            elif config_kind == "bad-sha":
                config[3] = "malformed"
            else:
                config[2] = str(self.root / "no-session")
            self.fail(name, s, a, reason, config=config)
            require(state(s)["fault"] is None and state(s)["rows"]["only"]["state"] == "pending",
                    "startup-entered-inner-ledger")

        s, a = self.case("wrong-cwd-config")
        config = self.config(s, a, "only")
        config[5] = str(self.scratch)
        self.fail("wrong-cwd-config", s, a, "ack-failed", config=config)
        require(state(s)["fault"] == "call-identity"
                and state(s)["rows"]["only"]["state"] == "refused"
                and not list(s.raw.iterdir()), "explicit-cwd-not-refused")

        # Actual Python startup/inner parser failures before admission.
        s, a = self.case("missing-plan")
        (s.root / "plan.json").unlink()
        self.fail("missing-plan", s, a, "ack-failed")
        require(state(s)["rows"]["only"]["state"] == "pending", "missing-plan-admitted")
        for name, plan_bytes in (("malformed-plan", b"{\n"), ("invalid-plan-schema", b"{}\n")):
            s, a = self.case(name, sha=digest(plan_bytes))
            (s.root / "plan.json").unlink()
            atom(s.root / "plan.json", plan_bytes)
            self.fail(name, s, a, "ack-failed")
            require(state(s)["fault"] is None and state(s)["rows"]["only"]["state"] == "pending",
                    "invalid-plan-admitted")

        for name, field, reason in (("missing-python", "python", "run-spawn"),
                                    ("missing-relay", "relay", "ack-failed")):
            absent = self.root / ("absent-" + field)
            s, a = self.case(name, **{field: absent})
            self.fail(name, s, a, reason, config=self.config(s, a, "only", **{field: absent}))
            require(state(s)["rows"]["only"]["state"] == "pending", "missing-executable-admitted")

        bad_relay = self.root / "malformed-relay.py"
        bad_relay.write_bytes(b"def (\n")
        s, a = self.case("malformed-relay", relay=bad_relay)
        self.fail("malformed-relay", s, a, "ack-failed",
                  config=self.config(s, a, "only", relay=bad_relay))
        require(state(s)["rows"]["only"]["state"] == "pending", "malformed-relay-admitted")

        for name, member in (("missing-state", "state.json"), ("missing-lock", "lock")):
            s, a = self.case(name)
            (s.root / member).unlink()
            self.fail(name, s, a, "ack-failed")
            require(not list(s.raw.iterdir()), "missing-ledger-admitted")

        s, a = self.case("missing-anchor")
        (a.root / "anchor").unlink()
        self.fail("missing-anchor", s, a, "anchor-missing", validation="outer-root-inventory")
        s, a = self.case("malformed-anchor")
        (a.root / "anchor").unlink()
        atom(a.root / "anchor", b"malformed\n")
        self.fail("malformed-anchor", s, a, "anchor-schema", validation="outer-anchor-identity")

        # Missing independent phase evidence cannot be replaced by a complete
        # inner ledger. Historical direct caller is intentionally used here
        # ONLY to prove that a bypass cannot earn qualification.
        for name, partial in (("missing-outer", False), ("partial-outer", True)):
            s, a = self.case(name)
            complete(s, "only", 7, 9)
            if partial:
                atom(a.root / "records/only.start", a.marker("only", "start"))
            require(len(s.validate_inner()) == 3, "bypass-inner-control")
            self.results[name] = {"validation": denied(a, "missing-receipt"), **status(a)}

        # An interrupted failure write that persisted only its first byte
        # is already nonclear; valid inner receipts cannot hide it.
        s, a = self.case("partial-trip")
        self.ok(s, a)
        trip = a.root / "records/trip"
        with trip.open("r+b") as fd:
            fd.write(b"F")
            fd.flush()
            os.fsync(fd.fileno())
        require(bounded_read(trip, MARKER) == b"F" + CLEAR_TRIP[1:]
                and len(s.validate_inner()) == 3, "partial-trip-control")
        self.results["partial-trip"] = {"validation": denied(a, "outer-fault"), **status(a)}

        # A missing reserved trip file is an infrastructure failure, not a
        # recoverable compiler status or an outer-success expected negative.
        s, a = self.case("unavailable-trip")
        self.ok(s, a)
        (a.root / "records/trip").unlink()
        proc = self.guard(s, a, "extra", "outer-unexpected", config=[], wait=False)
        try:
            reason, streams = capture(proc, 256, 5)
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=3)
            proc.stdout.close(); proc.stderr.close()
        require(reason == "exit" and proc.returncode == 126
                and sum(map(len, streams.values())) <= 256, "unrecordable-fault-not-fatal")
        self.results["unavailable-trip"] = {"actual_outer_rc": proc.returncode,
                                            "validation": denied(a, "missing-file"), **status(a)}

        # Two actual simultaneous guarded invocations, with independently
        # exclusive slots and the original inner shared reservation.
        gate = self.scratch / "outer-gate"
        s, a = self.case("concurrent", {"a": command(["gate", gate]), "b": command(["gate", gate])})
        children = [self.guard(s, a, label, wait=False) for label in ("a", "b")]
        try:
            wait_state(s, ["a", "b"])
            require(all((a.root / "records" / (label + ".start")).is_file() for label in ("a", "b")),
                    "outer-concurrent-start")
            gate.touch(exist_ok=False)
            for label, proc in zip(("a", "b"), children):
                require(wait_child(proc) == f"{label} guarded 0 65536 65536\n".encode(), "outer-concurrent-caller")
        finally:
            for proc in children:
                if proc.poll() is None:
                    proc.kill(); proc.wait(timeout=3)
        gate.unlink()
        self.results["concurrent"] = a.validate_session()["outer"]
        return self.results


def capacity_control(rustc):
    # Actual local Rust call boundary and exact 132-slot journal; deliberately
    # no Linux owner, mount, privilege or kernel allocation claim.
    from correction_hosted import specs, reservation, declared_profile, export_caps, RECEIPTS, JOURNAL
    from relay import git_source_identity
    commit = "8f70c6be35da21346c9e61fc56489e6161e11f78"
    tree = "8485766373a990c63a99ac6a5db28c5acfe0463d"
    vector = git_source_identity(commit, tree)
    require(vector == "e53651ee956deb04624567715219be27718a0d57f7fd283f353f5daab7f5fca7", "git-source-vector")
    for left, right in ((commit.upper(), tree), (commit, tree[:-1]), (commit + "0" * 24, tree)):
        try:
            git_source_identity(left, right)
        except Refusal as exc:
            require(str(exc) == "git-source-identity", "source-refusal")
        else:
            raise Refusal("invalid-source-id")
    require(git_source_identity(tree, commit) != vector, "source-domain-order")
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        binary, provenance = build(rustc, root / "build")
        scratch = root / "scratch"; scratch.mkdir()
        base = root / "outer"; base.mkdir()
        all_specs = specs(scratch)
        spec = all_specs[0]
        profile = declared_profile(all_specs)
        allocation = reservation(all_specs)
        require(profile["members"] == len(export_caps(all_specs)) == 998
                and profile["payload_cap"] == sum(export_caps(all_specs).values())
                and profile["live_receipt_allocated"] <= RECEIPTS and allocation["allocated"] <= JOURNAL,
                "declared-correction-profile")
        controls = Controls(base, binary, provenance, scratch)
        session, authority = controls.case("capacity", spec["calls"])
        for i in range(130):
            label = f"c{i:03}"
            out, err, rc = spec["sizes"][label]
            controls.ok(session, authority, label, rc, out, err)
        labels = ("c130", "c131")
        children = [controls.guard(session, authority, label, wait=False) for label in labels]
        gate = scratch / "capacity-gate"
        try:
            wait_state(session, labels)
            require(all((authority.root / "records" / (label + ".start")).exists()
                        for label in labels), "capacity-concurrent-start")
            gate.touch(exist_ok=False)
            for label, proc in zip(labels, children):
                require(wait_child(proc) == f"{label} guarded 0 65536 65536\n".encode(), "capacity-concurrent")
        finally:
            for proc in children:
                if proc.poll() is None:
                    proc.kill(); proc.wait(timeout=3)
        gate.unlink()
        evidence = authority.validate_session()
        files = [authority.root / "anchor", *sorted((authority.root / "records").iterdir())]
        logical = sum(p.stat().st_size for p in files)
        require(len(files) == 266 and logical <= allocation["capacity_case"]["logical"],
                "capacity-marker-bound")
        result = {"schema": 1, "scope": "Darwin-local-synthetic-only", "linux_qualified": False,
                  "capacity": {"files": len(files), "logical": logical,
                               "allocated_darwin": sum(p.stat().st_blocks * 512 for p in files),
                               "inodes_including_dirs": len(files) + 2,
                               "completed": evidence["outer"]["complete"], "concurrent": 2,
                               "raw_members": len(evidence["inner_members"])},
                  "declared_profile": profile, "journal_reservation": allocation,
                  "git_source": {"commit": commit, "tree": tree, "source": vector},
                  "provenance": strict(bounded_read(provenance, META))}
        print(json.dumps(result, sort_keys=True))


def main():
    rustc = Path(sys.argv[1])
    if len(sys.argv) == 3 and sys.argv[2] == "capacity":
        capacity_control(rustc)
        return
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        binary, provenance = build(rustc, root / "build")
        scratch = root / "scratch"; scratch.mkdir()
        historical = root / "historical"; historical.mkdir()
        old = Suite(historical, binary, provenance, scratch).run()
        new = root / "outer"; new.mkdir()
        outer = Controls(new, binary, provenance, scratch).run()
        print(json.dumps({"schema": 1, "historical_cases": old, "outer_cases": outer,
                          "provenance": strict(bounded_read(provenance, META)),
                          "linux_correction_qualified": False}, sort_keys=True))


if __name__ == "__main__":
    main()
