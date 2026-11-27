#!/bin/sh
set -eu

package_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_dir=$(CDPATH='' cd -- "$package_dir/../../.." && pwd)
meshc=${MESHC:-meshc}
build_dir=$(mktemp -d)
trap 'rm -rf "$build_dir"' EXIT

"$repo_dir/native/mesh-treesitter/build-native.sh"
"$meshc" build "$package_dir/tests/driver" --output "$build_dir/js-skeleton-fixtures"
python3 "$package_dir/tests/verify.py" "$build_dir/js-skeleton-fixtures"
