#!/bin/sh
set -eu

cd "$(dirname "$0")"
export RUSTUP_TOOLCHAIN=1.99.0
rustc_bin=$(rustup which rustc)
cargo_bin=$(rustup which cargo)
target=$("$rustc_bin" -vV | sed -n 's/^host: //p')

case "$target" in
    ?*-apple-darwin|?*-unknown-linux-gnu) ;;
    *) printf '%s\n' 'Unsupported Git blob native target' >&2; exit 1 ;;
esac

RUSTC="$rustc_bin" RUSTC_WRAPPER='' RUSTC_WORKSPACE_WRAPPER='' \
    "$cargo_bin" build --locked --release --target "$target" --target-dir .build/cargo

stage=$(mktemp -d .build/native.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
library=libbind_git_blob.a
cp ".build/cargo/$target/release/$library" "$stage/$library"
if command -v sha256sum >/dev/null 2>&1; then
    digest=$(sha256sum < "$stage/$library")
else
    digest=$(shasum -a 256 < "$stage/$library")
fi
archive_dir=".build/$target/${digest%% *}"
mkdir -p "$archive_dir"
mv "$stage/$library" "$archive_dir/$library"

cat > "$stage/mesh.toml" <<EOF
[package]
name = "bind-git-blob"
version = "0.1.0"

[native]
abi = 1
bindings = ["bindings/git_blob_native.mpl"]

[[native.libraries]]
target = "$target"
path = "$archive_dir/$library"
sha256 = "${digest%% *}"
EOF
mv "$stage/mesh.toml" mesh.toml
