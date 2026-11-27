#!/bin/sh
set -eu

package_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH='' cd -- "$package_dir/../../.." && pwd)
if [ -z "${MESHC:-}" ] && [ -x "$root/.build/toolchain/bin/meshc" ]; then
    MESHC="$root/.build/toolchain/bin/meshc"
    export MESH_RT_LIB_PATH="$root/.build/toolchain/lib/libmesh_rt.a"
    export MESH_TEST_RT_LIB_PATH="$root/.build/toolchain/lib/libmesh_test_rt.a"
fi
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

native="$stage/native/mesh-treesitter"
indexing="$stage/lib/indexing"
mkdir -p "$native" "$indexing"
for package in js_skeleton swift_skeleton wrapper_discovery; do
    mkdir "$indexing/$package"
    cp "$root/lib/indexing/$package/"*.mpl "$root/lib/indexing/$package/mesh.toml" "$indexing/$package/"
done
cp -R "$package_dir/tests" "$indexing/wrapper_discovery/"
cd "$root/native/mesh-treesitter"
cp -R Cargo.toml Cargo.lock rust-toolchain.toml build-native.sh bindings src "$native/"
"$native/build-native.sh"

cd "$indexing/wrapper_discovery/tests"
"${MESHC:-meshc}" test .
