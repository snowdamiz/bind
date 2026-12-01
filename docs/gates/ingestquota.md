# Ingest quota policy (T1.3.4)

**Recovery and R1 corrections implemented; native qualification pending.**
Restored `lib/ingestquota/` from `6459afa`; R1 builds on `7ef8ad7` (Bind
#57), preserving the `IngestQuota` interface, per-project Mesh service
actors, fixed-point refill, UTC-day quota, and injectable clock. R1 adds
a composed transition law and corrects retry timing for clock regression.
Local checks in the recovery checkout did not execute the compiler: see
the evidence below. This is not an HTTP or production gate result.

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
  If refill is needed after the injected monotonic clock regresses, the
  rate delay includes the time to catch up to the retained watermark
  before any new refill can accrue. It rounds the sum of catch-up and
  refill nanoseconds once, using whole seconds and fractional remainders
  so even two maximal Int delays cannot overflow. A clock regression
  alone adds no rate delay when retained credit already covers the cost.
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

The 18 Mesh tests use isolated synthetic projects, including a fixed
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

R1 retains all 14 original tests and adds four. Direct calls to
`assess` check the returned decision and every state field through
daily and rate denials, exact-limit admissions, fractional refill,
saturation, oversized batches and day rollover with regressing clocks.
The maximal-Int case checks both denial outcomes when the required
nanoseconds exceed Int, an unchanged daily rejection with enough held
tokens, and an admission exactly up to the daily Int limit. The
injected-clock actor regression checks both denial delays with a 3.5 s
watermark lag and 0.5 s refill: the delay must be four seconds, and
requests still lacking credit one second earlier remain denied.

D20: `mesh.toml` declares `law_roots = ["laws"]`. The 11 scalar laws
in `lib/ingestquota/laws/policy.law` specify the reservation primitive
(including bounds on the new consumed amount), the actual conjunction
of burst/daily/token reservations, refill saturation, ceiling division,
clock/day behavior, configuration bounds and overflow-safe combined
retry rounding. `lib/ingestquota/laws/transition.law` specifies the
actual `assess` state-and-decision tuple on reachable actor inputs:
calculate available tokens and remaining daily bytes independently,
observe both clocks without regression, reset only on a later day,
admit only when both budgets and the burst fit, and leave the observed
budgets unspent on denial with the applicable delay. The actor calls
this same pure transition. Concurrency and timeout effects also need
the compiled Mesh tests.

The new typed law is in the active root, not a prose placeholder.
Qualification must determine whether the candidate checker supports its
struct, tuple and sum types. Only if it reports a genuinely unsupported
new law, record the exact diagnostic and location, move that law to
`laws-pending/` and open the M17 follow-up (keeping its regression).
A falsified law or verifier defect instead requires investigation/fix.
No law has been moved to a pending root without checker diagnostics.

## Reproduce and qualify

Using the compiler built from the recorded Mesh gitlink (D19), from the
repository root:

```sh
meshc test lib/ingestquota
(cd lib/ingestquota && meshc verify . --json)
```

Recovery/R1 checkout evidence (2026-12-01):

- The restored source revision `6459afa` recorded Mesh
  `61f423a8a32eff8ab929df84c10411b17e5ff088`. The R1 base `7ef8ad7`
  records Mesh `f8050490b4c5729505fa6028deaa2dd2607fb789`
  (`git ls-tree 7ef8ad7 -- vendor/mesh`); this is the qualification pin
  for that PR base, not the older restoration source pin. The local
  recovery checkout's HEAD still records the older pin, and its submodule
  source checkout is empty.
- Both targeted commands above exited 127, `meshc: command not found`.
  No compiled tests or laws passed here, and no verifier-unsupported
  diagnostic was obtained. The parent must run these commands with
  the qualified candidate compiler and record its exact SHA and outputs
  before accepting T1.3.4.
- Static source/config inspection retained all 14 original test bodies
  and all 10 original law bodies byte-for-byte; the scoped files passed
  whitespace checks. Offline Python arithmetic models checked 10,121
  combined-delay cases against exact integer arithmetic and 20,000
  synthetic valid-state transitions against an independent reference.
  The latter preserved every admission category and post-state from the
  previous model, with no shortened retry delay. These are supplemental
  model checks, not execution of the Mesh artifact or law verification.
- No HTTP listener, real flood traffic, live endpoint, database, secret,
  infrastructure, install or full-repository build/test was used.
  The package fixtures exercise the typed 429 outcomes and delay values;
  transport-level header/status mapping and deployment qualification remain
  outside this recovery.
