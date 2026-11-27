# Combined Upstream-Ready Mesh Protected HTTP Patch

Self-contained patch artifacts and replay instructions for Bind's protected GitHub HTTP prerequisite on upstream Mesh `main`.

## Exact Revisions and Artifact Digests

- **Upstream Mesh base commit**: `659771588885c47ebbe9ce24965892301d5ef56d` (`origin/main`, `v0.1.10` + PR #46)
- **Bind checkout tested for loopback gate**: `e6edb53f184a376a15055f1bc1a727019836a931` (retaining `vendor/mesh` pin `61f423a8a32eff8ab929df84c10411b17e5ff088` unchanged)
- **Toolchain**: `rustc 1.99.0 (b940084d7 2026-09-28)`, `aarch64-apple-darwin`, Homebrew LLVM `21.1.8`, OpenSSL 3 (`/opt/homebrew/opt/openssl@3/bin/openssl`)

| File | Purpose | SHA-256 |
| --- | --- | --- |
| `mesh-protected-http.patch` | Complete upstream-ready Mesh patch for `659771588885c47ebbe9ce24965892301d5ef56d` | `eb6d047397ee32ce0b02da634d9ba920b23aee390648f9533bbb7ee1f3c653ce` |
| `ureq-scoped-diagnostics.diff` | Review-only 7-file diff applied on top of upstream `ureq 3.5.2` + `ureq-proto 0.7.1` | see `SHA256SUMS` |
| `bind-loopback-gate.patch` | Retained Bind minted-token loopback gate patch (unmodified) | `9302287d5e5a4de25a915812dd4f130fa5fa27083dc06928a08e49262f84689a` |

## What the Combined Patch Changes

1. **Scoped HTTP payload diagnostics (no build-wide `log` filtering)**:
   - Removes build-wide `log` level caps (`max_level_*` / `release_max_level_*` absent across the workspace).
   - Vendors `ureq 3.5.2` (`3ac5cecf619ca81f66a96482db09687c9f7465af65f4300a8c30cca05bd5a59d`, VCS `51bb001154f44cfab69653a74f7d45fbe1995b22`) and `ureq-proto 0.7.1` (`622dce33c252115466d83f63e9744a18f12b4406aae51a01c15ad8fcf1185eb3`, VCS `acb5cc3ee1261709316acd6538be08e82f84f3c6`) under `third_party/`, mirroring Mesh's existing `third_party/openraft` convention (retaining licenses and `.cargo_vcs_info.json`, omitting publish-time lockfiles/CI metadata and ureq's test private key).
   - Adds thread-local `ureq_proto::without_http_payload_logs` / `ureq::unversioned::without_http_payload_logs` guarding:
     - `ureq-proto` raw wire trace (`util::log_data`),
     - `ureq` request/response/redirect debug logging (`run.rs`: `DebugUri`, `DebugRequest`, `DebugResponse`, `Redirect`),
     - `ureq` unknown `Content-Encoding` header text logging (`body/mod.rs`), and
     - `ureq` cookie name/value diagnostic logging (`cookies.rs`).
   - Preserves transport/TLS diagnostics (`ureq::tls::rustls`) and unrelated `log::debug!` / `log::trace!` output inside and outside protected exchanges.
   - Adds `third_party/UREQ_PROVENANCE.md`, `scripts/ureq-upstream-audit.lock`, `scripts/verify-ureq-audit-coverage.py`, and wires `scripts/generate-crypto-release-evidence.sh` + its contract test so RustSec audits still cover the original crates.io identities.
   - Updates `TimedTlsConnector` (measures TLS handshake at the connector for `ureq 3.5.2`) and exact decoded body limit (`.limit(maximum as u64)`).
2. **Protected bearer send (`Http.send_bearer(request, secret)`)**:
   - Registers `Http.send_bearer` / `http_send_bearer` across `mesh-typeck` (`builtins`, `infer`, `ownership` with `(Move, Borrow)`), `mesh-codegen` (`mir/lower`, `codegen/intrinsics`), `mesh-repl` (`jit`), `mesh-rt` (`http/mod`, `http/client`), and `tools/skill/mesh/references/http.md`.
   - Enforces active actor-owned `SecretBytes`, RFC 6750 `b64token` validation, `Zeroizing`-backed `HeaderValue` with `set_sensitive(true)` dropped immediately after dispatch, duplicate `Authorization` refusal, HTTPS-or-literal-loopback-only URL validation, URL credential refusal, forced `max_redirects(0)`, plaintext loopback `proxy(None)`, finite global/stage deadlines, and fixed bearer error text (`<CLASS>: HTTP bearer request failed`).
   - Wraps protected `execute_exchange` on the blocking worker in `ureq::unversioned::without_http_payload_logs` through response body consumption.
3. **Active-request drop guard on actor unwind**:
   - Integrates `ActiveRequestRegistration` into `send_cooperatively`, shared by `Http.send`, `Http.send_with`, and `Http.send_bearer`.
   - On normal return, preparation failure, or killed-actor coroutine unwind, drops the guard to remove the active registration and set the worker cancellation flag without incrementing the explicit `Http.cancel` counter.

## Passed Invariants (Observed Results)

- **Patch hygiene & secrets scan**:
  - Clean `git apply --check` and `git apply` on a fresh export of upstream Mesh `659771588885c47ebbe9ce24965892301d5ef56d`.
  - Clean `git apply --check` of `bind-loopback-gate.patch` on Bind `e6edb53f184a376a15055f1bc1a727019836a931`.
  - `cargo fmt --all -- --check` passed; `git diff --check` clean on all non-vendored files.
  - `gitleaks dir --config .gitleaks.toml` scanned all 1.24 MB of patch artifacts: 0 leaks found.
- **Production release build**:
  - `cargo build --release --locked --offline -p meshc -p mesh-rt -p mesh-repl -p meshpkg` passed.
- **Release `mesh-rt` HTTP runtime suite (`25 passed; 0 failed`)**:
  - `bearer_send_keeps_wire_bytes_out_of_verified_tls_diagnostics` (in `--release`): verified TLS loopback (ephemeral ECDSA P-256 cert with IP SAN `127.0.0.1` + explicit `RootCerts`) across `[unprotected, protected, unprotected]`:
    - Positive diagnostic controls (`protected == false`, before and after): raw wire trace (`ureq_proto::util`), `DebugResponse` (`Response {`), `Unknown content-encoding: fixture-reflection`, reflected fixture marker, and `ureq::tls::rustls` debug logs all observed in `--release`.
    - Protected send (`protected == true`): wire trace, `DebugResponse`, `Unknown content-encoding`, and fixture marker all absent while `ureq::tls::rustls` debug diagnostics remained present.
    - Unrelated `log::debug!` and `log::trace!` inside `without_http_payload_logs(...)` remained present in `--release`.
  - `bearer_send_rejects_foreign_destroyed_and_invalid_secrets_before_io`: foreign process secret, malformed secret, destroyed secret, duplicate `aUtHoRiZaTiOn` header, non-literal-loopback `http://localhost`, and URL credentials all rejected before any TCP accept with exact error text and zero leaked active registrations.
  - `bearer_transport_preserves_first_byte_body_and_total_deadlines`: verified `TIMEOUT_FIRST_BYTE`, `TIMEOUT_BODY`, and `TIMEOUT_TOTAL` all return fixed bearer error text (`<CLASS>: HTTP bearer request failed`).
  - `https_requests_are_timed_and_verified`: both ordinary and protected HTTPS requests verify TLS certificates, record `tls_micros`, and protected failures return `TLS_ERROR: HTTP bearer request failed`.
  - `killing_a_waiting_http_actor_reclaims_its_request` & `killing_a_waiting_bearer_actor_reclaims_its_request_and_secret`: passed in `--release` suite and in **10/10 fresh release processes each** with held loopback peer, confirming zero lingering active registrations, worker cancellation flag set, zero leaked `SecretBytes` handles on killed actor, and zero late `Http.cancel` increments.
- **Release `meshc` E2E HTTP suite (`5 passed; 0 failed`)**:
  - `mesh_bearer_send_uses_bounds_and_returns_redirects_without_following` passed in `--release` (`200:ok`, `302` and `307` returned without following even with `max_redirects(5)`, `200:12345678` exact limit, `RESPONSE_TOO_LARGE: limit is 8 bytes`, zero stderr diagnostics, zero connections to redirect target).
- **Release runtime integration & typechecker suites**:
  - `mesh-rt` `--test library --test library_memory`: `2 passed` + `1 passed`.
  - `mesh-typeck`: all unit and integration test suites passed (0 failed, including `70 passed` ownership/resource tests).
- **Supply-chain & release-evidence verification**:
  - `scripts/tests/generate-crypto-release-evidence-contract.test.sh` passed (including `verify-openraft-audit-coverage.py` and `verify-ureq-audit-coverage.py` covering both `Cargo.lock` and `fuzz/Cargo.lock`).
  - Offline `cargo audit --no-fetch --deny warnings --json`:
    - Workspace `Cargo.lock`: `373` deps, `0` vulnerabilities, `0` warnings.
    - `scripts/openraft-upstream-audit.lock`: `2` deps, `0` vulnerabilities, `0` warnings.
    - `scripts/ureq-upstream-audit.lock`: `2` deps, `0` vulnerabilities, `0` warnings.
  - Note: `cargo metadata --manifest-path fuzz/Cargo.toml --locked --offline` could not run offline because `fuzz`'s `libfuzzer-sys` -> `bindgen v0.72.1` is not in the local Cargo cache; `fuzz/Cargo.lock` was updated and verified by `scripts/verify-ureq-audit-coverage.py`.
- **Retained Bind minted-token loopback gate**:
  - Applied `bind-loopback-gate.patch` on a disposable Bind checkout at `e6edb53f184a376a15055f1bc1a727019836a931`, pointed `MESHC` and `MESH_RT_LIB_PATH` at the release-built patched Mesh compiler and `libmesh_rt.a`, and ran `python3 lib/github_app/tests/verify.py`: all 4 assertions passed (native RS256 JWT, Mesh read with minted `SecretBytes`, pre-HTTP rejections, stale/redirect/transport error handling).

## Reproduction Instructions

Set `ARTIFACTS` to this directory, `MESH_DIR` to a disposable checkout of upstream Mesh at `659771588885c47ebbe9ce24965892301d5ef56d`, and `BIND_DIR` to a disposable checkout of Bind at `e6edb53f184a376a15055f1bc1a727019836a931`.

```sh
export PATH="/opt/homebrew/opt/rustup/bin:$PATH"
export RUSTUP_TOOLCHAIN=1.99.0
export LLVM_SYS_211_PREFIX=/opt/homebrew/opt/llvm@21
export CARGO_INCREMENTAL=0
export CARGO_NET_OFFLINE=true

# 1. Apply and verify the combined Mesh patch
git -C "$MESH_DIR" apply --check "$ARTIFACTS/mesh-protected-http.patch"
git -C "$MESH_DIR" apply "$ARTIFACTS/mesh-protected-http.patch"

cd "$MESH_DIR"
cargo fmt --all -- --check
cargo build --release --locked --offline -p meshc -p mesh-rt -p mesh-repl -p meshpkg
cargo test --release --locked --offline -p mesh-rt --lib http::client::tests -- --test-threads=1
cargo test --release --locked --offline -p meshc --test e2e_http_client
cargo test --release --locked --offline -p mesh-rt --test library --test library_memory
cargo test --release --locked --offline -p mesh-typeck
bash scripts/tests/generate-crypto-release-evidence-contract.test.sh

# Optional: run cargo-audit against workspace + vendored upstream lockfiles
cargo audit --no-fetch --deny warnings --json >/dev/null
cargo audit --no-fetch --deny warnings --json --file scripts/openraft-upstream-audit.lock >/dev/null
cargo audit --no-fetch --deny warnings --json --file scripts/ureq-upstream-audit.lock >/dev/null

# 2. Replay the Bind minted-token loopback gate against release Mesh artifacts
git -C "$BIND_DIR" apply --check "$ARTIFACTS/bind-loopback-gate.patch"
git -C "$BIND_DIR" apply "$ARTIFACTS/bind-loopback-gate.patch"
cd "$BIND_DIR"
MESHC="$MESH_DIR/target/release/meshc" \
MESH_RT_LIB_PATH="$MESH_DIR/target/release/libmesh_rt.a" \
OPENSSL=/opt/homebrew/opt/openssl@3/bin/openssl \
python3 lib/github_app/tests/verify.py
```
