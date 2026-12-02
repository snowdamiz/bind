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


## Current local qualification and checker boundary (2026-12-02)

The prepared source `2d8d5569392fdffbb91719a86bf5598397001c31`
includes landed main `7afa32d286d41b74163bf958d8f0d82883bd74e3`
and records Mesh `768c8edf54514d732982a986853ab7a8d55eeb86`.
The retained exact Linux artifacts were validated by SHA-256, and
tests ran in a network-disabled Linux/amd64 container on macOS arm64.
All 18 native quota tests passed on the recorded pin and on the
separately staged D19 candidate compiler
`284e8485a86bb2f172521bd54f7b6b5b37135090`.

The transition law's comma-separated target/type imports originally
failed P0201. Explicit nominal contexts repair inventory on both
compilers; the actual target now binds with its original signature.
Its body, the original 11 scalar law bodies, production code and
all compiled regression bodies are preserved.

| Law classification on both tested compilers | Targets |
| --- | --- |
| Verified | daily_usage, max_value, quota_admitted, valid_quota_time |
| V0003 (unsupported division/remainder) | rate_retry_seconds, refill_credit, round_up, utc_day, valid_project_limits, valid_reply_timeout |
| V0002 (proof complexity: 500,000 BDD node limit) | reserve_budget |
| V0002 (contextual proof model refuses division in helper) | assess |

Only the six genuine new V0003 obligations moved intact to
`laws-pending/division.law`. The full strict pending gate passed
against the recorded pin, including all inherited pending files.
The two V0002 obligations remain **active and failing**; neither
may be relabeled as unsupported. M17 still needs signed arithmetic,
the reservation proof complexity and the checked reachable-state
premise for the actual typed transition.

Local receipts: `/tmp/bind-pr57-local-receipts.MosqmU`.

- `linux.log`: `dce70b114a3e17b254f6782c3880640ba978131faecb6f525c427bf2c0d05078`
- `context.log`: `fd2296d13831b04bafc36c8d5122dac8b7a319648f6fce4e8bc969d784b1a280`
- `active-final.log`: `bb9eb6978bc008259bb44c35db2ad14e9c7e1de6297f395f83c2f6c5f222a1e6`
- `pending.log`: `4605ee4df9e2ba1a468224b1fc09ed587fec47ff8fce3c6fe67c08db83ceb3cf`

The next-pin checks are exploratory, not D19 merge qualification.
No HTTP load, services, real quotas or credentials were exercised.
The gateway-level two-project flood and Retry-After acceptance
remain unqualified, and T1.3.4 remains open.


## Checked transition premise on the staged D19 pin

Unpublished follow-up `64ac486d767fb362bfc898c410ae151685295591`
inherits the isolated D19 #66 candidate and records Mesh
`284e8485a86bb2f172521bd54f7b6b5b37135090`.
The source-built compiler was downloaded from exact-head #66 workflow
[46828641198](https://github.com/snowdamiz/bind/actions/runs/46828641198);
the published archive SHA-256
`b33ed6bce9839681aff4d009197afe25cc2d29761ac985db5edfe5c99e530c3b`
and every inner manifest entry matched.

The actor now checks the documented reachable input domain with the
same compiled `valid_assess_domain` predicate selected by the
`assess` law. Valid startup limits and retained state preserve the
existing decision path; invalid state or sampled clock fails closed.
The predicate allows older sampled clocks and over-cap retained usage
and excludes out-of-range credit, retained day, negative bytes and
invalid configured limits. Its credit multiplication is guarded by
the signed-safe burst bound. The retained-day maximum follows from
the existing maximum clock divided by 86,400,000 ms/day.

- All 20 compiled tests passed, including 18 prior cases and two
  new domain boundary regressions.
- All five supported active laws verified with independent verdicts
  and five matching project-bound proof replays, including the new
  predicate. Predicate requirement digest:
  `7df963c8bb0e5a5a8e54de5c2a9cfe0cfe0d5af028c830d478a7fb09ee7b09e6`.
- The actual assess law now inventories with checked source-bound
  premise; its body is unchanged. Requirement digest:
  `10bcdc9534f6b571f580eead5e8eff21750a8b8edcb7b84e8f1ba6a8ee662abd`.
  It remains V0002 at signed division in its reachable helper.
- The reservation law remains V0002 (BDD node limit); no proof
  emitted for either failing obligation.
- The final exact-source pending gate passed on the staged pin.

Logs: `next-premise.log` (`94d69b40235f4fc3253e248e94836c4e35bf4b7095981beb62bd8eb485f926a0`),
`next-premise-verdict.log` (`fa91549e4506d32fb180406050e85e40b2fd2c2c1b9097d055eb87f023a69119`),
`next-premise-pending.log` (`1799a5da5e0e647bc8d248ecdf83714ac96d0ed9a81d8b41fbb1d58baea089e0`).
Five replayable proof artifacts are in the local receipt directory.

The new predicate does not prove reachability, division semantics,
or the transition itself. Fresh independent review of this
follow-up, D19 integration and further M17 work remain mandatory.
No push, live test or hosted qualification is claimed.
