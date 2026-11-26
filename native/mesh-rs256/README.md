# mesh-rs256

`Bindings.Rs256` exports two functions through Mesh native ABI 1.

- `sign_jwt(private_key_pem :: Bytes, claims_json :: Bytes) -> Bytes!String` signs
  a JSON object and returns a compact RS256 JWT. It accepts PKCS#1 and
  unencrypted PKCS#8 RSA private keys in PEM.
- `verify_jwt(public_key_pem :: Bytes, token :: Bytes) -> Bytes!String` verifies
  the RS256 signature and returns the original JSON bytes. It accepts PKCS#1
  and SubjectPublicKeyInfo RSA public keys in PEM. The header accepts
  `"alg":"RS256"` and an optional `typ` of `JWT` (case-insensitive).

The package accepts 2048- to 4096-bit RSA keys, PEM up to 8 KiB, claims up to
16 KiB, and tokens up to 32 KiB. Callers enforce claim policy, including issuer
and lifetime. The worker owns access to its private key.

## Build and run the gate

Use Rust 1.99.0 through rustup, a C compiler, and the pinned Bind Mesh
toolchain. The native package, `mesh-codec`, and both Mesh runtimes use the
same Rust compiler and unwind panic strategy. [Bind Mesh toolchain](../../docs/mesh-pin.md)

Run the check with OpenSSL 3 or later and the pinned `meshc` on `PATH`.
Set `OPENSSL` to select a specific OpenSSL executable. For an unpacked
Mesh toolchain, set `MESHC`, `MESH_RT_LIB_PATH`, and
`MESH_TEST_RT_LIB_PATH` to the absolute paths to `meshc`, `libmesh_rt.a`,
and `libmesh_test_rt.a`.

```sh
native/mesh-rs256/check.sh
```

The check generates disposable keys, runs the Rust and linked Mesh tests,
and builds a Mesh executable with both native archives. Mesh verifies the
OpenSSL-signed token and OpenSSL verifies the Mesh-signed token. The linked
tests reject a different public key and a correctly signed token whose header
declares a different algorithm.

To build only the RS256 package, run `native/mesh-rs256/build-native.sh`.
The script writes a target-specific `mesh.toml` and a SHA-256-addressed
archive. Add `mesh-rs256` as a path dependency and import `Bindings.Rs256`.
