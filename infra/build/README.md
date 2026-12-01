# Mesh build image (T0.1.4)

`bind-build` is a Linux x86_64 build environment, based on Ubuntu 24.04,
with Rust 1.99.0, LLVM 21.1.8, the installed Mesh compiler and both runtime
archives. The Rust and Ubuntu base images are pinned by OCI digest. LLVM's
release archive is checked against the same SHA-256 used in the Mesh toolchain
workflow before extracting its compiler, linker and development libraries.

## Dependency and provenance

This image depends on the reusable **Mesh toolchain** workflow (T0.1.3 / #5).
The image workflow calls it for the same Bind commit with
`artifact_suffix: '-build-image'` and uses its successfully qualified,
checksum-verified artifact **from the same workflow run**. The compiler is
built with usable Git metadata in the full clean Mesh submodule checkout,
including the tracked `third_party/` path dependencies. There is no filtered
source copy, invented revision or second compiler build inside Docker.

The image build requires a D19 pin with native source-revision reporting in
`meshc --version`. Older pins without that capability fail the check. The
image must match the exact `HEAD:vendor/mesh` gitlink, both in its
`io.bind.mesh.revision` label and in the compiler's actual version output.
The artifact also carries its own source pin, build versions and SHA-256
manifest; the installed image checks all of those independently.

## Build and check locally

Run from the Bind repository root with Docker/BuildKit available. Start with
the same committed Bind revision as the trusted successful toolchain job in
the image workflow run. Initialize the recorded submodule (only its license is
copied to the image), and download that run's qualified artifact:

```sh
git submodule update --init --checkout -- vendor/mesh
mesh_revision=$(git rev-parse --verify HEAD:vendor/mesh)
mkdir -p .build/mesh-image-artifact
gh run view "$run_id" --web  # Set run_id to the trusted image workflow run ID.
# From the run summary, download the raw artifact named
# mesh-toolchain-$mesh_revision-linux-x86_64-build-image.tar.gz
# into .build/mesh-image-artifact (preserve the filename).
# Compare this SHA-256 to the artifact digest in the run summary.
shasum -a 256 ".build/mesh-image-artifact/mesh-toolchain-$mesh_revision-linux-x86_64-build-image.tar.gz"
infra/build/build-image .build/mesh-image-artifact
```

The helper supplies the verified artifact through a read-only named BuildKit
context, checks the image label, and runs both of these checks against the
final image on a clean container with no host runtime libraries or network:

```sh
docker run --rm --network none --platform linux/amd64 bind-build meshc --version
docker run --rm --network none --platform linux/amd64 bind-build verify-build-image "$mesh_revision"
```

The second command checks the installed Rust/LLVM versions, verifies the
compiler and archive checksums, compares the native compiler revision with
the gitlink, compiles and executes a Hello World executable against the regular
runtime, and compiles and runs a Mesh test against the test runtime. A failed
assertion or link, a missing test result, stale compiler, or mismatched artifact
fails the build. On Apple Silicon, Docker emulates Linux x86_64.

## CI and publication

The dedicated `.github/workflows/mesh-build-image.yml` builds and qualifies the
image for relevant pull requests and main pushes. Those paths include the
toolchain workflow and its build script as well as image files and the Mesh
gitlink. PR jobs have read-only permissions and never publish. The
registry-write job runs only for a push to `main` or an explicit dispatch on
`main`, and pushes the *same* image that passed both clean-container tests to
`ghcr.io/<owner>/bind-build:<Bind commit SHA>`. It does not publish from local
builds or update an ambiguous `latest` tag.

**Hourly Mesh pin updates (T0.1.8):** the bump workflow's fast-forward push
uses `GITHUB_TOKEN`, which does not trigger ordinary push workflows. After an
automated bump has qualified and landed, dispatch the image workflow on the
new `main` to build and publish an image for that commit:

```sh
gh workflow run mesh-build-image.yml --ref main
```

This is an explicit maintainer/authorized automation step, not an implicit
result of the bump. Until a separate approved integration adds a dispatch
from the bump workflow, do not assume the latest gitlink has a corresponding
published image. The shared bump workflow is unchanged.

The check for T0.1.4 is the actual clean-container version/run log and the
published image tag/digest from the authorized workflow. Static script checks
alone do not qualify an image. The local guard regression tests
(`python3 -B infra/build/test_image.py`, on Linux) use command doubles to
check rejection of stale or corrupt artifacts, wrong versions and failed
runtime invocations; they do not exercise the Mesh compiler.
