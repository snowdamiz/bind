#!/bin/sh
set -eu
export LC_ALL=C

package_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
meshc=${MESHC:-meshc}
openssl=${OPENSSL:-openssl}
"$meshc" --version
"$openssl" version

"$package_dir/build-native.sh"
(
    cd "$package_dir"
    rustc_bin=$(rustup which rustc)
    cargo_bin=$(rustup which cargo)
    OPENSSL="$openssl" RUSTC="$rustc_bin" RUSTC_WRAPPER='' RUSTC_WORKSPACE_WRAPPER='' \
        "$cargo_bin" test --locked
)

umask 077
fixtures=$(mktemp -d)
trap 'rm -rf "$fixtures"' EXIT
export RS256_TEST_FIXTURES="$fixtures"

generate_key() {
    "$openssl" genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$1" 2>"$fixtures/keygen.log" || {
        cat "$fixtures/keygen.log" >&2
        exit 1
    }
}

generate_key "$fixtures/private.pem"
generate_key "$fixtures/wrong-private.pem"
"$openssl" pkey -in "$fixtures/private.pem" -pubout -out "$fixtures/public.pem"
"$openssl" pkey -in "$fixtures/wrong-private.pem" -pubout -out "$fixtures/wrong-public.pem"
"$openssl" rsa -in "$fixtures/private.pem" -traditional -out "$fixtures/private-pkcs1.pem"
"$openssl" rsa -in "$fixtures/private.pem" -RSAPublicKey_out -out "$fixtures/public-pkcs1.pem"
printf '%s' '{ "iss": "disposable-test-app", "iat": 1, "exp": 2, "label": "café" }' > "$fixtures/claims.json"

base64url() {
    "$openssl" base64 -A | tr '/+' '_-' | tr -d '='
}

payload=$(base64url < "$fixtures/claims.json")
sign_with_openssl() {
    header=$(printf '%s' "$1" | base64url)
    printf '%s.%s' "$header" "$payload" > "$fixtures/signing-input"
    "$openssl" dgst -sha256 -sign "$fixtures/private.pem" -out "$fixtures/signature" "$fixtures/signing-input"
    printf '%s.%s.%s' "$header" "$payload" "$(base64url < "$fixtures/signature")" > "$fixtures/$2"
}

# The wrong-algorithm fixture has a valid RSA signature over its own header.
sign_with_openssl '{"typ":"JWT","alg":"RS256"}' openssl.jwt
sign_with_openssl '{"typ":"JWT","alg":"HS256"}' wrong-algorithm.jwt
"$meshc" test "$package_dir/tests"

# Exercise the RS256 and codec archives in the same normal Mesh executable.
"$package_dir/../mesh-codec/build-native.sh"
"$meshc" build "$package_dir/smoke" --output "$fixtures/rs256-smoke"
mesh_token=$("$fixtures/rs256-smoke")
printf '%s\n' 'Mesh verified the OpenSSL token and ran the linked codec.'

mesh_input=${mesh_token%.*}
mesh_signature=${mesh_token##*.}
expected_header=$(printf '%s' '{"alg":"RS256","typ":"JWT"}' | base64url)
test "$mesh_input" = "$expected_header.$payload"
# A 256-byte RSA signature needs two Base64 padding characters.
test "${#mesh_signature}" -eq 342
printf '%s==' "$mesh_signature" | tr '_-' '/+' | "$openssl" base64 -d -A > "$fixtures/signature"
printf '%s' "$mesh_input" > "$fixtures/signing-input"
"$openssl" dgst -sha256 -verify "$fixtures/public.pem" -signature "$fixtures/signature" "$fixtures/signing-input"
printf '%s\n' 'OpenSSL verified the Mesh token.'
