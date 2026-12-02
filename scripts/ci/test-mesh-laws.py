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
from unittest.mock import call, patch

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

    def test_empty_packages_also_run_ordinary_verification(self):
        self.package(self.base, "lib/other", "other")
        self.package(self.candidate, "lib/other", "other")
        empty = response(error=EMPTY)
        with patch.object(gate, "command", return_value=empty) as command:
            gate.write_baseline(self.base, "trusted", self.baseline)
            gate.check(self.candidate, "candidate", self.baseline)
        self.assertEqual(json.loads((self.baseline / "packages.json").read_text()), {})
        self.assertEqual(command.call_args_list, [
            call("trusted", "verify", self.base / "lib/other", "--list", "--json"),
            call("trusted", "verify", self.base / "lib/policy", "--list", "--json"),
            call("candidate", "verify", self.candidate / "lib/other", "--list", "--json"),
            call("candidate", "verify", self.candidate / "lib/other", "--json"),
            call("candidate", "verify", self.candidate / "lib/policy", "--list", "--json"),
            call("candidate", "verify", self.candidate / "lib/policy", "--json"),
        ])

    def test_empty_inventory_requires_exact_no_laws_from_ordinary_verification(self):
        with patch.object(gate, "command", return_value=response(error=EMPTY)):
            gate.write_baseline(self.base, "trusted", self.baseline)
        project = self.candidate / "lib/policy"
        failures = {
            "nonempty report": response({"schema_version": 1, "laws": [dict(LAW, status="verified")]}),
            "successful empty report": response({"schema_version": 1, "laws": []}),
            "successful no-laws diagnostic": subprocess.CompletedProcess([], 0, "", json.dumps(EMPTY)),
            "compiler error": response(error={"code": "E0001", "severity": "error", "message": "compile failed"}),
            "different V0002": response(error=dict(EMPTY, message="unverified law")),
            "wrong severity": response(error=dict(EMPTY, severity="warning")),
            "stdout present": response(data={}, error=EMPTY),
            "additional diagnostic": subprocess.CompletedProcess([], 1, "", json.dumps(EMPTY) + "\n" +
                                                                json.dumps(dict(EMPTY, severity="warning"))),
            "non-JSON diagnostic": subprocess.CompletedProcess([], 1, "", "unexpected error"),
            "crash": subprocess.CompletedProcess([], -9, "", ""),
            "wrong exit code": subprocess.CompletedProcess([], 2, "", json.dumps(EMPTY)),
        }
        for label in (False, True):
            for description, verification in failures.items():
                with self.subTest(label=label, response=description), contextlib.redirect_stderr(self.output):
                    with patch.object(gate, "command", side_effect=[response(error=EMPTY), verification]) as command:
                        with self.assertRaises(gate.GateError):
                            gate.check(self.candidate, "candidate", self.baseline, law_change=label)
                    self.assertEqual(command.call_args_list, [
                        call("candidate", "verify", project, "--list", "--json"),
                        call("candidate", "verify", project, "--json"),
                    ])

    def test_nonempty_inventory_cannot_verify_as_no_laws(self):
        with patch.object(gate, "command", side_effect=[
            response({"schema_version": 1, "laws": [LAW]}), response(error=EMPTY),
        ]), contextlib.redirect_stderr(self.output):
            with self.assertRaises(gate.GateError):
                gate.check(self.candidate, "candidate")

    def test_nightly_checks_empty_package_without_proof_export(self):
        self.package(self.candidate, "lib/other", "other")
        _, active_runner = self.compiler()
        empty_project = self.candidate / "lib/other"
        active_project = self.candidate / "lib/policy"
        proofs = self.root / "proofs"

        def run(meshc, *args):
            if args[0] == "verify" and args[1] == empty_project:
                return response(error=EMPTY)
            return active_runner(meshc, *args)

        with patch.object(gate, "command", side_effect=run) as command:
            gate.check(self.candidate, "candidate", proof_directory=proofs)
        artifact = proofs / "1/Proof_1.mesh-proof.json"
        self.assertEqual(command.call_args_list, [
            call("candidate", "verify", empty_project, "--list", "--json"),
            call("candidate", "verify", empty_project, "--json"),
            call("candidate", "verify", active_project, "--list", "--json"),
            call("candidate", "verify", active_project, "--json", "--verdict", "--emit-proof", proofs / "1"),
            call("candidate", "replay", artifact, "--project", active_project, "--verdict", "--json"),
        ])
        self.assertEqual(list(proofs.iterdir()), [proofs / "1"])
        self.assertTrue(artifact.is_file())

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


class FirstInstallTests(unittest.TestCase):
    """Synthetic compiler fixtures only; never evidence of Mesh qualification."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.base, self.candidate, self.baseline = (self.root / name for name in ("base", "candidate", "inventory"))
        for tree in (self.base, self.candidate):
            project = tree / "lib/health"
            (project / "laws").mkdir(parents=True)
            (project / "mesh.toml").write_text('[package]\nname = "bind-health"\n[verify]\nlaw_roots = ["laws"]\n')
            (project / "port.mpl").write_text("pub fn valid_port(port :: Int) -> Bool do\n  port > 0 && port <= 65535\nend\n")
            (project / "laws/port.law").write_text(
                "from Port import valid_port\nlaw valid_port(port :: Int) -> Bool do\n"
                "  port >= 1 && port < 65536\nend\n")
        other = self.base / "lib/other"
        other.mkdir()
        (other / "mesh.toml").write_text('[package]\nname = "other"\n')
        # Only the archive constant is substituted for this synthetic source tree.
        fingerprint = patch.object(gate, "FIRST_INSTALL_ARCHIVE", gate.archive_fingerprint(self.base))
        fingerprint.start()
        self.addCleanup(fingerprint.stop)
        self.output = io.StringIO()
        for redirect in (contextlib.redirect_stdout(self.output), contextlib.redirect_stderr(self.output)):
            redirect.__enter__()
            self.addCleanup(redirect.__exit__, None, None, None)

        # Synthetic compiler rows, never a trusted baseline or diagnostic receipt.
        self.law = {
            "target": {"package": "bind-health", "module": "Port", "function": "valid_port",
                       "arity": 1, "signature": "(Int) -> Bool"},
            "access": "public", "requirement_digest": "a" * 64,
            "location": {"path": "laws/port.law", "line": 2, "column": 1, "start": 28, "end": 100},
            "declaration": {"path": "port.mpl", "line": 1, "column": 1, "start": 0, "end": 64},
        }
        self.listed = self.report([self.law])
        self.verified = self.report([dict(self.law, status="verified", backend="native",
                                         assurance="native_second_checker")])

    @staticmethod
    def report(laws, preservation=None):
        return {"schema_version": 1, "law_roots": ["laws"], "laws": laws, "preservation": preservation}

    def runner(self, *, listed=None, verified=None, other=None, pin=gate.FIRST_INSTALL_PIN,
               candidate_laws=None, preserved=True):
        calls = []
        baselines = []
        base_list = response(self.listed) if listed is None else listed
        base_verdict = response(self.verified) if verified is None else verified
        other_list = response(error=EMPTY) if other is None else other
        candidate_laws = [self.law] if candidate_laws is None else candidate_laws

        def run(meshc, *args):
            calls.append((meshc, args))
            if meshc == "trusted" and args == ("--version",):
                return subprocess.CompletedProcess([], 0, f"meshc (git {pin})\n", "")
            project = args[1]
            if meshc == "trusted":
                if args == ("verify", self.base / "lib/other", "--list", "--json"):
                    return other_list
                self.assertEqual(project, self.base / "lib/health")
                if "--list" in args:
                    self.assertEqual(args, ("verify", project, "--list", "--json"))
                    return base_list
                self.assertEqual(args, ("verify", project, "--json", "--verdict"))
                return base_verdict
            self.assertEqual(meshc, "candidate")
            self.assertEqual(project, self.candidate / "lib/health")
            if "--list" in args:
                return response(self.report(candidate_laws)) if candidate_laws else response(error=EMPTY)
            self.assertEqual(args, ("verify", project, "--json", "--preserve", self.baseline / "0.json"))
            baselines.append(args[-1].read_bytes())
            return response(self.report([dict(law, status="verified") for law in candidate_laws],
                                        {"preserved": preserved}))
        return calls, baselines, run

    def bootstrap(self, output=None, base=gate.FIRST_INSTALL_BASE, pin=gate.FIRST_INSTALL_PIN):
        gate.bootstrap_inventory(self.base, "trusted", output or self.baseline, base, pin)

    def test_exact_base_inventory_and_verdict_feed_candidate_preserve(self):
        calls, baselines, runner = self.runner()
        with patch.object(gate, "command", runner):
            self.bootstrap()
            raw = (self.baseline / "0.json").read_bytes()
            self.assertEqual(json.loads(raw), self.listed)
            self.assertEqual(json.loads((self.baseline / "packages.json").read_text()), {"bind-health": "0.json"})
            receipt = json.loads((self.baseline / "first-install-receipt.json").read_text())
            self.assertEqual(receipt["verdict"], self.verified)
            self.assertEqual(receipt["base_sha"], gate.FIRST_INSTALL_BASE)
            self.assertEqual(receipt["compiler_pin"], gate.FIRST_INSTALL_PIN)
            self.assertEqual(receipt["archive_fingerprint"], gate.FIRST_INSTALL_ARCHIVE)
            gate.check(self.candidate, "candidate", self.baseline, first_install=True)
        self.assertEqual(calls[:4], [
            ("trusted", ("--version",)),
            ("trusted", ("verify", self.base / "lib/health", "--list", "--json")),
            ("trusted", ("verify", self.base / "lib/other", "--list", "--json")),
            ("trusted", ("verify", self.base / "lib/health", "--json", "--verdict")),
        ])
        self.assertEqual([compiler for compiler, _ in calls[4:]], ["candidate", "candidate"])
        self.assertEqual(baselines, [raw])

    def test_unrecognized_commit_or_pin_fails_before_inventory(self):
        with patch.object(gate, "command") as command:
            for base, pin in (("1" * 40, gate.FIRST_INSTALL_PIN),
                              ("7f053d2a896ea44abd7c71c073d1801a21bafeb0", gate.FIRST_INSTALL_PIN),
                              (gate.FIRST_INSTALL_BASE, "2" * 40)):
                with self.subTest(base=base, pin=pin), self.assertRaisesRegex(gate.GateError, "Unrecognized"):
                    self.bootstrap(base=base, pin=pin)
            command.assert_not_called()

    def test_missing_extra_changed_source_law_or_embedded_logic_fails(self):
        for relative, contents in (
            ("lib/health/laws/port.law", None),
            ("lib/health/laws/port.law", b"changed fixture law"),
            ("lib/health/laws/other.law", b"another fixture law"),
            ("lib/other/policy.mpl", b"logic Other\nend\n"),
            ("lib/health/mesh.toml", b'[package]\nname = "bind-health"\n'),
            ("lib/health/port.mpl", b"changed fixture implementation"),
        ):
            with self.subTest(relative=relative, contents=contents):
                path = self.base / relative
                original = path.read_bytes() if path.exists() else None
                try:
                    if contents is None:
                        path.unlink()
                    else:
                        path.write_bytes(contents)
                    with patch.object(gate, "command") as command:
                        with self.assertRaisesRegex(gate.GateError, "trusted archive"):
                            self.bootstrap()
                        command.assert_not_called()
                finally:
                    if original is None:
                        path.unlink()
                    else:
                        path.write_bytes(original)

    def test_actual_compiler_must_identify_pinned_source(self):
        calls, _, runner = self.runner(pin="3" * 40)
        with patch.object(gate, "command", runner):
            with self.assertRaisesRegex(gate.GateError, "compiler does not identify"):
                self.bootstrap()
        self.assertEqual(calls, [("trusted", ("--version",))])
        self.assertFalse(self.baseline.exists())

    def test_unrecognized_base_inventory_fails_without_receipt(self):
        cases = [
            {"listed": response(error=EMPTY)},
            {"listed": response(self.report([self.law, self.law]))},
            {"listed": response(self.report([dict(self.law, target=dict(self.law["target"], function="other"))]))},
            {"listed": response(dict(self.listed, law_roots=["other"]))},
            {"listed": response(self.report([dict(self.law, requirement_digest="")]))},
            {"other": response(self.report([LAW]))},
        ]
        for index, case in enumerate(cases):
            with self.subTest(index=index):
                output = self.root / f"inventory-{index}"
                _, _, runner = self.runner(**case)
                with patch.object(gate, "command", runner), self.assertRaises(gate.GateError):
                    self.bootstrap(output)
                self.assertFalse((output / "first-install-receipt.json").exists())

    def test_base_verdict_must_verify_the_same_inventory_independently(self):
        row = self.verified["laws"][0]
        cases = [
            response(self.report([dict(row, requirement_digest="b" * 64)])),
            response(self.report([dict(row, location=dict(row["location"], line=3))])),
            response(self.report([dict(row, status="unverified")])),
            response(self.report([dict(row, assurance="native_checked")])),
            response(self.report([])),
            subprocess.CompletedProcess([], 1, "", ""),
        ]
        for index, verdict in enumerate(cases):
            with self.subTest(index=index):
                output = self.root / f"inventory-{index}"
                _, _, runner = self.runner(verified=verdict)
                with patch.object(gate, "command", runner), self.assertRaises(gate.GateError):
                    self.bootstrap(output)
                self.assertFalse((output / "first-install-receipt.json").exists())

    def test_missing_or_altered_baseline_and_receipt_fail_before_candidate(self):
        _, _, runner = self.runner()
        with patch.object(gate, "command", runner):
            self.bootstrap()
        receipt = json.loads((self.baseline / "first-install-receipt.json").read_text())
        for filename, contents in (
            ("first-install-receipt.json", None),
            ("first-install-receipt.json", json.dumps(dict(receipt, compiler_pin="4" * 40))),
            ("first-install-receipt.json", json.dumps(dict(receipt, verdict=None))),
            ("packages.json", "{}"),
            ("packages.json", '{"bind-health":"0.json","other":"0.json"}'),
            ("0.json", None),
            ("0.json", json.dumps(self.report([dict(self.law, requirement_digest="b" * 64)]))),
            ("0.json", json.dumps(self.report([self.law, self.law]))),
            ("0.json", json.dumps(self.listed) + "\n"),
            ("extra.json", "{}"),
        ):
            with self.subTest(filename=filename, contents=contents):
                path = self.baseline / filename
                original = path.read_bytes() if path.exists() else None
                try:
                    if contents is None:
                        path.unlink()
                    else:
                        path.write_text(contents)
                    with patch.object(gate, "command") as command:
                        with self.assertRaises(gate.GateError):
                            gate.check(self.candidate, "candidate", self.baseline, first_install=True)
                        command.assert_not_called()
                finally:
                    if original is None:
                        path.unlink()
                    else:
                        path.write_bytes(original)

    def test_first_install_does_not_authorize_a_changed_or_removed_requirement(self):
        _, _, runner = self.runner()
        with patch.object(gate, "command", runner):
            self.bootstrap()
        for laws in ([], [dict(self.law, requirement_digest="b" * 64)]):
            with self.subTest(laws=laws):
                _, baselines, runner = self.runner(candidate_laws=laws, preserved=False)
                with patch.object(gate, "command", runner), self.assertRaises(gate.GateError):
                    gate.check(self.candidate, "candidate", self.baseline, first_install=True)
                self.assertEqual(baselines, [(self.baseline / "0.json").read_bytes()])
        with patch.object(gate, "command") as command:
            with self.assertRaisesRegex(gate.GateError, "without law-change"):
                gate.check(self.candidate, "candidate", self.baseline, law_change=True, first_install=True)
            with self.assertRaisesRegex(gate.GateError, "trusted baseline"):
                gate.check(self.candidate, "candidate", first_install=True)
            command.assert_not_called()

    def test_existing_no_law_bootstrap_does_not_require_migration_receipt(self):
        (self.base / "lib/health/laws/port.law").unlink()
        _, _, runner = self.runner(listed=response(error=EMPTY))
        with patch.object(gate, "command", runner):
            gate.write_baseline(self.base, "trusted", self.baseline)
        self.assertEqual(json.loads((self.baseline / "packages.json").read_text()), {})
        self.assertEqual(gate.read_baseline(self.candidate, self.baseline), {})
        self.assertFalse((self.baseline / "first-install-receipt.json").exists())
        # With no old requirement, new candidate laws are still verified.
        def candidate_run(meshc, *args):
            self.assertEqual(meshc, "candidate")
            self.assertNotIn("--preserve", args)
            return response(self.listed if "--list" in args else self.verified)

        with patch.object(gate, "command", side_effect=candidate_run) as command:
            gate.check(self.candidate, "candidate", self.baseline)
        self.assertEqual(command.call_count, 2)


if __name__ == "__main__":
    unittest.main()
