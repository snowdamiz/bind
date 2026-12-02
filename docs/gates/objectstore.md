# Object-store gate (T0.3.4)

**Recovery status (2026-12-01): offline harness tests pass; current Mesh
artifact, bounded hosted smoke and full US R2 acceptance remain
unqualified.** No live service, cloud account or credential was accessed
for this recovery. The plan task remains open.

## Historical receipt

The [archived gate summary at `6459afa`](https://github.com/snowdamiz/bind/blob/6459afa605a0cd822415079fd8a4e872e797e668/docs/gates/summary.md)
reports a disposable MinIO smoke with 12 objects: the independent Mesh
observer saw every object in its first LIST after PUT and GET verified
every byte. It also records separate same-slot closure and delayed-PUT
checks. That summary is historical local evidence, not proof on the
current compiler or live R2. It does not give the machine, individual
latency numbers or the exact command for the object-store run, so these
are not reconstructed as measurements.

Recovery source: `6459afa605a0cd822415079fd8a4e872e797e668`
(five files in `lib/objectstore`, its named Mesh tests, and the gate
adapter under `evals/gates/objectstore`). The source uses the SigV4
path-style signed PUT/GET/ListObjectsV2 requests in Mesh, the reusable
HTTP client, URL-encoded prefix and `start-after`, a separate writer and
observer process, and exact GET payload comparison.

## Focused recovery evidence

- Machine: disposable Linux 6.1.190 x86_64.
- Recorded Mesh gitlink at the recovery checkout's HEAD:
  `61f423a8a32eff8ab929df84c10411b17e5ff088`. No compiler or
  matching runtime artifact is present; `command -v meshc` returned no
  path. The eventual candidate must use its own recorded pin, not this
  historical pin as a requirement to hold back Mesh (D19). The R1 P2
  follow-up base `88959c24070c7950d516503b2c228d997cd07ab8` records
  `f8050490b4c5729505fa6028deaa2dd2607fb789`; no compiler for that pin
  was available either.
- Command, run UTC 2026-12-01:

  ```sh
  python3 -B -m unittest discover -s evals/gates/objectstore/tests -p 'test_run.py' -v
  ```

  Result: **PASS — 11 offline adapter tests, 0 errors** (re-run for
  the R1 P2 follow-up, UTC 2026-12-01). Mock protocol
  tests check separate workers, first LIST after acknowledged PUT, next
  PUT overlapping LIST, no retry on visibility failure, failed PUT
  handling, and GET mismatch rejection. Additional controls check
  nearest-rank percentile calculations, source pin mismatch, hosted
  refusal of cloud configuration and non-loopback ports, cleanup and
  the fixed hosted count and the local-only pass label (including failure
  if smoke-sized results are presented as a full run). Independent Python standard-library SHA-256,
  HMAC and URI encoding match the fixed synthetic Mesh signature vector.
  No actual HTTP requests were made; mock timings are not measured
  storage latencies.
- D20 (R1 P2): 12 new executable law candidates for the previously
  prose-only decisions, including `valid_metadata` and
  `parse_list_page`, `encode_byte`, parser helpers, request preconditions,
  object paths, conditional headers and stream identity/marker checks.
  Ten new named Mesh regression cases in
  [pure decisions](../../lib/objectstore/tests/pure_decisions.test.mpl)
  cover accepted synthetic values, ordinary malformed inputs and error
  precedence; one additional [gate test](../../evals/gates/objectstore/tests/gate_rules.test.mpl)
  covers ordinal formatting outside the admitted workload. Existing
  integer/Boolean laws for ASCII membership, object/list bounds,
  cursor/retirement bounds and gate ordinal admission remain active and
  unchanged. The executable String/Bytes/list/map/record/Result candidates
  are documented under
  [object-store M17 candidates](../../lib/objectstore/laws-pending/README.md)
  and [gate key candidates](../../evals/gates/objectstore/laws-pending/README.md).
  Neither active nor candidate laws nor the Mesh regression suites ran
  here. The exact compiler is unavailable, not an observed unsupported
  result. Pending placement is provisional; run the candidate's hosted
  law qualification on its exact Mesh pin, activate supported laws, and
  retain pending laws only with genuine unsupported diagnostics. Run
  `meshc test lib/objectstore/tests/objectstore.test.mpl`,
  `meshc test lib/objectstore/tests/pure_decisions.test.mpl` and
  `meshc test evals/gates/objectstore/tests/gate_rules.test.mpl`
  using that same toolchain. A read-only source inventory against
  `88959c2` confirmed all 12 new law targets, no removed law target,
  unchanged active laws, and unchanged listing/signing code, gate worker
  and original object-store regression file; this is not a compiler check.
  No installs, whole-repository builds,
  substitute compiler, or live endpoint operations were attempted.

## Separate qualification lanes

| Lane | Required workload | PUT P50/P99 | GET P50/P99 | LIST P50/P99 | Status |
| --- | --- | --- | --- | --- | --- |
| Historical local smoke | 12 objects, MinIO | Not reported | Not reported | Not reported | Historical local pass only |
| Current bounded hosted smoke | 8 × 8,000,000 bytes, disposable loopback MinIO | — | — | — | Not run |
| T0.3.4 target | 1,000 × 8,000,000 bytes, US-jurisdiction R2 | — | — | — | **Founder pending** |
| Terminal stream-fence gate | Conditional writes, closure and durable cursor/evidence | n/a | n/a | n/a | Separate T1.4.0/loader integration qualification pending |

The [bounded hosted fixture](../../evals/gates/objectstore/README.md#hosted-bounded-local-fixture-separate-from-acceptance)
uses the production Mesh worker and a credential-isolated, digest-pinned
disposable MinIO instance. The historical full R2 adapter retains the
fixed 1,000-object workload and the US endpoint/region contract for the
founder-owned test. Only the actual US gate with zero errors, measured
P50/P99 for PUT and GET, first-response LIST visibility of all 1,000
acknowledged objects from the independent process, and exact readback
qualifies the task. The terminal stream-fence source and combined loader
settlement test require their own evidence under
[section 6](../plan/06-ingest-storage.md); an ordinary potentially
truncated one-key listing does not prove the absence of later slots.

**T0.3.4 acceptance: NOT PASSED (founder-owned US R2 measurement
outstanding).**


## Current local combined-tree qualification (2026-12-02)

Local source `38659af5454a1d1a23e765c24f78ad6d3328321e` incorporates
landed Bind main `7afa32d286d41b74163bf958d8f0d82883bd74e3`.
The recorded Mesh gitlink is
`768c8edf54514d732982a986853ab7a8d55eeb86`.
No object-store implementation, regression test or hosted fixture changed.

On the macOS arm64 host, an isolated network-disabled Linux/amd64
container used the checksum-verified exact-pin compiler and matching
runtime. Results:

| Check | Outcome |
| --- | --- |
| Python adapter tests | PASS, 11/11 |
| Native object-store tests | PASS, 21/21 |
| Native gate rules tests | PASS, 3/3 |
| Active object-store/gate laws | PASS, 7/7 |
| Trusted-base law preservation | PASS, 26 inherited; 33 verified total |
| Pending law qualification | FAIL, five files remain V0101 |
| Real signed MinIO requests | NOT RUN |
| Live R2 or terminal stream qualification | NOT RUN |

The original active bounds law failed P0201 because comma-separated
law imports were invalid. Separate imports restored all six bounds
law verdicts without changing their bodies. The pending files likewise
now use discrete target and explicit nominal context imports.
The key reference expands the independent ordinal specification
rather than referring to an unbound local function; the list reducer
uses nested cases with identical first-error precedence. No target,
existing active requirement, or production behavior was removed.

On the final source, both gate key candidates inventory and produce
genuine target-specific V0003 results. The five object-store pending
files are not qualified: the current checker rejects the real ListPage,
ObjectStore, QueryParameter and SlotMetadata contexts (V0101).
M17's semantic binding work must be qualified before another attempt.
No failing inventory was relabeled as unsupported.

Raw local receipts under `/tmp/bind-pr23-local-receipts.gkCVZL`:

- `linux.log` (native tests and initial syntax failure): `b82896fe2867397dd976b49b9740b8d3830a23b3505831af15217ad586edffa4`
- `bounds-verify.log` (six active scalar laws): `33822989354cbbd0a3ca9af897503dd0283dbf3de977352b48e53a772038b3b6`
- `active-preserve.log` (trusted-base check): `7e2287ba961bfa5769be2456a98c3f981a8eeec5584ed13202299ab81fdbe77f`
- `pending-final.log` (final strict pending gate): `91f6c213508b4b2c8b5ad1db2f208c7dbcb53523675e0fce65b56e2d1690ddd1`

The eight-object live bounded MinIO workload is deferred while
the host is resource-constrained; no mock timings are presented as
storage measurements. Current local qualification is incomplete.
T0.3.4 remains open, and no real credentials or live endpoints
were used.
