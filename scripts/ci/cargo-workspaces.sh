#!/usr/bin/env bash
# T0.1.7: discover the locked Cargo graphs of the D21 Mesh source, not Bind crates.
# A vendored path dependency can have no lock of its own: its actual resolution
# in a locked graph is the authority, not the directory or the package name.
set -euo pipefail

ROOT=.
MODE=roots
while [ $# -gt 0 ]; do
  case "$1" in
    --root) ROOT="${2:?--root requires a directory argument}"; shift 2 ;;
    --roots) MODE=roots; shift ;;
    --lockfiles) MODE=lockfiles; shift ;;
    -h|--help)
      echo 'Usage: scripts/ci/cargo-workspaces.sh [--root DIR] [--roots | --lockfiles]'
      echo 'Requires Python 3 and Cargo (CARGO_BIN optionally selects the binary).'
      exit 0 ;;
    *) echo "ERROR [cargo-workspaces]: unknown argument: $1" >&2; exit 2 ;;
  esac
done

python3 - "$ROOT" "$MODE" <<'PY'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys


def fail(message):
    raise SystemExit(f"FAIL [cargo-workspaces]: {message}")


def resolve_cargo():
    explicit = os.environ.get("CARGO_BIN")
    if explicit:
        candidate = Path(explicit).absolute()
        if not candidate.is_file() or not os.access(candidate, os.X_OK):
            fail(f"CARGO_BIN is not executable: {explicit}")
        return str(candidate)
    candidate = shutil.which("cargo") or str(Path.home() / ".cargo/bin/cargo")
    if not Path(candidate).is_file() or not os.access(candidate, os.X_OK):
        fail("cargo binary was not found; install Cargo or set CARGO_BIN")
    return str(Path(candidate).absolute())


def walk_error(error):
    raise error


def main():
    root = Path(sys.argv[1]).resolve(strict=True)
    mesh = root / "vendor/mesh"
    if not mesh.is_dir() or mesh.resolve() != mesh:
        fail(f"missing or non-canonical Mesh checkout at {mesh}")
    manifests, locks = set(), set()
    for directory, dirs, files in os.walk(mesh, onerror=walk_error):
        dirs[:] = sorted(set(dirs) - {".git", "target", "node_modules"})
        for name in dirs:
            if (Path(directory) / name).is_symlink():
                fail(f"unexpected symlinked Mesh directory: {Path(directory) / name}")
        for name in ("Cargo.toml", "Cargo.lock"):
            if name not in files:
                continue
            path = Path(directory) / name
            if not path.is_file() or path.is_symlink() or any(c in str(path) for c in "\r\n"):
                fail(f"invalid Cargo input path: {path!r}")
            (manifests if name == "Cargo.toml" else locks).add(path)

    if mesh / "Cargo.toml" not in manifests or mesh / "Cargo.lock" not in locks:
        fail(f"Mesh root Cargo.toml and Cargo.lock are required at {mesh}")

    cargo = resolve_cargo()
    covered = set()
    roots = []
    # Inspect every existing lock independently (including fuzz, registry and
    # tool benchmarks). Never generate or update a lock to satisfy this gate.
    for lock in sorted(locks):
        manifest = lock.with_name("Cargo.toml")
        if manifest not in manifests:
            fail(f"orphan Cargo.lock: {lock}")
        print(f"INFO [cargo-workspaces]: resolving locked graph {manifest}", file=sys.stderr)
        result = subprocess.run(
            [cargo, "metadata", "--locked", "--all-features", "--format-version", "1",
             "--manifest-path", str(manifest)],
            cwd=manifest.parent, stdout=subprocess.PIPE, text=True, check=True,
        )
        graph = json.loads(result.stdout)
        workspace_root = Path(graph["workspace_root"]).resolve(strict=True)
        if workspace_root != manifest.parent:
            fail(f"{lock} is not the lock of its Cargo workspace ({workspace_root})")
        # The virtual root may itself have no package. Include it explicitly.
        covered.add(manifest)
        nodes = {node["id"] for node in graph["resolve"]["nodes"]}
        if not nodes or not set(graph["workspace_members"]).issubset(nodes):
            fail(f"incomplete Cargo resolve graph for {manifest}")
        for package in graph["packages"]:
            if package["id"] not in nodes or package["source"] is not None:
                continue
            # Check the actual resolved manifest path, not name/version alone:
            # registry crates with the same name cannot cover vendored crates.
            local = Path(package["manifest_path"]).resolve(strict=True)
            if local not in manifests:
                fail(f"resolved local package is outside the Mesh manifest inventory: {local}")
            covered.add(local)
        roots.append(manifest)

    uncovered = manifests - covered
    if uncovered:
        for manifest in sorted(uncovered):
            print(f"FAIL [cargo-workspaces]: not resolved by any locked Mesh graph: {manifest}", file=sys.stderr)
        fail("every Mesh manifest must belong to or be a dependency in a locked Cargo graph")

    # Emit only after all graphs and path dependencies have been checked; callers
    # must check the exit status before consuming this list.
    for manifest in roots:
        print(manifest if sys.argv[2] == "roots" else manifest.with_name("Cargo.lock"))


try:
    main()
except (OSError, subprocess.CalledProcessError, ValueError, KeyError, TypeError) as error:
    fail(str(error))
PY
