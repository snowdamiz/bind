#!/bin/sh
set -eu

package_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cd "$package_dir"

meshc=${MESHC:-meshc}
"$meshc" --version
./build-native.sh

# Support rustup installations without cargo/rustdoc proxy executables on PATH.
rust_bin_dir=$(dirname "$(rustup which rustc)")
PATH="$rust_bin_dir:$PATH" cargo test --locked
"$meshc" test tests

staging=$(mktemp -d "$package_dir/target/link-check.XXXXXXXX")
trap 'rm -rf "$staging"' EXIT
"$meshc" build tests/smoke --output "$staging/treesitter-smoke"
"$staging/treesitter-smoke" > "$staging/actual.jsonl"
diff -u tests/fixtures/expected.jsonl "$staging/actual.jsonl"
printf '%s\n' 'Linked FileFacts match all five fixture snapshots.'
