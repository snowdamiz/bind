#!/usr/bin/env python3
"""Exercise the bump's gitlink-only invariant against actual Git objects."""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import textwrap
import sys
import unittest

spec = importlib.util.spec_from_file_location("bump", Path(__file__).with_name("mesh-pin-bump.py"))
bump = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bump)
coverage_spec = importlib.util.spec_from_file_location("coverage", Path(__file__).with_name("mesh-bump-coverage.py"))
coverage = importlib.util.module_from_spec(coverage_spec)
coverage_spec.loader.exec_module(coverage)


class BumpTests(unittest.TestCase):
    def setUp(self):
        self.base = bump.git("rev-parse", "HEAD")
        self.fake = "a" * 40 if bump.pin(self.base) != "a" * 40 else "b" * 40
        self.environ = {
            "GIT_AUTHOR_NAME": "Bind bump test",
            "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Bind bump test",
            "GIT_COMMITTER_EMAIL": "test@example.invalid",
        }

    def test_candidate_is_exact_gitlink_only_direct_child(self):
        from unittest.mock import patch
        before = bump.git("status", "--porcelain")
        with patch.dict(os.environ, self.environ):
            head = bump.candidate(self.base, self.fake)
        bump.validates(self.base, head, self.fake)
        self.assertEqual(bump.pin(head), self.fake)
        self.assertEqual(bump.git("status", "--porcelain"), before)
        self.assertEqual(bump.git("rev-parse", "HEAD"), self.base)
        with self.assertRaisesRegex(ValueError, "requested new Mesh pin"):
            bump.validates(self.base, head, "c" * 40)

    def test_non_pin_commit_is_rejected(self):
        tree = bump.git("rev-parse", f"{self.base}^{{tree}}")
        env = dict(os.environ, **self.environ)
        head = bump.git("commit-tree", tree, "-p", self.base, "-m", "not a bump", env=env)
        with self.assertRaisesRegex(ValueError, "modify only"):
            bump.validates(self.base, head, self.fake)

    def test_equal_or_invalid_sha_cannot_create_candidate(self):
        with self.assertRaisesRegex(ValueError, "already records"):
            bump.candidate(self.base, bump.pin(self.base))
        with self.assertRaisesRegex(ValueError, "Expected full"):
            bump.candidate(self.base, "main")

    def test_inventory_reuses_manual_candidate_and_rejects_multiple(self):
        from unittest.mock import patch
        with patch.dict(os.environ, self.environ):
            head = bump.candidate(self.base, self.fake)
        ordinary = {"number": 9, "headRefName": "bind/mesh-hourly-bump",
                    "headRefOid": self.base, "files": [{"path": "scripts/ci/mesh-pin-bump.py"}]}
        manual = {"number": 10, "headRefName": "bind/manual-pin",
                  "headRefOid": head, "files": [{"path": "vendor/mesh"}]}
        automation = dict(manual, number=11, headRefName="automation/mesh-pin/old")
        self.assertIsNone(bump.active_bump([ordinary]))
        self.assertEqual(bump.active_bump([ordinary, manual]), (10, head))
        self.assertEqual(bump.active_bump([ordinary, automation]), (11, head))
        with self.assertRaisesRegex(ValueError, "Multiple active"):
            bump.active_bump([manual, automation])
        # A stale or malformed automatic branch remains an active candidate.
        automation["files"] = [{"path": "README.md"}, {"path": "vendor/mesh"}]
        self.assertEqual(bump.active_bump([automation]), (11, head))
        with self.assertRaisesRegex(ValueError, "complete"):
            bump.active_bump([ordinary] * 100)

    def test_stale_candidate_never_qualifies_against_new_base_or_source(self):
        from unittest.mock import patch
        with patch.dict(os.environ, self.environ):
            old = bump.candidate(self.base, self.fake)
        env = dict(os.environ, **self.environ)
        tree = bump.git("rev-parse", f"{self.base}^{{tree}}")
        advanced = bump.git("commit-tree", tree, "-p", self.base, "-m", "main advanced", env=env)
        with self.assertRaisesRegex(ValueError, "single direct child"):
            bump.validates(advanced, old, self.fake)
        with self.assertRaisesRegex(ValueError, "requested new Mesh pin"):
            bump.validates(self.base, old, "c" * 40)

    def test_inventory_command_is_fail_closed(self):
        command = [sys.executable, str(Path(__file__).with_name("mesh-pin-bump.py")), "active"]
        good = {"number": 12, "headRefName": "automation/mesh-pin/current",
                "headRefOid": self.base, "files": [{"path": "vendor/mesh"}]}
        result = subprocess.run(command, input=json.dumps([good]), text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), f"12 {self.base}")
        for inventory in ("not json", json.dumps([good, dict(good, number=13)]),
                          json.dumps([dict(good, files=None)])):
            result = subprocess.run(command, input=inventory, text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")


class WorkflowTests(unittest.TestCase):
    """Execute the actual shell steps against disposable Git remotes, never GitHub."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="bind-pin-workflow-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.repo = self.root / "repo"
        self.remote = self.root / "remote.git"
        self.upstream = self.root / "upstream"
        self.output = self.root / "output"
        self.inventory = self.root / "inventory.json"
        self.inventory.write_text("[]")
        self.log = self.root / "gh.log"
        self.log.touch()
        self.env = dict(os.environ, GIT_CONFIG_NOSYSTEM="1",
                        GIT_CONFIG_GLOBAL=str(self.root / "empty.gitconfig"),
                        GIT_AUTHOR_NAME="Fixture", GIT_AUTHOR_EMAIL="fixture@example.invalid",
                        GIT_COMMITTER_NAME="Fixture", GIT_COMMITTER_EMAIL="fixture@example.invalid",
                        GITHUB_OUTPUT=str(self.output), INVENTORY=str(self.inventory),
                        GH_LOG=str(self.log), GITHUB_REPOSITORY="fixture/bind", FIXTURE_REMOTE=str(self.remote),
                        GITHUB_RUN_ID="123", GITHUB_RUN_ATTEMPT="1", RUNNER_TEMP=str(self.root),
                        RUN_JSON=str(self.root / "run.json"), JOBS_JSON=str(self.root / "jobs.json"),
                        PATH=str(self.root) + os.pathsep + os.environ["PATH"])
        # No real GitHub access, even if a step accidentally contacts its URL.
        self.env["GIT_ALLOW_PROTOCOL"] = "file"
        self.git(self.root, "init", "--quiet", "--bare", "--initial-branch=main", str(self.remote))
        self.git(self.root, "init", "--quiet", "--initial-branch=main", str(self.upstream))
        self.git(self.upstream, "commit", "--quiet", "--allow-empty", "-m", "old Mesh")
        self.old = self.git(self.upstream, "rev-parse", "HEAD")
        self.git(self.upstream, "commit", "--quiet", "--allow-empty", "-m", "new Mesh")
        self.new = self.git(self.upstream, "rev-parse", "HEAD")
        self.git(self.root, "clone", "--quiet", str(self.remote), str(self.repo))
        self.git(self.repo, "config", f"url.{self.upstream}.insteadOf",
                 "https://github.com/snowdamiz/mesh-lang.git")
        self.git(self.repo, "update-index", "--add", "--cacheinfo", f"160000,{self.old},vendor/mesh")
        scripts = self.repo / "scripts/ci"
        scripts.mkdir(parents=True)
        shutil.copyfile(Path(__file__).with_name("mesh-pin-bump.py"), scripts / "mesh-pin-bump.py")
        shutil.copyfile(Path(__file__).with_name("mesh-bump-coverage.py"), scripts / "mesh-bump-coverage.py")
        source_root = Path(__file__).resolve().parents[2]
        shutil.copytree(source_root / ".github/workflows", self.repo / ".github/workflows")
        for relative in coverage.R7_SOURCE_BLOBS:
            target = self.repo / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source_root / relative, target)
        self.git(self.repo, "add", "scripts", ".github", "evals")
        self.git(self.repo, "commit", "--quiet", "-m", "tested base")
        self.base = self.git(self.repo, "rev-parse", "HEAD")
        self.git(self.repo, "push", "--quiet", "origin", "main")
        self.workflow = (Path(__file__).resolve().parents[2] / ".github/workflows/mesh-pin-bump.yml").read_text()
        gh = self.root / "gh"
        gh.write_text(r"""#!/usr/bin/env python3
import json, os, pathlib, sys
args = sys.argv[1:]
with open(os.environ["GH_LOG"], "a") as log:
    log.write(" ".join(args) + "\n")
inventory = json.loads(pathlib.Path(os.environ["INVENTORY"]).read_text())
if args[:2] == ["pr", "list"] and "--limit" in args:
    calls = pathlib.Path(os.environ["GH_LOG"]).read_text().count("pr list --base main --state open --limit")
    print(json.dumps([] if os.environ.get("APPEAR_ON_SECOND") and calls == 1 else inventory))
elif args[:2] == ["pr", "list"] and "--state" in args:
    matching = [pr for pr in inventory if pr["headRefName"] == args[args.index("--head") + 1]]
    if "--jq" in args:
        print(matching[0]["number"])
    else:
        print(json.dumps([dict(pr, state="OPEN") for pr in matching]))
elif args[:2] == ["pr", "create"]:
    import subprocess
    branch = args[args.index("--head") + 1]
    head = subprocess.check_output(["git", "ls-remote", "origin", "refs/heads/" + branch], text=True).split()[0]
    subprocess.check_call(["git", "push", "--quiet", "origin", head + ":refs/pull/11/head"])
    pathlib.Path(os.environ["INVENTORY"]).write_text(json.dumps([{
        "number": 11, "headRefName": branch, "headRefOid": head, "files": [{"path": "vendor/mesh"}]}]))
elif args[:2] == ["pr", "view"]:
    import subprocess
    assert args[args.index("--repo") + 1] == "fixture/bind"
    assert set(args[args.index("--json") + 1].split(",")) == {"number", "state", "headRefOid", "baseRefName", "baseRefOid"}
    pr = next(p for p in inventory if str(p["number"]) == args[2])
    base = subprocess.check_output(["git", "ls-remote", "origin", "refs/heads/main"], text=True).split()[0]
    if os.environ.get("MOVE_PULL_REF_ON_VIEW"):
        subprocess.check_call(["git", "--git-dir", os.environ["FIXTURE_REMOTE"], "update-ref",
                               "refs/pull/" + str(pr["number"]) + "/head", os.environ["MOVE_PULL_REF_ON_VIEW"]])
    if os.environ.get("MOVE_MAIN_REF_ON_VIEW"):
        subprocess.check_call(["git", "--git-dir", os.environ["FIXTURE_REMOTE"], "update-ref",
                               "refs/heads/main", os.environ["MOVE_MAIN_REF_ON_VIEW"]])
    print(json.dumps({"number": pr["number"], "state": os.environ.get("PR_STATE", "OPEN"),
                      "headRefOid": os.environ.get("PR_HEAD_OID", pr["headRefOid"]),
                      "baseRefName": os.environ.get("PR_BASE_NAME", "main"),
                      "baseRefOid": os.environ.get("PR_BASE_OID", base)}))
elif args[:1] == ["api"] and args[1] == "repos/fixture/bind/branches/main":
    print(os.environ.get("PROTECTED", "false"))
elif args[:1] == ["api"] and args[1] == "repos/fixture/bind/rules/branches/main":
    print(os.environ.get("RULES_COUNT", "0"))
elif args[:1] == ["api"] and args[1] == "repos/fixture/bind/actions/runs/123/attempts/1":
    print(pathlib.Path(os.environ["RUN_JSON"]).read_text())
elif args[:1] == ["api"] and args[1] == "repos/fixture/bind/actions/runs/123/attempts/1/jobs?per_page=100":
    print(pathlib.Path(os.environ["JOBS_JSON"]).read_text())
elif args[:2] == ["issue", "list"]:
    print("[]")
elif args[:2] == ["issue", "create"]:
    pathlib.Path(os.environ["GH_LOG"] + ".issue").write_text(sys.stdin.read())
else:
    sys.exit("Unexpected forge mutation/query: " + " ".join(args))
""")
        gh.chmod(0o755)

    def git(self, directory, *args):
        return subprocess.check_output(["git", "-C", str(directory), *args],
                                       env=self.env, text=True).strip()

    def candidate(self, pin):
        head = subprocess.check_output(
            [sys.executable, "scripts/ci/mesh-pin-bump.py", "candidate", self.base, pin],
            cwd=self.repo, env=self.env, text=True).strip()
        self.git(self.repo, "push", "--quiet", "origin", f"{head}:refs/pull/10/head")
        self.inventory.write_text(json.dumps([{
            "number": 10, "headRefName": "coordinator/pin", "headRefOid": head,
            "files": [{"path": "vendor/mesh"}]}]))
        return head

    def run_step(self, name, **extra_env):
        # Extract the literal run block; if the workflow changes shape, the
        # harness must fail rather than silently exercise a copy of the logic.
        _, step = self.workflow.split(f"      - name: {name}\n", 1)
        _, block = step.split("        run: |\n", 1)
        lines = []
        for line in block.splitlines():
            if line and not line.startswith("          "):
                break
            lines.append(line)
        self.assertTrue(lines)
        return subprocess.run(["bash", "-c", textwrap.dedent("\n".join(lines))],
                              cwd=self.repo, env=dict(self.env, **extra_env),
                              text=True, capture_output=True)

    def report_fixture(self, head):
        deps, job_names = coverage.inventory(self.repo)
        needs = {dep: {"result": "success"} for dep in deps}
        needs["prepare"]["outputs"] = {"needed": "true", "base": self.base,
                                       "head": head, "upstream": self.new, "pr": "10"}
        run = {"id": 123, "run_attempt": 1, "path": ".github/workflows/mesh-pin-bump.yml",
               "head_sha": self.base, "head_branch": "main", "event": "schedule",
               "repository": {"full_name": "fixture/bind"}}
        entries = [{"id": i, "name": name, "run_id": 123, "run_attempt": 1,
                    "head_sha": self.base, "status": "completed", "conclusion": "success"}
                   for i, name in enumerate(job_names, 1)]
        return needs, run, {"total_count": len(entries), "jobs": entries}

    def qualify(self, head, *, needs=None, run=None, jobs=None, **extra_env):
        fixture_needs, fixture_run, fixture_jobs = self.report_fixture(head)
        Path(self.env["RUN_JSON"]).write_text(json.dumps(fixture_run if run is None else run))
        Path(self.env["JOBS_JSON"]).write_text(json.dumps(fixture_jobs if jobs is None else jobs))
        self.output.write_text("")
        result = self.run_step("Require the complete same-run exact candidate receipt",
                               BASE=self.base, HEAD_SHA=head, UPSTREAM=self.new, PR="10",
                               CALLER_RESULTS=json.dumps(fixture_needs if needs is None else needs),
                               **extra_env)
        return result

    def integration_env(self, head):
        result = self.qualify(head)
        self.assertEqual(result.returncode, 0, result.stderr)
        receipt = dict(line.split("=", 1) for line in self.output.read_text().splitlines())
        self.assertEqual(receipt["head"], head)
        self.assertEqual(receipt["base"], self.base)
        return dict(BASE=self.base, HEAD_SHA=head, UPSTREAM=self.new, PR="10",
                    QUALIFIED_HEAD=receipt["head"], QUALIFIED_BASE=receipt["base"],
                    QUALIFIED_UPSTREAM=receipt["upstream"], QUALIFIED_PR=receipt["pr"],
                    QUALIFIED_RUN=receipt["run-id"], QUALIFIED_ATTEMPT=receipt["attempt"])

    def test_prepare_reuses_exact_manual_candidate_then_integrates_only_fixture_main(self):
        head = self.candidate(self.new)
        prepare = self.run_step("Open or reuse the exact bump PR")
        self.assertEqual(prepare.returncode, 0, prepare.stderr)
        self.assertIn("needed=true", self.output.read_text())
        self.assertIn("pr=10", self.output.read_text())
        self.assertIn(f"head={head}", self.output.read_text())
        vars = self.integration_env(head)
        blocked = self.run_step("Fast-forward only the tested main revision", PROTECTED="true", **vars)
        self.assertNotEqual(blocked.returncode, 0)
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)
        allowed = self.run_step("Fast-forward only the tested main revision", **vars)
        self.assertEqual(allowed.returncode, 0, allowed.stderr)
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), head)
        self.assertNotIn("pr create", self.log.read_text())

    def test_prepare_refuses_stale_pr_base_metadata_even_when_git_refs_are_exact(self):
        head = self.candidate(self.new)
        result = self.run_step("Open or reuse the exact bump PR", PR_BASE_OID="f" * 40)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("PR metadata does not identify the exact tested base and head", result.stderr)
        self.assertNotIn("needed=true", self.output.read_text())
        self.assertNotIn("pr create", self.log.read_text())
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)
        self.assertEqual(self.git(self.remote, "rev-parse", "refs/pull/10/head"), head)

    def test_receipt_and_delivery_refuse_stale_pr_base_or_head_metadata(self):
        head = self.candidate(self.new)
        result = self.qualify(head, PR_BASE_OID="f" * 40)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("PR metadata does not identify", result.stderr)
        self.assertEqual(self.output.read_text(), "")
        vars = self.integration_env(head)
        for override in ({"PR_BASE_OID": "f" * 40}, {"PR_BASE_OID": ""}, {"PR_HEAD_OID": self.base},
                         {"PR_BASE_NAME": "other"}, {"PR_STATE": "CLOSED"}):
            with self.subTest(override=override):
                result = self.run_step("Fast-forward only the tested main revision", **vars, **override)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("PR metadata does not identify", result.stderr)
                self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)

    def test_delivery_refuses_live_pr_head_drift_after_initial_fetch(self):
        head = self.candidate(self.new)
        vars = self.integration_env(head)
        result = self.run_step("Fast-forward only the tested main revision",
                               **vars, MOVE_PULL_REF_ON_VIEW=self.base)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Live Git main or PR head differs", result.stderr)
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)

    def test_delivery_refuses_late_main_drift_despite_exact_pr_metadata(self):
        head = self.candidate(self.new)
        vars = self.integration_env(head)
        tree = self.git(self.repo, "rev-parse", f"{self.base}^{{tree}}")
        advanced = self.git(self.repo, "commit-tree", tree, "-p", self.base, "-m", "late main")
        self.git(self.repo, "push", "--quiet", "origin", f"{advanced}:refs/heads/fixture-other")
        result = self.run_step("Fast-forward only the tested main revision",
                               **vars, MOVE_MAIN_REF_ON_VIEW=advanced)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Live Git main or PR head differs", result.stderr)
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), advanced)

    def test_prepare_constructs_exact_single_pin_when_inventory_empty(self):
        prepare = self.run_step("Open or reuse the exact bump PR")
        self.assertEqual(prepare.returncode, 0, prepare.stderr)
        outputs = dict(line.split("=", 1) for line in self.output.read_text().splitlines())
        self.assertEqual(outputs["needed"], "true")
        self.assertEqual(outputs["pr"], "11")
        self.assertEqual(outputs["base"], self.base)
        self.assertEqual(outputs["upstream"], self.new)
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)
        self.assertEqual(self.git(self.repo, "rev-list", "--parents", "-n", "1", outputs["head"]),
                         f'{outputs["head"]} {self.base}')
        self.assertEqual(self.git(self.repo, "diff-tree", "-r", "--no-commit-id", "--name-status",
                                  self.base, outputs["head"]), "M\tvendor/mesh")
        self.assertEqual(self.log.read_text().count("pr create"), 1)

    def test_integrate_leaves_candidate_open_when_main_advances(self):
        head = self.candidate(self.new)
        vars = self.integration_env(head)
        self.git(self.repo, "commit", "--quiet", "--allow-empty", "-m", "new main")
        advanced = self.git(self.repo, "rev-parse", "HEAD")
        self.git(self.repo, "push", "--quiet", "origin", "main")
        self.git(self.repo, "checkout", "--quiet", "--detach", self.base)
        result = self.run_step("Fast-forward only the tested main revision", **vars)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Main moved", result.stdout)
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), advanced)

    def test_track_failure_retains_candidate_and_records_actual_lane_failure(self):
        head = self.candidate(self.new)
        result = self.run_step("Record a Mesh track issue without merging the failing PR",
                               BASE=self.base, HEAD_SHA=head, UPSTREAM=self.new, PR="10",
                               CALLER_RESULTS=json.dumps({"differential": {"result": "failure"},
                                                          "qualification": {"result": "failure"}}),
                               GITHUB_SERVER_URL="https://example.invalid")
        self.assertEqual(result.returncode, 0, result.stderr)
        issue = Path(str(self.log) + ".issue").read_text()
        self.assertIn(f"mesh-bump-pr:10 base:{self.base}", issue)
        self.assertIn("differential: failure", issue)
        self.assertIn("https://example.invalid/fixture/bind/actions/runs/123", issue)
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)
        self.assertEqual(self.git(self.remote, "rev-parse", "refs/pull/10/head"), head)

    def test_manual_candidate_arriving_during_prepare_prevents_second_pr(self):
        head = self.candidate(self.new)
        result = self.run_step("Open or reuse the exact bump PR", APPEAR_ON_SECOND="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("needed=false", self.output.read_text())
        self.assertIn("A bump appeared during preparation", result.stdout)
        self.assertNotIn("pr create", self.log.read_text())
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)
        self.assertEqual(self.git(self.remote, "rev-parse", "refs/pull/10/head"), head)

    def test_prepare_refuses_new_unclassified_workflow_before_forge_actions(self):
        (self.repo / ".github/workflows/unknown-gate.yml").write_text(
            "name: Unknown\non: pull_request\njobs: {}\n")
        result = self.run_step("Open or reuse the exact bump PR")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unknown-gate.yml", result.stderr)
        self.assertEqual(self.log.read_text(), "")
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)
        refs = self.git(self.remote, "for-each-ref", "--format=%(refname)")
        self.assertEqual(refs, "refs/heads/main")

    def test_loader_identity_checks_accept_only_exact_git_candidate_and_pin(self):
        head = self.candidate(self.new)
        self.git(self.repo, "checkout", "--quiet", "--detach", head)
        loader = coverage.load_workflows(self.repo)[coverage.LOADER]
        for job_id, job in loader["jobs"].items():
            step = coverage.named_step(job, "Verify exact reusable candidate revision")
            for candidate, pin, expected in ((head, self.new, True),
                                             (self.base, self.new, False),
                                             (head, self.old, False)):
                with self.subTest(job_id=job_id, candidate=candidate, pin=pin):
                    result = subprocess.run(["bash", "-c", step["run"]], cwd=self.repo,
                                            env=dict(self.env, BIND_HEAD=candidate, MESH_REVISION=pin),
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode == 0, expected, result.stderr)

    def test_report_rejects_missing_gc_stress_despite_green_join_and_caller(self):
        head = self.candidate(self.new)
        needs, run, jobs = self.report_fixture(head)
        jobs["jobs"] = [entry for entry in jobs["jobs"] if entry["name"] != "qualify / conformance-gc-stress"]
        jobs["total_count"] -= 1
        result = self.qualify(head, needs=needs, run=run, jobs=jobs)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("qualify / conformance-gc-stress", result.stderr)
        self.assertEqual(self.output.read_text(), "")
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)

    def test_report_rejects_missing_matcher_production_despite_green_caller(self):
        head = self.candidate(self.new)
        needs, run, jobs = self.report_fixture(head)
        jobs["jobs"] = [entry for entry in jobs["jobs"] if entry["name"] != "matcher / throughput (production)"]
        jobs["total_count"] -= 1
        result = self.qualify(head, needs=needs, run=run, jobs=jobs)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("matcher / throughput (production)", result.stderr)
        self.assertEqual(self.output.read_text(), "")
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)

    def test_report_rejects_skipped_objectstore_toolchain_despite_green_caller(self):
        head = self.candidate(self.new)
        needs, run, jobs = self.report_fixture(head)
        next(entry for entry in jobs["jobs"] if entry["name"] == "objectstore / toolchain / toolchain")["conclusion"] = "skipped"
        result = self.qualify(head, needs=needs, run=run, jobs=jobs)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("objectstore / toolchain / toolchain", result.stderr)
        self.assertEqual(self.output.read_text(), "")
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)

    def test_report_rejects_skipped_synthetic_deploy_even_when_caller_green(self):
        head = self.candidate(self.new)
        needs, run, jobs = self.report_fixture(head)
        next(entry for entry in jobs["jobs"] if entry["name"] == "deploy / synthetic-rollback")["conclusion"] = "skipped"
        result = self.qualify(head, needs=needs, run=run, jobs=jobs)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("deploy / synthetic-rollback", result.stderr)
        self.assertEqual(self.output.read_text(), "")
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)

    def test_report_rejects_missing_loader_shard_even_when_caller_and_aggregate_are_green(self):
        head = self.candidate(self.new)
        needs, run, jobs = self.report_fixture(head)
        jobs["jobs"] = [entry for entry in jobs["jobs"] if entry["name"] != "loader / campaign (500000)"]
        jobs["total_count"] -= 1
        result = self.qualify(head, needs=needs, run=run, jobs=jobs)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("loader / campaign (500000)", result.stderr)
        self.assertEqual(self.output.read_text(), "")
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)

    def test_report_rejects_nested_skip_even_when_all_callers_are_green(self):
        head = self.candidate(self.new)
        needs, run, jobs = self.report_fixture(head)
        next(item for item in jobs["jobs"] if item["name"] == "session / sessions")["conclusion"] = "skipped"
        result = self.qualify(head, needs=needs, run=run, jobs=jobs)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("session / sessions", result.stderr)
        self.assertEqual(self.output.read_text(), "")
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)

    def test_report_rejects_a_different_attempt_and_integration_rejects_stale_receipt(self):
        head = self.candidate(self.new)
        needs, run, jobs = self.report_fixture(head)
        run["run_attempt"] = 2
        result = self.qualify(head, needs=needs, run=run, jobs=jobs)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("run identity", result.stderr)
        vars = self.integration_env(head)
        vars["QUALIFIED_ATTEMPT"] = "2"
        blocked = self.run_step("Fast-forward only the tested main revision", **vars)
        self.assertNotEqual(blocked.returncode, 0)
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)

    def test_repository_rules_refuse_direct_integration_even_if_branch_unprotected(self):
        head = self.candidate(self.new)
        vars = self.integration_env(head)
        result = self.run_step("Fast-forward only the tested main revision", RULES_COUNT="1", **vars)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)

    def test_prepare_preserves_stale_candidate_instead_of_opening_second(self):
        head = self.candidate(self.new)
        self.git(self.upstream, "commit", "--quiet", "--allow-empty", "-m", "newer Mesh")
        prepare = self.run_step("Open or reuse the exact bump PR")
        self.assertEqual(prepare.returncode, 0, prepare.stderr)
        self.assertIn("needed=false", self.output.read_text())
        self.assertIn("No additional bump opened", prepare.stdout)
        self.assertEqual(self.git(self.remote, "rev-parse", "main"), self.base)
        self.assertEqual(self.git(self.remote, "rev-parse", "refs/pull/10/head"), head)
        self.assertNotIn("pr create", self.log.read_text())


if __name__ == "__main__":
    unittest.main()
