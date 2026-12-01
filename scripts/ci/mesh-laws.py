#!/usr/bin/env python3
"""Inventory and enforce Bind's Mesh laws using separate trusted/candidate trees."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tomllib

NO_LAWS = "No laws found under the effective law roots"
EXCLUDED = {"vendor", "node_modules", "target"}


class GateError(Exception):
    pass


def packages(root):
    """Discover checked-in Bind packages, not dependency/build trees."""
    result = {}
    manifests = []
    for directory, names, files in os.walk(root):
        names[:] = sorted(name for name in names if not name.startswith(".") and name not in EXCLUDED)
        if "mesh.toml" in files:
            manifests.append(Path(directory) / "mesh.toml")
    for manifest in sorted(manifests):
        path = manifest.relative_to(root)
        if any(part.startswith(".") or part in EXCLUDED for part in path.parts):
            continue
        if manifest.is_symlink() or not manifest.resolve().is_relative_to(root):
            raise GateError(f"Package manifest escapes checkout: {path}")
        try:
            name = tomllib.loads(manifest.read_text())["package"]["name"]
        except (OSError, ValueError, KeyError, TypeError) as exc:
            raise GateError(f"Invalid package manifest {path}: {exc}") from exc
        if not isinstance(name, str) or not name:
            raise GateError(f"Invalid package name in {path}")
        if name in result:
            raise GateError(f"Duplicate package name {name}: {path} and {result[name]}")
        result[name] = path.parent
    if not result:
        raise GateError(f"No Mesh packages found in {root}")
    return result


def command(meshc, *args):
    print(f"+ {meshc} {' '.join(map(str, args))}", flush=True)
    try:
        return subprocess.run([meshc, *map(str, args)], capture_output=True, text=True, check=False)
    except OSError as exc:
        raise GateError(f"Could not execute Mesh compiler: {exc}") from exc


def checked_json(run, allow_preservation_failure=False):
    if run.stderr:
        print(run.stderr, file=sys.stderr, end="")
    if run.stdout:
        print(run.stdout, end="")
    if run.returncode and not (allow_preservation_failure and is_preservation_only_failure(run)):
        raise GateError(f"Mesh compiler exited {run.returncode}")
    try:
        value = json.loads(run.stdout)
    except ValueError as exc:
        raise GateError("Mesh compiler did not return JSON") from exc
    if not isinstance(value, dict):
        raise GateError("Mesh compiler did not return a JSON object")
    return value


def is_preservation_only_failure(run):
    if run.returncode != 1:
        return False
    try:
        diagnostics = [json.loads(line) for line in run.stderr.splitlines() if line.strip()]
    except ValueError:
        return False
    if not all(isinstance(item, dict) for item in diagnostics):
        return False
    errors = [item for item in diagnostics if item.get("severity") == "error"]
    return len(errors) == 1 and errors[0].get("code") == "V0002" and (
        errors[0].get("message") == "Law preservation failed"
    )


def is_no_laws(run):
    # Current meshc exits V0002 for an empty inventory. Only accept the exact
    # invocation-level diagnostic, never a compiler error or an unverified law.
    if run.returncode != 1 or run.stdout.strip():
        return False
    try:
        diagnostics = [json.loads(line) for line in run.stderr.splitlines() if line.strip()]
    except ValueError:
        return False
    return len(diagnostics) == 1 and isinstance(diagnostics[0], dict) and (
        diagnostics[0].get("code") == "V0002"
        and diagnostics[0].get("message") == NO_LAWS
        and diagnostics[0].get("severity") == "error"
    )


def inventory(meshc, project):
    run = command(meshc, "verify", project, "--list", "--json")
    if is_no_laws(run):
        return None
    result = checked_json(run)
    if result.get("schema_version") != 1 or not isinstance(result.get("laws"), list):
        raise GateError(f"Invalid law inventory for {project}")
    if not result["laws"]:
        raise GateError(f"Unexpected successful empty law inventory for {project}")
    return result


def protect_external(root, output):
    if output == root or output.is_relative_to(root) or root.is_relative_to(output):
        raise GateError("Baseline must be outside the checkout")


def write_baseline(root, meshc, output):
    protect_external(root, output)
    if output.exists():
        raise GateError(f"Refusing to overwrite baseline directory {output}")
    output.mkdir(parents=True)
    entries = {}
    for index, (name, path) in enumerate(packages(root).items()):
        found = inventory(meshc, root / path)
        if found is not None:
            filename = f"{index}.json"
            (output / filename).write_text(json.dumps(found))
            entries[name] = filename
    (output / "packages.json").write_text(json.dumps(entries, sort_keys=True))


def read_baseline(root, baseline):
    protect_external(root, baseline)
    value = json.loads((baseline / "packages.json").read_text())
    if not isinstance(value, dict):
        raise GateError("Invalid trusted baseline map")
    entries = {}
    for name, filename in value.items():
        if not isinstance(name, str) or not isinstance(filename, str) or Path(filename).name != filename:
            raise GateError("Invalid trusted baseline entry")
        path = baseline / filename
        content = json.loads(path.read_text())
        if not isinstance(content, dict) or content.get("schema_version") != 1 or not content.get("laws"):
            raise GateError(f"Invalid trusted baseline inventory: {filename}")
        entries[name] = path
    return entries


def check(root, meshc, baseline=None, law_change=False, proof_directory=None):
    trusted = read_baseline(root, baseline) if baseline else {}
    found = packages(root)
    removed = sorted(trusted.keys() - found.keys())
    if removed:
        raise GateError(f"Packages with trusted laws were removed: {', '.join(removed)}")

    for index, (name, relative) in enumerate(found.items()):
        project = root / relative
        current = inventory(meshc, project)
        old = trusted.get(name)
        # A deleted law or hidden root must still go through --preserve.
        if current is None and old is None:
            print(f"{name}: no active laws")
            continue
        args = ["verify", project, "--json"]
        if old:
            args.extend(["--preserve", old])
        if proof_directory:
            output = proof_directory / str(index)
            output.mkdir(parents=True, exist_ok=False)
            args.extend(["--verdict", "--emit-proof", output])
        report = checked_json(command(meshc, *args), allow_preservation_failure=bool(old and law_change))
        laws = report.get("laws")
        if not isinstance(laws, list) or not laws or any(law.get("status") != "verified" for law in laws):
            raise GateError(f"{name}: a law is missing or unverified")
        if len(laws) != len(current["laws"] if current else []):
            raise GateError(f"{name}: inventory and verification law counts differ")
        if old:
            preservation = report.get("preservation") or {}
            if preservation.get("preserved") is not True:
                changes = preservation.get("changes")
                if not (law_change and isinstance(changes, list) and changes and
                        all(isinstance(item, dict) and item.get("change") == "changed" for item in changes)):
                    raise GateError(f"{name}: trusted law requirements were not preserved")
                print(f"law-change: {len(changes)} changed requirement(s) in {name}")
        if proof_directory:
            artifacts = sorted(output.glob("*.mesh-proof.json"))
            if not artifacts:
                raise GateError(f"{name}: compiler did not emit any proof artifacts")
            for artifact in artifacts:
                replay = checked_json(command(meshc, "replay", artifact, "--project", project, "--verdict", "--json"))
                if (replay.get("status") != "verified" or replay.get("project_match") != "matched"
                        or replay.get("independent_verdict") is not True):
                    raise GateError(f"{name}: artifact replay did not match a verified project: {artifact}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", required=True, type=Path)
    parser.add_argument("--meshc", required=True, type=Path)
    sub = parser.add_subparsers(dest="operation", required=True)
    baseline = sub.add_parser("inventory")
    baseline.add_argument("--output", required=True, type=Path)
    run = sub.add_parser("check")
    run.add_argument("--baseline", type=Path)
    run.add_argument("--law-change", action="store_true")
    run.add_argument("--proof-directory", type=Path)
    args = parser.parse_args()
    try:
        root = args.root.resolve(strict=True)
        meshc = args.meshc.resolve(strict=True)
        if args.operation == "inventory":
            write_baseline(root, meshc, args.output.resolve())
        else:
            check(root, meshc, args.baseline.resolve() if args.baseline else None,
                  args.law_change, args.proof_directory.resolve() if args.proof_directory else None)
    except (GateError, OSError, ValueError, KeyError, TypeError) as exc:
        print(f"Mesh law gate: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
