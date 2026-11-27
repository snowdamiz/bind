#!/bin/sh
set -eu

cd "$(dirname "$0")/fs"
case "$(uname -s):$(uname -m)" in
    Darwin:arm64) target=aarch64-apple-darwin ;;
    Darwin:x86_64) target=x86_64-apple-darwin ;;
    Linux:aarch64) target=aarch64-unknown-linux-gnu ;;
    Linux:x86_64) target=x86_64-unknown-linux-gnu ;;
    *) printf '%s\n' 'Unsupported checkout filesystem target' >&2; exit 1 ;;
esac

mkdir -p .build
stage=$(mktemp -d .build/native.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
"${CC:-cc}" -std=c11 -fPIC -O2 -Wall -Wextra -Werror -c checkout.c -o "$stage/checkout.o"
ar rcs "$stage/libcheckout_fs.a" "$stage/checkout.o"
if command -v sha256sum >/dev/null 2>&1; then
    digest=$(sha256sum "$stage/libcheckout_fs.a")
else
    digest=$(shasum -a 256 "$stage/libcheckout_fs.a")
fi
digest=${digest%% *}
archive=".build/$target/$digest/libcheckout_fs.a"
mkdir -p "$(dirname "$archive")"
mv "$stage/libcheckout_fs.a" "$archive"
cat > "$stage/mesh.toml" <<END
[package]
name = "bind-checkout-fs"
version = "0.1.0"

[native]
abi = 1
bindings = ["bindings/checkout_fs.mpl"]

[[native.libraries]]
target = "$target"
path = "$archive"
sha256 = "$digest"
END
mv "$stage/mesh.toml" mesh.toml
