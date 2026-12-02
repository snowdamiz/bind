"""Local guard tests. Commands are doubles; only CI can qualify the real image."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
PIN = "a" * 40
OTHER_PIN = "b" * 40
FILES = (
    "bin/meshc", "lib/libmesh_rt.a", "lib/libmesh_test_rt.a",
    "mesh-pin.txt", "meshc-version.txt", "build-toolchain.txt",
)


def executable(path, body):
    path.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + body)
    path.chmod(0o755)


class ImageGuards(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", PIN=PIN)

    def run_script(self, path, *args, **env):
        return subprocess.run(
            ["bash", str(path), *args], env=dict(self.env, **env),
            text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        )

    def expect_pass(self, result):
        self.assertEqual(result.returncode, 0, result.stdout)

    def expect_fail(self, result):
        self.assertNotEqual(result.returncode, 0, result.stdout)


class BuildGuards(ImageGuards):
    def setUp(self):
        super().setUp()
        build_dir = self.root / "infra" / "build"
        build_dir.mkdir(parents=True)
        self.script = build_dir / "build-image"
        shutil.copyfile(HERE / "build-image", self.script)
        mesh = self.root / "vendor" / "mesh"
        mesh.mkdir(parents=True)
        (mesh / ".git").touch()
        self.artifact_dir = self.root / "artifact"
        self.artifact_dir.mkdir()
        self.artifact = self.artifact_dir / f"mesh-toolchain-{PIN}-linux-x86_64-build-image.tar.gz"
        self.artifact.touch()
        self.log = self.root / "docker.log"
        self.env["DOCKER_LOG"] = str(self.log)
        executable(self.bin / "git", r'''
case "$*" in
  "ls-tree HEAD -- vendor/mesh") printf '%s commit %s\tvendor/mesh\n' "${MODE:-160000}" "$PIN" ;;
  "rev-parse --verify HEAD:vendor/mesh") echo "$PIN" ;;
  "-C vendor/mesh rev-parse --verify HEAD") echo "${CHECKOUT_PIN:-$PIN}" ;;
  "-C vendor/mesh status --porcelain --untracked-files=all") echo "${DIRTY:-}" ;;
  "rev-parse HEAD") echo "$PIN" ;;
  *) exit 2 ;;
esac
''')
        executable(self.bin / "docker", r'''
echo "$*" >> "$DOCKER_LOG"
case "$1" in
  build) ;;
  image) echo "${LABEL_PIN:-$PIN}" ;;
  run)
    test "${RUN_FAIL:-0}" != 1
    if [[ $* == *'meshc --version' ]]; then
      echo "meshc 0.1.8 (git ${RUN_PIN:-$PIN})"
    fi
    ;;
  *) exit 2 ;;
esac
''')

    def build(self, **env):
        return self.run_script(self.script, str(self.artifact_dir), **env)

    def test_build_checks_final_image_offline(self):
        self.expect_pass(self.build())
        log = self.log.read_text()
        self.assertIn(f"--build-arg MESH_REVISION={PIN}", log)
        self.assertIn(f"--build-context mesh-artifact={self.artifact_dir}", log)
        self.assertIn("run --rm --network none --platform linux/amd64 bind-build meshc --version", log)
        self.assertIn(f"run --rm --network none --platform linux/amd64 bind-build verify-build-image {PIN}", log)

    def test_wrong_checkout_or_dirty_source_never_builds(self):
        for env in ({"MODE": "040000"}, {"CHECKOUT_PIN": OTHER_PIN}, {"DIRTY": " M Cargo.toml"}):
            with self.subTest(env=env):
                self.expect_fail(self.build(**env))
                self.assertFalse(self.log.exists())

    def test_missing_exact_artifact_never_builds(self):
        self.artifact.unlink()
        self.expect_fail(self.build())
        self.assertFalse(self.log.exists())

    def test_label_mismatch_and_failed_container_are_fatal(self):
        self.expect_fail(self.build(LABEL_PIN=OTHER_PIN))
        self.assertNotIn("run --rm", self.log.read_text())
        self.expect_fail(self.build(RUN_FAIL="1"))
        self.expect_fail(self.build(RUN_PIN=OTHER_PIN))


class RuntimeGuards(ImageGuards):
    def setUp(self):
        super().setUp()
        self.script = self.bin / "verify-build-image"
        shutil.copyfile(HERE / "verify-image", self.script)
        self.env["LLVM_SYS_211_PREFIX"] = str(self.root)
        executable(self.bin / "uname", "echo x86_64\n")
        executable(self.bin / "rustc", 'printf "release: %s\\nhost: x86_64-unknown-linux-gnu\\n" "${RUST_RELEASE:-1.99.0}"\n')
        executable(self.bin / "llvm-config", 'echo "${LLVM_RELEASE:-21.1.8}"\n')
        executable(self.bin / "meshc", r'''
case "$1" in
  --version) echo "meshc 0.1.8 (git ${BINARY_PIN:-$PIN})" ;;
  build)
    test -z "${MESH_RT_LIB_PATH+x}${MESH_TEST_RT_LIB_PATH+x}"
    printf '#!/bin/sh\necho "%s"\n' "${HELLO:-Hello, World!}" > "$4"
    chmod +x "$4"
    ;;
  test)
    test -f test-project/mesh.toml
    test -f "$2"
    test "${TEST_FAIL:-0}" != 1
    echo "${TEST_RESULT:-1 test file passed}"
    ;;
  *) exit 2 ;;
esac
''')
        (self.root / "lib").mkdir()
        for name in FILES[1:3]:
            (self.root / name).write_text(name)
        (self.root / "mesh-pin.txt").write_text(f"{PIN}\n")
        (self.root / "meshc-version.txt").write_text(f"meshc 0.1.8 (git {PIN})\n")
        (self.root / "build-toolchain.txt").write_text(
            "Mesh LLVM version: 21.1.8\nrelease: 1.99.0\nhost: x86_64-unknown-linux-gnu\n"
        )
        self.manifest()

    def manifest(self, files=FILES):
        (self.root / "SHA256SUMS").write_text("".join(
            f"{hashlib.sha256((self.root / name).read_bytes()).hexdigest()}  {name}\n"
            for name in files
        ))

    def verify(self, pin=PIN, **env):
        return self.run_script(self.script, pin, **env)

    def test_all_guards_and_both_runtime_invocations(self):
        result = self.verify(MESH_RT_LIB_PATH="/host/rt", MESH_TEST_RT_LIB_PATH="/host/test-rt")
        self.expect_pass(result)
        self.assertIn("PASS: compiler version, linked executable and installed test runtime", result.stdout)

    def test_versions_and_pin_mismatch(self):
        self.expect_fail(self.verify(OTHER_PIN))
        for env in ({"RUST_RELEASE": "1.98.0"}, {"LLVM_RELEASE": "21.1.7"}, {"BINARY_PIN": OTHER_PIN}):
            with self.subTest(env=env):
                self.expect_fail(self.verify(**env))

    def test_rejects_incomplete_or_corrupt_artifact(self):
        self.manifest(FILES[:-1])
        self.expect_fail(self.verify())
        self.manifest()
        (self.root / "lib/libmesh_test_rt.a").write_text("wrong archive")
        self.expect_fail(self.verify())

    def test_rejects_wrong_executable_output_or_missing_test_execution(self):
        for env in ({"HELLO": "wrong"}, {"TEST_FAIL": "1"}, {"TEST_RESULT": "no tests"}):
            with self.subTest(env=env):
                self.expect_fail(self.verify(**env))


if __name__ == "__main__":
    unittest.main()
