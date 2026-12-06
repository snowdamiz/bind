# GitHub App JWT format

This package serializes the planned app claims (`iss`, `iat`, `exp`) as an
RS256 compact JWT using Mesh Crypto. The caller supplies the claim values
and key; no issuer selection, clock policy, credentials, or networking is
implemented here. Signature verification returns typed authenticated claims
and does not constitute application authorization.

Run the ordinary native and token-level independent PyJWT interoperability
fixture with PyJWT and cryptography available in the Python environment:

```sh
python3 tests/interop.py /path/to/pinned/meshc
```

The fixture generates a disposable local RSA key and uses only synthetic
claims. It checks both directions against PyJWT without contacting GitHub.

The hosted `scripts/ci/test-mesh` regression gate owns fixture setup for the
same native test through `tests/interop_openssl.py`. It uses system OpenSSL
for RS256 and Python's standard library for compact JWT serialization; both
actual token directions and typed claims are checked. Missing OpenSSL or a
fixture failure fails the gate. No Python package installation is required.
The separate PyJWT check above remains unchanged.
