#!/bin/sh
set -eu

cd "$(dirname "$0")"
case "$(uname -s):$(uname -m)" in
    Linux:x86_64) target=x86_64-unknown-linux-gnu ;;
    Linux:aarch64) target=aarch64-unknown-linux-gnu ;;
    Darwin:arm64) target=aarch64-apple-darwin ;;
    Darwin:x86_64) target=x86_64-apple-darwin ;;
    *) printf '%s\n' 'Unsupported loader notification target' >&2; exit 2 ;;
esac

stage=$(mktemp -d ./archives.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
"${CC:-cc}" -std=c11 -Wall -Wextra -Werror -O2 -c notify.c -o "$stage/notify.o"
"${AR:-ar}" rcs "$stage/libbind_loader_notify.a" "$stage/notify.o"
if command -v sha256sum >/dev/null 2>&1; then
    digest=$(sha256sum < "$stage/libbind_loader_notify.a")
else
    digest=$(shasum -a 256 < "$stage/libbind_loader_notify.a")
fi
digest=${digest%% *}
archive_dir="archives/$target/$digest"
mkdir -p "$archive_dir"
mv "$stage/libbind_loader_notify.a" "$archive_dir/"
cat > "$stage/mesh.toml" <<EOF
[package]
name = "bind-loader-notify"
version = "0.1.0"

[native]
abi = 1
bindings = ["bindings/notify_native.mpl"]

[[native.libraries]]
target = "$target"
path = "$archive_dir/libbind_loader_notify.a"
sha256 = "$digest"
EOF
mv "$stage/mesh.toml" mesh.toml
