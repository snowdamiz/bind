#!/usr/bin/env python3
"""Regression tests for the CI helper's orchestration (no installed Mesh needed)."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("mesh_laws", Path(__file__).with_name("mesh-laws.py"))
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


def response(data=None, error=None):
    return subprocess.CompletedProcess(["meshc"], 1 if error else 0,
        "" if data is None else json.dumps(data),
        "" if error is None else json.dumps(error))


EMPTY = {"code": "V0002", "severity": "error", "message": gate.NO_LAWS}
LAW = {"target": {"package": "policy", "module": "Policy", "function": "ok"},
       "requirement_digest": "a" * 64}


class MeshLawGateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.base, self.candidate, self.baseline = (self.root / name for name in ("base", "candidate", "inventory"))
        self.package(self.base)
        self.package(self.candidate)
        self.output = io.StringIO()
        self.redirect = contextlib.redirect_stdout(self.output)
        self.redirect.__enter__()
        self.addCleanup(self.redirect.__exit__, None, None, None)

    def package(self, tree, path="lib/policy", name="policy"):
        dest = tree / path
        dest.mkdir(parents=True, exist_ok=True)
        (dest / "mesh.toml").write_text(f'[package]\nname = "{name}"\n')

    def compiler(self, candidate_law=LAW, preserve=True, verdict=True, replay=True):
        calls = []

        def run(meshc, *args):
            calls.append((meshc, args))
            if args[0] == "replay":
                return response({"status": "verified", "project_match": "matched" if replay else "not_matched",
                                 "independent_verdict": True})
            project = args[1]
            law = LAW if project.is_relative_to(self.base) else candidate_law
            if "--list" in args:
                return response({"schema_version": 1, "laws": [law]}) if law else response(error=EMPTY)
            if "--preserve" in args and (not preserve or not law):
                return response({"schema_version": 1,
                                 "laws": [dict(law, status="verified")] if law else [],
                                 "preservation": {"preserved": False, "changes": [
                                     {"change": "changed" if law else "missing"}]}},
                                {"code": "V0002", "severity": "error", "message": "Law preservation failed"})
            if "--emit-proof" in args:
                (args[args.index("--emit-proof") + 1] / "Proof_1.mesh-proof.json").write_text("{}")
            return response({"schema_version": 1,
                "laws": [dict(law, status="verified" if verdict else "unverified")],
                "preservation": {"preserved": True} if "--preserve" in args else None})
        return calls, run

    def test_preservation_uses_baseline_compiler_and_candidate_compiler(self):
        calls, runner = self.compiler()
        with patch.object(gate, "command", runner):
            gate.write_baseline(self.base, "trusted-compiler", self.baseline)
            gate.check(self.candidate, "candidate-compiler", self.baseline)
        self.assertEqual(calls[0][0], "trusted-compiler")
        self.assertIn("--preserve", calls[-1][1])
        self.assertEqual(calls[-1][0], "candidate-compiler")
        self.assertEqual(calls[-1][1][-1].parent, self.baseline)

    def test_deleted_law_fails_without_label(self):
        calls, runner = self.compiler(candidate_law=None)
        with patch.object(gate, "command", runner), contextlib.redirect_stderr(self.output):
            gate.write_baseline(self.base, "trusted", self.baseline)
            with self.assertRaises(gate.GateError):
                gate.check(self.candidate, "candidate", self.baseline)
            with self.assertRaises(gate.GateError):
                gate.check(self.candidate, "candidate", self.baseline, law_change=True)
        self.assertIn("--preserve", calls[-1][1])

    def test_changed_requirement_fails_without_label(self):
        _, runner = self.compiler(candidate_law=dict(LAW, requirement_digest="b" * 64), preserve=False)
        with patch.object(gate, "command", runner), contextlib.redirect_stderr(self.output):
            gate.write_baseline(self.base, "trusted", self.baseline)
            with self.assertRaises(gate.GateError):
                gate.check(self.candidate, "candidate", self.baseline)
            gate.check(self.candidate, "candidate", self.baseline, law_change=True)

    def test_label_does_not_allow_unverified_current_law(self):
        _, runner = self.compiler(verdict=False)
        with patch.object(gate, "command", runner):
            gate.write_baseline(self.base, "trusted", self.baseline)
            with self.assertRaises(gate.GateError):
                gate.check(self.candidate, "candidate", self.baseline, law_change=True)

    def test_removed_package_is_not_silently_skipped(self):
        _, runner = self.compiler()
        self.package(self.candidate, "lib/other", "other")
        (self.candidate / "lib/policy/mesh.toml").unlink()
        with patch.object(gate, "command", runner):
            gate.write_baseline(self.base, "trusted", self.baseline)
            with self.assertRaisesRegex(gate.GateError, "removed"):
                gate.check(self.candidate, "candidate", self.baseline)
            with self.assertRaisesRegex(gate.GateError, "removed"):
                gate.check(self.candidate, "candidate", self.baseline, law_change=True)

    def test_empty_inventory_is_distinct_from_failure(self):
        self.assertTrue(gate.is_no_laws(response(error=EMPTY)))
        self.assertFalse(gate.is_no_laws(response(error=dict(EMPTY, message="unexpected"))))
        self.assertFalse(gate.is_no_laws(response(error=dict(EMPTY, code="E0001"))))
        self.assertFalse(gate.is_no_laws(response(data={}, error=EMPTY)))
        self.assertFalse(gate.is_no_laws(subprocess.CompletedProcess([], -9, "", "")))
        with patch.object(gate, "command", return_value=response({"schema_version": 1, "laws": []})):
            with self.assertRaisesRegex(gate.GateError, "empty law inventory"):
                gate.inventory("compiler", self.candidate)

    def test_nightly_emits_and_replays_with_project(self):
        calls, runner = self.compiler()
        with patch.object(gate, "command", runner):
            gate.check(self.candidate, "candidate", proof_directory=self.root / "proofs")
        self.assertIn("--verdict", calls[-1][1])
        self.assertIn("--project", calls[-1][1])
        self.assertEqual(calls[-1][1][0], "replay")

    def test_replay_failure_is_a_gate_failure(self):
        _, runner = self.compiler(replay=False)
        with patch.object(gate, "command", runner):
            with self.assertRaisesRegex(gate.GateError, "replay"):
                gate.check(self.candidate, "candidate", proof_directory=self.root / "proofs")

    def test_excludes_submodule_and_rejects_duplicate_names(self):
        self.package(self.candidate, "vendor/mesh", "policy")
        self.assertEqual(list(gate.packages(self.candidate)), ["policy"])
        self.package(self.candidate, "lib/duplicate", "policy")
        with self.assertRaisesRegex(gate.GateError, "Duplicate package name"):
            gate.packages(self.candidate)

    def test_baseline_must_be_outside_checkout(self):
        with self.assertRaisesRegex(gate.GateError, "outside"):
            gate.write_baseline(self.candidate, "trusted", self.candidate / ".build/baseline")


if __name__ == "__main__":
    unittest.main()
