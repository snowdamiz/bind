#!/usr/bin/env python3
"""Qualify executable laws-pending obligations on the exact candidate Mesh pin.

Run on the hosted candidate checkout with its already validated toolchain.
Read HEAD's blobs, not the index or working files. Each file gets its own
disposable project tree; only there is the configured law root changed.
Receipts (JSON lines on stdout) retain the compiler's actual stdout/stderr,
including failed runs. A README is an obligation, not a verifier verdict.
"""

import argparse
import base64
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib


class GateError(Exception):
    pass


PENDING = "laws-pending"
PIN_PATH = Path("vendor/mesh")
SHA = re.compile(r"[0-9a-f]{40}")
DIGEST = re.compile(r"[0-9a-f]{64}")


def emit(record):
    print(json.dumps(record, sort_keys=True), flush=True)


def git(root, *args):
    # Read-only object access: no checkout, filters, export-ignore, or
    # export-subst. Disable replace refs so the reported SHA identifies the
    # actual tree being examined.
    result = subprocess.run(
        ["git", "--no-replace-objects", "-C", str(root), *args],
        capture_output=True, check=False,
    )
    if result.returncode:
        raise GateError(f"git {' '.join(args)} failed: {result.stderr.decode(errors='replace')}")
    return result.stdout


def relative_path(name):
    parts = name.split("/")
    if ("\\" in name or ":" in name or
            any(part in ("", ".", "..") or part.lower() == ".git" for part in parts)):
        raise GateError(f"Unsafe committed path: {name!r}")
    return Path(*parts)


def snapshot(root, destination):
    """Materialize regular committed blobs, never follow checkout symlinks."""
    checkout = Path(git(root, "rev-parse", "--show-toplevel").decode().strip()).resolve()
    if root != checkout:
        raise GateError("--root must be the candidate checkout root")
    commit = git(root, "rev-parse", "HEAD^{commit}").decode().strip()
    if not SHA.fullmatch(commit):
        raise GateError("Invalid candidate commit SHA")
    pin = None
    entries = []
    for row in git(root, "ls-tree", "-r", "-z", "--full-tree", commit).split(b"\0"):
        if not row:
            continue
        header, name = row.split(b"\t", 1)
        mode, kind, oid = header.decode("ascii").split()
        path = relative_path(name.decode("utf-8"))
        if not SHA.fullmatch(oid):
            raise GateError(f"Invalid object ID for {path}")
        if path == PIN_PATH and (mode, kind) == ("160000", "commit"):
            pin = oid
            continue  # Only the external compiler artifact uses this gitlink.
        if (mode, kind) not in (("100644", "blob"), ("100755", "blob")):
            raise GateError(f"Not a regular committed project file: {path} ({mode} {kind})")
        entries.append((path, oid))
    if pin is None:
        raise GateError(f"Missing committed Mesh gitlink {PIN_PATH}")
    destination.mkdir()
    for path, oid in entries:
        out = destination / path
        out.parent.mkdir(parents=True, exist_ok=True)
        # Exclusive creation also rejects colliding paths.
        with out.open("xb") as file:
            file.write(git(root, "cat-file", "blob", oid))
    return commit, pin, [path for path, _ in entries]


def compiler(meshc, cwd, *args):
    """Keep the process receipt verbatim, not a synthesized unsupported result."""
    argv = [str(meshc), *map(str, args)]
    run = subprocess.run(argv, cwd=cwd, capture_output=True, check=False)
    receipt = {"argv": argv, "cwd": str(cwd), "returncode": run.returncode}
    for field in ("stdout", "stderr"):
        raw = getattr(run, field)
        try:
            receipt[field] = raw.decode("utf-8")
        except UnicodeDecodeError:
            # Retain even malformed output, but never qualify from a lossy
            # decode. Base64 is used only for the invalid UTF-8 stream.
            receipt[field] = raw.decode("utf-8", errors="replace")
            receipt[field + "_bytes_base64"] = base64.b64encode(raw).decode("ascii")
            receipt["invalid_utf8"] = True
    return receipt


def select_manifest(manifest):
    """Change only law_roots in a copied canonical Bind manifest.

    tomllib has no writer. Limit the textual edit to a single assignment
    and compare the parsed manifest before/after; unfamiliar layouts fail
    closed rather than silently modifying dependencies or package metadata.
    """
    original = manifest.read_text(encoding="utf-8")
    data = tomllib.loads(original)
    if data.get("verify") != {"law_roots": ["laws"]}:
        raise GateError("Pending package must configure [verify].law_roots = [\"laws\"]")
    package = data.get("package")
    name = package.get("name") if isinstance(package, dict) else None
    if not isinstance(name, str) or not name:
        raise GateError("Missing package name")
    edited, count = re.subn(
        r"(?m)^[ \t]*law_roots[ \t]*=[ \t]*\[[^\]]*\][ \t]*(?:#[^\r\n]*)?$",
        'law_roots = ["laws-pending"]', original,
    )
    data["verify"]["law_roots"] = [PENDING]
    if count != 1 or tomllib.loads(edited) != data:
        raise GateError("Unsupported manifest layout for isolated law root selection")
    manifest.write_text(edited, encoding="utf-8")
    return name


def check_dependencies(tree, project, seen=None):
    """Keep the verifier's relative package inputs inside the committed copy."""
    if seen is None:
        seen = set()
    if project in seen:
        return
    seen.add(project)
    manifest = project / "mesh.toml"
    dependencies = tomllib.loads(manifest.read_text(encoding="utf-8")).get("dependencies", {})
    if not isinstance(dependencies, dict):
        raise GateError(f"Invalid dependencies table in {manifest.relative_to(tree)}")
    for name, spec in dependencies.items():
        if not isinstance(spec, dict) or set(spec) != {"path"} or not isinstance(spec["path"], str):
            raise GateError(f"Dependency {name} is not a committed relative path dependency")
        path = Path(spec["path"])
        resolved = (project / path).resolve()
        if path.is_absolute() or not resolved.is_relative_to(tree):
            raise GateError(f"Dependency {name} escapes the committed project tree")
        if not (resolved / "mesh.toml").is_file():
            raise GateError(f"Dependency {name} is missing from the committed project tree")
        check_dependencies(tree, resolved, seen)


def isolate(tree, file):
    """Select the one file at its original package-relative location."""
    index = file.parts.index(PENDING)
    project = tree.joinpath(*file.parts[:index])
    root = project / PENDING
    if file.parts.count(PENDING) != 1:
        raise GateError("Nested pending roots are unsupported")
    law = tree / file
    if not (project / "mesh.toml").is_file():
        raise GateError("Pending law has no owning package manifest")
    for parent in law.parents:
        if parent == project:
            break
        if (parent / "mesh.toml").exists():
            raise GateError("Pending law is inside a nested package")
    check_dependencies(tree, project)
    name = select_manifest(project / "mesh.toml")
    for other in root.rglob("*.law"):
        if other.is_file() and other != law:
            other.unlink()
    return project, name, law.relative_to(project).as_posix()


def json_object(raw):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise GateError(f"Duplicate JSON key: {key}")
            result[key] = value
        return result

    def invalid(value):
        raise GateError(f"Invalid JSON constant: {value}")

    try:
        data = json.loads(raw, object_pairs_hook=unique, parse_constant=invalid)
    except ValueError as exc:
        raise GateError("Invalid or missing compiler JSON report/diagnostic") from exc
    if not isinstance(data, dict):
        raise GateError("Expected compiler JSON object")
    return data


def errors(receipt):
    if receipt.get("invalid_utf8"):
        raise GateError("Compiler output is not valid UTF-8")
    result = []
    for line in receipt["stderr"].split("\n"):
        if not line.strip():
            continue
        diagnostic = json_object(line)
        if (diagnostic.get("severity") not in ("error", "warning") or
                not isinstance(diagnostic.get("code"), str) or
                not isinstance(diagnostic.get("message"), str)):
            raise GateError("Invalid compiler diagnostic")
        if diagnostic["severity"] == "error":
            result.append(diagnostic)
    return result


def location(value):
    if (not isinstance(value, dict) or not isinstance(value.get("path"), str) or
            not value["path"] or
            any(type(value.get(key)) is not int for key in ("line", "column", "start", "end")) or
            value["line"] < 1 or value["column"] < 1 or
            not 0 <= value["start"] < value["end"]):
        raise GateError("Invalid or missing law source location")
    return value


def law_entries(receipt, name, relative, size, *, inventory):
    if receipt.get("invalid_utf8"):
        raise GateError("Compiler output is not valid UTF-8")
    report = json_object(receipt["stdout"])
    if type(report.get("schema_version")) is not int or report["schema_version"] != 1:
        raise GateError("Unsupported law report schema")
    if report.get("law_roots") != [PENDING]:
        raise GateError("Missing or unexpected effective law roots")
    if report.get("preservation") is not None:
        raise GateError("Unexpected preservation report in pending qualification")
    laws = report.get("laws")
    if not isinstance(laws, list) or not laws:
        raise GateError("Missing pending law targets")
    entries = {}
    for law in laws:
        if not isinstance(law, dict):
            raise GateError("Invalid law report entry")
        target = law.get("target")
        if (not isinstance(target, dict) or target.get("package") != name or
                any(not isinstance(target.get(key), str) or not target[key]
                    for key in ("package", "module", "function", "signature")) or
                type(target.get("arity")) is not int or target["arity"] < 0):
            raise GateError("Invalid or missing pending law target")
        key = (target["package"], target["module"], target["function"], target["arity"])
        if key in entries:
            raise GateError(f"Duplicate pending law target: {key}")
        at = location(law.get("location"))
        if at["path"] != relative or at["end"] > size:
            raise GateError(f"Target {key} does not belong to the selected pending file")
        location(law.get("declaration"))
        if (not isinstance(law.get("requirement_digest"), str) or
                not DIGEST.fullmatch(law["requirement_digest"]) or
                law.get("access") not in ("public", "private", "theorem")):
            raise GateError(f"Invalid requirement identity for {key}")
        if inventory and "status" in law:
            raise GateError("Inventory unexpectedly contains verdicts")
        entries[key] = law
    return entries


def target_display(target):
    # The pinned meshc Target::fmt, used by verdict_diagnostic in verify.rs.
    return (f'{target["package"]}::{target["module"]}.{target["function"]}/'
            f'{target["arity"]} {target["signature"]}')


def unsupported_diagnostic(law, diagnostic, project):
    """Pinned verify.rs skips failure_code in its report. The V0003 code
    must come from the error diagnostic for this very target and reason.
    Its primary span is the law, or the unsupported expression inside it.

    Wire contract checked against upstream f8050490b4c5729505fa6028deaa2dd2607fb789
    (compiler/meshc/src/verify.rs and compiler/mesh-diagnostics/src/render/json.rs).
    """
    reason = law.get("reason")
    if not isinstance(reason, str) or not reason.strip():
        return False
    # Older pins report explicit proof holes as V0003 in both native
    # calculi, with a declaration/location prefix on the same reason.
    # A written `goal` is unfinished evidence, not an unsupported model.
    if "open Mesh proof goal" in reason:
        return False
    expected = f'Law for `{target_display(law["target"])}` did not verify: {reason}'
    if (diagnostic.get("code") != "V0003" or diagnostic.get("name") != "law-unsupported" or
            diagnostic.get("message") != expected):
        return False
    primary = law["location"]
    if "unsupported_at" in law:
        at = location(law["unsupported_at"])
        if at["path"] == primary["path"]:
            primary = at
    path = str(project / primary["path"])
    spans = diagnostic.get("spans")
    return (diagnostic.get("file") == path and isinstance(spans, list) and bool(spans) and
            isinstance(spans[0], dict) and spans[0].get("file") == path and
            spans[0].get("start") == primary["start"] and spans[0].get("end") == primary["end"])


def verdicts(receipt, inventory, report, project):
    if inventory.keys() != report.keys():
        raise GateError("Inventory and verification target sets differ")
    diagnostics = errors(receipt)
    problems = []
    # verify.rs checks one logic program as a batch and copies its failure
    # to every theorem report/diagnostic. Distinct target names and matching
    # spans do not establish which theorem actually needs model support.
    if sum(law["access"] == "theorem" for law in inventory.values()) > 1:
        problems.append("Ambiguous named theorem batch: keep at most one theorem per pending file")
    for key, law in report.items():
        target = target_display(law["target"])
        original = inventory[key]
        if any(law.get(field) != original.get(field) for field in
               ("target", "access", "requirement_digest", "location", "declaration", "proof_location")):
            problems.append(f"{target}: inventory and verification requirement identities differ")
            continue
        status = law.get("status")
        if status == "verified":
            problems.append(f"{target}: verified; promote to laws/")
        elif status == "falsified":
            problems.append(f"{target}: falsified; investigate, do not keep pending")
        elif status == "unverified":
            matches = [i for i, diag in enumerate(diagnostics)
                       if unsupported_diagnostic(law, diag, project)]
            if len(matches) != 1:
                problems.append(f"{target}: no unique target-specific V0003 LawUnsupported diagnostic")
            else:
                diagnostics.pop(matches[0])
        else:
            problems.append(f"{target}: missing or unexpected verification status")
    if diagnostics:
        problems.append("Unexpected or unmatched compiler errors: " +
                        ", ".join(diag["code"] for diag in diagnostics))
    # Exactly 1 is the upstream exit for reported unsupported verdicts.
    if receipt["returncode"] != 1:
        problems.append(f"Expected unsupported exit 1, got {receipt['returncode']}")
    return problems


def qualify(tree, file, meshc, context):
    source = (tree / file).read_bytes()
    record = dict(context, event="pending-law", file=file.as_posix(),
                  source_sha256=hashlib.sha256(source).hexdigest())
    try:
        project, name, relative = isolate(tree, file)
        listing = compiler(meshc, project, "verify", project, "--list", "--json")
        record["inventory_receipt"] = listing
        if listing["returncode"] != 0 or errors(listing):
            raise GateError("Pending law inventory failed")
        inventory = law_entries(listing, name, relative, len(source), inventory=True)
        record["targets"] = [law["target"] for law in inventory.values()]
        checking = compiler(meshc, project, "verify", project, "--json")
        record["verification_receipt"] = checking
        report = law_entries(checking, name, relative, len(source), inventory=False)
        record["errors"] = verdicts(checking, inventory, report, project)
    except (GateError, OSError, ValueError, TypeError, KeyError) as exc:
        record["errors"] = [str(exc)]
    record["result"] = "failed" if record["errors"] else "qualified-unsupported"
    emit(record)
    return not record["errors"]


def check(root, meshc):
    scratch_parent = Path(tempfile.gettempdir()).resolve()
    if scratch_parent.is_relative_to(root):
        raise GateError("Temporary directory must be outside the candidate checkout")
    with tempfile.TemporaryDirectory(prefix="bind-pending-laws-", dir=scratch_parent) as tmp:
        scratch = Path(tmp)
        committed = scratch / "committed"
        commit, pin, paths = snapshot(root, committed)
        context = {"candidate_commit": commit, "mesh_pin": pin}
        files = [path for path in paths if PENDING in path.parts[:-1]]
        laws = [path for path in files if path.suffix == ".law"]
        for path in files:
            if path.suffix != ".law":
                emit(dict(context, event="pending-document", file=path.as_posix(),
                          result="not-executable; no checker verdict"))
        if not laws:
            emit(dict(context, event="summary", result="no executable pending laws"))
            return True
        version = compiler(meshc, scratch, "--version")
        emit(dict(context, event="compiler-version", receipt=version))
        if (version["returncode"] != 0 or version.get("invalid_utf8") or version["stderr"].strip() or
                not version["stdout"].strip().endswith(f"(git {pin})")):
            raise GateError("Compiler version does not identify the candidate Mesh pin")
        context["compiler_version"] = version["stdout"].strip()
        passed = True
        for index, file in enumerate(laws):
            # Never reuse a modified manifest or compiler-generated files.
            tree = scratch / f"file-{index}"
            shutil.copytree(committed, tree)
            try:
                passed = qualify(tree, file, meshc, context) and passed
            finally:
                shutil.rmtree(tree)
        emit(dict(context, event="summary", executable_files=len(laws),
                  result="qualified-unsupported" if passed else "failed"))
        return passed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", required=True, type=Path)
    parser.add_argument("--meshc", required=True, type=Path)
    args = parser.parse_args()
    try:
        return 0 if check(args.root.resolve(strict=True), args.meshc.resolve(strict=True)) else 1
    except (GateError, OSError, ValueError, TypeError, KeyError) as exc:
        emit({"event": "gate-error", "result": "failed", "error": str(exc)})
        return 1


if __name__ == "__main__":
    sys.exit(main())
