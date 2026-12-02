"""Build/package immutable, hash-bound releases, never infer provenance from filenames."""
from __future__ import annotations

import hashlib
import io
import json
import os
import shutil
import subprocess
import tarfile
import tempfile
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

from .contract import SERVICES, TARGET, SHA, digest, json_load, manifest_identity, release_id


def utc_now_iso():
    return datetime.now(timezone.utc).isoformat()


def sha256_file(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def source_identity(repo):
    def git(*args):
        return subprocess.check_output(["git", "-C", str(repo), *args], text=True).strip()
    if Path(git("rev-parse", "--show-toplevel")).resolve() != repo.resolve():
        raise ValueError("Build source must be a Bind repository root")
    sha = digest(git("rev-parse", "--verify", "HEAD"), SHA)
    tree = git("ls-tree", "HEAD", "--", "vendor/mesh")
    mode, kind, pin, name = tree.split()
    if (mode, kind, name) != ("160000", "commit", "vendor/mesh"):
        raise ValueError("HEAD has no Mesh gitlink")
    return sha, digest(pin, SHA), bool(git("status", "--porcelain", "--untracked-files=normal", "--ignore-submodules=none"))


@dataclass
class ReleaseBundle:
    release_id: str
    bundle_dir: Path
    tarball_path: Path
    manifest: dict
    identity: dict


def build_release(repo_root, bin_dir, out_dir, release_id_value, *, synthetic=False,
                  skip_build=False, mesh_commit=None):
    sha, pin, dirty = source_identity(repo_root)
    if mesh_commit is not None and mesh_commit != pin:
        raise ValueError("Requested Mesh commit does not match HEAD gitlink")
    if not synthetic and dirty:
        raise ValueError("Candidate build requires clean committed source")
    rid = release_id(release_id_value or f"{sha[:12]}-{datetime.now(timezone.utc):%Y%m%d%H%M%S%f}")
    out_dir.mkdir(parents=True, exist_ok=True)
    final = out_dir / rid
    if final.exists() or final.is_symlink():
        raise ValueError("Release id already exists; use immutable releases")
    if synthetic and not skip_build:
        raise ValueError("Synthetic packaging requires explicit prebuilt fixture binaries")
    with tempfile.TemporaryDirectory(prefix=".pack-", dir=out_dir) as tmp:
        tmp = Path(tmp)
        if not skip_build:
            # Do not package stale outputs left by another build. A candidate is
            # not trusted until the independent image/artifact receipt is installed.
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            compiler = os.environ.get("MESHC", "meshc")
            version = subprocess.check_output([compiler, "--version"], text=True).strip()
            if not version.endswith(f" (git {pin})"):
                raise ValueError("Mesh compiler reports a different source revision")
            for name in SERVICES:
                subprocess.run([compiler, "build", str(repo_root / "services" / name),
                                "--output", str(bin_dir / name)], cwd=repo_root, check=True)
            if source_identity(repo_root) != (sha, pin, dirty):
                raise ValueError("Source changed during build")
        packed = tmp / "bundle"
        packed.mkdir()
        # Copy once, then hash the exact files that will enter the archive.
        snapshots = tmp / "snapshots"
        snapshots.mkdir()
        artifacts = {}
        for name in SERVICES:
            src = bin_dir / name
            if not src.is_file() or src.is_symlink() or not os.access(src, os.X_OK):
                raise ValueError(f"Missing regular executable {src}")
            dest = snapshots / name
            shutil.copyfile(src, dest)
            artifacts[name] = {"sha256": sha256_file(dest), "size_bytes": dest.stat().st_size}
        manifest = {"schema_version": 2, "release_id": rid, "git_sha": sha,
                    "mesh_commit": pin, "git_dirty": dirty, "target": TARGET,
                    "mode": "synthetic" if synthetic else "candidate",
                    "built_at": utc_now_iso(), "services": list(SERVICES), "artifacts": artifacts}
        manifest_raw = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode()
        identity = manifest_identity(manifest, hashlib.sha256(manifest_raw).hexdigest())
        sums = "".join(f"{artifacts[n]['sha256']}  {n}\n" for n in SERVICES).encode()
        metadata = {"release.json": manifest_raw, "SHA256SUMS": sums}
        for name, raw in metadata.items():
            (packed / name).write_bytes(raw)
        with tarfile.open(packed / f"{rid}.tar.gz", "w:gz") as tf:
            for name in SERVICES:
                info = tarfile.TarInfo(name)
                info.size = artifacts[name]["size_bytes"]
                info.mode = 0o755
                with (snapshots / name).open("rb") as f:
                    tf.addfile(info, f)
            for name, raw in metadata.items():
                info = tarfile.TarInfo(name)
                info.size = len(raw)
                info.mode = 0o644
                tf.addfile(info, io.BytesIO(raw))
        if source_identity(repo_root)[:2] != (sha, pin):
            raise ValueError("HEAD changed during packaging")
        # Rename fails if another packager published a nonempty bundle.
        packed.rename(final)
    return ReleaseBundle(rid, final, final / f"{rid}.tar.gz", manifest, identity)


def load_release_bundle(bundle_dir):
    manifest_raw = (bundle_dir / "release.json").read_bytes()
    manifest = json_load(manifest_raw)
    identity = manifest_identity(manifest, hashlib.sha256(manifest_raw).hexdigest())
    rid = identity["release_id"]
    tar = bundle_dir / f"{rid}.tar.gz"
    if bundle_dir.name != rid or not tar.is_file() or tar.is_symlink():
        raise ValueError("Invalid bundle directory or tarball")
    expected = "".join(f"{identity['artifacts'][n]}  {n}\n" for n in SERVICES)
    if (bundle_dir / "SHA256SUMS").read_text() != expected:
        raise ValueError("Bundle checksum manifest mismatch")
    return ReleaseBundle(rid, bundle_dir, tar, manifest, identity)


def require_current_source(bundle, repo_root, synthetic):
    sha, pin, dirty = source_identity(repo_root)
    identity = bundle.identity
    if (identity["git_sha"], identity["mesh_commit"]) != (sha, pin):
        raise ValueError("Stale release: Bind SHA or recorded Mesh gitlink mismatch")
    if identity["mode"] != ("synthetic" if synthetic else "candidate"):
        raise ValueError("Release mode does not match inventory")
    if not synthetic and (dirty or identity["git_dirty"]):
        raise ValueError("Live rollout requires clean source and clean release")
