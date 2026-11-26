#!/bin/sh
set -eu

if [ "$(uname -s)/$(uname -m)" != Linux/x86_64 ]; then
    printf 'The mesh-codec Linux gate must run on x86_64 Linux.\n' >&2
    exit 1
fi

package_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
meshc=${MESHC:-meshc}
"$meshc" --version
"$package_dir/build-native.sh" x86_64-unknown-linux-gnu
(cd "$package_dir" && cargo test --locked)
"$meshc" test "$package_dir/tests/codec.test.mpl"

staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
"$meshc" build "$package_dir/tests/smoke" --output "$staging/codec-smoke"
"$staging/codec-smoke"
