#!/usr/bin/env python3
"""Offline contract controls against the exact verified public suite checkout."""
import copy
import hashlib
import importlib.util
import itertools
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github/workflows/mesh-laws.yml"
WRAPPER = ROOT / "scripts/ci/qualify-parser-conformance"
PIN = "a" * 40
CANDIDATE_REF = "${{ inputs.checkout_ref || github.sha }}"
CHECKOUT = "actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803"
DOWNLOAD = "actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333"
NORMAL = "conformance-normal"
STRESS = "conformance-gc-stress"
MODES = ("normal", "gc-stress-a", "gc-stress-b", "gc-stress-c")
LEAVES = tuple(f"conformance-{mode}" for mode in MODES[1:])
RESULTS = ("success", "failure", "skipped", "cancelled", "", "unknown", None)
SUITES = ROOT / ".build/oss-golden/spec/vectors/suites"
CHECKER = ROOT / "scripts/ci/check-parser-conformance"
SELECTOR = ROOT / "scripts/ci/parser-conformance-shards.py"
SPEC = importlib.util.spec_from_file_location("parser_conformance_shards", SELECTOR)
INVENTORY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(INVENTORY)


def actual_jobs():
    output = subprocess.check_output([
        "ruby", "-ryaml", "-rjson", "-e",
        "puts JSON.generate(YAML.safe_load(File.read(ARGV.fetch(0)), aliases: false))",
        str(WORKFLOW),
    ], text=True)
    return json.loads(output)["jobs"]


def shell(run, **values):
    return subprocess.run(["bash", "-e"], input=run, env={**os.environ, **values},
                          capture_output=True, text=True)


class WorkflowTests(unittest.TestCase):
    def assert_workflow(self, jobs):
        self.assertEqual(set(jobs), {"scope", "candidate", "trusted", "laws", NORMAL, STRESS, "conformance", *LEAVES})
        self.assertEqual(jobs["candidate"]["needs"], "scope")
        self.assertEqual(jobs["candidate"]["if"], "${{ always() && !(needs.scope.result == 'success' && needs.scope.outputs.tier == 'light') }}")
        self.assertEqual(jobs["candidate"]["with"], {
            "checkout_ref": CANDIDATE_REF, "artifact_suffix": "-laws-candidate"})
        normal = jobs[NORMAL]
        require, checkout, select_pin, public, artifact = normal["steps"][:-1]
        self.assertEqual(set(require), {"name", "env", "run"})
        self.assertEqual(require["env"], {"SCOPE_RESULT": "${{ needs.scope.result }}",
                                          "CANDIDATE_RESULT": "${{ needs.candidate.result }}"})
        self.assertEqual(require["run"], 'test "$SCOPE_RESULT" = success && test "$CANDIDATE_RESULT" = success')
        self.assertEqual(checkout, {"uses": CHECKOUT, "with": {"ref": CANDIDATE_REF, "persist-credentials": False}})
        self.assertEqual(set(select_pin), {"name", "id", "run"})
        self.assertEqual(select_pin["id"], "public-pin")
        self.assertEqual(select_pin["run"],
                         'set -euo pipefail\nrevision=$(python3 -B evals/parser-diff/public_checkout.py --ci-ref)\n'
                         'echo "revision=$revision" >> "$GITHUB_OUTPUT"\n')
        self.assertEqual(public, {"uses": CHECKOUT, "with": {
            "repository": "snowdamiz/bind-oss", "ref": "${{ steps.public-pin.outputs.revision }}",
            "path": ".build/oss-golden", "persist-credentials": False}})
        self.assertEqual(artifact, {"uses": DOWNLOAD, "with": {
            "pattern": "mesh-toolchain-*-linux-x86_64-laws-candidate.tar.gz",
            "path": "${{ runner.temp }}/mesh-artifact", "merge-multiple": True}})
        self.assertEqual(normal["services"], {"clickhouse": {
            "image": "clickhouse/clickhouse-server:26.3.72.6@sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7",
            "env": {"CLICKHOUSE_SKIP_USER_SETUP": "1"}, "ports": ["8123:8123"],
            "options": '--health-cmd "clickhouse-client --query \'SELECT 1\'" '
                       '--health-interval 10s --health-timeout 5s --health-retries 12'}})
        for name, mode in zip((NORMAL, *LEAVES), MODES):
            job = jobs[name]
            self.assertEqual(set(job), {"needs", "if", "runs-on", "timeout-minutes", "steps"}
                             | ({"services"} if mode == "normal" else set()))
            self.assertEqual(job["needs"], ["scope", "candidate"])
            self.assertEqual(job["steps"][:-1], normal["steps"][:-1])
            self.assertEqual(job["steps"][-1]["run"], f"bash scripts/ci/qualify-parser-conformance {mode}")
            self.assertEqual(set(job["steps"][-1]), {"name", "run"})
            self.assert_bounded(job)
        gc_fields = dict(zip((f"GC_STRESS_{id}_RESULT" for id in "ABC"), LEAVES))
        fields = {"NORMAL_RESULT": NORMAL, "GC_STRESS_RESULT": STRESS, **gc_fields}
        for name, expected in ((STRESS, gc_fields), ("conformance", fields)):
            expected = {"SCOPE_RESULT": "scope", **expected}
            job = jobs[name]
            self.assertEqual(set(job), {"needs", "if", "runs-on", "timeout-minutes", "steps"})
            self.assertEqual(job["needs"], list(expected.values()))
            self.assert_bounded(job)
            guard = job["steps"][0]
            self.assertEqual(set(guard), {"name", "env", "run"})
            self.assertEqual(guard["env"], {key: "${{ needs." + dep + ".result }}" for key, dep in expected.items()})
            self.assertEqual(guard["run"], " && ".join(f'test "${key}" = success' for key in expected))
            if name == STRESS:
                self.assertEqual(len(job["steps"]), 1)
            else:
                self.assertEqual(job["steps"][1:-1], [checkout, select_pin, public])
                self.assertEqual(set(job["steps"][-1]), {"name", "run"})
                self.assertEqual(job["steps"][-1]["run"], "python3 -B scripts/ci/test-parser-conformance-jobs.py")

    def assert_bounded(self, job):
        self.assertEqual(job["if"], "${{ always() && !(needs.scope.result == 'success' && (needs.scope.outputs.tier == 'light' || needs.scope.outputs.tier == 'mesh')) }}")
        self.assertEqual(job["runs-on"], "ubuntu-24.04")
        self.assertEqual(job["timeout-minutes"], 40)
        for step in job["steps"]:
            self.assertNotIn("if", step)
            self.assertNotIn("continue-on-error", step)
        # No unreviewed environment/shell/working-directory or skipped step.
        for step in job["steps"]:
            self.assertTrue(set(step) <= {"name", "env", "run", "uses", "with", "id"})

    def test_four_real_lanes_and_two_explicit_joins(self):
        self.assert_workflow(actual_jobs())

    def test_structural_changes_fail_closed(self):
        original = actual_jobs()
        for name, edit in (
            ("omitted leaf", lambda j: j.pop(LEAVES[0])),
            ("unknown leaf", lambda j: j.update({"conformance-gc-stress-d": j[LEAVES[0]]})),
            ("wrong selector", lambda j: j[LEAVES[1]]["steps"][-1].update(run=j[LEAVES[0]]["steps"][-1]["run"])),
            ("candidate checkout", lambda j: j[LEAVES[0]]["steps"][1]["with"].update(ref="other")),
            ("public pin", lambda j: j[LEAVES[0]]["steps"][3]["with"].update(ref="other")),
            ("artifact", lambda j: j[LEAVES[0]]["steps"][4]["with"].update(pattern="other")),
            ("environment", lambda j: j[LEAVES[0]].update(env={"MESH_GC_STRESS": "0"})),
            ("missing join input", lambda j: j[STRESS]["needs"].pop()),
            ("removed top leaf", lambda j: j["conformance"]["needs"].pop()),
            ("removed guard", lambda j: j[STRESS]["steps"][0].update(run='true')),
            ("scope not a dependency", lambda j: j[NORMAL]["needs"].remove("scope")),
            ("unconditional skip", lambda j: j[STRESS].update(**{"if": "false"})),
            ("scope never required", lambda j: j[NORMAL]["steps"][0].update(run='test "$CANDIDATE_RESULT" = success')),
            ("conditional controls", lambda j: j["conformance"]["steps"][-1].update(**{"if": "false"})),
            ("ignored control failure", lambda j: j["conformance"]["steps"][-1].update(**{"continue-on-error": True})),
        ):
            with self.subTest(name=name):
                jobs = copy.deepcopy(original)
                edit(jobs)
                with self.assertRaises(AssertionError):
                    self.assert_workflow(jobs)

    def test_actual_guard_status_truth_tables(self):
        jobs = actual_jobs()
        for name in (NORMAL, *LEAVES, STRESS, "conformance"):
            with self.subTest(name=name):
                guard = jobs[name]["steps"][0]
                keys = list(guard["env"])
                commands = ["guard() { " + guard["run"] + "; }"]
                expected = []
                values_with_scope = itertools.chain(
                    (("success", *values) for values in itertools.product(RESULTS, repeat=len(keys) - 1)),
                    ((scope, *("success",) * (len(keys) - 1)) for scope in RESULTS if scope != "success"),
                )
                for values in values_with_scope:
                    commands.extend(f"unset {key}" if value is None else f"{key}={shlex.quote(value)}"
                                    for key, value in zip(keys, values))
                    commands.append("if guard; then printf 1; else printf 0; fi")
                    expected.append("1" if all(value == "success" for value in values) else "0")
                result = shell("\n".join(commands))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, "".join(expected))
                self.assertEqual(result.stdout.count("1"), 1)

    def test_aggregate_contract_step_propagates_failure(self):
        run = actual_jobs()["conformance"]["steps"][-1]["run"]
        with tempfile.TemporaryDirectory() as tmp:
            stub = Path(tmp) / "python3"
            stub.write_text("#!/bin/sh\nexit 19\n")
            stub.chmod(0o700)
            self.assertEqual(shell(run, PATH=tmp + os.pathsep + os.environ["PATH"]).returncode, 19)


class InventoryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tree, cls.available = INVENTORY.verified_inventory(SUITES)

    def test_actual_pinned_identity_and_exact_partition(self):
        self.assertEqual(self.tree, INVENTORY.SUITE_TREE)
        self.assertEqual(len(self.available), 10)
        selected = []
        for mode, numbers in zip(MODES[1:], (("01", "02", "04"), ("08", "09"), ("03", "05", "06", "07", "10"))):
            actual = INVENTORY.select(SUITES, mode)
            self.assertEqual(tuple(name[:2] for name in actual), numbers)
            selected.extend(actual)
        self.assertCountEqual(selected, self.available)
        self.assertEqual(len(selected), len(set(selected)))

    def test_bad_inventory_or_selector_is_rejected_against_actual_pinned_listing(self):
        a, b, c = MODES[1:]
        committed = INVENTORY.SHARDS
        for name, mutation in (
            ("missing shard", {a: committed[a], b: committed[b]}),
            ("unknown shard", {**committed, "gc-stress-d": ("extra.json",)}),
            ("empty shard", {**committed, a: ()}),
            ("omitted suite", {**committed, a: committed[a][1:]}),
            ("duplicate inside shard", {**committed, a: committed[a] + committed[a][:1]}),
            ("overlap", {**committed, c: committed[c] + committed[a][:1]}),
            ("unknown suite", {**committed, a: committed[a][1:] + ("extra.json",)}),
            ("malformed membership", {**committed, a: committed[a][0]}),
            ("malformed inventory", []),
        ):
            with self.subTest(name=name):
                with self.assertRaises(ValueError):
                    INVENTORY.partition(a, self.tree, self.available, mutation)
        for selector, tree, names in (
            ("gc-stress", self.tree, self.available), ("other", self.tree, self.available),
            (a, "0" * 40, self.available), (a, self.tree, self.available[:-1]),
            (a, self.tree, self.available + ["extra.json"]),
            (a, self.tree, self.available + self.available[:1]), (a, self.tree, []),
        ):
            with self.subTest(selector=selector, tree=tree, names=names):
                with self.assertRaises(ValueError):
                    INVENTORY.partition(selector, tree, names)

    def test_selection_requires_actual_checkout_and_strict_selector(self):
        result = subprocess.run([sys.executable, "-B", "evals/parser-diff/public_checkout.py", "--runtime-source"],
                                cwd=ROOT, env={**os.environ, "BIND_OSS_CHECKOUT": str(SUITES.parents[2])},
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run([sys.executable, "-B", str(SELECTOR), str(SUITES), MODES[1]],
                                    env={**os.environ, "BIND_OSS_CHECKOUT": tmp}, capture_output=True, text=True)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stdout, "")
        with self.assertRaises(ValueError):
            INVENTORY.select(SUITES.parent / "missing", MODES[1])
        for mode in ("normal", "gc-stress", "other"):
            result = subprocess.run([sys.executable, "-B", str(SELECTOR), str(SUITES), mode],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stdout, "")


# Execute the real shell wrapper against a tiny synthetic checksum-verified
# archive and recording executables. These tests never invoke a real compiler,
# SQL service, container or public checkout.
STUB = r'''
import json, os, pathlib, shutil, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
if name == "git":
    assert args == ["rev-parse", "HEAD:vendor/mesh"]
    print(os.environ["FAKE_PIN"])
    raise SystemExit(0)
if name == "python3":
    stage = {"--suite-root": "suite-root", "--runtime-source": "runtime-source",
             "-m": "options"}[args[2] if args[2] in ("--suite-root", "--runtime-source") else args[1]]
elif name == "check-parser-conformance":
    stage = "vectors"
elif name == "meshc":
    stage = args[0]
elif name == "parser-stress-consumer":
    stage = "consumer"
else:
    raise AssertionError(name)
with open(os.environ["TRACE"], "a") as stream:
    stream.write(json.dumps([stage, args, os.environ.get("MESH_GC_STRESS"),
                             os.environ.get("BIND_OSS_CHECKOUT"),
                             os.environ.get("MESH_RT_LIB_PATH"),
                             os.environ.get("MESH_TEST_RT_LIB_PATH")]) + "\n")
if os.environ.get("FAIL_STAGE") == stage:
    raise SystemExit(19)
if stage == "build":
    output = pathlib.Path(args[args.index("--output") + 1])
    shutil.copyfile(sys.argv[0], output)
    output.chmod(0o700)
'''


WRAPPER_STAGES = {
    "normal": ["suite-root", "runtime-source", "options", "vectors"],
    "gc-stress-a": ["suite-root", "runtime-source", "vectors"],
    "gc-stress-b": ["suite-root", "runtime-source", "vectors"],
    "gc-stress-c": ["suite-root", "runtime-source", "vectors", "test", "build", "consumer"],
}


class WrapperTests(unittest.TestCase):
    def exercise(self, mode, *, fail=None, bad_checksum=False, bad_pin=False):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            bin_dir = root / "fake-bin"
            bin_dir.mkdir()
            runner = root / "runner"
            download = runner / "mesh-artifact"
            download.mkdir(parents=True)
            source = root / "artifact-source"
            source.mkdir()
            for file in ("bin/meshc", "lib/libmesh_rt.a", "lib/libmesh_test_rt.a", "mesh-pin.txt"):
                (source / file).parent.mkdir(exist_ok=True)
            stub = "#!" + sys.executable + "\n" + STUB
            (source / "bin/meshc").write_text(stub)
            (source / "bin/meshc").chmod(0o700)
            for name in ("libmesh_rt.a", "libmesh_test_rt.a"):
                (source / "lib" / name).write_bytes(name.encode())
            (source / "mesh-pin.txt").write_text(("b" * 40 if bad_pin else PIN) + "\n")
            names = ["bin/meshc", "lib/libmesh_rt.a", "lib/libmesh_test_rt.a", "mesh-pin.txt"]
            manifest = "".join(hashlib.sha256((source / n).read_bytes()).hexdigest() + "  " + n + "\n"
                               for n in names)
            (source / "SHA256SUMS").write_text(manifest)
            if bad_checksum:
                (source / "lib/libmesh_rt.a").write_bytes(b"changed after checksum")
            with tarfile.open(download / f"mesh-toolchain-{PIN}-linux-x86_64-laws-candidate.tar.gz", "w:gz") as archive:
                for n in names + ["SHA256SUMS"]:
                    archive.add(source / n, arcname=n)
            commands = root / "scripts/ci"
            commands.mkdir(parents=True)
            for path in (bin_dir / "python3", bin_dir / "git", commands / "check-parser-conformance"):
                path.write_text(stub)
                path.chmod(0o700)
            trace = root / "trace"
            env = dict(os.environ, PATH=str(bin_dir) + os.pathsep + os.environ["PATH"],
                       RUNNER_TEMP=str(runner), TRACE=str(trace), FAKE_PIN=PIN, FAIL_STAGE=fail or "")
            env.pop("MESH_GC_STRESS", None)
            result = subprocess.run(["bash", str(WRAPPER), *([mode] if mode is not None else [])],
                                    cwd=root, env=env, capture_output=True, text=True)
            rows = [json.loads(line) for line in trace.read_text().splitlines()] if trace.exists() else []
            return result, rows, root, runner

    def test_complete_normal_and_stress_command_sequences(self):
        for mode, stages in WRAPPER_STAGES.items():
            with self.subTest(mode=mode):
                result, rows, root, runner = self.exercise(mode)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual([row[0] for row in rows], stages)
                checkout = str(root / ".build/oss-golden")
                suites = checkout + "/spec/vectors/suites"
                compiler = runner / "mesh-conformance"
                self.assertEqual(rows[0][1], ["-B", "evals/parser-diff/public_checkout.py", "--suite-root", suites])
                self.assertEqual(rows[1][1], ["-B", "evals/parser-diff/public_checkout.py", "--runtime-source"])
                for stage, args, gc, public, rt, test_rt in rows[2:]:
                    self.assertEqual(gc, "1" if mode != "normal" else None)
                    self.assertEqual(public, checkout)
                    self.assertEqual(rt, str(compiler / "lib/libmesh_rt.a"))
                    self.assertEqual(test_rt, str(compiler / "lib/libmesh_test_rt.a"))
                    if stage == "vectors":
                        self.assertEqual(args, [str(compiler / "bin/meshc"), suites, "http://127.0.0.1:8123"]
                                         + (["--mesh-only", mode] if mode != "normal" else []))
                    if stage == "options":
                        self.assertEqual(args, ["-B", "-m", "unittest", "discover", "-s",
                                                "lib/parser_sql/tests/clickhouse", "-p", "test_verify_options.py", "-v"])
                    if stage == "test":
                        self.assertEqual(args, ["test", "lib/parser"])
                    if stage == "build":
                        self.assertEqual(args, ["build", "lib/parser/tests/consumer", "--opt-level", "0",
                                                "--output", str(runner / "parser-stress-consumer")])
                    if stage == "consumer":
                        self.assertEqual(args, [])

    def test_failures_are_not_masked_in_either_lane(self):
        for mode, stages in WRAPPER_STAGES.items():
            for index, stage in enumerate(stages):
                with self.subTest(mode=mode, stage=stage):
                    result, rows, _, _ = self.exercise(mode, fail=stage)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual([row[0] for row in rows], stages[:index + 1])

    def test_invalid_mode_and_tampered_artifact_fail_before_qualification(self):
        for mode in (None, "other", "gc-stress", "gc-stress-d"):
            result, rows, _, _ = self.exercise(mode)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(rows, [])
        for mode, corruption in itertools.product(MODES, ("bad_checksum", "bad_pin")):
            with self.subTest(mode=mode, corruption=corruption):
                result, rows, _, _ = self.exercise(mode, **{corruption: True})
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual([row[0] for row in rows], ["suite-root", "runtime-source"])


# Drive the real checker with the actual verified suite selection. Only the
# compiler, parser, comparator and SQL execution are recording stand-ins.
CHECKER_STUB = r"""
import json, os, pathlib, shutil, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
if name == "python3":
    if args[0] == "-c":
        os.execv(os.environ["REAL_PYTHON"], [os.environ["REAL_PYTHON"], *args])
    target = args[1]
    stage = {
        "evals/parser-diff/public_checkout.py": "suite-root",
        "scripts/ci/parser-conformance-shards.py": "partition",
        "-m": "comparator-tests",
        "evals/parser-diff/mesh_conformance.py": "compare",
        "lib/parser_sql/tests/clickhouse/verify.py": "sql",
    }[target]
elif name == "meshc":
    stage = "parser-build"
elif name == "parser":
    stage = "parser"
else:
    raise AssertionError(name)
with open(os.environ["TRACE"], "a") as stream:
    stream.write(json.dumps([stage, args, os.environ.get("MESH_GC_STRESS"),
                             os.environ.get("BIND_OSS_CHECKOUT")]) + "\n")
if os.environ.get("FAIL_STAGE") == stage:
    raise SystemExit(19)
if stage in ("suite-root", "partition"):
    os.execv(os.environ["REAL_PYTHON"], [os.environ["REAL_PYTHON"], *args])
if stage == "parser-build":
    output = pathlib.Path(args[args.index("--output") + 1])
    shutil.copyfile(sys.argv[0], output)
    output.chmod(0o700)
if stage == "parser":
    pathlib.Path(args[1]).write_text("recording stand-in\n")
"""


class CheckerTests(unittest.TestCase):
    def exercise(self, mode, *, fail=None, selector_args=None, stress=None):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            for name in ("python3", "meshc"):
                path = root / name
                path.write_text("#!" + sys.executable + "\n" + CHECKER_STUB)
                path.chmod(0o700)
            trace = root / "trace"
            env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ["PATH"],
                       REAL_PYTHON=sys.executable, TRACE=str(trace), FAIL_STAGE=fail or "",
                       BIND_OSS_CHECKOUT=str(SUITES.parents[2]))
            env.pop("MESH_GC_STRESS", None)
            if stress is not None:
                env["MESH_GC_STRESS"] = stress
            elif mode != "normal":
                env["MESH_GC_STRESS"] = "1"
            extra = selector_args if selector_args is not None else ([] if mode == "normal" else ["--mesh-only", mode])
            result = subprocess.run(["bash", str(CHECKER), str(root / "meshc"), str(SUITES),
                                     "http://127.0.0.1:8123", *extra], cwd=ROOT, env=env,
                                    capture_output=True, text=True)
            rows = [json.loads(line) for line in trace.read_text().splitlines()] if trace.exists() else []
            return result, rows, str(root / "meshc")

    def test_whole_suite_execution_and_comparator_consumer_scope(self):
        _, full = INVENTORY.verified_inventory(SUITES)
        for mode in MODES:
            expected = full if mode == "normal" else INVENTORY.select(SUITES, mode)
            with self.subTest(mode=mode):
                result, rows, meshc = self.exercise(mode)
                self.assertEqual(result.returncode, 0, result.stderr)
                stages = ["suite-root"] + ([] if mode == "normal" else ["partition"])
                if mode in ("normal", "gc-stress-a"):
                    stages.append("comparator-tests")
                stages += ["parser-build"] + ["parser", "compare"] * len(expected)
                if mode == "normal":
                    stages.append("sql")
                self.assertEqual([row[0] for row in rows], stages)
                paths = [str(SUITES / name) for name in expected]
                self.assertEqual([row[1][0] for row in rows if row[0] == "parser"], paths)
                self.assertEqual([row[1][2] for row in rows if row[0] == "compare"], paths)
                for parser, compare in zip((r for r in rows if r[0] == "parser"),
                                           (r for r in rows if r[0] == "compare")):
                    self.assertEqual(parser[1][1], compare[1][3])
                for stage, args, gc, checkout in rows:
                    self.assertEqual(gc, None if mode == "normal" else "1")
                    self.assertEqual(checkout, str(SUITES.parents[2]))
                    if stage == "parser-build":
                        self.assertEqual(args[:5], ["build", "lib/parser", "--opt-level", "0", "--output"])
                    if stage == "comparator-tests":
                        self.assertEqual(args, ["-B", "-m", "unittest", "discover", "-s", "evals/parser-diff",
                                                "-p", "test_mesh_conformance.py"])
                    if stage == "sql":
                        self.assertEqual(args, ["-B", "lib/parser_sql/tests/clickhouse/verify.py", "--meshc", meshc,
                                                "--url", "http://127.0.0.1:8123", "--workers", "1",
                                                "--query-timeout", "60", *paths])

    def test_checker_failures_and_invalid_partial_modes(self):
        for mode, stages in (("normal", ("suite-root", "comparator-tests", "parser-build", "parser", "compare", "sql")),
                             ("gc-stress-a", ("suite-root", "partition", "comparator-tests", "parser-build", "parser", "compare")),
                             ("gc-stress-b", ("partition", "parser-build", "parser", "compare")),
                             ("gc-stress-c", ("partition", "parser-build", "parser", "compare"))):
            for stage in stages:
                with self.subTest(mode=mode, stage=stage):
                    result, rows, _ = self.exercise(mode, fail=stage)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(rows[-1][0], stage)
        for args, stress in ((["--mesh-only"], "1"), (["--mesh-only", "other"], "1"),
                             (["--mesh-only", "gc-stress-a"], "0"),
                             (["--other", "gc-stress-a"], "1"),
                             (["--mesh-only", "gc-stress-a", "extra"], "1")):
            with self.subTest(args=args, stress=stress):
                result, rows, _ = self.exercise("gc-stress-a", selector_args=args, stress=stress)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(rows, [])


if __name__ == "__main__":
    unittest.main()
