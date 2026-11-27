#!/bin/sh
set -eu

cd "$(dirname "$0")/native"
case "$(uname -s):$(uname -m)" in
    Darwin:arm64) target=aarch64-apple-darwin ;;
    Darwin:x86_64) target=x86_64-apple-darwin ;;
    Linux:aarch64) target=aarch64-unknown-linux-gnu ;;
    Linux:x86_64) target=x86_64-unknown-linux-gnu ;;
    *) printf '%s\n' 'Unsupported tarball socket client target' >&2; exit 2 ;;
esac

mkdir -p .build
stage=$(mktemp -d .build/native.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
"${CC:-cc}" -std=c11 -fPIC -O2 -Wall -Wextra -Werror -c tarball_socket.c -o "$stage/socket.o"
"${AR:-ar}" rcs "$stage/libbind_tarball_socket.a" "$stage/socket.o"
if command -v sha256sum >/dev/null 2>&1; then
    digest=$(sha256sum < "$stage/libbind_tarball_socket.a")
else
    digest=$(shasum -a 256 < "$stage/libbind_tarball_socket.a")
fi
digest=${digest%% *}
archive=".build/$target/$digest/libbind_tarball_socket.a"
mkdir -p "$(dirname "$archive")"
mv "$stage/libbind_tarball_socket.a" "$archive"
cat > "$stage/mesh.toml" <<EOF
[package]
name = "bind-tarball-socket"
version = "0.1.0"

[native]
abi = 1
bindings = ["tarball_socket.mpl"]

[[native.libraries]]
target = "$target"
path = "$archive"
sha256 = "$digest"
EOF
mv "$stage/mesh.toml" mesh.toml
