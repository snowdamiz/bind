# T3.1.3 GitHub App token gate

`mint_installation_token` takes the caller's current project authorization callback and checks the exact app client ID, installation ID, and repository ID before signing. Use `https://api.github.com` as the production origin. The gate uses a loopback origin from trusted test configuration. [Bind §11 authority and credential lifetimes](../plan/11-github-app.md)

The native signer sets `iss` to the app client ID, `iat` to 60 seconds before minting, and `exp` to nine minutes after minting. The exchange sends exactly one integer in `repository_ids` and the read permissions the job requests. It requires HTTP 201 and checks the response for the matching repository, the requested read permissions, and an expiry within one hour. It accepts `metadata: read` when the response includes it alongside the requested permissions. [GitHub JWT claims](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-json-web-token-jwt-for-a-github-app) · [GitHub token exchange contract](https://docs.github.com/en/rest/apps/apps?apiVersion=2026-03-10#create-an-installation-access-token-for-an-app)

The exchange returns an actor-owned `SecretBytes` and its expiry in Unix milliseconds. The pinned Mesh HTTP API takes a `String` for an authorization header. Using this protected token for outbound worker reads needs an adapter that can send the header from a secret handle.

## Replay the gate

Use the [pinned Mesh compiler and runtime](../mesh-pin.md), Rust 1.99.0 with the Cargo dependencies cached, Python 3, and OpenSSL 3 or later. Set `MESHC` and `MESH_RT_LIB_PATH` for an unpacked Mesh toolchain.

```sh
python3 lib/github_app/tests/verify.py
```

The gate builds the native archive from parent `f9ebf45`, generates disposable keys, and verifies the Mesh JWT signature with OpenSSL at the loopback provider. It checks possession of the issued credential through an HMAC over a test challenge. The provider then uses those same credentials to exercise successful reads, cross-repository denials, and an expired-token denial. Build dependencies resolve from the local cache. The provider serves all requests over loopback.

On Apple Silicon, the gate reported:

```text
PASS native RS256 JWT, exact claims, read grants, fresh tokens and bidirectional repo isolation
PASS invalid input, caller app mapping, authority failure and signing failure stop before HTTP
PASS stale JWT and token, invalid grants and expiry, redirects, provider status and transport errors
```

The parent signer gate `native/mesh-rs256/check.sh` also passed on this build. It ran three Rust tests, five linked Mesh tests, and two-way OpenSSL verification.

## Protected HTTP candidate

The upstream actor cleanup releases the HTTP registration when a waiting actor unwinds. The dependent bearer send borrows an actor-owned secret, disables redirects, and rejects repeated `Location` headers before the response map is built. The tarball caller still verifies status `302`, the presence of the header, and the exact target. [Actor cleanup PR](https://github.com/snowdamiz/mesh-lang/pull/52) · [Protected HTTP draft](https://github.com/snowdamiz/mesh-lang/pull/53)

On macOS arm64 with Rust 1.99.0, the upstream base `c5195e7` passed 21 release HTTP runtime tests with the cleanup fix. The dependent candidate passed 26 runtime tests and five compiled HTTP tests. Verified TLS loopback kept the protected exchange out of payload diagnostics while retaining unrelated diagnostics. The Bind loopback extension at `eb0cb2e` also passed with the candidate compiler and runtime. It used minted fixture secrets for both authorized repository reads, both cross-repository denials, and a redirect with zero follow-up requests.

Bind still uses Mesh `61f423a8`. Worker activation requires an updated pin, a protected token exchange and provider transport, and an assembled worker gate.
