#!/bin/sh
set -eu
export LC_ALL=C

if [ "$#" -gt 1 ]; then
    printf 'Usage: %s [target-triple]\n' "$0" >&2
    exit 2
fi

package_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cd "$package_dir"

rust_toolchain_help() {
    printf '%s\n' 'Install it with: rustup toolchain install 1.99.0 --profile minimal' \
        'Check RUSTUP_TOOLCHAIN, RUSTC, and CARGO_BUILD_RUSTC for overrides.' >&2
    exit 2
}

require_pinned_rustc() {
    if rustc_version=$("$1" -vV) &&
        printf '%s\n' "$rustc_version" | grep -qx 'release: 1\.99\.0' &&
        printf '%s\n' "$rustc_version" | grep -qx 'commit-hash: b940084d7eb6a299eb4bfeb8e34901bc051e7ac4'; then
        return
    fi

    printf 'mesh-codec requires Rust 1.99.0 (b940084d7) to match the pinned Mesh runtimes.\n' >&2
    printf 'Compiler %s reported: %s\n' "$1" "${rustc_version:-version unavailable}" >&2
    rust_toolchain_help
}

if ! rustc_bin=$(rustup which rustc) || ! cargo_bin=$(rustup which cargo); then
    printf 'mesh-codec requires the Rust 1.99.0 toolchain from rustup.\n' >&2
    rust_toolchain_help
fi
# Check rustup's selection even when Cargo has a separate compiler override.
compiler_override=${RUSTC:-${CARGO_BUILD_RUSTC:-}}
if [ -n "$compiler_override" ]; then
    require_pinned_rustc "$compiler_override"
fi
require_pinned_rustc "$rustc_bin"

if [ "$#" -eq 1 ]; then
    target=$1
else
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

# Keep the vendored zstd build independent of the host's pkg-config.
unset ZSTD_SYS_USE_PKG_CONFIG
# Pass the checked compiler directly so Cargo configuration cannot substitute it.
RUSTC="$rustc_bin" RUSTC_WRAPPER='' RUSTC_WORKSPACE_WRAPPER='' \
    "$cargo_bin" build --locked --release --target "$target" --target-dir target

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
