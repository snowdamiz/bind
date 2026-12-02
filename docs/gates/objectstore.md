# Object-store gate (T0.3.4)

**Current local status (2026-12-02): exact-pin native tests, active-law
preservation, strict pending-law qualification and offline reporting
regressions pass.** Hosted bounded smoke, live US R2 bulk measurements,
and full T0.3.4 conditional-write/fence acceptance remain unqualified.
No live service, cloud account or credential was accessed. The plan task
remains open; see the staged D19 #68 and reporting-correction receipts below.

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
| T0.3.4 bulk component | 1,000 × 8,000,000 bytes, US-jurisdiction R2 | — | — | — | **Founder pending** |
| Terminal stream-fence gate | Conditional writes, closure and durable cursor/evidence | n/a | n/a | n/a | Separate T1.4.0/loader integration qualification pending |

The [bounded hosted fixture](../../evals/gates/objectstore/README.md#hosted-bounded-local-fixture-separate-from-acceptance)
uses the production Mesh worker and a credential-isolated, digest-pinned
disposable MinIO instance. The historical R2 bulk adapter retains the
fixed 1,000-object workload and the US endpoint/region contract for the
founder-owned test. Zero errors, measured P50/P99 for PUT and GET,
first-response LIST visibility of all 1,000 acknowledged objects from
the independent process, and exact readback qualify only the bulk
component. Full T0.3.4 also requires conditional writes, exact-key
confirmation, and proof that delayed conditional appends cannot
overwrite close sentinels or retirement markers. The terminal
stream-fence source and combined loader settlement test require their
own evidence under [section 6](../plan/06-ingest-storage.md); an ordinary
potentially truncated one-key listing does not prove the absence of
later slots.

**T0.3.4 acceptance: NOT PASSED (founder-owned US R2 bulk measurement
and conditional-write/fence qualification outstanding).**


## Historical local combined-tree qualification (Mesh 768c8edf, 2026-12-02)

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

## Historical staged D19 exact-pin requalification (Mesh 26acb0a0, 2026-12-02)

The local combined source `e4e66b50ac67322451adc4c4cc95ccb088002c48`
is based on the staged PR #67 commit
`0f908f712fede5210f9e9a60aacfa4cdd0a63156` and incorporates the
recovered original source `557d29432d50bac39f287139d174c50d3377f063`
through merge `88bfe3428905e0ed7b68bb7deb8ec911a3845cbd`.
The gitlink is exactly
`26acb0a048f590ed79d419cdee3caa04f71e621c`. This is a local
qualification, not a claim that #67 has landed or that PR #23 has been
retargeted, pushed, independently reviewed or merged.

The macOS arm64 host reused the existing Linux/amd64 runner image with
`--network none`, the hosted source-built artifact from workflow run
`46838905209` (artifact `15583888519`) mounted read-only, and no
compiler rebuild. The raw artifact SHA-256 is
`7400ca44dbb69f1a43818fc92adb8b60a43a135a948f483be5f8dc435bc9d973`.
All six compiler/runtime/metadata manifest entries passed SHA-256
verification, and the executing compiler identified the exact gitlink.

| Check | Outcome |
| --- | --- |
| Python adapter package | PASS, 11/11 |
| Mesh object-store package | PASS, 21/21 |
| Mesh gate package | PASS, 3/3 |
| Trusted law inventory from actual staged base | PASS, 54 requirements across seven packages |
| Active native laws and preservation against trusted base | PASS, 61/61 verified, all 54 inherited preserved |
| Recovered active laws and tests, inherited active law and Mesh test blobs | Unchanged |
| Strict pending gate, exact committed candidate | **FAIL**, four binding errors |
| Ownership against exact staged base | PASS with exact `shared` label, FAIL without (evaluation and structuring) |
| Ownership checker regression suite | PASS, 33/33 |
| Bounded real signed MinIO | NOT RUN |
| US R2, terminal stream-fence integration, cold volume | NOT RUN |

The strict pending gate ran the staged base's unmodified
`scripts/ci/check-pending-laws.py` against the committed candidate
blobs. It validates inventory, requirement identity, result and the
location-specific V0003 diagnostic for each reported target. All 25
object-store/gate pending target names were retained. The previously
unbound references to other laws were expanded as independent local
function expressions with equivalent inputs, outputs and first-error
order. Independent obligations with different context requirements
were separated without changing their target or reference.

- 21 object-store/gate targets inventory and are genuinely unsupported
  (target-specific V0003): 2 gate key, 6 listing, 2 page, 5 signing,
  1 configuration and 5 slot targets. None verified for promotion.
- Four real obligations fail inventory with V0101. `object_path`
  cannot bind the actual ObjectStore field `scope :: SigningScope`.
  `valid_metadata`, `conditional_header` and `signed_metadata`
  require the actual cross-module SigV4.SigningHeader, which the
  current contextual admission restricts to the target's own
  declarations. These are binding failures, **not** proof-model
  unsupported verdicts. They remain executable candidates in
  `laws-pending/`, with the strict gate deliberately failing.
- The 22 inherited pending targets all returned genuine unsupported
  verdicts; no inherited law or test was edited.

Raw receipts (local, not hosted artifacts) under
`/tmp/bind-pr23-26acb0-receipts.0Z4hdE`:

| Receipt | SHA-256 |
| --- | --- |
| `toolchain.log` | `80f789cfbb546f0b736ad4ae9a9abdc0fee694b468383754777ddac8d747ef0a` |
| `base-inventory-combined.log` | `869d40613ae155eab31fe4d43deed61333f0da2cfd1fcda5238f82311f98e732` |
| `final-python.log` | `748e4f9a17ae6b2ad50ef6964a3742dca002b9b1a2e0d303bf454ce497b3176a` |
| `final-objectstore-tests.log` | `78574a6db1b2b30be0647941b1c850185ac3277752957e8efe04efceeceb6dc6` |
| `final-gate-tests.log` | `30b3c899da8ca1a5377f045e48c77819ba48c6912edea2654086c684432f6b01` |
| `final-active-preserve.log` | `874ca20548e5ac6d95087cde2dcf1c4b8a94f969b4a129d102c4157004e1269d` |
| `final-pending.log` | `298f5078ccffad573f8bca2ef73f714017c62faf56cc1895a668fda890a70c28` |
| `final-ownership.log` | `a79b117346cb093859da75e570072eac030676beca093bdcffc6393fcc4a3e2e` |
| `pending-target-preservation.log` | `3906f48399ec36997829b4781e0e7b056e708df6fbb840eb0f7d75403972fad1` |
| `final-status.log` | `35ca58347e2166b49ec0db69419a2ba7fb752f6580f36dfa5ad6bfbc74fb9f45` |

The resident network-disabled amd64 runner lacks both the MinIO
executable and the AWS CLI used for disposable bucket bootstrap; the
cached pinned MinIO image is arm64. No image pull, additional service,
credential access or network expansion was attempted on the
resource-constrained host. No local storage latency or live storage
result was measured.

**Qualification remains incomplete.** M17 must admit these real
cross-module nominal contexts, then the pending gate must rerun.
T0.3.4 still requires real US-jurisdiction R2 and terminal-fence evidence.
T0.3.12 cold-volume acceptance (move/merge/read/delete/mask/restore,
latencies and request counts) is a separate open live gate; neither the
native tests nor the synthetic adapter tests establish it. Fresh
independent review and #67 landing are required before any PR delivery.

## Staged D19 #68 exact-pin qualification (2026-12-02)

The following receipts are for the exact local source
`56a50714fb7832bb1d076a543dc6b45371497b6e`, staged on PR #68
`c82a79e9dfe72861ca04f2e261ecc6eb6068fd53` (main
`d63901bc0070328081c74c26b94e9e576bcfbfb1`), with gitlink
`749fab8e1137305258015af2b7b7a27632bf06e3`. They supersede the old
pin's binding failures, not its historical receipts. The only task
source change from the preceding candidate was explicit context
selection of the actual `SigV4.SigningScope` in `object_path.law`.
Its body and the three existing SigningHeader contexts were preserved.

On the macOS arm64 host, a single network-disabled Linux/amd64
container reused the existing runner image, with the authenticated
source-built artifact mounted read-only. It used a 512 MiB tmpfs,
1,800 MiB memory limit and 1.5 CPUs. No compiler rebuild or live
service was required. Artifact `15597943737` from workflow run
`46867684006` has raw SHA-256
`f584a08dd2aebcdd7f180757d2668fc7fabdf1ac29a30de4ef80eac9d6680a39`;
all six compiler/runtime/metadata checks passed, and the running
compiler identified the exact gitlink. The container exited zero and
was removed. Minimum observed host free memory was 48%, pressure
remained normal, and available disk stayed above 7 GiB.

| Check on exact source | Outcome |
| --- | --- |
| Trusted staged-base active inventory | PASS, 56 |
| Native active verification and requirement preservation | PASS, 63/63, all 56 inherited requirement digests preserved, seven PR #23 requirements verified |
| Strict pending gate against committed source | PASS, all 51 targets in 21 files inventoried and qualified unsupported (26 inherited, 25 PR #23) |
| Python adapter package | PASS, 11/11 |
| Mesh object-store package | PASS, 21/21 |
| Mesh gate package | PASS, 3/3 |
| Actual hosted bounded smoke | NOT RUN |
| Live US R2 bulk and conditional-write/fence qualification | NOT RUN |
| T0.3.12 live cold-volume qualification | NOT RUN |

The unmodified trusted pending gate on the exact pin accepted the
following four previously unbound obligations only after successful
inventory and matching target-specific V0003 diagnostics:

| Actual target | Unsupported checked signature type |
| --- | --- |
| `object_path` | `String` |
| `conditional_header` | `Result<SigningHeader, String>` |
| `valid_metadata` | `List<SigningHeader>` |
| `signed_metadata` | `String` |

None was verified for promotion. These are genuine proof-model
unsupported verdicts, not V0101 inventory failures or proof of the
runtime semantics. No active requirement was demoted and no pending
target was removed. Artifact qualification is local; #68 qualification
and landing, fresh independent review and hosted checks remain
required for PR #23.

Raw receipts under `/tmp/bind-pr23-749fab8e-qualification.H7uvzz`:

| Receipt | SHA-256 |
| --- | --- |
| `toolchain-host.log` | `b26ee62138b6c13843ab784543ea6eb5ddffd828d5b21de9cfd50832d51b142b` |
| `base-inventory.log` | `70eaefaf7438f1d439c25ca3ae4dbdac72c6e5d93c26df82514c6f04baa2566b` |
| `active-preserve.log` | `a84f4878a7537836f7560f125be2268b18ce3e47a10e13b44e38d4db56745aa8` |
| `pending.log` | `25c3d63391fa7a00f2d1924002ccf209d87da19e5014743a0df303fb7acb9656` |
| `python.log` | `f2a45ae5d32aceff46a8dd2f73f937a5338efb10b14a83405805f2c872fd0154` |
| `objectstore-tests.log` | `d58494fefc282db94cd660d3014a114ecf98b79b8bab8d036d44a63026ba9978` |
| `gate-tests.log` | `aa47bd54aa6997cb37146dbc4ca549e70ef0d10c9b066459df4c5eceaa651cff` |
| `status.log` | `5d360a46727fb3f9c8a2ab013456b3fb7cfbd1066656099d46f80805795f1a0c` |
| `runner.log` | `781f5bd7381e92daf0cb7a44f4603b6a0daea984f71fb76033e0ea917ea168aa` |
| `resource-monitor.log` | `582ee915e71e1e2ed18770b2d9971ca5e2d26330b9a4932c42539ebc88c6b4cb` |
| `host-result.log` | `a3fac066001b065226034e7f788d3425fb620fb36c19d28f1e58bb947b3e2302` |

## R1 review reporting correction (2026-12-02)

R1 accepted the exact-pin evidence above but found that a successful
ordinary PUT/LIST/GET bulk run could be labeled as a full T0.3.4 pass.
The report now labels its measured result as the bulk component and
always marks full T0.3.4 acceptance pending, explicitly naming the
untested conditional-write, exact-key confirmation, and close-sentinel
and retirement-marker fence requirements. The completion predicate,
exit status, operation dispatch, workload, live consent controls and
hosted fixture are unchanged. The correction makes no acceptance
claim based on synthetic timing.

The corrected Python sources descend from
`56a50714fb7832bb1d076a543dc6b45371497b6e`:

- `evals/gates/objectstore/run.py` blob
  `aad34654a50fc0f0b150eb7e12eaa4c15d365894`
- `evals/gates/objectstore/tests/test_run.py` blob
  `02299d738c2a9b6588e6f27c2cbd6e76400e81df`

Commands run on the macOS host, with no container, build, install,
credentials, or live endpoint access:

```sh
python3 -B -m unittest discover -s evals/gates/objectstore/tests -p test_run.py \
  -k test_full_r2_bulk_report_never_claims_full_task_acceptance -v
python3 -B -m unittest discover -s evals/gates/objectstore/tests -p test_run.py -v
```

The focused synthetic regression failed before the report fix (the
unqualified heading), then passed all four cases: 1,000-object
bulk success, missing LIST, GET mismatch and unverified compiler.
The complete offline suite passed 12/12. The prior exact-pin
Mesh test and law receipts remain bound to their source above;
they were not rerun on the Python-only correction under low disk
capacity.

Raw receipts under `/tmp/bind-pr23-r1-report-fix.K7kkdV`:

| Receipt | SHA-256 |
| --- | --- |
| `red.log` | `20f23c4c9969bf0990bba5087a0caad2a2b4ac2005f427d3078f899052338f95` |
| `green.log` | `7ca98e06838e5b914488ff9b0158e7d3ac58eeb344d56358f7b2691183d85f46` |
| `full-python.log` | `9d53d240590533efe201e3b0bf53c2d54470c23b764e3999cfa79248467743fa` |

Fresh independent R2 review of the correction and actual hosted
bounded MinIO qualification are outstanding, as is #68 landing.
**Full T0.3.4 and T0.3.12 live acceptance remain pending.**

## Hosted bulk failure and diagnostic continuation (2026-12-02)

Both bounded hosted attempts ran on PR #23 published head
`ed8d045628751cbcaa61791c993140fc7493b086` against landed base
`21cb173a4fe8ad8c7eab18a6b5459e8a8bbec9c6`, at Mesh pin
`749fab8e1137305258015af2b7b7a27632bf06e3`. The job checkout
`ffa4e13b57ac057414fb52bc52bde2cf6f8e1a2c` has those exact parents
and the same tree as the published head
(`e62254c15ddeecdd12bbc39b16a24689f01c37e3`).

| Workflow run | Job | Receipt artifact | Outcome |
| --- | --- | --- | --- |
| 46874529219 | 143446536252 | 15598804964 (1,800 bytes) | FAIL, 0 PUT/LIST/GET |
| 46874529730 | 143446251777 | 15601625361 (1,799 bytes) | FAIL, 0 PUT/LIST/GET |

Both authenticated receipt ZIPs contain only `result.md` and
`run.log`. Their SHA-256 digests match the published digests:

- `15598804964`: `49c53cae5776a9ca1fd4c179ec6242b3f15f44c702a552b8929b5af3b663115a`
- `15601625361`: `a5ed01ef51d975a440e254bbcd4e2fd84a50299f71131dc0a1bf5c2603d40b01`

Both jobs passed the pin check, 12 Python tests, 21 native object-store
tests, and three native gate tests. They pulled the pinned MinIO
image and successfully compiled the worker. Each failed approximately
half a second after the compilation message, before any successful
operation, with the identical report: `gate subprocess or I/O failed`.
No real storage timings or successful smoke are established.

The job logs and both receipt members contain no further subprocess
stderr for this failure. The source discards AWS CLI and Mesh worker
stderr and catches any `OSError` or `subprocess.SubprocessError` in
the same generic report. Docker startup/port lookup, disposable bucket
bootstrap, payload preparation, worker startup, exercise and cleanup
therefore cannot be distinguished from the existing evidence.
Compilation alone does not establish that the resulting executable
launched successfully. No particular underlying fixture or Mesh
defect is established, and no speculative runtime fix is applied.

The local diagnostic-only continuation reports a fixed failure phase,
exception class, and numeric errno or child exit code where available.
It separates hosted MinIO startup, port lookup, readiness, bucket
creation and cleanup, and distinguishes writer/observer startup,
payload preparation, exercise and worker cleanup. Raw exception
strings, commands, environment and captured stderr are not emitted
as diagnostic fields. The existing measured workload, compiler and
loopback checks, live consent controls, cleanup actions, completion
predicate, result scope and failure exit status remain unchanged.

The focused offline regression failed against the old generic report
then passed for simulated bucket-executable absence, Docker port
lookup failure and writer launch permission failure. It checks nonzero
gate status, preserved cleanup, no private exception content, and
pending full T0.3.4 acceptance. The complete offline tests passed
13/13 without running subprocesses, compiling, or contacting storage.
These mock exception cases demonstrate diagnostic discrimination;
none is evidence of the actual hosted cause.

Receipts: `/tmp/bind-pr23-hosted-r3.GFAHre`.

| Receipt | SHA-256 |
| --- | --- |
| `job-143446536252.log` | `95aab8d98302edeb3c20f956bb880ec5799c3de8e53e8c9ca481a0401a8bb1bb` |
| `job-143446251777.log` | `b596530ee5202fbc313f8291686baf0716a005ef29eee175ca2163358520e837` |
| `hosted-merge-identity.json` | `a000f6b16e6b64b816590059fa803a5b2958f0c0f6befd256c14cd79f9f91973` |
| `diagnostic-red.log` | `a968d147d892b6eff271ad50fc479af72b22012a65df0f53535192d5883a6c05` |
| `diagnostic-green.log` | `d5e73d764a818e4972326463ea52627b6b6bab4478981d2b4544a2af29300c82` |
| `diagnostic-final-python.log` | `800726944b91fa98ad5f5a2440cdbd56d5b07a1545c18a28b66d5ba6fd2eba66` |

Next: obtain fresh independent R3 review, then one constrained hosted
bounded run using the same pinned source-built compiler and synthetic
fixture. Use the precise failure phase/status to target the actual
root cause; if still insufficient, collect only the identified
subprocess's safe diagnostic output. If that points to Mesh, isolate
the defect upstream rather than work around it in Bind. Do not retry
unchanged blindly. No hosted run was triggered by this continuation.
**Hosted smoke remains failed and full live acceptance remains open.**

## R3 hosted readiness failure and R4 retry correction (2026-12-02)

The diagnostic continuation ran on published head
`27d73b94412b369ba9b46e10b4c353af345ed1be` (base
`21cb173a4fe8ad8c7eab18a6b5459e8a8bbec9c6`, Mesh pin
`749fab8e1137305258015af2b7b7a27632bf06e3`). The independently
retrieved Actions artifact metadata binds artifact `15602398030` to
workflow run `46879106833` and that exact head. Job `143453467658`
(`local-minio`) concluded failure; the exact-compiler fixture step
failed and the artifact upload succeeded. The raw 1,880-byte ZIP
matches its published SHA-256:
`60602d43694152d5de9895f789060a6f4b96dc77cb3e7b841955db6090fe05ae`.

Both members (`result.md` and `run.log`) record a matched compiler
identity, the pinned MinIO image, eight 8,000,000-byte objects, one
error, **FAIL (local smoke)** and 0/0/0 successful PUT/GET/LIST.
Their actual diagnostic is:

```text
gate subprocess or I/O failed during disposable MinIO readiness (ConnectionResetError, errno=104)
```

The two earlier hosted failures above remain failures; this third
receipt identifies the phase, not a successful storage operation.
The parent `await_minio` handles `URLError` and `TimeoutError` but
allows a direct `ConnectionResetError` during the health probe to
escape the readiness loop immediately. A startup reset may be
transient even when the peer has not yet become ready. The correction
adds only `ConnectionResetError` to that probe's existing retry
classification. It keeps the 30-second monotonic loop deadline,
one-second probe timeout, 100 ms error backoff, liveness check and
HTTP 200 requirement. Permanent resets or refusals without a 200
still fail closed; unrelated direct I/O errors still surface through
the phase diagnostic. No bucket creation, PUT, GET or LIST is retried
by this change. The container contract, cleanup, workload, report and
completion predicate are unchanged. The receipt establishes the
premature-exit defect, not that this fixture will eventually become
healthy; that requires a real hosted run.

On the unchanged parent implementation, the new focused offline
suite failed in two cases: a direct reset escaped before a subsequent
HTTP 200 could be observed, and persistent resets aborted on the
first probe instead of reaching the existing deadline. The identical
suite passed 5/5 after the correction. It checks reset then non-200
then 200, persistent resets with deadline expiry and zero bulk
operations (nonzero gate exit and disposable cleanup), persistent
refusal/non-200, dead local server and a direct nontransient I/O
error with the safe phase diagnostic. The complete adapter suite
passed 18/18. A mocked health response proves retry control flow
only; it is not a successful live smoke receipt.

```sh
python3 -B -m unittest discover -s evals/gates/objectstore/tests -p test_run.py \
  -k MinioReadinessTest -v
python3 -B -m unittest discover -s evals/gates/objectstore/tests -p test_run.py -v
```

Corrected source blobs:

- `evals/gates/objectstore/run.py`: `d0df0719fad005d20d169b5f8239a63c6b05ebd3`
- `evals/gates/objectstore/tests/test_run.py`: `69383090100bcb7c824c9f4657bf2361f6c57869`

Raw receipts under `/tmp/bind-pr23-r4-readiness.y5mFaN`:

| Receipt | SHA-256 |
| --- | --- |
| `artifact-15602398030.json` | `585c3d2f534daaae5b85f6a70b4bb6f753471e224b625bf1c8f4ca824cdf384c` |
| `artifact-15602398030.zip` | `60602d43694152d5de9895f789060a6f4b96dc77cb3e7b841955db6090fe05ae` |
| `result.md` | `3a1f446754f8db38294c5439683a604f07b90cd1a951be1def59e7755310fbc3` |
| `run.log` | `e3d5e0848c51d455bc9f4abbde6339d8592311ccad31118f20fe0ea98fef1ad6` |
| `job-143453467658.json` | `f0f24abea9d440ea519172d9cea5bf0a860f6035b738aa2a12cc67444b062ff8` |
| `readiness-red.log` | `af6e0a2284908f942443b07601de6a205174ffb0d841d001e04920a10eb96547` |
| `readiness-green.log` | `f096fde0eace5dc3ecb5c99d1feafe89fee86b890dc7a4358eab0d64cb358dd9` |
| `full-python.log` | `68fb07578eba6a5cd6ba96d712f436dfed3e835ab2800b6245e62ae814ede6b5` |

Only the Python adapter, its tests and this report changed; previous
Mesh laws, preservation/pending and native-test evidence is retained
at the recorded source and pin, not rerun locally under critical disk
pressure. No build, container, storage endpoint or live credential was
used for the local checks. No new hosted run was triggered here.

**HOLD:** fresh independent R4 review followed by one current hosted
bounded attempt is required. The three genuine hosted smoke failures
remain recorded. Full T0.3.4 and T0.3.12 live acceptance remain
**PENDING**.
