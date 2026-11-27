#!/usr/bin/env python3
"""Run the dashboard ranking component against synthetic inputs and an installed Mesh pin."""

import json
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent


def main():
    with TemporaryDirectory(prefix="bind-dashboard-ranking-") as directory:
        scratch = Path(directory)
        source = scratch / "mesh"
        shutil.copytree(HERE / "mesh", source)
        ranking_path = json.dumps(str(HERE.parent))
        (source / "mesh.toml").write_text(
            '[package]\nname = "bind-dashboard-ranking-fixture"\nversion = "0.1.0"\n'
            f'[dependencies]\nbind-dashboard-ranking = {{ path = {ranking_path} }}\n'
        )
        meshc = os.environ.get("MESHC", "meshc")
        binary = scratch / "fixture"
        subprocess.run([meshc, "build", source, "-o", binary], cwd=scratch, check=True, timeout=120)
        subprocess.run([binary], cwd=scratch, check=True, timeout=30)


if __name__ == "__main__":
    main()
