# T1.3.6 — SDK durable acknowledgement cache recovery

**Status: source recovered and focused static checks passed (2026-12-01).
Native Mesh and gateway/loader acceptance pending.**

Source: archived integrated Bind commit
`6459afa605a0cd822415079fd8a4e872e797e668`,
`lib/gatewaybatch/sdk_retry_cache.mpl` (introduced in `02b8d1c`).
The historical integration receipt was `docs/gates/gateway-sdk-retries.md`
in that tree; its old MinIO and compiler results are historical only.
Current contract: [section 6](../plan/06-ingest-storage.md), T1.3.6
in [section 21](../plan/21-task-breakdown.md), and the D20 law gate in
[section 17](../plan/17-testing-evaluation.md).

## Recovered artifact and integration boundary

- [SDK cache](../../lib/gatewaybatch/sdk_retry_cache.mpl): the historical
  timestamp map and bounded insertion-order confirmation queue. The
  cache lives on a gateway node, not in Postgres or in an SDK. Default
  capacity is 1,250,000 confirmation records (1,200,000 at 2,000/s over
  ten minutes, plus headroom). A smaller test cache executes the same
  transition, with its limit clamped to 1 through 1,250,000.
- The [manifest](../../lib/gatewaybatch/mesh.toml) preserves the historical
  package name/version, has no dependencies for this pure module, and
  configures `[verify] law_roots = ["laws"]`. The streaming-buffer task
  can add its own required dependencies when it integrates its writer.
  This task does not recover or edit `gateway_batch.mpl` or service wiring.
- `retry_key(project_id, batch_id)` constructs the canonical
  `<authenticated positive UInt32 project>/<lowercase SDK UUID>`
  identity. Only a canonical identity (38–47 ASCII bytes) can be inserted.
  The gateway must derive the project from the authenticated grant and
  run authentication, quota, validation and scope checks before a cached
  acknowledgement. It must pass the same canonical batch ID to the
  segment writer. No lookup bypasses authentication or accepts a
  project supplied by the body. OTLP exports do not use SDK retry IDs.
- `record_write_result(cache, key, stored, now)` is the explicit pure
  settlement transition: `stored=true` means that the exact append
  has a confirmed durable receipt. A failed or ambiguous append uses
  `false`, changes nothing, and cannot mint a cached success.
  The original `empty_retry_cache`, `recently_confirmed`, and
  `remember_confirmation(cache, key, now)` signatures are retained so
  the separately recovered writer's successful-settlement branch can
  integrate without a conflicting source edit. The last function is a
  shorthand for an already confirmed append, **not** a write receipt
  generator. Prefer the explicit transition for new settlement wiring.
- A confirmation is fresh only for `0 <= confirmed_at <= now` and
  `now - confirmed_at < 600000000000` monotonic nanoseconds. The end is
  exclusive, subtraction is safe on ordered nonnegative Int64 values,
  and a negative/backwards clock misses. Lookup is read-only; a cached
  200 cannot extend the lifetime. Same-time or older confirmations for
  an already recorded key do not append another FIFO record. Expired
  entries are logically absent, and their memory is reclaimed by the
  bounded FIFO as new confirmations arrive.
- The writer/stream transport is responsible for positive confirmation:
  successful immutable append, or an exact-key reconciliation that
  verifies data kind, write ID and declared and computed SHA-256 after
  the conditional PUT. A timeout, refusal, pending group, unverified
  conflict or mere arrival of an SDK retry is not a receipt. In-flight
  coalescing remains the writer's responsibility.

## Pure invariant argument (conditional on the receipt boundary)

For states reachable from either cache constructor through the settlement
transition, the queue length is at most the configured cap. Every map
entry names the latest queued confirmation for its exact key; every
queued confirmation came from a positive durable receipt.

The empty cache establishes both properties. A failure, invalid identity,
negative timestamp, or non-advancing timestamp for the same key leaves
the entire state unchanged. Otherwise the transition removes a FIFO
record if full before inserting exactly one. It deletes that record's
map entry only if the map still names that timestamp; a newer
confirmation cannot be deleted by eviction of an obsolete timestamp.
The accepted transition then inserts the new timestamp in both
collections. Per-key stamps strictly advance, so equal-stamp aliases
cannot invalidate newer entries. Inductively the map cardinality is at
most the queue cardinality, which is at most the limit. The canonical
key's length bound limits retained identity size as well.

A lookup returns true only for a member of that map whose timestamp
satisfies the half-open freshness interval. Thus a cache hit implies a
previous confirmed exact append for that project and SDK batch,
not just enqueueing or attempting one. It cannot extend the interval.
Canonical decimal project IDs and UUIDs contain no separator, so exact
key equality requires both components to agree. Normalizing UUID case
does not merge projects or distinct UUID identities. This argument
assumes the authenticated-grant, identical SDK retry payload and
positive-receipt contracts; it is not a proof of the effectful writer,
HTTP authentication path or object-store implementation.

### Durable owner is distinct from this optimization

An expired or evicted entry, a new node, or a lost/ambiguous append
result can lead to another immutable physical copy. A cache miss
requires the ordinary durable append path, not an acknowledgement
from this cache. A gateway hit suppresses an unnecessary repeat write
locally; it does not establish global physical exactly-once writes.

Under the proposed [section 6 contract correction (Bind #55)](https://github.com/snowdamiz/bind/pull/55) the loader selects one durable
`batches_seen` owner for each `(project_id, batch_id)`, recording the
selected segment ordinal and batch position for the project's lifetime.
A seven-day hot index is an optimization only: on a miss, consult the
durable owner. Other copies are skipped whole and not billed, including
copies delayed in the buffer past that hot window and copies re-read on
recovery. The cache does not create, refresh, replace or expire this
durable owner. Loader migrations, fenced selection, billing and replay
checks remain their separate tasks. The currently published base still describes seven-day expiration; the lifetime owner is a pending plan reconciliation, not a claim that the base contract or durable loader has already changed.

## Added laws and regression vectors

- [Six active scalar laws](../../lib/gatewaybatch/laws/confirmation.law)
  specify the bounded capacity, valid project range, exact freshness,
  positive-receipt/advancing-timestamp guard, stale FIFO eviction guard
  and full-queue decision. All target the actual production functions.
- [Five pending String/collection laws](../../lib/gatewaybatch/laws-pending/cache.law)
  specify canonical identities, exact-key hits, settlement's map/FIFO
  post-state and the historical entry point's delegation to confirmed
  settlement. These require String, Map, Queue, and struct support
  beyond the documented automatic scalar fragment ([M17 #41](https://github.com/snowdamiz/bind/issues/41)).
  They are candidate obligations; no new checker rejection has been
  observed and no active law was moved aside. The final pinned compiler
  must classify these targets; promote any that verify, and retain only
  genuinely unsupported ones under M17.
- [Nine Mesh regression definitions](../../lib/gatewaybatch/tests/sdk_retry_cache.test.mpl)
  call the actual cache module: miss before confirmation, failed/uncertain
  outcomes, confirmed hit, cross-project and cross-batch isolation,
  uppercase normalization, malformed identities, TTL boundary and
  non-refresh on lookup/failure, renewed confirmation, signed Int64
  clock edges, production and smaller capacity limits, FIFO eviction,
  stale timestamp preservation and single-entry reinsertion.

## Local source evidence

Focused Git object reads, TOML parsing and Python standard-library
source inspection were performed, with the following results:

| Check | Result |
| --- | --- |
| Manifest vs historical package, D20 root and original grouped-writer signatures | PASS; dependency-free cache manifest and all three original signatures retained. |
| Scalar and collection law binding inventory | PASS; six active and five pending signatures/imports match actual cache functions. |
| Finite scalar source comparison | PASS; 1,471 comparisons of the actual scalar production expressions and independent arithmetic/Boolean expectations, including the signed Int64 extremes, TTL, project and capacity boundaries. Python integer evaluation is not a Mesh execution or a proof-checker verdict. |
| Regression inventory and focused file hygiene | PASS; nine compiled-test definitions present, final newlines and no trailing whitespace. Tests have not run. |

The local recovery checkout recorded the historical Mesh gitlink
`61f423a8a32eff8ab929df84c10411b17e5ff088`, with an empty submodule
directory and no `meshc` on PATH. No install, build, full suite, staging,
remote mutation, gateway run, external request or infrastructure access
was performed. The published candidate instead records
`f8050490b4c5729505fa6028deaa2dd2607fb789`; the hosted tests and actual pending-law classification must run there. Callers must provide globally nondecreasing monotonic time to both lookup and settlement. A timestamp before its confirmation misses, but this pure lookup does not mutate a global clock high-water mark; an injected clock regression within an old confirmation window is outside the production clock precondition.

## Current-pin acceptance still required

On the final recorded, qualified Mesh compiler, run the real artifacts:

```sh
meshc test lib/gatewaybatch/tests/sdk_retry_cache.test.mpl
meshc verify lib/gatewaybatch --list --json
meshc verify lib/gatewaybatch --json
```

Retain the native test and law receipts, the trusted-baseline preservation
result, and the pending-law qualification receipt. Run the nightly
dual-checker and proof replay in the normal gate. Only after separately
authorized integration, demonstrate that the real gateway acknowledges
a same-node SDK retry within the window without another append; that no
unconfirmed write is cached; that reconciled writes, in-flight retry
joining and cross-project isolation behave correctly; and that expiry,
eviction, restart, cross-node retries and delayed physical copies leave
one durable owner, one selected record set and one eligible charge under
the loader protocol. Qualify the authentication and OTLP separation
with the actual writer, not with this pure cache alone.

This receipt does not mark T1.3.6 or the durable loader acceptance
complete.


## Local current-pin combined-tree qualification (2026-12-02)

Source commit `a83d17d27a2baefe8877dbdd674b02176e9df566`
integrates current Bind main `7afa32d286d41b74163bf958d8f0d82883bd74e3`.
Recorded Mesh pin: `768c8edf54514d732982a986853ab7a8d55eeb86`.

The retained exact-pin Linux compiler and runtime were hash-verified
and executed in a network-disabled Linux/amd64 container on the
macOS arm64 host. All nine compiled cache regressions passed;
all six active cache laws verified. The trusted-base law check
verified 32 active laws overall and preserved all 26 requirements
from the exact integrated base.

The original pending file contained an invalid comma-separated
target/nominal import. The two identity laws are now in a separate
executable file using discrete imports; all five original law bodies
are unchanged. The exact final pending gate confirms genuine
target-specific V0003 for `retry_key` and `valid_retry_key`.
The remaining three nominal cache-state laws are **not qualified**:
the current checker rejects Confirmation's context at binding with
V0101. The full pending gate therefore remains failing. M17's
qualified contextual binding support is required; no law was removed
or misclassified.

Local receipts: `/tmp/bind-pr58-local-receipts.ZPawNM`.

- `linux.log` SHA-256 `803c3b3c151d5973f16a052b36bfcbb0142ed40f428d4f926b780f3fd28599d2`
- `active-preserve.log` SHA-256 `46793812cc73533678196e22dc7f8833079b35870c5f96b03fcd14cbecda3277`
- `pending.log` SHA-256 `f4040c0e81df53bf3ee245e146e3dc789fc9d1170ca89e983f6d7cbdd8af4b03`

No grouped-writer or service implementation changed, no live requests
were made, and T1.3.6 remains open until actual durable confirmation
and gateway/loader integration are qualified.
