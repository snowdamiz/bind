"""Actual local cross-boundary scope guards; no workflow, checkout, or Linux work."""
import json
import re
import subprocess
import sys
import tempfile
import textwrap
from pathlib import Path

from correction_hosted import BRANCH, BASE, WORKFLOW_REF, require_context
from relay import Refusal, require

REPO = Path(__file__).resolve().parents[2]
WORKFLOW = REPO / ".github/workflows/mesh-toolchain.yml"
FIXTURE_HEAD = "d0c0d18b2b372941143fc003a2d8fdafbb8155e1"
OLD = ("diagnostic/nested-relay-outer-linux-v2", "diagnostic/nested-relay-outer-linux-v2-v1")


def workflow_ref(branch):
    return "snowdamiz/bind/.github/workflows/mesh-toolchain.yml@refs/heads/" + branch


def scope(source, branch, workflow_branch):
    # Synthetic event only; no runner credentials or workflow execution.
    with tempfile.TemporaryDirectory() as tmp:
        event = Path(tmp) / "event.json"
        event.write_text(json.dumps({"repository": {"id": 1473591843, "full_name": "snowdamiz/bind"},
                                     "ref": branch, "inputs": {"expected_head": FIXTURE_HEAD}}))
        env = {"EXPECTED_HEAD": FIXTURE_HEAD, "GITHUB_SHA": FIXTURE_HEAD, "GITHUB_WORKFLOW_SHA": FIXTURE_HEAD,
               "GITHUB_REPOSITORY": "snowdamiz/bind", "GITHUB_REPOSITORY_ID": "1473591843",
               "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF_TYPE": "branch",
               "GITHUB_REF_NAME": branch, "GITHUB_REF": "refs/heads/" + branch,
               "GITHUB_WORKFLOW": "Mesh toolchain", "GITHUB_WORKFLOW_REF": workflow_ref(workflow_branch),
               "GITHUB_RUN_ATTEMPT": "1", "GITHUB_SERVER_URL": "https://github.com",
               "GITHUB_API_URL": "https://api.github.com", "RUNNER_ENVIRONMENT": "github-hosted",
               "RUNNER_OS": "Linux", "RUNNER_ARCH": "X64", "ImageOS": "ubuntu24",
               "ImageVersion": "20261122.23.1", "GITHUB_RUN_ID": "123", "RUNNER_NAME": "Synthetic",
               "RUNNER_TEMP": tmp, "GITHUB_EVENT_PATH": str(event)}
        proc = subprocess.run([sys.executable, "-I", "-B", "-c", source], env=env, capture_output=True, timeout=5)
        base = Path(tmp) / BASE
        marker = base / "failure/status.json"
        context = base / "context.json"
        if proc.returncode == 0:
            require(marker.is_file() and context.is_file(), "scope-output")
            value = json.loads(marker.read_bytes())
            require(value["status"] == "hold" and value["qualification"] is False, "scope-hold")
            return json.loads(context.read_bytes())
        require(not base.exists() and not marker.exists() and not context.exists(), "refused-scope-wrote")
        require(b"HOLD: non-exact preflight dispatch" in proc.stderr, "scope-refusal")
        return None


def rejected_context(context):
    try:
        require_context(context)
    except Refusal as exc:
        require(str(exc) == "hosted-context", "wrong-hosted-refusal")
        return str(exc)
    raise Refusal("hosted-accepted-noncanonical")


def main():
    raw = WORKFLOW.read_text()
    expected = "refs/heads/" + BRANCH
    # The job's static expression is checked, not evaluated by Actions here.
    require(re.findall(r"github\.ref\s*==\s*'([^']+)'", raw) == [expected], "job-branch")
    require(re.findall(r'(?m)^\s+branch = "([^"]+)"$', raw) == [BRANCH], "scope-branch")
    require(WORKFLOW_REF == workflow_ref(BRANCH), "hosted-branch")
    require(subprocess.check_output(["git", "branch", "--show-current"], cwd=REPO, text=True).strip() == BRANCH,
            "local-branch")
    source = textwrap.dedent(raw.split("<<'PY_SCOPE'\n", 1)[1].split("\n          PY_SCOPE", 1)[0])
    positive = scope(source, BRANCH, BRANCH)
    require(positive is not None and positive["ref"] == expected and positive["workflow_ref"] == WORKFLOW_REF,
            "canonical-scope")
    require_context(positive)
    results = {"canonical": {"scope": "accepted-hold-only", "hosted": "accepted-context-only"}}
    for branch in OLD:
        for ref_branch, workflow_branch in ((branch, branch), (branch, BRANCH), (BRANCH, branch)):
            require(scope(source, ref_branch, workflow_branch) is None, "old-scope-accepted")
            altered = {**positive, "ref": "refs/heads/" + ref_branch, "workflow_ref": workflow_ref(workflow_branch)}
            key = f"{ref_branch} | {workflow_branch}"
            results[key] = {"scope": "refused-before-marker", "hosted": rejected_context(altered)}
    # Expressions can compare case-insensitively, exact Python guards must not.
    upper = BRANCH.upper()
    require(scope(source, upper, upper) is None, "case-scope-accepted")
    results["case-mismatch"] = {"scope": "refused-before-marker",
                                "hosted": rejected_context({**positive, "ref": "refs/heads/" + upper,
                                                            "workflow_ref": workflow_ref(upper)})}
    print(json.dumps({"schema": 1, "branch": BRANCH, "job_guard_static": expected,
                      "fixture_head": FIXTURE_HEAD, "cases": results,
                      "actual_linux_or_workflow": False}, sort_keys=True))


if __name__ == "__main__":
    main()
