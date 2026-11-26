#!/bin/sh
set -eu
export LC_ALL=C

if [ "$#" -gt 1 ]; then
    printf 'Usage: %s [target-triple]\n' "$0" >&2
    exit 2
fi

package_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
if [ "$#" -eq 1 ]; then
    target=$1
else
    rustc_version=$("${RUSTC:-rustc}" -vV)
    target=$(printf '%s\n' "$rustc_version" | sed -n 's/^host: //p')
fi

case "$target" in
    *[!a-zA-Z0-9_-]*) target= ;;
esac
case "$target" in
    ?*-apple-darwin|?*-unknown-linux-gnu) ;;
    *)
        printf 'Expected an exact Rust target triple for Darwin or Linux GNU.\n' >&2
        exit 2
        ;;
esac

cd "$package_dir"
# Keep the vendored zstd build independent of the host's pkg-config.
unset ZSTD_SYS_USE_PKG_CONFIG
cargo build --locked --release --target "$target" --target-dir target

staging=$(mktemp -d .native-build.XXXXXXXX)
trap 'rm -rf "$staging"' EXIT
archive=libmesh_codec.a
cp "target/$target/release/$archive" "$staging/$archive"
if command -v sha256sum >/dev/null 2>&1; then
    checksum=$(sha256sum < "$staging/$archive")
else
    checksum=$(shasum -a 256 < "$staging/$archive")
fi
sha256=${checksum%% *}

# Publish the archive first so either version of the manifest can resolve.
archive_dir="archives/$target/$sha256"
mkdir -p "$archive_dir"
mv "$staging/$archive" "$archive_dir/$archive"
cat > "$staging/mesh.toml" <<EOF
[package]
name = "mesh-codec"
version = "0.1.0"

[native]
abi = 1
bindings = ["bindings/codec.mpl"]

[[native.libraries]]
target = "$target"
path = "$archive_dir/$archive"
sha256 = "$sha256"
EOF
mv "$staging/mesh.toml" mesh.toml
printf 'Generated %s/mesh.toml for %s (%s)\n' "$package_dir" "$target" "$sha256"
