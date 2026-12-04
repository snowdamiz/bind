# T1.5.2 — email magic links

**2026-12-04: ordinary local named check PASS.** Implementation receipt for
guard `7e10692e`; not independent review, hosted qualification or deployment.

## Provenance

- Bind parent `a8b11a5fb37a30e2f7097dd92df2b4f09a1b46ea`, tree
  `26f9b59fc3f141be69cfa2a1324361d884858fd5` (landed #84).
- Mesh gitlink and retained compiler revision:
  `946f6a0c02c6966c40be03ca0f84cb4d2443444b`.
- The historical task delta at `7a64291` was consulted for the Postmark HTTP
  interface. The historical `20261126200429_login_tokens` pair is absent on
  this parent. The new pair `20261204195606_login_tokens` follows current
  migrations and leaves all recorded migration bytes unchanged.
- The exact retained compiler and both runtime archives match
  `bind-t184-guard94bc2c82.ZXPWE6/retained-toolchain-sha256.txt`.
  No Mesh rebuild or gitlink change.

## Local checks

| Check | Result |
| --- | --- |
| Pinned native API build and compiled Mesh policy regression | PASS |
| Six new active laws; 90 existing active laws preserved | PASS (96 total, 15 preservation comparisons) |
| PostgreSQL 17.11 canonical PostgreSQL migration phase; new pair up/down/up | PASS |
| Restricted runtime role, actual native HTTP health and configured TLS health | PASS |
| Actual provider POST to owned local mock; canonical template, 15-minute hash-at-rest state and browser nonce | PASS |
| Existing verified GitHub address linked to email identity; actual session and committed audit chain | PASS |
| Same link after normal successful confirmation refused, consumed row retained | PASS |
| Second request to a new synthetic address; elapsed link refused, expired row retained without a new session | PASS |
| Real confirmation and request counter rows; loopback bindings and owned fixture shutdown | PASS |

The driver ran once, through the compiled production API entry point with both
sign-in providers registered. PostgreSQL, both native API listener invocations,
and the mock provider bound solely to literal `127.0.0.1`. No real provider
or external email was contacted. The driver models a browser's normal cookie
handling through the native API, not a rendered UI test. It used the actual
`Session.issue_session` and existing append-only platform audit table, and
did not run the historical fixture or adversarial cases. The new-address
request was delivered and expired; successful first-time registration and
full browser onboarding were not exercised in this finite check.

The actual current GitHub route module, OAuth library, session library and
canonical template infrastructure are unchanged. The candidate requires
`shared` on future publication because its commercial changes include the
general API entry point and manifest.

## Evidence

Driver: [auth_email_normal.py](../../services/api/tests/auth_email_normal.py).
Runtime contract: [magiclink README](../../lib/magiclink/README.md).

Raw output, startup and shutdown logs, exact candidate and tool hashes are in
`~/.local/state/t3-pstack/review-receipts/bind-t152-guard7e10692e/`.
The PostgreSQL server log was retained before removal; `pg_ctl` confirmed the
owned server stopped. The temporary fixture was approximately 41 MiB, excluding
retained evidence. Free disk remained above the 12 GiB floor.

Fresh independent review, hosted qualification, existing pending-law work,
actual provider and production configuration, and integration remain open.
No push, PR, dispatch, merge, deployment or release was performed.
