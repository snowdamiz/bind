# Build the Mesh toolchain image

Run these commands from the Bind repository root with Docker running.

```sh
git submodule update --init --checkout -- vendor/mesh &&
mesh_revision=$(git rev-parse --verify HEAD:vendor/mesh) &&
test "$(git -C vendor/mesh rev-parse HEAD)" = "$mesh_revision" &&
docker build --platform linux/amd64 --file infra/build/Dockerfile \
  --build-arg MESH_REVISION="$mesh_revision" --tag bind-build . &&
docker run --rm --network none --platform linux/amd64 bind-build meshc --version
```

The Ubuntu 24.04 image contains Rust 1.99.0, LLVM 21, and `meshc` with both Mesh
runtime archives. The `io.bind.mesh.revision` image label records the Mesh source
commit. On Apple Silicon, Docker emulates Linux x86_64. If memory is limited,
pass `--build-arg CARGO_BUILD_JOBS=2` to the build.

The GitHub Actions workflow builds and checks the image on an x86_64 runner.
Registry publication is a separate operation.
