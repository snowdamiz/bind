#!/usr/bin/env python3
"""Inventory and enforce Bind's Mesh laws using separate trusted/candidate trees."""

import argparse
import hashlib
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tomllib

NO_LAWS = "No laws found under the effective law roots"
EXCLUDED = {"vendor", "node_modules", "target"}

# One narrowly pinned migration: actual main before the gate was installed.
# This is a source-tree fingerprint, not a compiler requirement digest.
# Every archived path (including hidden paths) and every file's bytes are bound.
FIRST_INSTALL_BASE = "91948dfa1566154efb569f7fde8b931f16332f42"
FIRST_INSTALL_PIN = "f8050490b4c5729505fa6028deaa2dd2607fb789"
FIRST_INSTALL_ARCHIVE = "c6d766c2ddbc0743e1f1d2de701da633435dc4d2cbd8bfb93fffe9abeb198008"
FIRST_INSTALL_PACKAGE = "bind-health"
FIRST_INSTALL_PROJECT = Path("lib/health")
FIRST_INSTALL_MAP = {FIRST_INSTALL_PACKAGE: "0.json"}
FIRST_INSTALL_TARGET = {
    "package": FIRST_INSTALL_PACKAGE, "module": "Port", "function": "valid_port",
    "arity": 1, "signature": "(Int) -> Bool",
}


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


def file_sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def archive_fingerprint(root):
    """Hash the extracted git archive's paths, entry types and file contents."""
    entries = []

    def fail(exc):
        raise exc

    for directory, names, files in os.walk(root, onerror=fail):
        for name in names + files:
            path = Path(directory) / name
            if path.is_symlink() or not (path.is_dir() or path.is_file()):
                raise GateError(f"Unexpected entry in first-install archive: {path}")
            entries.append([path.relative_to(root).as_posix(),
                            "dir" if path.is_dir() else file_sha256(path)])
    return hashlib.sha256(json.dumps(sorted(entries), separators=(",", ":")).encode()).hexdigest()


def first_install_law(report):
    if (not isinstance(report, dict) or report.get("schema_version") != 1
            or report.get("law_roots") != ["laws"]
            or "preservation" not in report or report["preservation"] is not None
            or not isinstance(report.get("laws"), list) or len(report["laws"]) != 1):
        raise GateError("Unexpected first-install health law inventory or verdict")
    law = report["laws"][0]
    if (not isinstance(law, dict) or law.get("target") != FIRST_INSTALL_TARGET
            or law.get("access") != "public"
            or not isinstance(law.get("location"), dict) or law["location"].get("path") != "laws/port.law"
            or not isinstance(law.get("declaration"), dict) or law["declaration"].get("path") != "port.mpl"
            or not isinstance(law.get("requirement_digest"), str)
            or not re.fullmatch(r"[0-9a-f]{64}", law["requirement_digest"])):
        raise GateError("Unexpected first-install health requirement")
    return law


def first_install_inventory(root, baseline):
    entries = read_baseline(root, baseline)
    if entries != {name: baseline / filename for name, filename in FIRST_INSTALL_MAP.items()}:
        raise GateError("First-install baseline must cover exactly bind-health")
    path = entries[FIRST_INSTALL_PACKAGE]
    found = json.loads(path.read_text())
    first_install_law(found)
    return entries, found


def first_install_receipt(entries, found, verdict):
    listed = first_install_law(found)
    verified = first_install_law(verdict)
    if (verified.get("status") != "verified" or verified.get("backend") != "native"
            or verified.get("assurance") != "native_second_checker"
            or any(verified.get(key) != value for key, value in listed.items())):
        raise GateError("First-install base inventory and independent verdict do not match")
    return {
        "base_sha": FIRST_INSTALL_BASE,
        "compiler_pin": FIRST_INSTALL_PIN,
        "archive_fingerprint": FIRST_INSTALL_ARCHIVE,
        "inventory_sha256": file_sha256(entries[FIRST_INSTALL_PACKAGE]),
        "verdict": verdict,
    }


def bootstrap_inventory(root, meshc, output, base_sha, base_pin):
    """Construct the sole grandfathered baseline from the actual base compiler."""
    if base_sha != FIRST_INSTALL_BASE or base_pin != FIRST_INSTALL_PIN:
        raise GateError("Unrecognized first-install base commit or Mesh pin")
    if archive_fingerprint(root) != FIRST_INSTALL_ARCHIVE:
        raise GateError("First-install trusted archive does not match the reviewed source tree")
    if packages(root).get(FIRST_INSTALL_PACKAGE) != FIRST_INSTALL_PROJECT:
        raise GateError("First-install health project is missing or moved")
    version = command(meshc, "--version")
    if version.returncode or f"(git {FIRST_INSTALL_PIN})" not in version.stdout:
        raise GateError("First-install trusted compiler does not identify the reviewed pin")

    # Inventory EVERY discovered base package, with the usual fail-closed
    # no-laws diagnostic handling. Only the reviewed health requirement may exist.
    write_baseline(root, meshc, output)
    entries, found = first_install_inventory(root, output)
    verdict = checked_json(command(meshc, "verify", root / FIRST_INSTALL_PROJECT, "--json", "--verdict"))
    receipt = first_install_receipt(entries, found, verdict)
    (output / "first-install-receipt.json").write_text(json.dumps(receipt, sort_keys=True))


def read_first_install_baseline(root, baseline):
    protect_external(root, baseline)
    files = list(baseline.iterdir())
    if ({path.name for path in files} != {"packages.json", "0.json", "first-install-receipt.json"}
            or any(path.is_symlink() or not path.is_file() for path in files)):
        raise GateError("Missing or unexpected first-install baseline receipt files")
    entries, found = first_install_inventory(root, baseline)
    receipt = json.loads((baseline / "first-install-receipt.json").read_text())
    if (not isinstance(receipt, dict)
            or receipt != first_install_receipt(entries, found, receipt.get("verdict"))):
        raise GateError("First-install baseline does not match the trusted receipt")
    return entries


def check(root, meshc, baseline=None, law_change=False, proof_directory=None, first_install=False):
    if first_install:
        if baseline is None or law_change:
            raise GateError("First-install requires its trusted baseline, without law-change")
        trusted = read_first_install_baseline(root, baseline)
    else:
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
            run = command(meshc, "verify", project, "--json")
            if not is_no_laws(run):
                checked_json(run)
                raise GateError(f"{name}: inventory and verification disagree on absence of active laws")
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
    bootstrap = sub.add_parser("bootstrap-inventory")
    bootstrap.add_argument("--output", required=True, type=Path)
    bootstrap.add_argument("--base-sha", required=True)
    bootstrap.add_argument("--base-pin", required=True)
    run = sub.add_parser("check")
    run.add_argument("--baseline", type=Path)
    run.add_argument("--first-install", action="store_true")
    run.add_argument("--law-change", action="store_true")
    run.add_argument("--proof-directory", type=Path)
    args = parser.parse_args()
    try:
        root = args.root.resolve(strict=True)
        meshc = args.meshc.resolve(strict=True)
        if args.operation == "inventory":
            write_baseline(root, meshc, args.output.resolve())
        elif args.operation == "bootstrap-inventory":
            bootstrap_inventory(root, meshc, args.output.resolve(), args.base_sha, args.base_pin)
        else:
            check(root, meshc, args.baseline.resolve() if args.baseline else None,
                  args.law_change, args.proof_directory.resolve() if args.proof_directory else None,
                  args.first_install)
    except (GateError, OSError, ValueError, KeyError, TypeError) as exc:
        print(f"Mesh law gate: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
