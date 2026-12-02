#!/usr/bin/env python3
"""Controlled verifier receipts for pending-law qualification; no Mesh or Git writes."""

import contextlib
import base64
import copy
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tempfile
import tomllib
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "pending_laws", Path(__file__).with_name("check-pending-laws.py"))
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)

COMMIT = "a" * 40
PIN = "b" * 40
VERSION = f"meshc 0.1.0 (git {PIN})\n"
MESH = Path("/toolchain/bin/meshc")
MANIFEST = b'[package]\nname = "policy"\nversion = "0.1.0"\n[dependencies]\ncommon = { path = "../common" }\n[verify]\nlaw_roots = ["laws"]\n'
COMMON = b'[package]\nname = "common"\nversion = "0.1.0"\n'
FILE = "lib/policy/laws-pending/contract.law"
OTHER = "lib/policy/laws-pending/nested/extra.law"
README = "lib/policy/laws-pending/README.md"
ACTIVE = "lib/policy/laws/active.law"
SOURCE = b"law first() -> Bool do true end\nlaw second() -> Bool do true end\n"
ACTIVE_SOURCE = b"law active() -> Bool do true end\n"


def entry(function="first", relative="laws-pending/contract.law", start=0):
    return {
        "target": {"package": "policy", "module": "Policy", "function": function,
                   "arity": 0, "signature": "() -> Bool"},
        "access": "public", "requirement_digest": hashlib.sha256(function.encode()).hexdigest(),
        "location": {"path": relative, "line": 1, "column": 1, "start": start, "end": start + 5},
        "declaration": {"path": "policy.mpl", "line": 1, "column": 1, "start": 0, "end": 5},
    }


def theorem_entry(function="first", relative="laws-pending/contract.law", start=0):
    law = entry(function, relative, start)
    law["target"] = dict(law["target"], module="<logic>", signature="Prop")
    law["access"] = "theorem"
    law["declaration"] = copy.deepcopy(law["location"])
    law["proof_location"] = dict(law["location"], start=start + 5, end=start + 10)
    return law


def report(laws, roots=None):
    return {"schema_version": 1, "law_roots": ["laws-pending"] if roots is None else roots,
            "laws": laws, "preservation": None}


def diagnostic(project, law, code="V0003"):
    target = law["target"]
    display = f'{target["package"]}::{target["module"]}.{target["function"]}/{target["arity"]} {target["signature"]}'
    status = law["status"]
    message = (f"Law for `{display}` did not verify: {law['reason']}" if status == "unverified"
               else f"Law for `{display}` was falsified")
    primary = law.get("unsupported_at", law["location"])
    if primary["path"] != law["location"]["path"]:
        primary = law["location"]
    path = str(project / primary["path"])
    return {"code": code, "severity": "error", "name": "law-unsupported" if code == "V0003" else "other",
            "message": message, "file": path,
            "spans": [{"file": path, "start": primary["start"], "end": primary["end"]}]}


def unsupported(law):
    return dict(law, status="unverified", reason="checked signature is outside the supported domain")


def receipt(cwd, args, value=None, diagnostics=(), code=0, raw_stdout=None, raw_stderr=None):
    return {"argv": [str(MESH), *map(str, args)], "cwd": str(cwd), "returncode": code,
            "stdout": (raw_stdout if raw_stdout is not None else
                       "" if value is None else json.dumps(value) + "\n"),
            "stderr": (raw_stderr if raw_stderr is not None else
                       "".join(json.dumps(d) + "\n" for d in diagnostics))}


class CommittedTree:
    """A read-only Git object fixture, independent from local checkout content."""

    def __init__(self, root, files, extra_rows=()):
        self.root = root
        self.calls = []
        self.blobs = {}
        rows = [f"160000 commit {PIN}\tvendor/mesh".encode()]
        for path, data in files.items():
            oid = hashlib.sha1(data).hexdigest()
            self.blobs[oid] = data
            rows.append(f"100644 blob {oid}\t{path}".encode())
        rows.extend(extra_rows)
        self.tree = b"\0".join(rows) + b"\0"

    def __call__(self, root, *args):
        if root != self.root:
            raise AssertionError("Git read from unexpected root")
        self.calls.append(args)
        if args == ("rev-parse", "--show-toplevel"):
            return str(root).encode() + b"\n"
        if args == ("rev-parse", "HEAD^{commit}"):
            return COMMIT.encode() + b"\n"
        if args == ("ls-tree", "-r", "-z", "--full-tree", COMMIT):
            return self.tree
        if args[:2] == ("cat-file", "blob"):
            return self.blobs[args[2]]
        raise AssertionError(f"Unexpected Git command {args}")


class PendingLawTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.parent = Path(self.tmp.name)
        self.root = self.parent / "checkout"
        self.root.mkdir()
        self.files = {"lib/policy/mesh.toml": MANIFEST,
                      "lib/common/mesh.toml": COMMON,
                      "lib/common/common.mpl": b"pub fn ok() -> Bool do true end",
                      "lib/policy/policy.mpl": b"pub fn first() -> Bool do true end",
                      FILE: SOURCE, ACTIVE: ACTIVE_SOURCE, README: b"Unencoded obligations."}
        # Deliberately divergent local checkout, including an untracked file.
        for path, data in self.files.items():
            dest = self.root / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(data)
        (self.root / FILE).write_bytes(b"dirty uncommitted law")
        (self.root / "lib/policy/laws-pending/untracked.law").write_text("untracked")
        self.before = self.fingerprint()
        self.calls = []

    def fingerprint(self):
        return {p.relative_to(self.root): p.read_bytes()
                for p in self.root.rglob("*") if p.is_file()}

    def run_gate(self, *, listing=None, checking=None, version=VERSION, files=None):
        output = io.StringIO()
        fixture = CommittedTree(self.root, self.files if files is None else files)

        def fake_compiler(meshc, cwd, *args):
            self.assertEqual(meshc, MESH)
            self.assertFalse(cwd.is_relative_to(self.root))
            self.calls.append((cwd, args))
            if args == ("--version",):
                return receipt(cwd, args, raw_stdout=version)
            self.assertEqual(args[0:2], ("verify", cwd))
            manifest = tomllib.loads((cwd / "mesh.toml").read_text())
            original = tomllib.loads(MANIFEST.decode())
            original["verify"]["law_roots"] = ["laws-pending"]
            self.assertEqual(manifest, original)
            self.assertEqual((cwd / "../common/mesh.toml").read_bytes(), COMMON)
            self.assertEqual((cwd / "laws/active.law").read_bytes(), ACTIVE_SOURCE)
            pending = sorted((cwd / "laws-pending").rglob("*.law"))
            self.assertEqual(len(pending), 1)
            self.assertEqual(pending[0].read_bytes(), SOURCE)
            self.assertFalse((cwd / "laws-pending/untracked.law").exists())
            relative = pending[0].relative_to(cwd).as_posix()
            entries = [entry(relative=relative), entry("second", relative=relative, start=32)]
            if args == ("verify", cwd, "--list", "--json"):
                return (listing or (lambda p, a, e: receipt(p, a, report(e))))(cwd, args, entries)
            self.assertEqual(args, ("verify", cwd, "--json"))
            if checking:
                return checking(cwd, args, entries)
            laws = [unsupported(law) for law in entries]
            return receipt(cwd, args, report(laws), [diagnostic(cwd, law) for law in laws], 1)

        with patch.object(gate, "git", fixture), patch.object(gate, "compiler", fake_compiler), \
                patch.object(gate.tempfile, "gettempdir", return_value=str(self.parent)), \
                contextlib.redirect_stdout(output):
            try:
                result = gate.check(self.root, MESH)
            finally:
                self.assertEqual(self.fingerprint(), self.before)
                self.assertEqual(list(self.parent.glob("bind-pending-laws-*")), [])
        records = [json.loads(line) for line in output.getvalue().splitlines()]
        return result, records

    def law_records(self, records):
        return [item for item in records if item["event"] == "pending-law"]

    def test_exact_committed_inputs_per_file_and_raw_receipts(self):
        self.files[OTHER] = SOURCE
        passed, records = self.run_gate()
        self.assertTrue(passed)
        qualification = self.law_records(records)
        self.assertEqual([item["file"] for item in qualification], [FILE, OTHER])
        for record in qualification:
            self.assertEqual(record["source_sha256"], hashlib.sha256(SOURCE).hexdigest())
            self.assertEqual(record["candidate_commit"], COMMIT)
            self.assertEqual(record["mesh_pin"], PIN)
            self.assertEqual(record["compiler_version"], VERSION.strip())
            self.assertEqual(record["result"], "qualified-unsupported")
            self.assertEqual(len(record["targets"]), 2)
            raw = record["verification_receipt"]
            self.assertEqual(raw["returncode"], 1)
            self.assertEqual(len(raw["stderr"].splitlines()), 2)
            self.assertTrue(all(json.loads(line)["code"] == "V0003"
                                for line in raw["stderr"].splitlines()))
            self.assertEqual(json.loads(raw["stdout"])["laws"][0]["status"], "unverified")
        self.assertNotEqual(self.calls[1][0], self.calls[3][0])
        self.assertEqual(self.calls[1][0], self.calls[2][0])
        self.assertTrue(any(r.get("file") == README and r["result"] == "not-executable; no checker verdict"
                            for r in records))

    def test_prose_only_is_not_an_unsupported_result(self):
        del self.files[FILE]
        passed, records = self.run_gate()
        self.assertTrue(passed)
        self.assertFalse(self.calls)
        self.assertFalse(self.law_records(records))
        self.assertEqual(records[-1]["result"], "no executable pending laws")
        self.assertEqual(records[0]["result"], "not-executable; no checker verdict")

    def test_mixed_verified_unsupported_and_falsified(self):
        def checking(project, args, entries):
            laws = [dict(entries[0], status="verified"), unsupported(entries[1])]
            return receipt(project, args, report(laws), [diagnostic(project, laws[1])], 1)
        passed, records = self.run_gate(checking=checking)
        self.assertFalse(passed)
        self.assertIn("promote to laws/", " ".join(self.law_records(records)[0]["errors"]))

        def listing(project, args, entries):
            return receipt(project, args, report(entries + [entry("third", start=48)]))

        def mixed(project, args, entries):
            laws = [dict(entries[0], status="verified"), unsupported(entries[1]),
                    dict(entry("third", start=48), status="falsified", inputs={},
                         expected=True, actual=False)]
            return receipt(project, args, report(laws),
                           [diagnostic(project, laws[1]), diagnostic(project, laws[2], "V0001")], 1)
        passed, records = self.run_gate(listing=listing, checking=mixed)
        self.assertFalse(passed)
        problems = " ".join(self.law_records(records)[0]["errors"])
        self.assertIn("falsified", problems)
        self.assertIn("promote to laws/", problems)

    def test_verified_file_demands_promotion(self):
        def checking(project, args, entries):
            return receipt(project, args, report([dict(law, status="verified") for law in entries]))
        passed, records = self.run_gate(checking=checking)
        self.assertFalse(passed)
        self.assertIn("promote to laws/", " ".join(self.law_records(records)[0]["errors"]))

    def test_other_unverified_codes_or_missing_target_diagnostic_fail(self):
        def checking(project, args, entries):
            laws = [unsupported(law) for law in entries]
            return receipt(project, args, report(laws),
                           [diagnostic(project, laws[0]), diagnostic(project, laws[1], "V0201")], 1)
        passed, records = self.run_gate(checking=checking)
        self.assertFalse(passed)
        self.assertIn("target-specific V0003", " ".join(self.law_records(records)[0]["errors"]))

        def wrong_target(project, args, entries):
            laws = [unsupported(law) for law in entries]
            diag = diagnostic(project, laws[0])
            return receipt(project, args, report(laws), [diag, copy.deepcopy(diag)], 1)
        self.assertFalse(self.run_gate(checking=wrong_target)[0])

    def test_old_pin_open_goal_cannot_qualify_as_unsupported(self):
        # Controlled receipts only: both prefixes come from the old native
        # adapters; no actual compiler verdict is claimed by these tests.
        for reason in (
            "laws-pending/contract.law:1:1: open Mesh proof goal: ⊢ True (core syntax)",
            "first (source bytes 0..5): open Mesh proof goal: ⊢ Eq(Nat, Local(0), Local(0)) (core syntax)",
        ):
            for code in ("V0003", "V0002"):
                with self.subTest(reason=reason, code=code):
                    def listing(project, args, entries):
                        return receipt(project, args, report([theorem_entry()]))

                    def checking(project, args, entries):
                        theorem = theorem_entry()
                        law = dict(theorem, status="unverified", reason=reason,
                                   unsupported_at=theorem["proof_location"])
                        diag = diagnostic(project, law, code)
                        if code == "V0002":
                            # Non-V0003 diagnostics use the theorem span,
                            # not the unsupported_at span.
                            diag["name"] = "law-unverified"
                            diag["spans"][0]["start"] = law["location"]["start"]
                            diag["spans"][0]["end"] = law["location"]["end"]
                        return receipt(project, args, report([law]), [diag], 1)

                    passed, records = self.run_gate(listing=listing, checking=checking)
                    self.assertFalse(passed)
                    record = self.law_records(records)[0]
                    self.assertEqual(record["result"], "failed")
                    self.assertEqual(json.loads(record["verification_receipt"]["stdout"])["laws"][0]["reason"],
                                     reason)
                    self.assertIn("target-specific V0003", " ".join(record["errors"]))

    def test_named_batch_failure_is_not_individual_pending_evidence(self):
        theorems = [theorem_entry(), theorem_entry("second", start=32)]

        def listing(project, args, entries):
            return receipt(project, args, report(theorems))

        def checking(project, args, entries):
            # The group failure is copied to both targets. Even exact
            # target-specific diagnostic text and spans are not attribution.
            laws = [dict(unsupported(theorem),
                         unsupported_at=theorems[0]["proof_location"])
                    for theorem in theorems]
            return receipt(project, args, report(laws),
                           [diagnostic(project, law) for law in laws], 1)

        passed, records = self.run_gate(listing=listing, checking=checking)
        self.assertFalse(passed)
        record = self.law_records(records)[0]
        self.assertEqual(record["errors"], [
            "Ambiguous named theorem batch: keep at most one theorem per pending file"])
        self.assertEqual(len(record["verification_receipt"]["stderr"].splitlines()), 2)

    def test_single_named_and_scalar_string_unsupported_can_still_qualify(self):
        def listing(project, args, entries):
            return receipt(project, args, report([theorem_entry()]))

        def checking(project, args, entries):
            law = unsupported(theorem_entry())
            return receipt(project, args, report([law]), [diagnostic(project, law)], 1)

        self.assertTrue(self.run_gate(listing=listing, checking=checking)[0])

        def scalar_entries(entries):
            first = copy.deepcopy(entries[0])
            first["target"] = dict(first["target"], arity=1,
                                   signature="(String) -> Int")
            return [first, entries[1]]

        def listing_scalar(project, args, entries):
            return receipt(project, args, report(scalar_entries(entries)))

        def checking_scalar(project, args, entries):
            scalar = scalar_entries(entries)
            laws = [dict(unsupported(scalar[0]),
                         reason="automatic result laws require Mesh Int or Bool parameters and result; found (String) -> Int"),
                    unsupported(scalar[1])]
            return receipt(project, args, report(laws),
                           [diagnostic(project, law) for law in laws], 1)

        self.assertTrue(self.run_gate(listing=listing_scalar, checking=checking_scalar)[0])

    def test_unsupported_span_in_law_and_in_helper(self):
        def checking(project, args, entries):
            laws = [dict(unsupported(entries[0]),
                         unsupported_at={"path": entries[0]["location"]["path"],
                                         "start": 2, "end": 4, "line": 1, "column": 3}),
                    dict(unsupported(entries[1]),
                         unsupported_at={"path": "policy.mpl", "start": 1, "end": 3,
                                         "line": 1, "column": 2})]
            return receipt(project, args, report(laws), [diagnostic(project, law) for law in laws], 1)
        self.assertTrue(self.run_gate(checking=checking)[0])

    def test_wrong_span_or_wrong_source_diagnostic_fails(self):
        for change in ("span", "file"):
            with self.subTest(change=change):
                def checking(project, args, entries):
                    laws = [unsupported(law) for law in entries]
                    diagnostics = [diagnostic(project, law) for law in laws]
                    if change == "span":
                        diagnostics[0]["spans"][0]["start"] += 1
                    else:
                        diagnostics[0]["file"] = str(self.root / FILE)
                    return receipt(project, args, report(laws), diagnostics, 1)
                self.assertFalse(self.run_gate(checking=checking)[0])

    def test_invalid_missing_or_duplicate_json_preserved_and_rejected(self):
        for raw in ("not json\n", "", '{"schema_version":1,"schema_version":1}'):
            with self.subTest(raw=raw):
                def checking(project, args, entries):
                    return receipt(project, args, code=1, raw_stdout=raw)
                passed, records = self.run_gate(checking=checking)
                self.assertFalse(passed)
                self.assertEqual(self.law_records(records)[0]["verification_receipt"]["stdout"], raw)

        def malformed_diagnostic(project, args, entries):
            laws = [unsupported(law) for law in entries]
            return receipt(project, args, report(laws), code=1, raw_stderr="{broken\n")

        passed, records = self.run_gate(checking=malformed_diagnostic)
        self.assertFalse(passed)
        self.assertEqual(self.law_records(records)[0]["verification_receipt"]["stderr"], "{broken\n")

    def test_inventory_errors_stop_verification(self):
        for raw in ("parse failure", json.dumps({"code": "V0101", "severity": "error",
                                                 "message": "Binding failed"})):
            with self.subTest(raw=raw):
                self.calls.clear()
                def listing(project, args, entries):
                    return receipt(project, args, code=1, raw_stderr=raw)
                passed, records = self.run_gate(listing=listing)
                self.assertFalse(passed)
                self.assertEqual(len(self.calls), 2)
                self.assertEqual(self.law_records(records)[0]["inventory_receipt"]["stderr"], raw)

    def test_missing_or_unexpected_effective_roots_in_either_receipt(self):
        for roots in (None, [], ["laws"], ["laws-pending", "laws"]):
            with self.subTest(roots=roots):
                def wrong_report(project, args, entries):
                    value = report(entries)
                    if roots is None:
                        del value["law_roots"]
                    else:
                        value["law_roots"] = roots
                    return receipt(project, args, value)
                self.assertFalse(self.run_gate(listing=wrong_report)[0])
                self.assertFalse(self.run_gate(checking=wrong_report)[0])

    def test_missing_extra_changed_or_wrong_file_target_fails(self):
        for case in ("missing", "extra", "digest", "location", "signature", "duplicate"):
            with self.subTest(case=case):
                def checking(project, args, entries):
                    laws = [unsupported(law) for law in entries]
                    if case == "missing":
                        laws.pop()
                    elif case == "extra":
                        laws.append(unsupported(entry("third")))
                    elif case == "digest":
                        laws[0]["requirement_digest"] = "c" * 64
                    elif case == "location":
                        laws[0]["location"] = dict(laws[0]["location"], path="laws/active.law")
                    elif case == "signature":
                        laws[0]["target"] = dict(laws[0]["target"], signature="() -> Int")
                    elif case == "duplicate":
                        laws.append(copy.deepcopy(laws[0]))
                    return receipt(project, args, report(laws),
                                   [diagnostic(project, law) for law in laws], 1)
                self.assertFalse(self.run_gate(checking=checking)[0])

    def test_empty_inventory_and_unknown_report_schema_fail(self):
        for data in (report([]), dict(report([entry()]), schema_version=2),
                     {"schema_version": 1, "law_roots": ["laws-pending"]}):
            with self.subTest(data=data):
                def listing(project, args, entries):
                    return receipt(project, args, data)
                self.assertFalse(self.run_gate(listing=listing)[0])

    def test_crash_or_unmatched_error_is_not_unsupported(self):
        for exit_code, extra in ((-9, []), (0, []), (2, []), (1, [
            {"code": "V0101", "severity": "error", "message": "unresolved binding"}])):
            with self.subTest(exit_code=exit_code, extra=extra):
                def checking(project, args, entries):
                    laws = [unsupported(law) for law in entries]
                    return receipt(project, args, report(laws),
                                   [diagnostic(project, law) for law in laws] + extra, exit_code)
                self.assertFalse(self.run_gate(checking=checking)[0])

    def test_missing_or_noncanonical_active_roots_fail(self):
        for source in (MANIFEST.split(b"[verify]")[0],
                       MANIFEST.replace(b'["laws"]', b'["."]'),
                       MANIFEST.replace(b'["laws"]', b'["laws-pending"]'),
                       MANIFEST.replace(b'["laws"]', b'[]')):
            with self.subTest(source=source):
                self.calls.clear()
                self.files["lib/policy/mesh.toml"] = source
                passed, records = self.run_gate()
                self.assertFalse(passed)
                self.assertEqual(len(self.calls), 1)
                self.assertIn("law_roots", " ".join(self.law_records(records)[0]["errors"]))

    def test_multiline_active_root_preserves_manifest_semantics(self):
        self.files["lib/policy/mesh.toml"] = MANIFEST.replace(
            b'["laws"]', b'[\n  "laws",\n] # active laws')
        self.assertTrue(self.run_gate()[0])

    def test_stale_compiler_pin_rejected_before_inventory(self):
        with self.assertRaisesRegex(gate.GateError, "candidate Mesh pin"):
            self.run_gate(version=VERSION.replace(PIN, COMMIT))
        self.assertEqual(len(self.calls), 1)

    def test_scratch_parent_inside_checkout_is_rejected(self):
        with patch.object(gate.tempfile, "gettempdir", return_value=str(self.root)), \
                patch.object(gate, "git") as read:
            with self.assertRaisesRegex(gate.GateError, "outside"):
                gate.check(self.root, MESH)
            read.assert_not_called()
        self.assertEqual(self.fingerprint(), self.before)

    def test_committed_symlinks_gitlinks_and_traversal_rejected_before_copy(self):
        for filename, mode, kind in (("../outside", "100644", "blob"),
                                     ("/absolute", "100644", "blob"),
                                     ("lib/.git/config", "100644", "blob"),
                                     ("lib/policy/laws-pending/link.law", "120000", "blob"),
                                     ("another-module", "160000", "commit")):
            with self.subTest(filename=filename):
                fixture = CommittedTree(self.root, self.files, [
                    f"{mode} {kind} {PIN}\t{filename}".encode()])
                dest = self.parent / "snapshot"
                with patch.object(gate, "git", fixture):
                    with self.assertRaises(gate.GateError):
                        gate.snapshot(self.root, dest)
                self.assertFalse(dest.exists())

    def test_relative_dependency_cannot_escape_or_use_uncommitted_source(self):
        for path in ("../../..", "/tmp", "../missing"):
            with self.subTest(path=path):
                self.files["lib/policy/mesh.toml"] = MANIFEST.replace(b"../common", path.encode())
                passed, records = self.run_gate()
                self.assertFalse(passed)
                self.assertIn("Dependency common", " ".join(self.law_records(records)[0]["errors"]))

    def test_compiler_runner_uses_exact_binary_and_collects_receipt(self):
        with patch.object(gate.subprocess, "run", return_value=subprocess.CompletedProcess(
                [], 1, b'{"laws":[]}\r\n', b'{"code":"V0003"}\n')) as run:
            result = gate.compiler(MESH, self.parent, "verify", self.parent, "--json")
        self.assertEqual(run.call_args.args[0], [str(MESH), "verify", str(self.parent), "--json"])
        self.assertEqual(run.call_args.kwargs["cwd"], self.parent)
        self.assertEqual(result["stdout"], '{"laws":[]}\r\n')
        self.assertEqual(result["stderr"], '{"code":"V0003"}\n')
        self.assertEqual(result["returncode"], 1)

    def test_invalid_utf8_retains_bytes_but_cannot_qualify(self):
        raw = b'{"reason":"\xff"}\n'
        with patch.object(gate.subprocess, "run", return_value=subprocess.CompletedProcess(
                [], 1, raw, b"")):
            result = gate.compiler(MESH, self.parent, "verify", self.parent, "--json")
        self.assertEqual(base64.b64decode(result["stdout_bytes_base64"]), raw)
        with self.assertRaisesRegex(gate.GateError, "valid UTF-8"):
            gate.law_entries(result, "policy", "laws-pending/contract.law", len(SOURCE), inventory=False)


if __name__ == "__main__":
    unittest.main()
