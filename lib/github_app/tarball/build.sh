#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
    printf 'Usage: %s output-path\n' "$0" >&2
    exit 2
fi
case "$1" in
    /*) output=$1 ;;
    *) output=$PWD/$1 ;;
esac

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH='' cd -- "$here/../../.." && pwd)
staging=$(mktemp -d "${TMPDIR:-/tmp}/bind-tarball-build.XXXXXXXX")
trap 'rm -rf "$staging"' EXIT
package="$staging/lib/github_app/tarball"
archive="$staging/native/mesh-archive"
mkdir -p "$package/transport" "$archive"
cp "$here/mesh.toml" "$here/main.mpl" "$package/"
cp "$here/transport/transport.mpl" "$here/transport/Cargo.toml" "$here/transport/Cargo.lock" "$package/transport/"
cp -R "$here/transport/src" "$package/transport/"
cp "$root/native/mesh-archive/Cargo.toml" "$root/native/mesh-archive/Cargo.lock" \
    "$root/native/mesh-archive/rust-toolchain.toml" "$root/native/mesh-archive/build-native.sh" "$archive/"
cp -R "$root/native/mesh-archive/bindings" "$root/native/mesh-archive/src" "$archive/"

export RUSTUP_TOOLCHAIN=1.99.0
cd "$archive"
./build-native.sh
rustc_bin=$(rustup which rustc)
cargo_bin=$(rustup which cargo)
native_target=$("$rustc_bin" -vV | sed -n 's/^host: //p')
cd "$package/transport"
case "${BIND_TARBALL_BUILD_FIXTURE:-0}" in
    0) set -- ;;
    1) set -- --features loopback-fixture ;;
    *) printf '%s\n' 'Invalid fixture build selection' >&2; exit 2 ;;
esac
RUSTC="$rustc_bin" RUSTC_WRAPPER='' RUSTC_WORKSPACE_WRAPPER='' \
    "$cargo_bin" build --locked --release --target "$native_target" "$@"
library="target/$native_target/release/libbind_tarball_transport.a"
if command -v sha256sum >/dev/null 2>&1; then
    checksum=$(sha256sum < "$library")
else
    checksum=$(shasum -a 256 < "$library")
fi
cat > mesh.toml <<MANIFEST
[package]
name = "bind-tarball-transport"
version = "0.1.0"

[native]
abi = 1
bindings = ["transport.mpl"]

[[native.libraries]]
target = "$native_target"
path = "$library"
sha256 = "${checksum%% *}"
MANIFEST
"${MESHC:-meshc}" build "$package" --output "$output"
