"""Bind's explicit, verified checkout boundary for the public differential core."""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from types import ModuleType
from typing import Sequence

PIN_PATH = Path(__file__).resolve().with_name("public-pin.json")
CORE = ("canonical", "constructed", "generator", "comparer")
TREES = ("spec/differential", "spec/vectors", "runtime-ts")
CHECKOUT_ENV = "BIND_OSS_CHECKOUT"
SHA = re.compile(r"[0-9a-f]{40}")


class PublicCheckoutError(ValueError):
    pass


def read_pin() -> dict:
    pin = json.loads(PIN_PATH.read_text(encoding="utf-8"))
    if (not isinstance(pin, dict)
            or set(pin) != {"publication_ready", "revision", "trees", "core_blobs"}
            or type(pin["publication_ready"]) is not bool
            or not isinstance(pin["trees"], dict) or not isinstance(pin["core_blobs"], dict)
            or set(pin["trees"]) != set(TREES)
            or set(pin["core_blobs"]) != set(CORE)
            or not all(isinstance(value, str) and SHA.fullmatch(value)
                       for value in [pin["revision"], *pin["trees"].values(),
                                     *pin["core_blobs"].values()])):
        raise PublicCheckoutError(f"invalid public pin: {PIN_PATH}")
    return pin


def _git(root: Path, *args: str) -> str:
    try:
        return subprocess.check_output(
            ["git", "-C", str(root), *args], text=True, stderr=subprocess.PIPE,
            env=dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_NO_REPLACE_OBJECTS="1"),
        ).strip()
    except (OSError, subprocess.CalledProcessError) as exc:
        raise PublicCheckoutError(f"{root}: git {' '.join(args)} failed: {exc}") from exc


def _absolute(raw: str | Path) -> Path:
    path = Path(raw)
    if not path.is_absolute():
        raise PublicCheckoutError(f"expected an absolute public checkout path: {path}")
    try:
        return path.resolve(strict=True)
    except OSError as exc:
        raise PublicCheckoutError(f"public checkout path does not exist: {path}") from exc


def _checkout_root(explicit: Path | None = None) -> Path:
    configured = os.environ.get(CHECKOUT_ENV)
    if explicit is None:
        if not configured:
            raise PublicCheckoutError(f"set {CHECKOUT_ENV} to the absolute pinned Bind-OSS checkout root")
        return _absolute(configured)
    root = _absolute(explicit)
    if configured and _absolute(configured) != root:
        raise PublicCheckoutError(f"{CHECKOUT_ENV} disagrees with the checkout containing the suites")
    return root


def _blob(data: bytes) -> str:
    return hashlib.sha1(f"blob {len(data)}\0".encode("ascii") + data).hexdigest()


def _verified_file(root: Path, relative: str, wanted: str) -> tuple[Path, bytes]:
    path = root / relative
    try:
        if path.resolve(strict=True) != path or not path.is_file():
            raise PublicCheckoutError(f"not a regular file in the pinned checkout: {path}")
        data = path.read_bytes()
    except OSError as exc:
        raise PublicCheckoutError(f"missing pinned source: {path}") from exc
    if _blob(data) != wanted:
        raise PublicCheckoutError(f"pinned blob mismatch: {path}")
    return path, data


def verify_checkout(explicit: Path | None = None) -> tuple[Path, dict, dict[str, tuple[Path, bytes]]]:
    root = _checkout_root(explicit)
    pin = read_pin()
    if Path(_git(root, "rev-parse", "--show-toplevel")).resolve() != root:
        raise PublicCheckoutError(f"not the public checkout root: {root}")
    if _git(root, "rev-parse", "HEAD") != pin["revision"]:
        raise PublicCheckoutError(f"public checkout HEAD does not match {pin['revision']}: {root}")
    for name, wanted in pin["trees"].items():
        if _git(root, "rev-parse", f"HEAD:{name}") != wanted:
            raise PublicCheckoutError(f"public tree mismatch: {name}")
    sources = {}
    for name in CORE:
        relative = f"spec/differential/{name}.py"
        wanted = pin["core_blobs"][name]
        if _git(root, "rev-parse", f"HEAD:{relative}") != wanted:
            raise PublicCheckoutError(f"public core identity mismatch: {relative}")
        sources[name] = _verified_file(root, relative, wanted)
    return root, pin, sources


_loaded: tuple[Path, dict[str, ModuleType]] | None = None


def load_public_core() -> None:
    """Execute precisely the verified source bytes, never a PYTHONPATH/pyc copy."""
    global _loaded
    root, _, sources = verify_checkout()
    if _loaded is not None:
        previous, modules = _loaded
        if previous != root or any(sys.modules.get(name) is not module for name, module in modules.items()):
            raise PublicCheckoutError("public differential module identity changed within this process")
        return
    for name in CORE:
        if name in sys.modules:
            raise PublicCheckoutError(f"ambiguous preloaded public core module: {name}")
    modules = {}
    try:
        for name, (path, data) in sources.items():
            spec = importlib.util.spec_from_file_location(name, path)
            if spec is None:
                raise PublicCheckoutError(f"cannot construct public module: {path}")
            module = importlib.util.module_from_spec(spec)
            sys.modules[name] = modules[name] = module
            exec(compile(data, str(path), "exec"), module.__dict__)
    except BaseException:
        for name in modules:
            sys.modules.pop(name, None)
        raise
    _loaded = root, modules


def verify_suite_paths(paths: Sequence[str | Path], *, root: Path | None = None) -> list[Path]:
    """Require all selected golden files to be exact blobs of this same checkout."""
    root, _, _ = verify_checkout(root)
    directory = root / "spec/vectors/suites"
    listing = _git(root, "ls-tree", "-r", "HEAD", "--", "spec/vectors/suites")
    tracked = {}
    for line in listing.splitlines():
        entry, relative = line.split("\t", 1)
        mode, kind, blob = entry.split()
        path = root / relative
        if path.parent == directory and path.suffix == ".json":
            if mode != "100644" or kind != "blob":
                raise PublicCheckoutError(f"invalid pinned golden suite entry: {relative}")
            tracked[path] = blob
    if not tracked:
        raise PublicCheckoutError("pinned public tree contains no golden suites")
    selected = []
    for raw in paths:
        path = _absolute(raw)
        if path == directory:
            if set(path.glob("*.json")) != set(tracked):
                raise PublicCheckoutError(f"golden suite directory differs from pinned inventory: {path}")
            selected.extend(sorted(tracked))
        elif path in tracked:
            selected.append(path)
        else:
            raise PublicCheckoutError(f"golden suite not in the pinned public checkout: {path}")
    if not selected:
        raise PublicCheckoutError("no pinned golden suites selected")
    for path in selected:
        _verified_file(root, str(path.relative_to(root)), tracked[path])
    return selected


def root_from_suites(raw: str | Path) -> Path:
    path = _absolute(raw)
    if path.name != "suites" or path.parent.name != "vectors" or path.parent.parent.name != "spec":
        raise PublicCheckoutError(f"expected the public spec/vectors/suites directory: {path}")
    root = path.parents[2]
    verify_suite_paths([path], root=root)
    return root


def verify_runtime_source() -> None:
    """Before packing TS, check actual tracked runtime source bytes against the pin."""
    root, _, _ = verify_checkout()
    listing = _git(root, "ls-tree", "-r", "HEAD", "--", "runtime-ts")
    expected_src = set()
    for line in listing.splitlines():
        entry, relative = line.split("\t", 1)
        mode, kind, blob = entry.split()
        if mode not in ("100644", "100755") or kind != "blob":
            raise PublicCheckoutError(f"invalid pinned runtime entry: {relative}")
        path, _ = _verified_file(root, relative, blob)
        if relative.startswith("runtime-ts/src/"):
            expected_src.add(path)
    # Even an ignored file or symlink cannot silently enter src/**/*.ts.
    actual_src = {path for path in (root / "runtime-ts/src").rglob("*")
                  if path.is_file() or path.is_symlink()}
    if actual_src != expected_src:
        raise PublicCheckoutError(f"runtime-ts has missing or untracked source in src: {root}")
    # Extra/staged source files must not silently enter a glob-based build.
    # Git-ignored generated dist/node_modules are outside the source tree.
    if _git(root, "status", "--porcelain", "--untracked-files=all", "--", "runtime-ts"):
        raise PublicCheckoutError(f"runtime-ts has staged, modified or untracked source: {root}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--ci-ref", action="store_true", help="print the approved public checkout revision")
    group.add_argument("--suite-root", type=Path, help="verify suite tree and print containing checkout root")
    group.add_argument("--runtime-source", action="store_true", help="verify checked-out TS source before packing")
    args = parser.parse_args()
    try:
        if args.ci_ref:
            pin = read_pin()
            if not pin["publication_ready"]:
                raise PublicCheckoutError("unpublished staging pin; replace with reviewed landed public commit/trees/blobs")
            print(pin["revision"])
        elif args.suite_root:
            print(root_from_suites(args.suite_root))
        else:
            verify_runtime_source()
        return 0
    except (OSError, ValueError) as exc:
        print(f"public differential checkout: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
