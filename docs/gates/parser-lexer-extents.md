# T2.1.3 — six lexer extent obligations (partial)

The source baseline is Bind `edf4ad24d2467f2368ead689d58a9fed635255b4`,
tree `eb33c21c8330e756a7a68670e87d710338690ed0`, with Mesh
`49be1d663c551694c16b42810f01e07805ee9c65`. The retained source-built
compiler reports `meshc 0.1.13` at that pin. No compiler or production
parser source changed.

## Qualification

Six private author receipts were authenticated against their sealed
manifests. Each corrected law had a successful exact-target inventory
(exit 0) and a native unverified verdict (exit 1), with a single
target-specific V0003 for the checked `ScanInput.bytes : List<Int>`
field. These are pending obligations under
[M17 issue #41](https://github.com/snowdamiz/bind/issues/41), not proofs.
The prior IP and time P0201 failures and JSON E0004 failure remain part of
the author evidence; none was classified as unsupported. The corrected
JSON law differs from its initially authored form by one semicolon.

The following unchanged ordinary regressions were compiled and run
individually with the pinned compiler from isolated copies of the
candidate parser and Record sources. Each invocation exited 0.

| Test file | Named tests passed |
| --- | ---: |
| `ordinary_hole_lexers.test.mpl` | 2 |
| `ordinary_ip_capture.test.mpl` | 1 |
| `ordinary_time_capture.test.mpl` | 1 |
| `ordinary_quoted_capture.test.mpl` | 1 |
| `ordinary_json_capture.test.mpl` | 1 |
| Total | 6 |

No historic discrepancy or fuzz input was exercised by these focused runs.

The unchanged base law gate generated the trusted inventory using the
retained exact-pin compiler (exit 0): 97 active requirements in 17 packages.
The same gate checked the candidate with that external inventory (exit 0):
all 97 requirements verified and were preserved, with no requirement
changes. All three existing parser pending law sources and the configured
active root remain unchanged. The final committed pending-checker result
is retained with the sealed implementation receipt.

## Scope

This is a necessary partial step, not T2.1.3 completion. The word, until
and rest shared-target obligations still require independent
whole-semantics laws. Neither proof support nor the full cross-runtime
golden-vector domain is qualified by these checks.
