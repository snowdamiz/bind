#!/usr/bin/env python3
"""Exercise T0.1.9's negative controls using the actual compiled policy."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def run(meshc, *args, succeeds=True, assertion_failure=False):
    print("+", meshc, *args, flush=True)
    result = subprocess.run([str(meshc), *map(str, args)], text=True, capture_output=True)
    print(result.stdout, end="")
    print(result.stderr, file=sys.stderr, end="")
    if (result.returncode == 0) != succeeds:
        raise RuntimeError(f"Unexpected exit {result.returncode}")
    if assertion_failure:
        diagnostics = [json.loads(line) for line in result.stderr.splitlines() if line.strip()]
        if not any(item.get("code") == "T0002" and item.get("severity") == "error"
                   for item in diagnostics):
            raise RuntimeError("Mutated compiled test did not report the expected assertion failure")
    return result.stdout


def main():
    meshc, project = map(Path, sys.argv[1:])
    meshc, project = meshc.resolve(), project.resolve()
    with tempfile.TemporaryDirectory(prefix="bind-retry-negative-") as temp:
        temp = Path(temp)
        baseline = temp / "baseline.json"
        baseline.write_text(run(meshc, "verify", project, "--list", "--json"))
        run(meshc, "verify", project, "--json")
        run(meshc, "test", project)
        candidate = temp / "candidate"
        shutil.copytree(project, candidate)
        policy = candidate / "otlp_retry.mpl"
        original = policy.read_text()
        replacement = original.replace("status == 429", "status == 400", 1)
        if replacement == original:
            raise RuntimeError("Seed retry mutation no longer applies")
        policy.write_text(replacement)
        bad = json.loads(run(meshc, "verify", candidate, "--json", succeeds=False))
        if not any(law["status"] == "falsified" for law in bad["laws"]):
            raise RuntimeError("Seeded bug was not falsified by a law")
        run(meshc, "test", candidate, "--json", succeeds=False, assertion_failure=True)
        policy.write_text(original)
        law = candidate / "laws/eligibility.law"
        law_source = law.read_text()
        law.unlink()
        deleted = json.loads(run(meshc, "verify", candidate, "--preserve", baseline, "--json",
                                 succeeds=False))
        if deleted["preservation"]["preserved"] is not False:
            raise RuntimeError("Deleted retry law was not rejected by preservation")
        # Even a newly self-consistent requirement must not replace the
        # trusted requirement silently.
        changed = law_source.replace("429 ->", "400 ->", 1)
        if changed == law_source:
            raise RuntimeError("Seed law-change mutation no longer applies")
        law.write_text(changed)
        policy.write_text(replacement)
        run(meshc, "verify", candidate, "--json")
        changed_report = json.loads(run(meshc, "verify", candidate, "--preserve", baseline,
                                        "--json", succeeds=False))
        if changed_report["preservation"]["preserved"] is not False:
            raise RuntimeError("Changed retry requirement was not rejected by preservation")
    print("Real Mesh retry negative controls passed.")


if __name__ == "__main__":
    main()
