#!/bin/sh
set -eu

package_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
meshc=${MESHC:-meshc}
staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
export BIND_MESH_ARCHIVE_TEST_PARENT="$staging"
"$meshc" test "$package_dir/tests"
[ "$(find "$staging" -type d -name 'bind-checkout-*' | wc -l | tr -d ' ')" = 1 ]
[ "$(find "$staging" -type f | wc -l | tr -d ' ')" = 1 ]
