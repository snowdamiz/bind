# T1.3.6 — SDK durable acknowledgement cache recovery

**Status (2026-12-02): exact #68-pin hosted diagnostic received.
All six active cache laws verified and replayed; three pending targets
have genuine V0003 receipts. Two cache-state obligations still fail
the strict pending gate. The prior native receipts remain historical.
Full trusted qualification, durable gateway/loader integration and
independent review remain open.**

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

Under the current [section 6 contract](../plan/06-ingest-storage.md)
the loader selects one durable
`batches_seen` owner for each `(project_id, batch_id)`, recording the
selected segment ordinal and batch position for the project's lifetime.
A seven-day hot index is an optimization only: on a miss, consult the
durable owner. Other copies are skipped whole and not billed, including
copies delayed in the buffer past that hot window and copies re-read on
recovery. The cache does not create, refresh, replace or expire this
durable owner. Loader migrations, fenced selection, billing and replay
checks remain their separate tasks. The lifetime owner is now specified
in the #67 candidate's plan; that does not establish that its effectful
implementation, recovery or billing have qualified.

## Added laws and regression vectors

- [Six active scalar laws](../../lib/gatewaybatch/laws/confirmation.law)
  specify the bounded capacity, valid project range, exact freshness,
  positive-receipt/advancing-timestamp guard, stale FIFO eviction guard
  and full-queue decision. All target the actual production functions.
- [Two identity laws](../../lib/gatewaybatch/laws-pending/identity.law)
  and three cache-state obligations:
  [lookup](../../lib/gatewaybatch/laws-pending/recently_confirmed.law),
  [settlement](../../lib/gatewaybatch/laws-pending/record_write_result.law),
  and [confirmed-append delegation](../../lib/gatewaybatch/laws-pending/remember_confirmation.law)
  specify canonical identities, exact-key hits, settlement's map/FIFO
  post-state and the historical entry point's delegation to confirmed
  settlement. These require String, Map, Queue, and struct support
  beyond the documented automatic scalar fragment ([M17 #41](https://github.com/snowdamiz/bind/issues/41)).
  No active law was moved aside. On the historical #67 pin, the two
  identity targets had qualified V0003 receipts and the three
  cache-state targets were blocked at context binding. The #68
  split below awaits actual checker qualification.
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

## Local restack and qualification on the #67 candidate (2026-12-02)

- Preserved old source head: `782f70db327f0f775e89312d692f493cfa7088ea`.
- Exact base: `0f908f712fede5210f9e9a60aacfa4cdd0a63156`.
- Qualified source commit: `8ba5cf9680a54b92c7ff5c9e13f63b7fc020fedd`.
- Inherited Mesh gitlink: `26acb0a048f590ed79d419cdee3caa04f71e621c`.

The seven-file old-head delta reapplied byte-for-byte to the exact base.
No cache implementation, test, law, manifest, gate, or gitlink changed
during this restack. The following receipt update changes documentation
only.

The hosted Linux x86_64 toolchain artifact ID 15583888519 from #67's
exact candidate SHA was reused, not rebuilt. Its archive digest was
`7400ca44dbb69f1a43818fc92adb8b60a43a135a948f483be5f8dc435bc9d973`;
all six extracted checksums and the reported pin matched. Execution
used existing Linux/amd64 images in disposable, read-only, networkless
containers with bounded memory, CPU and scratch storage.

| Real check | Result |
| --- | --- |
| Native cache regressions | 9/9 passed. |
| Actual cache active verification | 6/6 verified; original requirements retained. |
| Exact base inventory and trusted gate | 54 base requirements preserved with no changes; 60 active candidate laws verified, exit 0. |
| Trusted law/pending-gate self-tests | 19/19 and 24/24 passed. |
| Committed-source pending gate | Exit 1; 10 of 11 executable files qualified unsupported, including both cache identity targets. |
| Track ownership | PASS; structuring only, no shared label needed. |

The two identity targets, `retry_key(Int, String) -> Option<String>`
and `valid_retry_key(String) -> Bool`, inventory successfully and each
receives a target-specific V0003 diagnostic. The actual state obligations
for `recently_confirmed`, `record_write_result` and
`remember_confirmation` do not inventory. On the newer pin, the
diagnostic has advanced from the first `Confirmation` context to the
second `SdkRetryCache` context:

```text
V0101 cache.law:2:1
Invalid context import `SdkRetryCache.SdkRetryCache`: field `order` has unbound or inadmissible type Queue<Confirmation>
```

Both isolated inventory and verification exit 1; the committed-source
gate records an empty inventory stdout and "Pending law inventory
failed". Queue admission remains a blocker. The obligations are
unchanged, not replaced by scalar surrogate types or declared qualified
unsupported. No `law-change` exception is warranted.

### Defensive boundary review against the current plan

From constructor-reachable states, the FIFO retains at most 1,250,000
confirmations, and every map entry is backed by one of those confirmations.
Failures and non-advancing per-key timestamps do not mutate the cache;
lookup does not refresh it. The regressions exercise the same eviction
transition at small capacities, not production-size memory or throughput.

The Boolean settlement argument is a caller contract, not independent
evidence of an object-store receipt or durable stream registration.
The actual cache contains only identity, time and ordering; it cannot
decide whether registration or append authority remains valid. No
gateway caller of these functions exists in this candidate. Integration
must serialize node cache updates, authenticate and scope a retry,
and independently establish both durable registration/authority and
positive exact-append confirmation. An uncertain failover must fence
cached acknowledgements until the affected authority is requalified;
a monotonic-clock TTL alone is insufficient. The lifetime owner and
no-duplicate-charge contract remain separate loader acceptance checks.
No live gateway, credentials, durable writer or production acceptance
was exercised.

Raw receipts: `/private/tmp/bind-pr58-26acb0-receipts.wezBST`.

- `focused.log`: `32816f8befe8e246c21bd8e611eed9d5549016fc1409fd0a63537a4204c3329f`
- `gate/trusted-inventory.log`: `f274462ce0d186a50a27923de97d15ffd8b88928c1e5afe194937145847ade69`
- `gate/active-preserve.log`: `2b9937cf31a68e65301646ed40cb1ab89bb46ef4bc8c23d00641941ceea294c5`
- `gate/pending.jsonl`: `a3ca3d83260539837bc6ce804cae750a148f15a0f81f60361a05b7e939554627`
- `gate/status.log`: `34e630989caf44a35a8a4f6a8b58444dacdc38932071bfbfea74cec56f79eb7e`

This is a local candidate only. Hold #58 until #67 qualification, the
pending-law blocker is resolved, and fresh independent review and all
applicable checks pass. Nothing was pushed, retargeted, or merged.

## Source-only continuation on the #68 candidate (2026-12-02)

- Preserved local head: `af65e0ea42442e08b91e3100417c9111e7e283e4`.
- Exact #68 base: `c82a79e9dfe72861ca04f2e261ecc6eb6068fd53`,
  whose parent is `d63901bc0070328081c74c26b94e9e576bcfbfb1`.
- Local integration commit: `0083eb3b710c1ee0e1bad370cccce04be7366efd`.
- Inherited Mesh gitlink: `749fab8e1137305258015af2b7b7a27632bf06e3`.

The old cache implementation, manifest, active scalar laws, pending
identity laws and nine native test definitions are byte-identical.
The original three-law `cache.law` is preserved at the old head
(SHA-256 `65c0000b38af15b25b949fb81c3dbfcbb2a5d14e82570cb09b796e08e3e2200a`).
Its three declarations and bodies were split byte-for-byte, including
the full nominal context of both `Confirmation` and `SdkRetryCache`.
Each new file has exactly one law for its actual public production target:

| File | Target and required import |
| --- | --- |
| `recently_confirmed.law` | Public `recently_confirmed`; no helper import. |
| `record_write_result.law` | Public `record_write_result`; explicit `from SdkRetryCache import private valid_retry_key` for its real call. |
| `remember_confirmation.law` | Public `remember_confirmation`; the real public `record_write_result` helper remains explicitly imported as public. |

Source-only provenance (SHA-256 of each complete original law
declaration, from the `law` line through its top-level `end` and newline;
each new file has identical bytes for that declaration):

| Law | Original and split declaration SHA-256 |
| --- | --- |
| `recently_confirmed` | `ee0024d76dc071eb15d63994d4a38c0dc7fe91144032e8cf8623e0e95830ac68` |
| `record_write_result` | `b4df1d0d63c48d2acfc2c3316ffaf3f1a99e02f6eeb6bc5c685a1cd6eeda5b97` |
| `remember_confirmation` | `7ed4ce94b7d9498dec36174b2e25bd68265dbadb95b0af9746430a29fa2c7862` |

These are source hashes, not checker requirement digests. The old
state-law file never yielded an inventory, and changes to import
binding can affect the compiler's semantic digest. Only the exact
new compiler can establish the resulting target inventories, digests,
and verification or target-specific unsupported diagnostics.

Mesh #79's single-law/private-helper admission motivates isolation
of the lookup and settlement obligations. Its private-helper scope
does not admit the actual public helper used by the delegation law.
That law is retained, unchanged in body and public access, rather
than rewritten, weakened, hidden or relabeled. Actual diagnostics
for all three must be retained when the new artifact is available;
no compiler result is inferred from the split.

No #68 native test, law inventory, proof, build, container or gate
was run in this source-only continuation. The recorded gitlink is
inherited directly from #68; the local submodule checkout remains
at the previous pin because the new object/artifact is not available
in this checkout. Do not build or qualify against that checkout as
though it were the recorded pin.

Hold publication until the coordinator has qualified #68 and the
actual current compiler and trusted full gate have run on #58.
The public-helper requirement, any remaining diagnostic, fresh
independent review, and actual durable-confirmation integration
remain unresolved. No credentials, live gateway, push, PR retarget,
new PR or hosted merge were used.

## Actual hosted #68-pin law diagnostic (2026-12-02)

[Run 46877735573](https://github.com/snowdamiz/bind/actions/runs/46877735573),
[laws job 143448694032](https://github.com/snowdamiz/bind/actions/runs/46877735573/job/143448694032),
attempt 1, checked `776daf62be83ff0732fec0a38b04bdfefa16a794` on
landed main `21cb173a4fe8ad8c7eab18a6b5459e8a8bbec9c6`.
Its tree `c75877142ed5b9fd478c75e5f5c8bf6803db8bfd` is identical to
local source commit `46b713034dd5a9f8e01b58eae02793c255bd6b8b`.
The compiler reported Mesh `749fab8e1137305258015af2b7b7a27632bf06e3`.

Independently read the raw [pending artifact](https://github.com/snowdamiz/bind/actions/runs/46877735573/artifacts/15602190668)
in memory: 8,313 bytes, SHA-256
`418dc63365e272c71cba3202e5d5e1b4096af7e81995178f0e05270c2357f3fa`.
All 15 executable pending-file source hashes match the committed blobs;
13 files qualified unsupported and two failed. All five cache pending
law declarations and bodies match the preserved source byte-for-byte.
For inventoried cache targets, the package, module, function, arity,
signature, access and source span matched the actual production source.
The actual public delegation target exists in source but has no
compiler inventory because its law body fails binding.

| Actual cache obligation | Exact diagnostic outcome | Requirement digest (where inventoried) |
| --- | --- | --- |
| Public `retry_key(Int, String) -> Option<String>` | V0003, qualified unsupported | `2728bb6a4c63892f4ed18a552eac029a62934e79cd41bdbe9637f5b4d96f6938` |
| Private `valid_retry_key(String) -> Bool` | V0003, qualified unsupported | `9704a2be41d623e65341d8bc5eecd9fed03d7c972d2b1ef755f9b5b6ceb487e3` |
| Public `recently_confirmed(SdkRetryCache, String, Int) -> Bool` | V0003, contextual proof model does not support checked signature type String | `2dd38d16e5a1a353ed5662517902398713108b0ebbecffce420946bdfc0beb99` |
| Public `record_write_result(SdkRetryCache, String, Bool, Int) -> SdkRetryCache` | Inventory exit 0, verification exit 1, V0002 | `bf66e1c4c749bfea547c073dae5c7168fba5439095b3811def213cd09dcfe9bc` |
| Public `remember_confirmation(SdkRetryCache, String, Int) -> SdkRetryCache` | Inventory exit 1, E0004 | None |

Exact remaining checker errors:

- V0002: Checked private helper admission refused: unselected or unbound expected MIR project call `__queue_pop_Confirmation`.
- E0004: Invalid law body for `SdkRetryCache.remember_confirmation`: undefined variable `record_write_result`.

Body SHA-256 values (excluding the declaration line and final top-level
`end`, matching the earlier source byte check):

| Law | Original and hosted-tree body SHA-256 |
| --- | --- |
| `retry_key` | `9b2ebb5c700171a4268c90cfebea0c20927f4786d7476aff90d3b6c134bd1c6a` |
| `valid_retry_key` | `6ad45cbce5c6da6afe5d7a16fa8cf5175280b79bd41e6a861bc6b14a85f3bcdd` |
| `recently_confirmed` | `f9315706ac099db8f1f97569572156a1abf80da0167f28622c610eb008758390` |
| `record_write_result` | `74a6f4c89ac01a1267027566873b80a97903715b449280351120e3b932b1e48e` |
| `remember_confirmation` | `ec195573366151d704b9331a20c161e78f161bba579d2c046cb4007ec545ed18` |

The separately inspected raw laws job log (SHA-256
`fc25ea2dd949d86b6b4073ccf81b0c7a6ebcee194b641c8ac0dd48a49ff43642`)
shows all six exact active cache targets verified with unchanged
requirements and six corresponding project-matched independent
replays. The full active verification step passed, but this diagnostic
had no trusted baseline configured, so it is not a preservation
qualification against landed main. The strict pending step failed;
the laws job concluded failure. No current-pin native cache test
result is established by this diagnostic.

Public-helper support and the generated Queue/MIR helper admission
are distinct remaining upstream issues. The coordinator reports
public-helper R2 reviewed; any lifted closure issue remains to be
demonstrated separately. Neither V0002 nor E0004 qualifies as V0003.
All obligations are retained unchanged. Full trusted preservation,
strict pending qualification, native regressions, fresh independent
review and actual durable-confirmation integration remain required.
No build, container, local test, source edit or publication was
performed for this receipt update.

## Actual R7 focused cache diagnostic (2026-12-02)

**Evidence integrity passed. Full qualification remains blocked.** This
receipt supersedes the focused-test status at the top of this document.
It does not change or replace the earlier receipts.

### Source and artifact identity

[Repeat run 46935240809](https://github.com/snowdamiz/bind/actions/runs/46935240809),
attempt 1, ran the temporary diagnostic head
`393aadc14982968ee7b93aa8d4086fc3ecc961f1` (tree
`301caabf7f25b8036476ae231bd9251e3ceeba86`).
Its sole parent is the reviewed R7 source
`4dc64452639a07498e9fffc88a76a9e6f551b61c` (tree
`866d0bee0883fc4dd2b19e24a6e7dba6afa6c2cf`).
That source combines the prior reviewed composition
`9ea500c2c477259ec3b1fd4b5e0c5e298067f643` and landed #47 merge
`2808d0af50f51790d4e0a0f396e3d0a66fbff27a`.

Both the source and diagnostic head record Mesh
`ebd49fece6a0d000604eb2c4c7e4b1b20c587469` and gatewaybatch package tree
`df311e7f769e20e61dd3beb6cb335481dbe77fee`. The diagnostic head adds
only one temporary job to the original toolchain workflow. It changes
no production code, tests, laws, or package configuration.

The same-run [toolchain job 143655014449](https://github.com/snowdamiz/bind/actions/runs/46935240809/job/143655014449)
succeeded, including the Bind regression step. The diagnostic
[job 143660439822](https://github.com/snowdamiz/bind/actions/runs/46935240809/job/143660439822)
authenticated the producer archive
[15634934474](https://github.com/snowdamiz/bind/actions/runs/46935240809/artifacts/15634934474).
The archive metadata records 103,891,026 bytes and SHA-256
`bcfcf4485d95445034b8cebb7c43cdde4a3e00be7791424ba44ae4a5c89f9a76`.
The runner checked the archive, inner checksums, and exact compiler
version `meshc 0.1.13 (git ebd49fece6a0d000604eb2c4c7e4b1b20c587469)`.
It also authenticated the pinned Z3 4.15.7 and Lean 4.36.0 reference
tools. The local audit inspected those receipts and independently
checked API metadata. It did not download or rehash the compiler
or reference binaries locally.

The [focused receipt artifact 15637625556](https://github.com/snowdamiz/bind/actions/runs/46935240809/artifacts/15637625556)
is 278,986 bytes, SHA-256
`6c181eeba8781f32a1b5e40f037f57ead5c154f1479e89633638c8ab99355f9b`.
The independent audit checked ZIP integrity and the exact file set,
including all 214 payload checksums. It checked all 33 command receipts
and 66 raw stdout and stderr streams for length, hash, exit status,
and completeness. The audit matched all eight committed package
blobs and the previous gate document to the source manifest by blob
ID, byte count, and SHA-256. A fresh read-only execution of the
coordinator's audit script reproduced its output exactly. Direct
GitHub run, job, and artifact metadata matched the retained records.

### Compiled regressions and active laws

The immutable cache test file passed all nine named regressions:
exit 0, nine tests passed, and one test file passed. Each name matched
its committed test declaration.

Both active inventories exited 0 with exactly six private targets.
The native, reference, and independent native verdicts verified all
six with matching requirement identities and source spans. Each law
emitted one proof with a matching obligation digest. Six fresh
project replays returned `verified`, `project_match=matched`, and
`independent_verdict=true` with assurance `native_second_checker`.

| Active target | Requirement digest | Replay obligation digest |
| --- | --- | --- |
| `bounded_capacity` | `ea9db7d76c753c7ee4e8124be23b7001a5fbb870c8f143243e4865dab6671ef9` | `82a8f9c7745574b104d48bdee91e47a4ef4926f6eb1805babbbb6bf674582c5c` |
| `evicts_current` | `b04a088fbc2ed68b3502a8cb3adabf77cab48e29b8e3c5e0caae9060d5250adc` | `1351dfdc8b9f1dd773e90ff02cfde604a2c570146c4bb36ae9a490862fb30cc3` |
| `fresh_confirmation` | `caec9915d50fb351d97883951d5ee4f71ce7d173f1ccb74e74ae26eedb58eb52` | `6aa25680dc133b61815a4467841d357884d3a5fca1c640bc519142d78f3cb09e` |
| `full` | `1931cca7c043b34c5ce7218e5d92e5340b58a12ae5e9d8f1a5da324d3352b3e5` | `c1037bae942de10cdde33c268ba8ec19e235d472fb6f6841dde1663881fe63a8` |
| `should_record_confirmation` | `b4306d9081d989847887725a283300987b004fd2765f7106cf4aaced07f978ed` | `2894a26ce5ff7cd6c6cbfb26e0a0bda9c57005e8f015c5a611dcc6847890ae85` |
| `valid_project_id` | `4803e6930f1bf0a8c3e29a3bb4bce82510ef1ee7f98a6bb59c28fec6c75f95ca` | `401009554bba8ba91d139044972d23744ec9a809cb29775d6d465d4c38c61d8e` |

The audit compared these six requirements and replay obligations with
the separate historical actual-pin log. All matched. These are actual
current-pin focused checks. They are not trusted-baseline preservation:
all verifier and replay reports carry `preservation: null`. The
optional source and service smoke steps did not run.

### Pending obligations remain unchanged

Each pending file ran in a separate copy of the actual package. The
diagnostic changed only the copied manifest's law root and omitted
the other pending files from that copy. It retained the original
context imports and exact law bodies.

| Obligation | Current inventory | Current verdict (native, reference, independent) | Requirement digest |
| --- | --- | --- | --- |
| Public `retry_key` | Both exit 0 | V0003, unsupported String parameter and Option result | `2728bb6a4c63892f4ed18a552eac029a62934e79cd41bdbe9637f5b4d96f6938` |
| Private `valid_retry_key` | Both exit 0 | V0003, unsupported String parameter | `9704a2be41d623e65341d8bc5eecd9fed03d7c972d2b1ef755f9b5b6ceb487e3` |
| Public `recently_confirmed` | Both exit 0 | V0003, contextual model does not support checked signature type String | `2dd38d16e5a1a353ed5662517902398713108b0ebbecffce420946bdfc0beb99` |
| Public `record_write_result` | Both exit 0 | V0002, helper admission refusal | `bf66e1c4c749bfea547c073dae5c7168fba5439095b3811def213cd09dcfe9bc` |
| Public `remember_confirmation` | Both exit 1, no JSON inventory | E0004 before binding | None |

All pending verdict commands exited 1. The four bound targets have
the same full requirement identities and native verdicts as the
historical actual-pin artifact 15602190668. The three V0003 diagnostics
match their bound targets. Settlement remains unverified with the
same digest and exact reason:

```text
Checked private helper admission refused: unselected or unbound expected MIR project call `__queue_pop_Confirmation`
```

Delegation still returns E0004, including both inventory calls and
all three verdict calls. Each reports the same source span at line 11,
column 3:

```text
Invalid law body for `SdkRetryCache.remember_confirmation`: undefined variable `record_write_result`
```

The source still imports that public helper explicitly. The compiler
does not emit an inventory for the delegation law and therefore does
not establish a requirement digest for it. Neither settlement's
post-binding V0002 nor delegation's E0004 is a genuine V0003. No
pending proof was emitted, and no law was falsified or eligible for
promotion.

The separate Mesh branch-only Queue and lexical R2
[artifact 15632930393](https://github.com/snowdamiz/mesh-lang/actions/runs/46917310974/artifacts/15632930393)
remains historical evidence. Its authentic settlement digest matched
the digest above, but both stages refused the remaining expected
helper MIR function reference with V0002. Those stages emitted no
proof and do not qualify the landed `ebd49fe` compiler.

### First producer failure and exact repeat

The original [run 46934585643](https://github.com/snowdamiz/bind/actions/runs/46934585643),
attempt 1, used the same diagnostic head and pin.
[Toolchain job 143652595650](https://github.com/snowdamiz/bind/actions/runs/46934585643/job/143652595650)
failed before packaging or the Bind regression step. Rust 1.99.0
(`b940084d7`) received SIGSEGV while compiling `rustls-webpki`
0.103.16. The log includes an LLVM SelectionDAG code-generation
backtrace and Cargo exit 101. The dependent diagnostic job was
skipped, and the first run produced no artifacts.

The exact repeat used the same head, workflow, Mesh pin, and logged
cache key. Both attempts missed the cache. The repeat built and
packaged the toolchain successfully. This establishes a successful
repeat, not the cause or transience of the original crash.

The repeat diagnostic intentionally exits nonzero after collecting
the receipts, and its final step also prevents a passing qualification
status. Receipt collection completed with no command timeout or
truncation. Evidence validation did not complete because the real
delegation binding failure yielded no compiler inventory or verdict
JSON. This is distinct from the first producer crash.

### Retained evidence and remaining gates

The raw archives, command receipts, API records, audit script, and
both producer logs are retained in the local evidence handoff at
`/Users/andreyyurlov/.t3/receipts/bind/pr58-r7-actual-46935240809`.

| Retained file | SHA-256 |
| --- | --- |
| `coordinator/receipts.zip` | `6c181eeba8781f32a1b5e40f037f57ead5c154f1479e89633638c8ab99355f9b` |
| `coordinator/verification.txt` | `b8515d59be18a84f4efce30cd7ca64a50c9762a51a3cdadf77533818df2654dc` |
| `coordinator/verify_receipts.py` | `c36f847eb2eefcce53681fcb0b511c9305bec308704ca4a46a5d8abfa35ea5ef` |
| `coordinator/first-builder.log` | `58e026f0aec3d5787ee07b0fb437cbc56d18a57b160e66d0e96c61bbe27c13bf` |
| `coordinator/repeat-builder.log` | `93d2ef4bfd834423ffde8063a2acd685fddc0b6b4621b258c7404487ad81aa7c` |
| `coordinator/repeat-diagnostic.log` | `b846e48980a49282c3465558c34fe072e45638a29d500814f2b166914393361c` |
| `coordinator/historical-receipts.zip` | `418dc63365e272c71cba3202e5d5e1b4096af7e81995178f0e05270c2357f3fa` |
| `coordinator/historical-laws.log` | `fc25ea2dd949d86b6b4073ccf81b0c7a6ebcee194b641c8ac0dd48a49ff43642` |

The full strict pending gate remains blocked by the actual V0002 and
E0004. Trusted preservation, required integration and merge checks,
and actual durable writer-confirmation and failover-authority
acceptance remain open. This evidence-only successor preserves
the implementation, test and law bytes, law-root assignments, Mesh
pin, and all preceding receipts. It changes no classification or
acceptance requirement. T1.3.6 remains open, and #58 remains held
for fresh independent review.
