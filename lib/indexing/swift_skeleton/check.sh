#!/bin/sh
set -eu

package_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH='' cd -- "$package_dir/../../.." && pwd)
if [ -z "${MESHC:-}" ] && [ -x "$root/.build/toolchain/bin/meshc" ]; then
    MESHC="$root/.build/toolchain/bin/meshc"
    export MESH_RT_LIB_PATH="$root/.build/toolchain/lib/libmesh_rt.a"
    export MESH_TEST_RT_LIB_PATH="$root/.build/toolchain/lib/libmesh_test_rt.a"
fi

"$root/native/mesh-treesitter/build-native.sh"
cd "$package_dir/tests"
"${MESHC:-meshc}" test .
