# Ingest quota policy (T1.3.4)

**Recovery implemented; native qualification pending.** Restored
`lib/ingestquota/` from `6459afa`, preserving the `IngestQuota` interface,
per-project Mesh service actors, fixed-point refill, UTC-day quota, and
injectable clock. Local checks in the recovery checkout did not execute
the compiler: see the evidence below. This is not an HTTP or production
gate result.

## Contract and scope

- A configured project owns its own token balance and daily enforcement
  counter; an authenticated project ID is supplied by the caller. At
  admission the actor computes both reservations and commits neither
  unless both fit. Rejected requests can advance clock/refill observation
  but do not spend either budget. Refill uses the monotonic clock and
  saturates at the burst; daily usage resets only on a strictly later
  UTC day. Regressing clocks do not create extra budget.
- Both rate and daily policy use caller-supplied metered bytes, not
  compressed wire bytes. Section 13 defines these as the sum of
  `billable_bytes(RawRecord)` for scrubbed, eligible records (with a
  200-byte minimum per record). Section 6's preliminary wire-size and
  admission checks are distinct from the metered reservation before
  durability. This package does not calculate record sizes or decode
  requests.
- `UsageSnapshot` seeds the current day's enforcement total; a missing
  entry is zero, a past-day snapshot is ignored, and a future or
  negative current-day input is rejected. The actor then adds local
  reservations. The counter is a conservative, node-local estimate,
  not the count of accepted durable records. It must not be used for
  billing, and ambiguous outcomes can conservatively retain reservations.
  The exact billing ledger is written by the loader (sections 6 and 13).
  Maintaining the historical actor across key-cache refreshes is
  important: refreshing shared totals must reconcile local reservations
  without double-counting already reflected usage or restoring spent
  token credit. Periodic ledger reconciliation, durable accept/reject
  counters and trailers belong to the gateway enforcement-counter
  integration (T1.3.7); this recovery provides the startup seed and
  per-project admission policy only.
- `RateLimited(seconds)` and `DailyQuotaExceeded(seconds)` are the
  typed outcomes for the gateway's 429 and integer `Retry-After` header.
  The delay is rounded up, at least one second, and a daily denial
  covers both the next retained UTC-day boundary and token refill.
  A request larger than the configured burst or its entire daily
  allowance cannot become admissible unchanged merely by waiting.
  `QuotaUnavailable` is fail-closed, mapped to overload/unavailable by
  transport integration, not to `Admitted`. Admission itself does not
  authorize an HTTP 200 before durable acceptance.
- Section 14's per-key/source-IP policy, separate device-key quota,
  and Cloudflare rule are additional gateway controls; the project
  actor is not a replacement for them. The section 13 monthly/organization
  hard cap and `keep_errors` policy are also separate from the daily
  spike guard. Multi-node enforcement is approximate; nothing here
  changes the invoice hard cap or treats a denied request as revenue.

All implementation is Mesh (D21). The bounded `Job.async` is used only
to isolate a request-scoped actor call, not as a background queue; no
worker queue or alternative to durable Mesh Jobs (D22) is introduced.

## Tests and laws

The 14 Mesh tests use isolated synthetic projects, including a fixed
clock and small 200-byte metered reservations. The isolation test makes
only a handful of local calls: project A returns `RateLimited(2)` and
`RateLimited(1)` after spending its bucket, while B spends its own
credit and refills independently. Three local concurrent reservations
test atomic daily admission: exactly two 200-byte admits fit A's
400-byte cap; the third returns `DailyQuotaExceeded(86400)`, while B
retains its own 400-byte budget.

Other tests cover fractional refill and whole-second rounding, midnight
and backwards wall/monotonic clocks, combined delay, startup seeds and
over-quota seeds, oversized/negative/unknown requests, timeout and
invalid clock/limits. Pure regression tests call the same compiled
helpers as the actors, including signed Int boundary cases.

D20: `mesh.toml` declares `law_roots = ["laws"]`. The 10 active laws
in `lib/ingestquota/laws/policy.law` specify the reservation primitive
(including bounds on the new consumed amount), the actual conjunction
of burst/daily/token reservations, refill saturation, ceiling division,
clock/day behavior and configuration bounds. The typed actor transition
uses these helpers; concurrency, the assembled decision and timeout
effects still need the compiled regression tests. No law has been moved
to a pending root without checker diagnostics.

## Reproduce and qualify

Using the compiler built from the recorded Mesh gitlink (D19), from the
repository root:

```sh
meshc test lib/ingestquota
(cd lib/ingestquota && meshc verify . --json)
```

Recovery checkout evidence (2026-12-01):

- `git ls-tree HEAD -- vendor/mesh` recorded
  `61f423a8a32eff8ab929df84c10411b17e5ff088`; the submodule source checkout
  was absent/empty.
- Both targeted commands above exited 127, `meshc: command not found`.
  No compiled tests or laws passed here, and no verifier-unsupported
  diagnostic was obtained. The parent must run these commands with
  the qualified candidate compiler and record its exact SHA and outputs
  before accepting T1.3.4.
- Static source/config inspection found all 10 law targets declared in
  the implementation and called by regression tests. All five recovery
  files passed the whitespace check. This is not Mesh verification.
- No HTTP listener, real flood traffic, live endpoint, database, secret,
  infrastructure, install or full-repository build/test was used.
  The package fixtures exercise the typed 429 outcomes and delay values;
  transport-level header/status mapping and deployment qualification remain
  outside this recovery.
