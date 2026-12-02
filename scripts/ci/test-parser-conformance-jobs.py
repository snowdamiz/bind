#!/usr/bin/env python3
"""Offline controls for the two bounded conformance lanes and required join."""
import hashlib
import itertools
import json
import os
from pathlib import Path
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


def actual_jobs():
    output = subprocess.check_output([
        "ruby", "-ryaml", "-rjson", "-e",
        "puts JSON.generate(YAML.safe_load(File.read(ARGV.fetch(0)), aliases: false))",
        str(WORKFLOW),
    ], text=True)
    return json.loads(output)["jobs"]


def shell(run, **values):
    return subprocess.run(["bash", "-e", "-c", run], env={**os.environ, **values},
                          capture_output=True, text=True)


class WorkflowTests(unittest.TestCase):
    def test_both_lanes_are_independent_bounded_and_use_same_authenticated_inputs(self):
        jobs = actual_jobs()
        self.assertEqual(set(jobs), {"candidate", "trusted", "laws", NORMAL, STRESS, "conformance"})
        self.assertEqual(jobs["candidate"]["with"], {
            "checkout_ref": CANDIDATE_REF, "artifact_suffix": "-laws-candidate"})
        normal, stress = jobs[NORMAL], jobs[STRESS]
        for name, job, mode in ((NORMAL, normal, "normal"), (STRESS, stress, "gc-stress")):
            with self.subTest(name=name):
                self.assertEqual(set(job), {"needs", "if", "runs-on", "timeout-minutes", "steps"}
                                 | ({"services"} if mode == "normal" else set()))
                self.assertEqual(job["needs"], ["candidate"])
                self.assertEqual(job["if"], "${{ always() }}")
                self.assertEqual(job["runs-on"], "ubuntu-24.04")
                self.assertEqual(job["timeout-minutes"], 40)
                for step in job["steps"]:
                    self.assertNotIn("if", step)
                    self.assertNotIn("continue-on-error", step)
                self.assertEqual(job["steps"][-1]["run"], f"bash scripts/ci/qualify-parser-conformance {mode}")
        self.assertEqual(normal["steps"][:-1], stress["steps"][:-1])
        require, checkout, select_pin, public, artifact = normal["steps"][:-1]
        self.assertEqual(require["env"], {"CANDIDATE_RESULT": "${{ needs.candidate.result }}"})
        self.assertEqual(checkout, {"uses": CHECKOUT, "with": {"ref": CANDIDATE_REF, "persist-credentials": False}})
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
        self.assertEqual(set(normal["services"]), {"clickhouse"})
        for result in ("success", "failure", "skipped", "cancelled", ""):
            self.assertEqual(shell(require["run"], CANDIDATE_RESULT=result).returncode == 0,
                             result == "success", result)

    def test_original_required_identity_joins_every_success_and_rejects_all_other_results(self):
        job = actual_jobs()["conformance"]
        self.assertEqual(set(job), {"needs", "if", "runs-on", "timeout-minutes", "steps"})
        self.assertEqual(job["needs"], [NORMAL, STRESS])
        self.assertEqual(job["if"], "${{ always() }}")
        self.assertEqual(job["timeout-minutes"], 40)
        guard, checkout, controls = job["steps"]
        self.assertEqual(checkout, {"uses": CHECKOUT, "with": {"ref": CANDIDATE_REF, "persist-credentials": False}})
        self.assertEqual(controls["run"], "python3 -B scripts/ci/test-parser-conformance-jobs.py")
        for step in job["steps"]:
            self.assertNotIn("if", step)
            self.assertNotIn("continue-on-error", step)
        self.assertEqual(guard["env"], {"NORMAL_RESULT": "${{ needs.conformance-normal.result }}",
                                        "GC_STRESS_RESULT": "${{ needs.conformance-gc-stress.result }}"})
        results = ("success", "failure", "skipped", "cancelled", "")
        for normal, stress in itertools.product(results, repeat=2):
            with self.subTest(normal=normal, stress=stress):
                actual = shell(guard["run"], NORMAL_RESULT=normal, GC_STRESS_RESULT=stress)
                self.assertEqual(actual.returncode == 0, (normal, stress) == ("success", "success"))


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
        for mode, stages in (("normal", ["suite-root", "runtime-source", "options", "vectors"]),
                             ("gc-stress", ["suite-root", "runtime-source", "vectors", "test", "build", "consumer"])):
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
                    self.assertEqual(gc, "1" if mode == "gc-stress" else None)
                    self.assertEqual(public, checkout)
                    self.assertEqual(rt, str(compiler / "lib/libmesh_rt.a"))
                    self.assertEqual(test_rt, str(compiler / "lib/libmesh_test_rt.a"))
                    if stage == "vectors":
                        self.assertEqual(args, [str(compiler / "bin/meshc"), suites, "http://127.0.0.1:8123"]
                                         + (["--mesh-only"] if mode == "gc-stress" else []))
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
        for mode, stages in (("normal", ["suite-root", "runtime-source", "options", "vectors"]),
                             ("gc-stress", ["suite-root", "runtime-source", "vectors", "test", "build", "consumer"])):
            for index, stage in enumerate(stages):
                with self.subTest(mode=mode, stage=stage):
                    result, rows, _, _ = self.exercise(mode, fail=stage)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual([row[0] for row in rows], stages[:index + 1])

    def test_invalid_mode_and_tampered_artifact_fail_before_qualification(self):
        for mode in (None, "other"):
            result, rows, _, _ = self.exercise(mode)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(rows, [])
        for mode, corruption in itertools.product(("normal", "gc-stress"), ("bad_checksum", "bad_pin")):
            with self.subTest(mode=mode, corruption=corruption):
                result, rows, _, _ = self.exercise(mode, **{corruption: True})
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual([row[0] for row in rows], ["suite-root", "runtime-source"])


if __name__ == "__main__":
    unittest.main()
