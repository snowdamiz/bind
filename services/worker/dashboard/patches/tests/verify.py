#!/usr/bin/env python3
"""Run the pure dashboard patch fixture with Bind's pinned Mesh toolchain."""

import json
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent

if __name__ == "__main__":
    with TemporaryDirectory(prefix="bind-dashboard-patches-") as directory:
        scratch = Path(directory)
        source = scratch / "mesh"
        shutil.copytree(HERE / "mesh", source)
        path = json.dumps(str(HERE.parent))
        (source / "mesh.toml").write_text(
            '[package]\nname = "bind-dashboard-patch-fixture"\nversion = "0.1.0"\n'
            f'[dependencies]\nbind-dashboard-patches = {{ path = {path} }}\n'
        )
        binary = scratch / "fixture"
        subprocess.run(
            [str(Path(os.environ["MESHC"]).resolve()) if "MESHC" in os.environ else "meshc",
             "build", source, "-o", binary],
            check=True, timeout=180,
        )
        subprocess.run([binary], cwd=scratch, check=True, timeout=45)
