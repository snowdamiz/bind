# T2.1.6 parser differential qualification

## December 2, 2026 — Retarget to the integrated law gate

**Decision: hold.** This is a local qualification receipt, not an assertion
that the required merge checks or the nightly run passed.

Tested source: `3a679a6dbee57b2e97fbce3749eeaa30b1d9a26b` (PR #47 head
`a93060981cc999308cb92f625bf4239c80c0b4e5` integrated with
`aab712f180573ddeb6b3069c210e7307252b2c0d`, the current main).
The gitlink is unchanged: `f8050490b4c5729505fa6028deaa2dd2607fb789`.

### Hosted infrastructure vs. actual source qualification

The original failed hosted [toolchain](https://github.com/snowdamiz/bind/actions/runs/46735223535/job/142957142244),
[trusted law compiler](https://github.com/snowdamiz/bind/actions/runs/46735223712/job/142957143705),
[candidate law compiler](https://github.com/snowdamiz/bind/actions/runs/46735223712/job/142957144422),
and [differential](https://github.com/snowdamiz/bind/actions/runs/46735223739/job/142982452323)
jobs have no executed steps or downloadable logs. Their check-run annotations
say the jobs did not start because recent account payments failed or the
spending limit needs to be increased. This explains the hosted failure; it
is not evidence for, or against, any parser result. Billing changes and
retries are outside this task.

### Actual local evidence

- Exact pinned macOS arm64 compiler and runtime archives from the clean
  `f8050490` source checkout; the compiler reports
  `meshc 0.1.13 (git f8050490b4c5729505fa6028deaa2dd2607fb789)`.
  Fresh Mesh parser and SQL compiler executables were built at
  `--opt-level 0`. A separate verified Linux x86-64 hosted artifact at
  the same pin also built both runners. The Linux vector-runner wrapper
  returned an I/O error locally; the differential numbers below use the
  macOS runner executables instead.
- Corpus `ffc78700fe0ed132e442f4ad79bbe432828d228a`, packaged TS source
  `12ccdcb5d12bf14eb16a7d1bf4ff0b8e4ae0bcf8`: downloaded by exact GitHub
  revision, compared the complete `spec/vectors` trees byte-for-byte,
  built and packed TypeScript, installed into an isolated prefix, and
  executed the package CLI with Node 22.23.5. ClickHouse 26.3.72.6 used the
  recorded image digest `sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7`
  in an isolated, loopback-bound local container with one SQL worker.
- Python harness unit tests: **20/20**; SQL fixture option tests: **3/3**.
- Exact corpus: **761/761** passed in 126.782 s with strict error codes,
  733 SQL evaluations, 28 documented SQL refusals, zero disagreements and
  zero diagnostic-code differences.
- Trusted active-law inventory at `aab712f`, followed by the trusted
  gate's candidate check with the same pinned compiler: both health and
  retry requirements verified and preserved, zero changes. No active
  law was removed.
- **Pending-law gate FAIL**: isolated inventory of all three production
  obligations failed, two with E0069 (unknown `ScanInput` / `FieldValue`)
  and one with E0004 (undefined `decimal_integer` despite private import).
  These are neither verified laws nor accepted unsupported-model verdicts.
  The verifier's result-law expected-function typechecking does not bind
  the imported production types/helpers; M17 [#41](https://github.com/snowdamiz/bind/issues/41)
  tracks the checked-context capability. All three obligations and the
  gate are retained without weakening.
- Matcher: **18/18** compiled tests passed. Parser compiled suite:
  **FAILED** on the exact pin on both macOS arm64 and Linux x86-64
  after 23 named tests passed, with T0101 (SIGSEGV). The test suite and
  assertions are retained. Root cause is not established; this is a native
  failure and is not a corpus comparison failure.

### Historical deterministic generated cases

All previous seeds were executed with `--strict-error-codes --minimize
--max-reproducers 100 --sql-workers 1` against the same three live runners.

| Seed | Cases | Passed | Disagreements | SQL evaluated / refused | Failing indices |
| --- | ---: | ---: | ---: | ---: | --- |
| `bind-t216-v1` | 200 | 195 | 5 | 177 / 23 | 3, 47, 114, 177, 183 |
| `bind-t216-v2` | 100 | 99 | 1 | 91 / 9 | 74 |
| `bind-t216-v3` | 200 | 194 | 6 | 171 / 29 | 91, 93, 103, 144, 157, 174 |
| **Total** | **500** | **488** | **12** | **439 / 61** | |

All 12 are the known structured `as_json` number-precision disagreement:
Mesh and SQL preserve the same numeric value, while TypeScript returns a
rounded number. There were no diagnostic-code differences and no other
pairwise disagreements in these 500 cases. The other 12 historically
disagreeing case IDs now pass at these exact revisions. This is evidence
that the previously made parser/corpus corrections work, not a new policy
decision. All 12 remaining witnesses were minimized and retained; the
comparer still fails on them. No choice about the cross-runtime JSON numeric
domain or the other unsettled numeric contracts in
[#45](https://github.com/snowdamiz/bind/issues/45) has been made.

### Seeded disagreement controls

A fresh complete 761-vector strict baseline again passed, then
`self-check --strict-error-codes --sql-workers 1` caught and identically
replayed all four seeded differences in independent runner processes:

| Control | Vector |
| --- | --- |
| TS float ULP | `vec_hole_int_to_float_field_016` |
| Mesh integer precision loss | `vec_hole_word_before_comma_id_lit_019` |
| SQL dropped-to-missing status change | `vec_tr_int_hole_overflow_string_drop_020` |
| SQL unexpected refusal | `vec_hole_word_basic_001` |

Total elapsed: 96.883 s; baseline clean, 4/4 caught and 4/4 replayed.

### Additional required checks

The one local `MESH_GC_STRESS=1` Mesh-only golden attempt was deliberately
bounded: the first three suite comparisons completed, the fourth
(`04-transforms-core`) was still running after more than three minutes in
that suite, and the owned process was terminated (exit 143). Full stress
conformance and stress parser/consumer tests are **not qualified**.

The recovered generator marks clean construction with
`oracle_expect_match`; the comparer checks that matching occurred, but
generated cases do not carry independent expected field values as golden
cases do. The §17 constructed-value oracle is therefore incomplete in the
recovered harness. Keep the pairwise value and strict diagnostic checks,
and add the independent value oracle before declaring the task complete.
No seed mappings, comparison expectations, or timed workflow budgets were
changed by this retarget.

### Bounded sample of the current seed

`bind-t216-current`, indices 0–199, ran with strict diagnostics and
minimization: **199/200 passed**, 171 SQL evaluations and 29 documented
refusals, one disagreement at index 140 (`as_json` numeric precision),
zero diagnostic-code differences, elapsed 73.466 s. The minimized case
was retained. No new settled-domain discrepancy was found in this sample;
there was no justified private runtime parity edit. The sampled lane is
not the required 600-second PR run. Neither a new full PR-duration nor a
nightly run was attempted after establishing the repeatable disagreement,
native test failure, and pending-law gate failure. The unchanged CI
workflow still requires 600/3600 seconds and zero disagreements.

### Receipt provenance and remaining merge conditions

Local raw reports, all minimized witnesses, compiler/runtime hashes and
native/checker logs are preserved under `.build/pr47-receipts/` in the
qualification worktree. The tested source commit above differs from
the receipt commit only by these documentation updates; no harness,
runtime, or workflow code changed after the measured runs.

| Raw report | SHA-256 |
| --- | --- |
| `golden-macos/report.json` | `52ee4c6524e1d1ccf236c6b93c0d934418e6cd3764d2dbfb1eaba6743524e423` |
| `self-check/report.json` | `fcb246741cd2f60c2e0fae64397cc9cba2b0540e22dafdf7ab06c2ec24bd86f7` |
| `bind-t216-v1/report.json` | `6e0328f2f74307ae433d6d8139d09509574f893706d4048a41ab25f6c5c2f237` |
| `bind-t216-v2/report.json` | `2a7d166d38ae904e38db1001306063cefdfed916e58f51ecc7155a4b9ef34ea3` |
| `bind-t216-v3/report.json` | `a62eb384df3df1247732b8a600cd14246af71719b7c69d7980aa9251e30b2aa3` |
| `current-sample/report.json` | `330b4e55e7d0c953ce82f0e02d451b254618402eaeb47f3b74718f208a47c707` |

Still blocked: hosted infrastructure and required checks; M17 checked-context
binding; the exact-pin native regression/stress qualification; #45 numeric
domain agreement and public runtime follow-up; the constructed-value oracle;
full timed PR/nightly agreement; and fresh independent Sol review of this
protected-path PR. No merge authorization or gate exception is inferred
from this receipt.
