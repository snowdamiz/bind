# T1.5.3 — browser sessions, CSRF and sign-in limits

**2026-12-01: source recovered; offline checks pass; native qualification
NOT RUN.** Recovered the six original package files from
`6459afa605a0cd822415079fd8a4e872e797e668` (`lib/session/` only).
The intended native Mesh revision for this recovery is
`f8050490b4c5729505fa6028deaa2dd2607fb789`. The original integrated source
is provenance, not a passing result for that revision.

## Contract

- The [Session module](../../lib/session/session.mpl) keeps all twelve
  public functions and both returned structs. Only a verified sign-in
  caller may issue a new session. Its independent 32 random bytes are
  represented as lowercase hex in a host-scoped, HttpOnly, Secure,
  SameSite=Lax, Path=/ cookie. PostgreSQL stores the SHA-256 of the
  bytes, not the cookie value. The CSRF tag is a domain-separated
  HMAC-SHA256 derived with Mesh's native Crypto/Secret APIs. The tag is
  compared with `Bytes.secure_equals` after browser-policy checks.
- Authentication looks up and touches the row in one database statement.
  Expiration uses the same authoritative PostgreSQL statement timestamp
  and elapsed seconds throughout the statement (14 days idle, 60 days
  absolute); both cutoffs are exclusive of an expired session. The
  activity timestamp does not move backward. Rotation on role change
  replaces the identifier and CSRF tag while preserving the original
  creation and authentication times; remaining cookie lifetime is
  floored and bounded by the original 60-day lifetime. Sign-in
  replacement is atomic, and sign-out and user-wide revocation delete
  the stored session rows. Callers must deliver the issued cookie only
  to the browser after a successful commit.
- Cookie-authenticated mutations require the configured, exactly
  matching app origin, one JSON content type and the session's CSRF
  tag. The unauthenticated browser sign-in transport checks origin and
  JSON. WebSocket origin policy, CORS, verified identity and browser
  nonce handling of the other sign-in tasks, and the assembled API's
  choice of authenticated route/middleware remain caller responsibilities.
- Confirmations are limited to **10 per rolling ten minutes** per
  trusted ingress client address (§13); the task's eleventh-in-one-minute
  check is a consequence of that limit, not a different one-minute
  policy. The atomic PostgreSQL upsert records admitted attempts across
  API nodes, canonicalizes mapped IPv4, and removes expired entries.
  Commit the reservation even if the later confirmation fails. Database
  errors are not an admission. Pruning removes inactive buckets.

## Canonical schema dependency

The local #8 control-plane account migration
`20261126193942_accounts.up.sql` (Git blob
`844fe7d5f701f8fa96f673b1d5f3e0144420f481`) exactly matches the
same migration at `6459afa` and the local
`origin/bind/control-plane-schema` ref. The implementation uses its
`public.users(id)` and
`public.sessions(token_hash, user_id, authenticated_at, created_at, last_seen_at)`
directly, respecting the 32-byte digest and ordered timestamp constraints.

The additional historical timestamped rate-limiter migration pair
`20261126200440_sign_in_attempts.{up,down}.sql` is **not present in the
recovered #8 migration checkout**. Its historical blobs are
`4795001e9e10b8dedf43fe95c479d53d62af4a72` (up) and
`3cecc56516c244bf5b04a894242829aabe313a2e` (down) at `6459afa`.
The required contract is `public.sign_in_attempts(client_ip inet PRIMARY
KEY, attempts timestamptz[] NOT NULL)` with the historical cardinality
constraint (1 through 10) and recent-attempt index. Recovery of that
canonical pair and its service-role wiring must be coordinated
separately by the parent. This package does not introduce substitute
schema, runtime DDL or a migration change.

## D20 and hermetic regression coverage

`lib/session/mesh.toml` declares `[verify] law_roots = ["laws"]`.
The six active [scalar laws](../../lib/session/laws/policy.law) constrain
the actual `SessionPolicy` decisions consumed by the Session module:
credential length, configured/exact origin, conjunction of browser
transport conditions, CSRF comparison preconditions, bounded remaining
cookie lifetime and the atomic bucket write's affected-row admission.
The independently shaped result laws call no surrogate policy model.

The [five scalar regression tests](../../lib/session/tests/policy.test.mpl)
check the policy constants, boundary values, transport truth table,
credential lengths and affected-row decisions. The [four browser
regressions](../../lib/session/tests/browser.test.mpl) exercise the real
Session entry points with inert fixture digests, normal browser
origins, JSON/plain-text headers, cookie-name handling, an omitted
tag and an obsolete synthetic form. They require no listener or DB.
The scalar laws do not purport to prove the String/Option/list parsing,
native crypto operations, SQL interval arithmetic, DB atomicity or
HTTP transport. Those remain compiled regression/effect checks and
further verification obligations under D20/M17. No law was moved to
a pending root without a real verifier diagnostic.

## Opt-in integration driver

[`lib/session/fixtures/verify.py`](../../lib/session/fixtures/verify.py)
is separate from `meshc test` and `meshc verify`. It checks the exact
native compiler SHA and canonical migration paths before compiling
only its fixture. On an isolated runner it starts a fresh,
loopback-only disposable PostgreSQL cluster, applies the real account
and historical rate migrations, and executes the compiled fixture
against synthetic users. No production DSN or externally supplied
client address is accepted. No issued test credential is printed or
sent to a remote service.

The native DB fixture checks the stored digest, 13-day idle activity
and touch, CSRF, rotation with preservation of sign-in time and cookie
expiry, rejection at 14 idle days and 60 elapsed days, replacement
rollback, sign-out, user-wide invalidation, rolling-window boundary,
canonical address storage and pruning. Expiry fixtures seed timestamps
relative to the database clock instead of waiting days; rotation's
remaining lifetime is bracketed by database clock readings.

The bounded HTTP fixture checks ordinary JSON posts using fixed
documentation-only client addresses and synthetic origins:
a different-origin POST must return 403, ten same-origin confirmations
must return 200 and the eleventh 429 within one minute; a separate group
of 16 concurrent local confirmations must admit exactly ten. The
driver then reverses the rate migration on that disposable database
and verifies its table is gone. These are component checks, not an
assembled API, browser, live service or deployment qualification.
At the target pin `HTTP.serve` binds all interfaces, so use a runner
isolated from external inbound access; the driver clients use
`127.0.0.1`. It serves only the fixture's fixed synthetic scenarios
and does not perform an account action.

## Recovery checks actually run

| Check | Result |
| --- | --- |
| Read-only historical Git tree and public API inventory | **PASS**: all six historical paths restored; 12 public functions and 2 structs retain their signatures/shape. |
| Canonical schema source comparison | **PASS**: account migration byte-identical to #8 and historical tree; both rate migration blobs exist in historical Git objects. No migration edited. |
| Scalar source/configuration checks | **PASS (offline only)**: six law targets resolve to the actual scalar helpers and both production and regression call sites; 567 finite comparisons of the source-derived scalar implementation, law expression and independent oracle, covering Int bounds and Bool combinations. This was a restricted Python scalar-syntax evaluator, not Mesh verification. |
| Package metadata, SQL policy wiring, Python parsing, whitespace | **PASS**: 9 Mesh test definitions, canonical schema paths, strict SQL cutoffs, shared limit constants, and final newlines/no trailing whitespace. |
| `python3 -B -m unittest discover -s lib/session/fixtures -p 'test_verify.py' -v` | **PASS**: 5 offline driver tests (all subprocesses/environment/filesystem probes mocked), including exact revision, missing migration, synthetic connection environment and preflight not starting integration. |
| `python3 -B lib/session/fixtures/verify.py --preflight` | **BLOCKED**, exit 1, names the missing up/down rate migration files. |
| `meshc test lib/session` | **NOT RUN**, exit 127: `meshc: command not found`. |
| `(cd lib/session && meshc verify . --json)` | **NOT RUN**, exit 127: `meshc: command not found`. |
| Native integration | **NOT RUN**: no compiler or complete canonical schema here. |

The recovery checkout's existing Git tree records
`61f423a8a32eff8ab929df84c10411b17e5ff088`, with an empty
`vendor/mesh` directory and no available native compiler. The intended
`f8050490b4c5729505fa6028deaa2dd2607fb789` toolchain was not built
or executed here. No PostgreSQL instance, listener, external service,
real credential, install, additional checkout, Git staging or remote
mutation was used.

## Remaining acceptance

After the parent restores the canonical rate migration pair and
records the native Mesh pin, run these independent checks with the
matching checksum-verified source-built compiler and runtime on an
isolated runner (set absolute `MESHC`, matching `MESH_RT_LIB_PATH` and
`MESH_TEST_RT_LIB_PATH`):

```sh
pin=$(git rev-parse HEAD:vendor/mesh)
"$MESHC" --version
"$MESHC" test lib/session
(cd lib/session && "$MESHC" verify . --list --json && "$MESHC" verify . --json)
python3 -B -m unittest discover -s lib/session/fixtures -p 'test_verify.py' -v
python3 -B lib/session/fixtures/verify.py --mesh-revision "$pin" --preflight
python3 -B lib/session/fixtures/verify.py --mesh-revision "$pin"
```

Record the exact compiler SHA, native test and law results, PostgreSQL
version, and fixture output in this receipt. Require the actual
403/429 checks and the native lifecycle/rolling-window assertions
before marking T1.5.3 complete; run the trusted D20 baseline
preservation and nightly proof replay as required by the repository.


## Current local exact-pin qualification (2026-12-02)

Prepared source `16867ddf0c19666da6439636ef7f9bcc645673fb`
integrates main `7afa32d286d41b74163bf958d8f0d82883bd74e3`
and records Mesh `768c8edf54514d732982a986853ab7a8d55eeb86`.
Both account and sign-in-attempt migration pairs are byte-identical
to their historical `6459afa` Git blobs. The account pair is also
preserved from main.

The checksum-verified Linux/amd64 compiler and runtime ran in a
network-disabled container on macOS arm64:

| Check | Outcome |
| --- | --- |
| Native browser and scalar tests | PASS, 9/9 |
| Active session-policy laws | PASS, 6/6 |
| Trusted-base active law preservation | PASS, 32 verified, 26 retained |
| Python driver tests and real compiler/migration preflight | PASS, 5/5 plus preflight |
| Native fixture build | PASS |
| Native loopback readiness and listener check | PASS |
| PostgreSQL-backed lifecycle and concurrent HTTP qualification | NOT RUN |

The fixture now uses native `HTTP.serve_on("127.0.0.1", port)`;
the hosted private network namespace remains unchanged. Both the
original and corrected binaries returned the actual readiness
response and shut down successfully. The original binary was
observed listening on the IPv6 wildcard; the correction listened
only on IPv4 loopback in actual /proc socket tables. This is a
socket/lifecycle check, not the database/session acceptance gate.

The canonical migrations, policy code, HTTP 403/429 fixture behavior
and all prior regression expectations are unchanged. Track ownership
with the existing shared label passed.

Raw receipts: `/tmp/bind-pr63-local-receipts.gpnUqm`.

- `linux.log`: `3194ce76c5627cfea1f46275e7d3e94ab4c42dda4b42a2ba7d6cba5af03cc5d6`
- `loopback.log`: `9152ea4ef37b775a6a17594d56bfbdc887d51451a038a55b6869ad9a20f4535d`
- `active-preserve.log`: `ee3929b523b75e0e3871090597e469483e536a6800fbed69d867713ff775ef01`
- `loopback.py`: `b7fdb218854456786f198063dcb0b09d9d23ad66d656b5a67ca6a8f0a11e0f66`

No real account, credentials or live service were accessed.
The current PG18.7/session integration and fresh hosted qualification
remain required; T1.5.3 stays open.


### Landed D19 pin qualification

After #66 landed, source `92eedc913ae229194be54b7cc31a1dff3dee6711`
incorporated actual main `57a29987b7f7c0fbeffe8a441c89d424316bdf81`
and records `284e8485a86bb2f172521bd54f7b6b5b37135090`.
The checksum-verified exact-pin compiler again passed all nine native
tests, all six active laws, all five focused driver tests, real
migration/compiler preflight and native fixture build. The source
delta from the older locally qualified task is unchanged apart from
this report. Log `/tmp/bind-pr63-local-receipts.gpnUqm/linux-284e848.log` SHA-256
`8db02cda0d14dee9d97a1c42a2008db94c8564f641e992d3c50201e31e7cada6`.
The hosted PG18.7 lifecycle, real HTTP 403/429 and independent
review remain required for this revision.
