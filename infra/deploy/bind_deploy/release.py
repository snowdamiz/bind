"""Build, checksum, manifest, and package Bind release bundles from .build/bin."""

from __future__ import annotations

import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import tarfile
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

RELEASE_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
HEX_SHA_RE = re.compile(r"\b([0-9a-f]{40})\b")


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def validate_release_id(release_id: str) -> str:
    if not isinstance(release_id, str) or not RELEASE_ID_RE.match(release_id):
        raise ValueError(f"Invalid release_id {release_id!r}; must match {RELEASE_ID_RE.pattern}")
    return release_id


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def detect_git_sha(repo_root: Path) -> tuple[str | None, bool]:
    proc = subprocess.run(
        ["git", "rev-parse", "HEAD"],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return None, False
    sha = proc.stdout.strip()
    dirty_proc = subprocess.run(
        ["git", "status", "--porcelain"],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        check=False,
    )
    dirty = bool(dirty_proc.stdout.strip()) if dirty_proc.returncode == 0 else False
    return sha, dirty


def detect_mesh_commit(repo_root: Path, explicit: str | None = None) -> str:
    if explicit:
        return explicit.strip()

    proc = subprocess.run(
        ["git", "submodule", "status", "vendor/mesh"],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode == 0 and proc.stdout.strip():
        token = proc.stdout.strip().lstrip("+-U ").split()[0]
        if token:
            return token

    pin_doc = repo_root / "docs" / "mesh-pin.md"
    if pin_doc.is_file():
        m = HEX_SHA_RE.search(pin_doc.read_text(encoding="utf-8", errors="replace"))
        if m:
            return m.group(1)

    return "unknown"


@dataclass
class ReleaseBundle:
    release_id: str
    bundle_dir: Path
    tarball_path: Path
    manifest_path: Path
    sums_path: Path
    manifest: dict[str, Any]


def build_release(
    repo_root: Path,
    bin_dir: Path,
    out_dir: Path,
    services: list[str],
    target: str = "x86_64-unknown-linux-gnu",
    release_id: str | None = None,
    mesh_commit: str | None = None,
    build_cmd: str | None = None,
    skip_build: bool = False,
) -> ReleaseBundle:
    """Build (or collect from .build/bin), hash, and package a verifiable Bind release bundle."""
    if not services:
        raise ValueError("At least one service binary must be specified for a release")
    for svc in services:
        if "/" in svc or "\\" in svc or svc in (".", ".."):
            raise ValueError(f"Invalid service binary name: {svc!r}")

    git_sha, git_dirty = detect_git_sha(repo_root)
    if not release_id:
        ts = datetime.now(timezone.utc).strftime("%Y%m%d%H%M%S")
        short_sha = git_sha[:12] if git_sha else "nogit"
        release_id = f"{short_sha}-{ts}"
    validate_release_id(release_id)

    resolved_mesh_commit = detect_mesh_commit(repo_root, explicit=mesh_commit)
    bin_dir.mkdir(parents=True, exist_ok=True)

    if not skip_build:
        if build_cmd:
            env = os.environ.copy()
            env.update(
                {
                    "BIND_REPO_ROOT": str(repo_root),
                    "BIND_BIN_DIR": str(bin_dir),
                    "BIND_RELEASE_ID": release_id,
                    "BIND_TARGET": target,
                    "BIND_SERVICES": " ".join(services),
                }
            )
            proc = subprocess.run(
                build_cmd,
                shell=True,
                cwd=str(repo_root),
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            if proc.returncode != 0:
                raise RuntimeError(
                    f"Build command failed (rc={proc.returncode}):\n"
                    f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}"
                )
        else:
            meshc = shutil.which(os.environ.get("MESHC", "meshc"))
            extractor = repo_root / "lib/github_app/tarball/build.sh"
            all_services_present = all(
                extractor.is_file() if svc == "github-tarball-extractor" else (repo_root / "services" / svc).is_dir()
                for svc in services
            )
            if meshc and all_services_present:
                meshc = str(Path(meshc).resolve())
                for svc in services:
                    out_bin = bin_dir / svc
                    env = os.environ.copy()
                    if svc == "github-tarball-extractor":
                        command = [str(extractor), str(out_bin)]
                        env.update(MESHC=meshc, BIND_TARBALL_BUILD_FIXTURE="0")
                    else:
                        command = [meshc, "build", str(repo_root / "services" / svc), "-o", str(out_bin)]
                    proc = subprocess.run(
                        command,
                        cwd=str(repo_root),
                        env=env,
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    if proc.returncode != 0:
                        raise RuntimeError(
                            f"Build failed for {svc} (rc={proc.returncode}): {proc.stderr or proc.stdout}"
                        )
            else:
                raise RuntimeError(
                    "No build command configured and Mesh service sources/meshc were not found. "
                    "Built assets under .build/bin are produced outside infra/deploy/: pass "
                    "--build-cmd '<cmd>' or pre-populate .build/bin and pass --skip-build."
                )

    artifacts: dict[str, dict[str, Any]] = {}
    binary_paths: dict[str, Path] = {}
    for svc in sorted(services):
        p = bin_dir / svc
        if not p.is_file():
            raise FileNotFoundError(
                f"Expected built binary {p} does not exist. Ensure build outputs assets to {bin_dir}."
            )
        size = p.stat().st_size
        if size <= 0:
            raise ValueError(f"Built binary {p} is empty (0 bytes)")
        digest = sha256_file(p)
        artifacts[svc] = {"sha256": digest, "size_bytes": size}
        binary_paths[svc] = p

    bundle_dir = out_dir / release_id
    bundle_dir.mkdir(parents=True, exist_ok=True)

    manifest: dict[str, Any] = {
        "schema_version": 1,
        "release_id": release_id,
        "git_sha": git_sha,
        "git_dirty": git_dirty,
        "mesh_commit": resolved_mesh_commit,
        "target": target,
        "built_at": utc_now_iso(),
        "services": sorted(services),
        "artifacts": artifacts,
    }

    manifest_bytes = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode("utf-8")
    sums_lines = [f"{artifacts[name]['sha256']}  {name}\n" for name in sorted(artifacts.keys())]
    sums_bytes = "".join(sums_lines).encode("utf-8")

    manifest_path = bundle_dir / "release.json"
    sums_path = bundle_dir / "SHA256SUMS"
    manifest_path.write_bytes(manifest_bytes)
    sums_path.write_bytes(sums_bytes)

    tarball_path = bundle_dir / f"{release_id}.tar.gz"
    tmp_tar = bundle_dir / f".{release_id}.tar.gz.tmp.{os.getpid()}"
    try:
        with tarfile.open(tmp_tar, "w:gz") as tf:
            for name in sorted(binary_paths.keys()):
                src = binary_paths[name]
                info = tarfile.TarInfo(name=name)
                info.size = src.stat().st_size
                info.mode = 0o755
                info.mtime = 0
                info.uid = 0
                info.gid = 0
                info.uname = "root"
                info.gname = "root"
                with src.open("rb") as f:
                    tf.addfile(info, f)

            for meta_name, meta_bytes in (("SHA256SUMS", sums_bytes), ("release.json", manifest_bytes)):
                info = tarfile.TarInfo(name=meta_name)
                info.size = len(meta_bytes)
                info.mode = 0o644
                info.mtime = 0
                info.uid = 0
                info.gid = 0
                info.uname = "root"
                info.gname = "root"
                tf.addfile(info, io.BytesIO(meta_bytes))
        os.replace(tmp_tar, tarball_path)
    finally:
        if tmp_tar.exists():
            tmp_tar.unlink(missing_ok=True)

    return ReleaseBundle(
        release_id=release_id,
        bundle_dir=bundle_dir,
        tarball_path=tarball_path,
        manifest_path=manifest_path,
        sums_path=sums_path,
        manifest=manifest,
    )


def load_release_bundle(bundle_dir: Path) -> ReleaseBundle:
    """Load an existing built release bundle directory and validate its metadata + tarball."""
    manifest_path = bundle_dir / "release.json"
    sums_path = bundle_dir / "SHA256SUMS"
    if not manifest_path.is_file():
        raise FileNotFoundError(f"Missing release.json in bundle dir {bundle_dir}")
    if not sums_path.is_file():
        raise FileNotFoundError(f"Missing SHA256SUMS in bundle dir {bundle_dir}")

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    release_id = validate_release_id(str(manifest.get("release_id") or ""))
    tarball_path = bundle_dir / f"{release_id}.tar.gz"
    if not tarball_path.is_file():
        raise FileNotFoundError(f"Missing release tarball {tarball_path}")

    return ReleaseBundle(
        release_id=release_id,
        bundle_dir=bundle_dir,
        tarball_path=tarball_path,
        manifest_path=manifest_path,
        sums_path=sums_path,
        manifest=manifest,
    )
