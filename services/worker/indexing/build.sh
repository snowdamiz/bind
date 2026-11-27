#!/bin/sh
set -eu

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
root=$(git -C "$here" rev-parse --show-toplevel)
cd "$here"
case $(uname -s)/$(uname -m) in
    Darwin/arm64) target=aarch64-apple-darwin ;;
    Darwin/x86_64) target=x86_64-apple-darwin ;;
    Linux/aarch64) target=aarch64-unknown-linux-gnu ;;
    Linux/x86_64) target=x86_64-unknown-linux-gnu ;;
    *) printf '%s\n' 'Unsupported indexing build target' >&2; exit 1 ;;
esac

out="$root/.build/indexing"
mkdir -p "$out"
"${CC:-cc}" -std=c11 -O2 -Wall -Wextra -Werror -c launcher/launch.c -o "$out/launch.o"
"${AR:-ar}" rcs "$out/libbind_index_launcher.a" "$out/launch.o"
if command -v sha256sum >/dev/null 2>&1; then
    checksum=$(sha256sum < "$out/libbind_index_launcher.a")
else
    checksum=$(shasum -a 256 < "$out/libbind_index_launcher.a")
fi
sha=${checksum%% *}
archive="launcher/archives/$sha/libbind_index_launcher.a"
mkdir -p "$(dirname "$archive")"
cp "$out/libbind_index_launcher.a" "$archive"
cat > launcher/mesh.toml <<MANIFEST
[package]
name = "bind-index-launcher"
version = "0.1.0"

[native]
abi = 1
bindings = ["launcher.mpl"]

[[native.libraries]]
target = "$target"
path = "archives/$sha/libbind_index_launcher.a"
sha256 = "$sha"
MANIFEST

"$root/native/mesh-treesitter/build-native.sh" "$target"
"$root/lib/github_app/incremental/blob/build-native.sh"
"${MESHC:-meshc}" build parser --output "$out/parser"
