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


## Current-main source composition and focused qualification plan (2026-12-02)

**Source composed; qualification not run.** The local source-only merge
`4dac0ab8f34aa0346b6fb1835be20ca8b6a77542` (tree
`f6ab6d96af192610e96cf3b63bc6cb7da591ddcd`) joins the retained checked-premise
handoff `0a6ce1adac589dfdf3cbbb8e2575d8ebce5e0471` and Bind main
`8194b459e1d006babcfe783425bb66a00edb1fca`. Published #57 head
`1cc3456fffbc67bf9a290cec325d7525312ab5f3` remains an ancestor.
All seven package files and the gate report at the source merge are
byte-identical to the handoff. The only addition beyond that merge is
this qualification plan. The main-side gitlink is
`ebd49fece6a0d000604eb2c4c7e4b1b20c587469`; no arithmetic
draft pin is included. All law bodies, roots, policy, actor behavior and
regression tests remain unchanged. The prior 20 tests, five independent
proofs/replays and pending-gate result belong to the earlier staged
`284e8485a86bb2f172521bd54f7b6b5b37135090` compiler, not this pin.

### Toolchain and evidence boundaries

1. **Recorded pin:** qualify the exact source merge with a native Linux
   x86-64 compiler and its normal/test runtimes from the landed D19
   `ebd49fece6a0d000604eb2c4c7e4b1b20c587469` artifact.
   Match exact source/build provenance, archive SHA-256, inner
   `SHA256SUMS`, `mesh-pin.txt` and `meshc --version` (full git SHA).
2. **Future compiler, separate diagnostic:** Mesh supplemental source
   `13ab66b2` and diagnostic workflow run
   [46899214795](https://github.com/snowdamiz/mesh-lang/actions/runs/46899214795)
   are reported successful in the handoff. The independent evidence
   audit is in progress. The full supplemental source SHA and artifact
   manifest were not present in the narrow local Git inspection. Require
   the audited exact run/head, full SHA, verified compiler archive and
   matching runtimes before using this compiler; do not use a branch
   name, short SHA alone or a binary from another run. Run against
   the **same** immutable quota package bytes in a separate diagnostic
   lane. The authoritative Mesh Q gate has not run. Neither the assess
   obligation nor automatic round_up admission is closed. This lane
   is off-pin and not D19, PR law qualification or a promotion.
3. Record the actual candidate commit, tree, package tree, gitlink,
   compiler source SHA, manifest/archive and binary/runtime hashes,
   platform, commands, stdout, stderr, exit codes, inventory and proof
   digests for each lane. Use disjoint fresh output directories.
   Do not reuse older receipts or proof files. This plan does not
   authorize a new gitlink, checkout, build, install, dispatch or push.

### Focused package commands (future authorized native runner)

Materialize only the committed package with Git archive, outside the
candidate checkout. Keep the complete `laws/` root and tests intact for
the actual package run. For each audited compiler artifact, set
`MESHC` to the absolute compiler binary and
`MESH_RT_LIB_PATH` / `MESH_TEST_RT_LIB_PATH` to its matching archives.
Use a fresh `SRC` and `OUT` directory per compiler, both outside the
checkout. The following commands are a plan, not execution evidence:

```sh
git archive 4dac0ab8f34aa0346b6fb1835be20ca8b6a77542 lib/ingestquota | tar -xf - -C "$SRC"
P="$SRC/lib/ingestquota"
"$MESHC" --version
"$MESHC" test "$P" --json
"$MESHC" verify "$P" --backend native --list --json
"$MESHC" verify "$P" --backend native --json
"$MESHC" verify "$P" --backend native --json --verdict --emit-proof "$OUT/proofs"
# For each emitted .mesh-proof.json, with an explicit expected target:
"$MESHC" replay "$ARTIFACT" --project "$P" --verdict --json
```

Capture each exit status and both streams independently (including
nonzero exits); continue collecting diagnostic evidence after a known
failure without turning its exit into success. Check exactly 20 passing
compiled package tests, no failed/skipped tests, and an inventory of
seven active requirements. Record native and independent verdicts for
every target below, including file/span, function/arity/signature,
requirement digest, status, reason and the matching compiler diagnostic
code/name/message/location. Preserve and compare the actual current-pin
inventory on the future compiler with
`verify "$P" --backend native --json --preserve "$CURRENT_ACTIVE_INVENTORY"`;
a digest, binding or preservation mismatch is a blocker to investigate,
not grounds to replace the law. Replay each newly emitted artifact
against the unchanged complete package with matched project and
independent verdict, comparing its exact target and requirement digest.

| Active file | Exact target (IngestQuota) | Earlier 284e diagnostic, not a new result |
| --- | --- | --- |
| laws/policy.law | valid_quota_time/2 | verified |
| laws/policy.law | max_value/2 | verified |
| laws/policy.law | daily_usage/3 | verified |
| laws/policy.law | quota_admitted/3 | verified |
| laws/domain.law | valid_assess_domain/4 | verified, source-bound proof |
| laws/policy.law | reserve_budget/3 | V0002, 500,000 BDD node limit |
| laws/transition.law | assess/4 | V0002, division in reachable helper |

The tool has no per-target CLI selector at the landed pin; inspect the
individual result and diagnostic for each exact target, not the overall
exit as a proxy for individual success. If extra isolation is needed,
use separate disposable copies with just the exact target import and
unchanged law/proof block; for assess keep the entire transition file,
its contexts and its checked source-bound premise. Require the isolated
inventory target and digest to match the intact source. Such a slice
is diagnostic only. There must be no committed root/body change.
Check the previously recorded domain and assess requirement digests
above against the new inventories. Do not collapse a failure into
unsupported or infer an assess proof from the domain predicate.

### Pending arithmetic targets (separate diagnostics)

Use another fresh copy of the same archived package per compiler.
Only in that copy set `[verify].law_roots = ["laws-pending"]`, selecting
the unchanged `laws-pending/division.law`. Leave the original active
root on the real source untouched. Run:

```sh
"$MESHC" verify "$PENDING_COPY" --backend native --list --json
"$MESHC" verify "$PENDING_COPY" --backend native --json
"$MESHC" verify "$PENDING_COPY" --backend native --json --verdict --emit-proof "$OUT/pending-proofs"
# Replay any emitted proof with --project "$PENDING_COPY" --verdict --json.
```

Compare the six exact targets and requirement digests using the
inventory and target-specific diagnostic receipts (not the exit
alone): `valid_reply_timeout/1`, `valid_project_limits/3`,
`utc_day/1`, `round_up/2`, `refill_credit/4`,
`rate_retry_seconds/2`. All six were V0003 on the earlier pins;
their status on the current and future compiler is unknown. Check the
unique exact V0003 LawUnsupported diagnostic and source span against
each unverified target, as required by
`scripts/ci/check-pending-laws.py`. A V0002, falsification, binding
mistake, crash, resource failure, unmatched diagnostic or missing
target is not a pending qualification. If a target now verifies,
record its independent proof and matching replay; the strict pending
gate must fail on that now-verifiable obligation until a separately
reviewed promotion. In particular, a supplemental arithmetic proof
or a favorable diagnostic for a different/helper target does not
establish that the unchanged automatic `round_up/2` law is admitted.
For ambiguously aggregated diagnostics, repeat using the single
unchanged law and its exact import in a fresh scratch pending root;
match its inventory digest back to the intact six-law file.

The focused pending-root check is not the repository-wide strict pending
gate. That gate also binds the compiler version to the gitlink, so do
not run or reinterpret it with an off-pin compiler. Before ordinary
qualification, use the trusted base inventory and the real candidate
pin for the existing CI active/preservation and strict pending checks
without exceptions, and run the complete required checks. Any remaining
active failure means the package and full law gate are not qualified,
even if all focused supported proofs replay. A full green diagnostic
would still not replace the independent review, authoritative Mesh Q
gate, D19 acceptance or gateway-native HTTP flood check (429 and
Retry-After, second project unaffected). T1.3.4 remains open.


## Actual current-pin focused diagnostic and independent receipt audit

**Receipt integrity and scoped native execution audit PASS; Bind #57
remains NOT QUALIFIED.** Run
[46925282380](https://github.com/snowdamiz/bind/actions/runs/46925282380),
attempt 1, used temporary diagnostic head
`fc1c0a461b62a30cf4ba15fcf2135655651af814`, direct child of reviewed
source `8e1b2525b4d6e5f3031755019a217d06d6dca1aa`. It inherited the
actual D19 gitlink `ebd49fece6a0d000604eb2c4c7e4b1b20c587469`
and the identical seven-file package tree
`3c7ac9a76a7d13798de93183473156b6ebdb62c1`. Only the temporary
workflow differed (append-only diagnostic job); its original
registered bytes and gates stayed intact. This evidence append changes
no package source, law root, requirement, test or gitlink.

The ordinary toolchain job 143618198117 built the pinned Linux x86-64
compiler from source (cache miss; Rust 1.99.0, pinned LLVM 21.1.8),
verified the inner manifest, ran the hello smoke and completed 25
regression suites. Diagnostic job 143627543924 authenticated the
same-run toolchain artifact 15631607712, SHA-256
`b4b04ba58024db8ab78d4acd48976a1a9dd974d8fec11307c7b7f99d0abc468b`.
Compiler `meshc 0.1.13` identified the full recorded gitlink.
Binary and runtime archive SHA-256 values:

- compiler: `8ad81b11fca50f87ef4e552ad36cedd672e00cd9cfd9499ce422615aadb98b98`
- normal runtime: `c13cd0a4e2e01e3139eeaaaaa929dfc6988d1ec1e33f160e48cd56de207f8dcb`
- test runtime: `95d890984f0fb19ad26a5192fc272038dea24fbb78cb52984ecfc00df80bd95f`

All 20 named compiled package tests passed twice, once in the ordinary
toolchain suite and again in the fresh focused package run. No failed
or skipped quota tests. The 13 full law requirement identities,
including exact signatures, digests and source locations, match the
retained historical projection. The independent audit also matched
every fixture hash to the immutable package. These are actual scoped
Linux executions; the independent audit checked retained raw
receipts and proofs, not a new local binary execution.

| Actual target(s) | Native | Independent native | Reference |
| --- | --- | --- | --- |
| valid_quota_time, max_value, daily_usage, quota_admitted, valid_assess_domain | verified | verified, project replay matched | verified |
| reserve_budget/3 | V0002 | V0002 | verified |
| assess/4 | V0002 | V0002 | V0002 |
| all six pending: valid_reply_timeout, valid_project_limits, utc_day, round_up, refill_credit, rate_retry_seconds | genuine V0003 | genuine V0003 | genuine V0003 |

Five distinct proof artifacts match their requirements and obligation
digests, and each replay returned exit 0, `project_match=matched`,
`independent_verdict=true` and `native_second_checker`. There
is no native proof for reserve_budget, assess or any pending target.
The domain predicate proof is not a proof of assess.

The unchanged active `reserve_budget/3` requirement
`507faf73482690cb5516bab51de804de78a039d1799c31c8c06e0ad562e8a65f`
remains V0002: scalar decision BDD nodes limit exceeded (500000).
The reference result verifies this requirement but does not close the
native checker failure. The unchanged active `assess/4` requirement
`10bcdc9534f6b571f580eead5e8eff21750a8b8edcb7b84e8f1ba6a8ee662abd`
remains V0002 in all three verification modes: contextual nominal
model admission refuses implementation helper refill_credit ->
round_up -> binary operator Div at ingest_quota.mpl:215. Neither
active V0002 is a pending classification or a counterexample.
All six pending automatic targets returned unique matched V0003
unsupported diagnostics in all three verification modes. There
was no falsification, unexpected pending verification, timeout,
missing target or unaccounted error. All 14 command receipts are
complete. Both inventory commands and tests exited 0; every actual
verification mode exited 1; five replays exited 0. There was no
preservation run: all reports had `preservation=null`.

Durable coordinator evidence:

- `.build/plan-coordination/pr57-current-audit/AUDIT.md`
  SHA-256 `bb032ab41f1181960ff056deeb41144cd443c8a49d0fb57e18f667b7ebc4eb61`.
- `classification.tsv` in the same directory, with all 13 signatures,
  digests and actual per-mode results, SHA-256
  `c495ab224f3bbecb4b09800b14bb9a4fce8a532dc68d92c113e24d6982441c22`.
- `receipt/active-inventory.stdout`, entire actual seven-law
  inventory SHA-256
  `aec42040fbb32fc07643e68c9911fbc8627e695ce34a5201eafd4f3993eed6b8`.
- `receipt/pending-inventory.stdout`, entire actual six-law inventory
  SHA-256
  `64862d9b4418a8f9f3931ac4512f4bdc84ccc5f93e6bb0910e4ba9ebd7224f26`.
- Retained receipt ZIP `.build/plan-coordination/receipts/bind-15631174522.zip`
  (artifact 15631174522, 79,358 bytes), SHA-256
  `934552f83d043a04c5e1668b03f45050f6ddcf9a6afc0b9cf5e7bf4cfe14c291`.
  All 85 unique ZIP members and CRCs, copied bytes and 84 inner
  file hashes were independently verified. `receipt/receipt.sha256`
  SHA-256 is
  `a53dd4b113cef90cb17e575f3891738dc7249b99640e6427832d1933a1f5de36`.
  The original historical logs had disappeared; their previously
  hash-verified projection is retained and matched, not newly
  authenticated from missing log bytes.

### Q2 source-only diagnostic preparation; do not dispatch yet

Q1 `13ab66b2d5b90e0fe033dcb8d07abf9bb80413d4` had a successful
supplemental diagnostic but failed authoritative run 46917503995
(fixture CRLF, an actual previously unsupported falsification, and
pinned syn syntax). It is not a qualification candidate.

The separately reviewed Q2 source
`8e4f4f055904efd563dc79f6f57f992895781655`
on `qualification/m17-arithmetic-source-8e4f4f05` is the only
hypothetical successor considered here. Its authoritative run
[46926081447](https://github.com/snowdamiz/mesh-lang/actions/runs/46926081447)
and supplemental run
[46927238938](https://github.com/snowdamiz/mesh-lang/actions/runs/46927238938)
were still in progress in the retained coordinator metadata.
No Q2 qualification or successful execution is claimed.

Any temporary Q2 diagnostic remains separate from this source-only
record. In addition to the preserved full-package tests and per-target
active/pending checks, it must use the exact authenticated current
seven-law inventory bytes above with native `--preserve` on the
entire unchanged active root. It must retain the preservation report,
all verdicts and actual nonzero exit statuses, check every current and
historical requirement identity, and separately execute the entire
six-law scratch pending root. Actual unchanged automatic round_up/2,
contextual assess/4 with its source-bound premise, and native
reserve_budget/3 are not replaced by auxiliary lemmas or detached
fixtures. Only genuinely verified native targets get independent
project-bound proof replay; a newly verified pending target is
reported as such without reclassification or promotion.

The coordinator may dispatch only after actual authoritative and
supplemental Q2 evidence have received independent audit and a
fresh protected review of the exact temporary diagnostic. Neither
temporary workflow nor hypothetical gitlink may merge. The ordinary
candidate-pin/trusted-base law gate, strict repository-wide pending
gate, required checks and real two-project gateway-native HTTP
flood (429 and integer Retry-After, second project unaffected) remain
mandatory. No policy, gate or acceptance criterion changes; T1.3.4
remains open.


## Actual Q2 off-pin diagnostic and terminal receipt audit

**Authenticated receipt integrity, exact identities, scoped compiled tests
and whole-active preservation PASS; collector completeness and Bind
candidate qualification FAIL.** This section records off-pin evidence,
not a D19 pin change or a promotion. The current evidence-only source
has been composed onto landed R7 Bind main
`2808d0af50f51790d4e0a0f396e3d0a66fbff27a` via source merge
`4275360d6f05c795d4ee028952f6a53fffecacb9` (tree
`8bfbf45ed9143154814ff6d00c09c481096e71bc`). The current actual gitlink remains
`ebd49fece6a0d000604eb2c4c7e4b1b20c587469`; the immutable quota package tree
`3c7ac9a76a7d13798de93183473156b6ebdb62c1`, all law roots, code and tests are unchanged.

Actual diagnostic run
[46932618502](https://github.com/snowdamiz/bind/actions/runs/46932618502),
attempt 1, completed failure. Its never-merge diagnostic head
`c6e88ab0a74c2f5a6680a994af0219bac31436bf`
(tree `6617de1c335675e00e19eff10a557bdb8c8a9c78`) is the direct
child of hypothetical gitlink-only parent
`ce8172c727a6876b6a7c2b571cf00fbae18c8f26`. That parent inherited
the exact prior reviewed evidence source
`f340392d4a081655ccc67434fe9a6c9b707873a3` and selected Q2 Mesh
`8e4f4f055904efd563dc79f6f57f992895781655`. The temporary
workflow was append-only; the actual seven package blobs match the
reviewed source and historical package. The diagnostic changed no
requirement, law class, contextual premise, production behavior or
test. It is not a qualification run against the live PR head.

Toolchain job 143645403926 succeeded on Linux x86-64, with a cache
miss, exact pinned source build, six inner manifest checks, exact
compiler version and hello smoke. All 25 Bind regression suites
completed; the same 20 named quota tests passed twice (ordinary
toolchain and fresh focused package), with no failed or skipped
quota tests. Source/service smoke steps were skipped by default.
Diagnostic job 143649335666 authenticated the same-run toolchain
artifact 15635677600 (103,916,244 bytes), SHA-256
`551c68f049bd178e5715b8ed20a7e8b4609dc211e8566ad718fefcc35b097732`.
The exact Q2 compiler SHA-256 is
`85b7db300a43ff4b17e24cf5a519a2d3d3aa4a99b912e273a1aaef62853bb85c`;
matching normal and test runtime SHA-256 values are
`c13cd0a4e2e01e3139eeaaaaa929dfc6988d1ec1e33f160e48cd56de207f8dcb`
and
`95d890984f0fb19ad26a5192fc272038dea24fbb78cb52984ecfc00df80bd95f`.
The native lanes explicitly selected native; the reference lane
used hash-pinned Z3 4.15.7 and Lean 4.36.0, not native certification.

Both complete actual Q2 inventory streams were byte-identical to the
earlier ebd49fe raw inventory files and the embedded baselines:
active seven SHA-256
`aec42040fbb32fc07643e68c9911fbc8627e695ce34a5201eafd4f3993eed6b8`,
pending six SHA-256
`64862d9b4418a8f9f3931ac4512f4bdc84ccc5f93e6bb0910e4ba9ebd7224f26`.
All 13 full identities (including law/declaration spans and the
domain proof location) match. Each of the three active verification
modes applied `--preserve` against the entire earlier actual seven-law
inventory and returned `preserved=true, changes=[]`. All six active
project-bound replays independently retained that whole preservation
check. Pending verification selected only the scratch pending root,
with preservation null. Preservation is not a proof of every law.

| Actual unchanged target(s) | Q2 native | Q2 independent native | Q2 reference |
| --- | --- | --- | --- |
| daily_usage, max_value, quota_admitted, valid_assess_domain, valid_quota_time | verified | verified and replay matched | verified |
| reserve_budget/3 | verified | verified and replay matched | verified |
| assess/4 | V0002 | V0002 | V0002 |
| utc_day/1, valid_project_limits/3, valid_reply_timeout/1 (still pending) | verified | verified and replay matched | verified |
| round_up/2 (still pending) | V0002 | V0002 | V0203 |
| refill_credit/4, rate_retry_seconds/2 (still pending) | genuine V0003 | genuine V0003 | genuine V0003 |

The six active and three pending native proof artifacts each matched
the expected full requirement and obligation digest, and their nine
project replays returned exit 0, empty stderr,
`project_match=matched`, `independent_verdict=true` and
`native_second_checker`. No proof was emitted for unresolved or
unsupported targets. No local independent binary replay was performed.

- **reserve_budget/3**: the exact active requirement
  `507faf73482690cb5516bab51de804de78a039d1799c31c8c06e0ad562e8a65f`
  now verifies on Q2, including the 8,556,067-byte factored scalar
  BDD proof SHA-256
  `b0071635fd982c0479d6b88fa74c21dc6ad4c65fb8f022b84d846eae08aefb27`,
  obligation digest
  `4282dbaa31218dcd9c80e569cc080e623177402a38dd8c6af6fed971022f43d9`,
  and matched full-preserve replay. This is exact off-pin evidence,
  not a resolution of the current ebd49fe 500000-node V0002.
- **assess/4**: still V0002 in all modes, contextual nominal
  proof-model admission refused for the actual implementation helper
  refill_credit -> round_up -> binary operator Div at
  ingest_quota.mpl:215. The unchanged actor premise predicate proof
  does not prove the transition. Keep assess active and unresolved;
  contextual admission research is separate.
- **round_up/2**: the exact unchanged automatic requirement
  `ba590c8c70b21a9898c68b3491c3c421027bc6274feabf0d9c15b8270c890fb0`
  now refuses native and independent verification at the 500000-node
  scalar decision BDD cap (V0002). Reference reports V0203,
  `solver time budget exhausted`. This is a genuine solver-internal
  time budget exhaustion, not the outer command timeout, a counterexample,
  unsupported V0003, missing output or a crash. No proof exists.
  Observe exact actual automatic-law extraction next; detached
  helpers and auxiliary arithmetic certificates are not substitutes.
- **refill_credit/4 and rate_retry_seconds/2**: both remain genuine
  V0003 in all modes (eager bindings, arguments, case or discarded
  statements in division/remainder admission); do not move or
  relabel them.
- **Future promotion candidates only:** utc_day/1,
  valid_project_limits/3 and valid_reply_timeout/1 now verify in all
  modes with independent native project-bound replay. They remain
  in the pending root on disk. Any later promotion requires actual
  authorized Mesh landing, ordinary qualified D19 pin, exact
  current-pin re-verification and separate scoped review; the
  resulting real candidate must pass ordinary strict qualification.
  The strict pending gate must refuse newly verified obligations
  while pending, and also refuses round_up's non-V0003 results.
  Do not move any source law now.

All 18 raw command receipts are present and complete as command
receipts (12 exit 0, six exit 1, no outer timeouts or launch errors).
The collector correctly failed: its sole problem was
`pending-reference: unexpected diagnostic round_up`, the actual
V0203 above. The bounded receipt upload passed. Receipt integrity
PASS is not collector completeness or candidate qualification PASS.

Durable independent audit and exact artifact receipts:

- `.build/plan-coordination/pr57-q2-actual-audit/AUDIT.md`
  SHA-256 `a6bd63830d5d1cdf58494a0ec1d2ef0fe720b80f2f7a3e71fb46f0f7962d605d`.
- `classification.tsv` (all 13 exact signatures, identities and
  verdicts) SHA-256
  `8de59d8840b30de4e1d4cdec6422cc6ef8272ced9e7858850666b6797745aa1d`;
  `proofs.tsv` (all nine artifact/obligation/replay bindings)
  SHA-256 `d0ee4bf85e4fa77e7f3aeb80ae7d26c78385c9a53ee295800da569be0f15bd14`.
- `AUDIT-SHA256SUMS` SHA-256
  `4b01d6da52d751ff9116e43446aafb383963e7f46320376d5a94db403ec01683`.
- `.build/plan-coordination/receipts/bind-15636292290.zip`,
  artifact 15636292290 (1,531,538 bytes), SHA-256
  `a8552459cf065392335e455a3bc894f0bea087a02dbbf99722279b75d8af6c6b`.
  Rechecked 111 unique regular ZIP entries, CRCs, all 110 inner
  hashes and retained loose raw files. Its `receipt.sha256`
  SHA-256 is
  `180761d0f040a178800b1df117cfda7832227fa45311a6bb3dd7508d57073d11`.
  Proof contents remain in the archived receipt.

The exact Q2 authoritative run 46926081447 and distinct supplemental
run 46927238938 completed successfully and each has a separate
independent scoped evidence audit. The retained comparison showed
Mesh main had not integrated Q2. Neither source-level audit,
off-pin Bind diagnostic nor its five previously supported and four
new proof results is a normal Bind/D19 acceptance. The actual
landed R7 main still records ebd49fe. The actual automatic
round_up extraction observation and contextual assess research
remain separate next steps. The ordinary trusted-base/candidate
active preservation and law gate, strict pending gate, required
checks, fresh review and real T1.3.4 two-project gateway-native
HTTP flood (429, integer Retry-After, unaffected second project)
all remain required. **No combined acceptance, promotion, merge
or T1.3.4 completion is claimed.**
