#!/usr/bin/env python3
"""Exercise both installed scope jobs against real Git histories and routing expressions."""
import ast
import itertools
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
CLASSIFIER = "scripts/ci/pr-qualification-scope.py"
LAWS = ".github/workflows/mesh-laws.yml"
DIFF = ".github/workflows/parser-differential.yml"
WORKFLOWS = (LAWS, DIFF)
REPOSITORY = "snowdamiz/bind"
REF = "refs/pull/47/merge"
MANIFESTS = {
    'lib/parser/mesh.toml': '[package]\nname = "bind-parser"\nversion = "0.1.0"\n\n[dependencies]\nbind-record = { path = "../record" }\n\n[verify]\nlaw_roots = ["laws"]\n',
    'lib/parser/tests/consumer/mesh.toml': '[package]\nname = "bind-parser-import-check"\nversion = "0.1.0"\n\n[dependencies]\nbind-parser = { path = "../.." }\n',
    'lib/parser_sql/mesh.toml': '[package]\nname = "bind-parser-sql"\nversion = "0.1.0"\n\n[dependencies]\nbind-record = { path = "../record" }\n',
    'lib/parser_sql/tests/clickhouse/mesh.toml': '[package]\nname = "parser-sql-fixture"\nversion = "0.1.0"\n\n[dependencies]\nbind-parser-sql = { path = "../.." }\n',
    'lib/record/mesh.toml': '[package]\nname = "bind-record"\nversion = "0.1.0"\n',
}
CHECKOUT = "actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803"


def document(workflow):
    return json.loads(subprocess.check_output([
        "ruby", "-ryaml", "-rjson", "-e",
        "puts JSON.generate(YAML.safe_load(File.read(ARGV.fetch(0)), aliases: false))",
        str(ROOT / workflow),
    ], text=True))


DOCS = {workflow: document(workflow) for workflow in WORKFLOWS}


def evaluate(condition, *, result, tier, event="pull_request", baseline=""):
    predicates = {
        "always()": True,
        "needs.scope.result == 'success'": result == "success",
        "needs.scope.outputs.tier == 'light'": tier == "light",
        "needs.scope.outputs.tier == 'mesh'": tier == "mesh",
        "github.event_name == 'pull_request'": event == "pull_request",
        "inputs.baseline_ref != ''": bool(baseline),
    }
    source = condition.removeprefix("${{").removesuffix("}}")
    for predicate, value in predicates.items():
        source = source.replace(predicate, str(value))
    source = source.replace("&&", " and ").replace("||", " or ").replace("!", " not ")
    tree = ast.parse(source.strip(), mode="eval")
    assert all(isinstance(node, (ast.Expression, ast.BoolOp, ast.And, ast.Or, ast.UnaryOp,
                                 ast.Not, ast.Constant)) for node in ast.walk(tree))
    return eval(compile(tree, "<routing>", "eval"), {"__builtins__": {}})


class Repo:
    def __init__(self, directory, *, omit_classifier=False, classifier_content=None, base_changes=None):
        self.directory = Path(directory)
        self.repo = self.directory / "checkout"
        self.repo.mkdir()
        self.git("init", "-q", "-b", "main")
        for key, value in (("user.name", "Scope tests"), ("user.email", "scope@example.invalid"),
                           ("commit.gpgsign", "false"), ("core.filemode", "true")):
            self.git("config", key, value)
        for path in (*MANIFESTS, *WORKFLOWS, CLASSIFIER):
            if path == CLASSIFIER and omit_classifier:
                continue
            if path in MANIFESTS:
                self.write(path, MANIFESTS[path])
            else:
                self.write(path, ((ROOT / path).read_bytes() if path != CLASSIFIER or classifier_content is None
                                  else classifier_content.encode()))
        self.write("README.md", "old prose")
        self.write("lib/query/query.mpl", "old query")
        self.write("lib/parser/parser.mpl", "old parser")
        self.write("unknown.txt", "old unknown")
        self.write(".gitmodules", '[submodule "vendor/mesh"]\n\tpath = vendor/mesh\n\turl = https://invalid.example/mesh\n\tignore = all\n')
        if base_changes:
            base_changes(self)
        self.fork = self.commit("fork")
        (self.repo / "vendor/mesh").mkdir(parents=True)
        self.git("update-index", "--add", "--cacheinfo", f"160000,{self.fork},vendor/mesh")
        self.git("commit", "-qm", "pin")
        self.fork = self.git("rev-parse", "HEAD")
        self.git("branch", "pr")
        self.write("base-only.txt", "base advanced")
        self.base = self.commit("base")

    def git(self, *args, data=None):
        return subprocess.check_output(["git", "-C", str(self.repo), *args], input=data, text=True).strip()

    def write(self, path, content="new"):
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content if isinstance(content, bytes) else content.encode())

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-qm", message)
        return self.git("rev-parse", "HEAD")

    def merge(self, change, *, synthetic=False):
        self.git("checkout", "-q", "pr")
        change(self)
        self.head = self.commit("head")
        self.git("checkout", "-q", "main")
        if synthetic:
            self.write("README.md", "changed prose on merge")
            tree_commit = self.commit("tree to use")
            tree = self.git("rev-parse", f"{tree_commit}^{{tree}}")
            self.merge_sha = self.git("commit-tree", tree, "-p", self.base, "-p", self.head, data="merge\n")
            self.git("reset", "--hard", self.merge_sha)
        else:
            self.git("merge", "--no-ff", "--no-edit", "pr")
            self.merge_sha = self.git("rev-parse", "HEAD")

    def invoke(self, workflow, *, event_change=None, env_change=None, classifier_only=False):
        event = {
            "number": 47, "action": "synchronize",
            "pull_request": {"number": 47, "labels": [],
                             "base": {"sha": self.base, "repo": {"full_name": REPOSITORY}},
                             "head": {"sha": self.head}, "merge_commit_sha": self.merge_sha},
        }
        if event_change:
            replacement = event_change(event)
            if isinstance(replacement, str):
                event = replacement
        event_path = self.directory / "event.json"
        event_path.write_text(json.dumps(event) if isinstance(event, dict) else event)
        output = self.directory / "output"
        summary = self.directory / "summary"
        output.write_text("")
        summary.write_text("")
        env = {**os.environ, "SCOPE_WORKFLOW": workflow, "SCOPE_CHECKOUT_REF": "", "SCOPE_BASELINE_REF": "",
               "SCOPE_BASE_SHA": self.base, "GITHUB_EVENT_NAME": "pull_request", "GITHUB_REPOSITORY": REPOSITORY,
               "GITHUB_REF": REF, "GITHUB_WORKFLOW_REF": f"{REPOSITORY}/{workflow}@{REF}",
               "GITHUB_EVENT_PATH": str(event_path), "GITHUB_SHA": self.merge_sha,
               "RUNNER_TEMP": str(self.directory), "GITHUB_OUTPUT": str(output), "GITHUB_STEP_SUMMARY": str(summary)}
        env.update(env_change or {})
        if classifier_only:
            return subprocess.run(["python3", "-I", "-B", str(self.repo / CLASSIFIER)],
                                  cwd=self.repo, env=env, text=True, capture_output=True)
        step = DOCS[workflow]["jobs"]["scope"]["steps"][1]
        result = subprocess.run(["bash", "-e"], input=step["run"], cwd=self.repo, env=env,
                                text=True, capture_output=True)
        if result.returncode:
            raise AssertionError(result.stderr)
        values = dict(line.split("=", 1) for line in output.read_text().splitlines())
        assert "Skipped lanes are not proof." in summary.read_text()
        assert set(values) == {"tier", "fuzz_seconds", "reason"} and values["reason"]
        return values["tier"], int(values["fuzz_seconds"]), values["reason"]


def writes(*paths):
    return lambda repo: [repo.write(path, "changed") for path in paths]


class ScopeTests(unittest.TestCase):
    def check(self, change, expected, *, repo_options=None, synthetic=False, event_change=None, env_change=None):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Repo(tmp, **(repo_options or {}))
            repo.merge(change, synthetic=synthetic)
            for workflow in WORKFLOWS:
                with self.subTest(workflow=workflow):
                    actual = repo.invoke(workflow, event_change=event_change, env_change=env_change)
                    self.assertEqual(actual[:2], expected, actual)

    def test_pr_sha_identity_diagnostic(self):
        def add_pr_copy(event):
            event["pull_request"]["title"] = "Update ordinary fixture"
            event["pull_request"]["body"] = "An ordinary PR description."

        with tempfile.TemporaryDirectory() as tmp:
            repo = Repo(tmp)
            repo.merge(writes("unknown.txt"))
            expected = (f"scope-pr-sha-identity event_base_sha={repo.base} event_head_sha={repo.head} "
                        f"event_merge_commit_sha={repo.merge_sha} scope_base_sha={repo.base} "
                        f"github_sha={repo.merge_sha}\n")
            for workflow in WORKFLOWS:
                with self.subTest(workflow=workflow):
                    result = repo.invoke(workflow, event_change=add_pr_copy, classifier_only=True)
                    self.assertEqual(result.returncode, 0)
                    self.assertEqual(result.stdout, "full|600|critical-or-unknown-path\n")
                    self.assertEqual(result.stderr, expected)

    def test_known_and_unknown_paths(self):
        light = ("light", 600)
        mesh = ("mesh", 600)
        parser = ("full", 180)
        full = ("full", 600)
        for paths, expected in (
            (("README.md",), light),
            (("docs/brand.md", "docs/gates/loader/receipt.md", "docs/plan/21-task-breakdown.md"), light),
            (("web/src/page.tsx", "web/site/e2e/hero.spec.ts", "web/site/public/logo.svg",
              "web/public/icon.png", "web/README.md", "web/index.html", "web/site/CREDITS.md"), light),
            (("db/migrations/postgres/20261205123456_new.up.sql", "db/tests/migrations/registry/verify.py",
              "tests/migrations/verify.py", "db/tests/migrations/registry/data.json"), light),
            (("db/migrations/clickhouse/20261205123456_new.sql", "tests/migrations/verify_parse_origin.py"), light),
            (("README.md", "lib/query/query.mpl"), mesh),
            (("lib/session/new.law", "templates/email/new.json", "evals/grouping/corpus.py"), mesh),
            (("services/api/src/new.mpl", "evals/gates/jobs/batches.sql",
              "evals/gates/compression/tests/test.test.mpl", "evals/gates/postgres/main.mpl",
              "evals/gates/objectstore/run.py"), mesh),
            (("lib/parser/parser.mpl", "README.md", "lib/query/query.mpl"), parser),
            (("lib/parser_sql/new.mpl", "lib/record/new.mpl", "evals/parser-diff/cli.py"), parser),
            (("docs/plan.md", "lib/parser/parser.mpl"), full),
            (("AGENTS.md",), full), (("docs/mesh-pin.md",), full),
            (("docs/plan/17-testing-evaluation.md",), full),
            (("docs/new.md",), full), (("docs/gates/logic.law",), full),
            (("web/src/new.mpl",), full), (("web/site/public/mesh.toml",), full),
            (("web/package.json",), full), (("web/site/src/package-lock.json",), full),
            (("web/src/vite.config.ts",), full), (("docs/gates/AGENTS.md",), full),
            (("db/tests/migrations/package.json",), full),
            (("db/tests/migrations/new.law",), full), (("db/tests/migrations/runner.sh",), full),
            (("infra/build/Dockerfile",), full), (("infra/tofu/new.tf",), full),
            (("lib/matcher/new.mpl",), full), (("lib/registry/resolution/new.mpl",), full),
            (("lib/new_package/new.mpl",), full), (("lib/query/unknown.bin",), full),
            (("evals/unknown/new.py",), full), (("Makefile",), full),
            (("scripts/ci/other.py", "lib/parser/parser.mpl"), full),
            (("README.md", "new-root/file.md"), full),
            (("docs/gates/name\nwith-newline.md",), full),
        ):
            with self.subTest(paths=paths):
                self.check(writes(*paths), expected)

    def test_git_modes_and_cross_boundary_rename(self):
        def executable(repo):
            repo.write("docs/gates/tool.md", "#!/bin/sh\n")
            (repo.repo / "docs/gates/tool.md").chmod(0o755)

        def symlink(repo):
            (repo.repo / "docs/gates").mkdir(parents=True)
            (repo.repo / "docs/gates/link.md").symlink_to("../../README.md")

        def type_change(repo):
            (repo.repo / "README.md").unlink()
            (repo.repo / "README.md").symlink_to("unknown.txt")

        def rename(repo):
            (repo.repo / "unknown.txt").rename(repo.repo / "docs.md")
            (repo.repo / "README.md").unlink()
            (repo.repo / "docs.md").rename(repo.repo / "README.md")

        def pin(repo):
            repo.git("update-index", "--cacheinfo", f"160000,{repo.base},vendor/mesh")


        for change in (executable, symlink, type_change, rename, pin):
            with self.subTest(change=change.__name__):
                self.check(change, ("full", 600))

    def test_original_head_diff_cannot_be_hidden_by_merge_resolution(self):
        self.check(writes("unknown.txt"), ("full", 600), synthetic=True)

    def test_missing_or_changed_trusted_script_or_workflow(self):
        for options in ({"omit_classifier": True},
                        {"classifier_content": "raise RuntimeError('failed')\n"},
                        {"classifier_content": "print('light|180|invalid')\n"}):
            with self.subTest(options=options):
                self.check(writes("README.md"), ("full", 600), repo_options=options)
        for path in (CLASSIFIER, LAWS, DIFF):
            self.check(writes(path), ("full", 600))

    def test_unknown_dependency_contract_in_base_or_candidate(self):
        for path in ("lib/parser/mesh.toml", "lib/parser/new/mesh.toml", "lib/record/mesh.lock",
                     "mesh.toml", "lib/mesh.toml", "evals/parser-diff/mesh.toml"):
            with self.subTest(path=path):
                self.check(writes("README.md"), ("full", 600), repo_options={"base_changes": writes(path)})
                self.check(writes(path), ("full", 600))

    def test_labels_action_and_metadata(self):
        for label in ("LAW-CHANGE", "parser-full-qualification", "Parser-Full-Qualification"):
            self.check(writes("README.md"), ("full", 600),
                       event_change=lambda e: e["pull_request"].update(labels=[{"name": label}]))
        self.check(writes("README.md"), ("light", 600),
                   event_change=lambda e: e["pull_request"].update(labels=[{"name": "shared"}]))
        for action in ("labeled", "unlabeled"):
            self.check(writes("README.md"), ("light", 600),
                       event_change=lambda e: e.update(action=action))
        for change in (
            lambda e: e["pull_request"].pop("labels"),
            lambda e: e["pull_request"].update(labels=[{}]),
            lambda e: e["pull_request"].update(labels="law-change"),
            lambda e: e["pull_request"]["head"].update(sha="x"),
            lambda e: e["pull_request"]["base"].update(sha="0" * 40),
            lambda e: e["pull_request"].update(merge_commit_sha="1" * 40),
            lambda e: e.update(number=48),
            lambda e: e.update(action="edited"),
            lambda e: e["pull_request"]["base"]["repo"].update(full_name="other/repo"),
            lambda e: "[malformed",
            lambda e: json.dumps(e).replace('"number": 47,', '"number": 47, "number": 47,', 1),
        ):
            self.check(writes("README.md"), ("full", 600), event_change=change)

    def test_explicit_and_non_own_calls(self):
        for override in (
            {"GITHUB_EVENT_PATH": "/nonexistent/scope-event.json"}, {"SCOPE_BASE_SHA": ""},
            {"SCOPE_CHECKOUT_REF": "1" * 40}, {"SCOPE_BASELINE_REF": "2" * 40},
            {"GITHUB_EVENT_NAME": "schedule"}, {"GITHUB_EVENT_NAME": "workflow_dispatch"},
            {"GITHUB_EVENT_NAME": "workflow_call"}, {"GITHUB_EVENT_NAME": "pull_request_target"},
            {"GITHUB_WORKFLOW_REF": f"{REPOSITORY}/.github/workflows/mesh-pin-bump.yml@{REF}"},
            {"GITHUB_WORKFLOW_REF": f"{REPOSITORY}/.github/workflows/parser-differential.yml-copy@{REF}"},
            {"GITHUB_REF": "refs/heads/main"}, {"GITHUB_SHA": "0" * 40},
        ):
            self.check(writes("lib/parser/parser.mpl"), ("full", 600), env_change=override)

    def test_real_git_parent_identity_and_empty_diff(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Repo(tmp)
            repo.merge(writes("README.md"))
            actual = repo.invoke(LAWS, event_change=lambda e: e["pull_request"]["head"].update(sha=repo.fork))
            self.assertEqual(actual, ("full", 600, "merge-parent-mismatch"))
            stale = repo.invoke(LAWS, event_change=lambda e: e["pull_request"]["base"].update(sha=repo.fork),
                                env_change={"SCOPE_BASE_SHA": repo.fork})
            self.assertEqual(stale, ("full", 600, "merge-parent-mismatch"))
            tree = repo.git("rev-parse", f"{repo.base}^{{tree}}")
            repo.merge_sha = repo.git("commit-tree", tree, "-p", repo.base, "-p", repo.head, data="empty\n")
            repo.git("reset", "--hard", repo.merge_sha)
            self.assertEqual(repo.invoke(LAWS)[:2], ("full", 600))

    def test_ambiguous_merge_base(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Repo(tmp)
            repo.merge(writes("README.md"))
            old_base, old_head = repo.base, repo.head
            tree = repo.git("rev-parse", f"{repo.merge_sha}^{{tree}}")
            repo.base = repo.git("commit-tree", tree, "-p", old_base, "-p", old_head, data="cross A\n")
            repo.head = repo.git("commit-tree", tree, "-p", old_head, "-p", old_base, data="cross B\n")
            repo.merge_sha = repo.git("commit-tree", tree, "-p", repo.base, "-p", repo.head, data="merge\n")
            repo.git("reset", "--hard", repo.merge_sha)
            self.assertEqual(repo.invoke(LAWS), ("full", 600, "ambiguous-merge-base"))


class WorkflowTests(unittest.TestCase):
    def test_scope_checkout_and_explicit_reusable_inputs(self):
        for workflow, doc in DOCS.items():
            on = doc.get("on", doc.get("true"))
            self.assertEqual(on["pull_request"], {"types": ["opened", "synchronize", "reopened", "labeled", "unlabeled"]})
            inputs = {"checkout_ref": {"type": "string", "default": ""}}
            if workflow == LAWS:
                inputs["baseline_ref"] = {"type": "string", "default": ""}
            self.assertEqual(on["workflow_call"], {"inputs": inputs})
            scope = doc["jobs"]["scope"]
            self.assertEqual(set(scope), {"runs-on", "timeout-minutes", "outputs", "env", "steps"})
            self.assertEqual(scope["runs-on"], "ubuntu-24.04")
            self.assertEqual(scope["timeout-minutes"], 5)
            self.assertEqual(scope["outputs"], {name: "${{ steps.classify.outputs."+name+" }}"
                                               for name in ("tier", "fuzz_seconds", "reason")})
            self.assertEqual(scope["env"], {
                "SCOPE_WORKFLOW": workflow, "SCOPE_CHECKOUT_REF": "${{ inputs.checkout_ref }}",
                "SCOPE_BASELINE_REF": "${{ inputs.baseline_ref }}" if workflow == LAWS else "",
                "SCOPE_BASE_SHA": "${{ github.event.pull_request.base.sha }}",
            })
            checkout, step = scope["steps"]
            baseline = " && inputs.baseline_ref == ''" if workflow == LAWS else ""
            self.assertEqual(checkout, {"uses": CHECKOUT,
                                       "if": f"github.event_name == 'pull_request' && inputs.checkout_ref == ''{baseline} && startsWith(github.workflow_ref, format('{{0}}/{workflow}@', github.repository))",
                                       "with": {"ref": "${{ github.sha }}", "fetch-depth": 0, "persist-credentials": False}})
            self.assertEqual(set(step), {"name", "id", "shell", "run"})
            self.assertEqual(step["id"], "classify")
            self.assertEqual(step["shell"], "bash")
        self.assertEqual(DOCS[LAWS]["jobs"]["scope"]["steps"][1],
                         DOCS[DIFF]["jobs"]["scope"]["steps"][1])

    def test_actual_job_condition_truth_tables(self):
        laws = DOCS[LAWS]["jobs"]
        diff = DOCS[DIFF]["jobs"]
        mesh_jobs = {"candidate", "trusted", "laws"}
        full_jobs = {"conformance-normal", "conformance-gc-stress-a", "conformance-gc-stress-b",
                     "conformance-gc-stress-c", "conformance-gc-stress", "conformance"}
        self.assertEqual(set(laws), {"scope", *mesh_jobs, *full_jobs})
        self.assertEqual(set(diff), {"scope", "toolchain", "differential"})
        for result, tier, event, baseline in itertools.product(
                ("success", "failure", "skipped", "cancelled", ""), ("light", "mesh", "full", "", "unknown"),
                ("pull_request", "schedule", "workflow_dispatch"), ("", "1" * 40)):
            mesh = not (result == "success" and tier == "light")
            full = not (result == "success" and tier in ("light", "mesh"))
            for name in mesh_jobs | full_jobs:
                expected = mesh if name in mesh_jobs else full
                if name == "trusted":
                    expected = expected and (event == "pull_request" or bool(baseline))
                with self.subTest(job=name, result=result, tier=tier, event=event, baseline=baseline):
                    job = laws[name]
                    self.assertIn("scope", job["needs"])
                    self.assertEqual(evaluate(job["if"], result=result, tier=tier, event=event, baseline=baseline), expected)
            for name in ("toolchain", "differential"):
                job = diff[name]
                self.assertIn("scope", job["needs"])
                self.assertEqual(evaluate(job["if"], result=result, tier=tier), full)

    def test_exact_full_qualification_bindings(self):
        laws = DOCS[LAWS]["jobs"]
        diff = DOCS[DIFF]["jobs"]
        checkout = "${{ inputs.checkout_ref || github.sha }}"
        baseline = "${{ inputs.baseline_ref || github.event.pull_request.base.sha }}"
        for job, source, suffix in ((laws["candidate"], checkout, "-laws-candidate"),
                                    (laws["trusted"], baseline, "-laws-base"),
                                    (diff["toolchain"], checkout, "-diff")):
            self.assertEqual(job["uses"], "./.github/workflows/mesh-toolchain.yml")
            self.assertEqual(job["with"], {"checkout_ref": source, "artifact_suffix": suffix})
            self.assertEqual(job["needs"], "scope")
        self.assertEqual(laws["laws"]["needs"], ["scope", "candidate", "trusted"])
        self.assertEqual(diff["differential"]["needs"], ["scope", "toolchain"])
        self.assertEqual(laws["laws"]["env"]["BASE_SHA"], baseline)
        self.assertEqual(laws["laws"]["env"]["NIGHTLY"],
                         "${{ github.event_name != 'pull_request' && inputs.baseline_ref == '' }}")
        for job in (laws["laws"], diff["differential"]):
            self.assertEqual(job["steps"][1]["uses"], CHECKOUT)
            self.assertEqual(job["steps"][1]["with"]["ref"], checkout)
        self.assertEqual(laws["laws"]["steps"][1]["with"]["fetch-depth"], 0)
        self.assertIn("python3 -B scripts/ci/test-pr-qualification-scope.py",
                      [step.get("run") for step in laws["laws"]["steps"]])

    def test_scope_failure_never_passes_required_guards(self):
        laws = DOCS[LAWS]["jobs"]["laws"]["steps"][0]
        diff = DOCS[DIFF]["jobs"]["differential"]["steps"][0]
        for step in (laws, diff):
            self.assertEqual(step["env"]["SCOPE_RESULT"], "${{ needs.scope.result }}")
            for result in ("success", "failure", "skipped", "cancelled", ""):
                env = {**os.environ, "SCOPE_RESULT": result, "BASE_SHA": "1" * 40,
                       "CANDIDATE_RESULT": "success", "TRUSTED_RESULT": "success", "TOOLCHAIN_RESULT": "success"}
                process = subprocess.run(["bash", "-e"], input=step["run"], env=env, text=True)
                self.assertEqual(process.returncode == 0, result == "success")


if __name__ == "__main__":
    unittest.main()
