# T1.5.1 — GitHub OAuth browser sign-in

**2026-12-04: local normal-path qualification PASS.** This is the
implementation receipt for guard `59d77b9e`, not independent review,
hosted qualification, or deployment approval.

## Provenance

- Exact Bind base: `6d674b49219c6a3f2a1298ec0d558efaa35a6999`
  (tree `3e2f437700360febad22b22ac5d17f9969265a3f`).
- Exact Mesh pin and observed upstream main:
  `946f6a0c02c6966c40be03ca0f84cb4d2443444b`.
- Historical library source: `4332ba10892f66116d69b56ea21b95983bb2f60e`;
  provider configuration from `9c05531`. The historical fixture's
  fabricated issuer and unrelated API were not restored.
- Retained compiler and both native runtime archives matched the
  SHA-256 manifest in `bind-t184-guard94bc2c82.ZXPWE6`.
  No toolchain rebuild was needed.

## Local checks

| Check | Result |
| --- | --- |
| Pinned native API and browser fixture builds | PASS |
| Actual service health-only startup, loopback binding, status and body | PASS |
| Relevant canonical PostgreSQL account, audit and rate migrations; new OAuth migration up/down/up | PASS |
| Disposable restricted `bind_api` role, PostgreSQL and listener loopback bindings | PASS |
| Chromium normal OAuth sign-in, twice, against a local mock | PASS |
| Verified primary address links to intended user, PKCE, callback GET leaves state untouched, state consumed on confirmation | PASS |
| Real session cookie and durable SHA-256 hash; previous session replaced | PASS |
| Platform audit chain, identity-link and two sign-in entries; both confirmation admissions recorded | PASS |
| OAuth compiled policy and URL regression tests | PASS (2 tests) |
| Active OAuth laws and repository-wide active-law preservation | PASS (7 new laws; all 90 active laws verified, 14 preservation comparisons) |

The browser used the actual API's shared `github_router` and the
landed `Session.issue_session`, not a fabricated issuer. The fixture
used direct native TLS API and app listeners and an HTTP mock provider
on literal loopback. Chromium trusted only the ephemeral fixture
certificate's public-key pin and was restricted to fixture origins.
The first two browser invocations stopped in fixture binding/resolver
observations; the corrected invocation passed. No adversarial browser
scenario or existing adversarial test was run.

The new migration leaves every existing migration unchanged. No
session package source, security controls, visual code, CI, or Mesh
gitlink changed. The actual ownership map requires `shared` because
the commercial OAuth changes touch the general API entry point and
manifest (query-and-web); the new timestamped migrations are exempt.

## Evidence

The durable raw receipts and SHA-256 manifest are in
`~/.local/state/t3-pstack/review-receipts/bind-t151-guard59d77b9e/`.
See `exact-candidate.txt` for the final commit and tree and
`SHA256SUMS` for the logs and artifacts.

Browser driver: [verify_github_browser.mjs](../../services/api/tests/verify_github_browser.mjs).
Runtime and rerun contract: [OAuth README](../../lib/oauth/README.md).

Provider credentials and registration, actual provider access, live
ingress, deployment, existing pending-law qualification and fresh
independent review are not established here. No push, PR, dispatch or
merge was performed. Leave the roadmap task open until its integration
and review requirements are satisfied.
