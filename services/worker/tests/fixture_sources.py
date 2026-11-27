"""Stage the assembled worker and its native dependencies for local gates."""

import os
from pathlib import Path
import shutil
import subprocess


def stage_worker_sources(root, destination):
    ignore = shutil.ignore_patterns(".build", ".mesh", "build", "mesh.lock", "__pycache__")
    for tree in ("lib", "services/worker"):
        shutil.copytree(root / tree, destination / tree, ignore=ignore)

    rs256 = Path(os.environ.get("BIND_RS256_PACKAGE", root / "native/mesh-rs256")).resolve()
    if not (rs256 / "mesh.toml").is_file():
        raise RuntimeError("Build mesh-rs256 or point BIND_RS256_PACKAGE at its built package")
    (destination / "native").mkdir()
    (destination / "native/mesh-rs256").symlink_to(rs256, target_is_directory=True)

    worker = destination / "services/worker"
    subprocess.run([worker / "repo_maintenance/build-native.sh"], check=True, timeout=30)
    subprocess.run([destination / "lib/github_app/incremental/blob/build-native.sh"], check=True, timeout=90)
    return worker
