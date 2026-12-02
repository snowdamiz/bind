# Ranked wildcard proof-model support (M17)

Retained new result obligation: [ranked_wildcards.law](ranked_wildcards.law).
On Mesh `26acb0a048f590ed79d419cdee3caa04f71e621c`, an isolated copy
with this real law and the actual `HoleClasses.ranked_wildcards` bound
successfully (requirement digest
`8b2bafa15ea1ff9a5ee5e39ab1d01d705e3a314f9b526b455f3cf072a548e514`).
Ordinary verification reported V0003, `contextual proof model does not
support checked signature type List<HoleClass>`. This is the explicit
unsupported verdict for a new obligation required by D20, not a binding
failure or a change to an existing verified requirement.

The law retains the real concrete enum, original absolute class ranks and
duplicate/absence semantics. The direct ranked-wildcard test and matcher
behavior tests run against the compiled function. Track the proof-model
extension under [Bind M17 #41](https://github.com/snowdamiz/bind/issues/41);
once supported, move the unchanged obligation back into the active root
and verify it. At that pin the seven provisional tokenizer laws remained
active; their cross-module binding refusal was not a V0003 classification.
The later actual-pin evidence below addresses those seven separately.


## Forward tokenizer model boundaries (M17)

Actual Bind nightly [laws job 143448223474](https://github.com/snowdamiz/bind/actions/runs/46877617375/job/143448223474)
tested source `4fa1d8dc847591b61e1986d0eef7635e90cea243`
on landed D19 #68 `21cb173a4fe8ad8c7eab18a6b5459e8a8bbec9c6`
using Mesh `749fab8e1137305258015af2b7b7a27632bf06e3`.
The candidate tree is identical to the independently reviewed staged source.
The job downloaded the exact-pin candidate toolchain artifact 15602510336
with matching SHA-256
`e51888367da9cb217f3971faebfa2c8a267cbf2f21208fc8b0763f7a988905f4`
and all six component checksums passed.

The genuine full matcher inventory contains eight targets, including all
seven real tokenizer laws and the verified guard. The actual
`meshc verify lib/matcher --json --verdict --emit-proof ...` report
has the same target, access, declaration, location and requirement digest
for each. Each of the seven is unverified solely at the checked model
boundary below, with a matching V0003 (`law-unsupported`) target message
and exact diagnostic span. None carries verified assurance.

| Target | Bound requirement digest | Unsupported model detail |
| --- | --- | --- |
| [`collect_block`](provisional/collect_block.law) | `f7fac2c0c50de3c5d102b1c770ac8631031dcabb3f841d29343ca50f9316a947` | signature type `List<Token>` |
| [`collect_tokens`](provisional/collect_tokens.law) | `630c9f3f83a0ec45ea00bea706499dd7573db98df32220bb71f44d7d13c5c9c8` | signature type `(List<Token>, Int)` |
| [`next_token`](provisional/next_token.law) | `a372c597f45ef14355e35623543f854bc28a3da31edbf2b782f965165a89be7f` | signature type `Option<(Token, Int)>` |
| [`scan_end`](provisional/scan_end.law) | `cc7828bc2574346db20e7a3a8f2ef283115bfaebae358fe832fcad070709ddbc` | field `ParserRuntime.Cursor.ScanInput.bytes` of type `List<Int>` |
| [`separator_width`](provisional/separator_width.law) | `0b875b0c3fe7487c9c46d0789cd2717a717b70f50e8d4ac1b2ccbf9bc6f23d71` | field `ParserRuntime.Cursor.ScanInput.bytes` of type `List<Int>` |
| [`skip_separators`](provisional/skip_separators.law) | `51e44d1c2ca5876e214b7d266f711b87048f97406a4306da89c9a4e9f882c661` | field `ParserRuntime.Cursor.ScanInput.bytes` of type `List<Int>` |
| [`tokenize`](provisional/tokenize.law) | `2ae93830fc48ae73af443becc2cdf65241a03f273b35facac6938bdefb43b180` | signature type `String` |

The original whole-file bytes, nominal contexts, targets and expected
expressions are unchanged; the seven files moved from `laws/provisional/`
only. Location is not part of the contextual requirement digest in the
pinned compiler; the post-move strict pending run must reproduce every
digest above, including the diagnostic identity on the new relative file
path. The original source/receipt archive and compiled matcher regression
files are retained. The [forward tokenizer reference](../laws/README.md)
describes their exact intended domains, not checked premises or proofs.

The separate source history audit (SHA-256
`5ee2fbef9f9c4f099b292e0930bc928d45be2e1760050adb384afbd54c5b6a05`)
and retained actual prior-pin receipts show no prior verified requirement
among these seven. All five previously verified active requirements are
byte-unchanged; their exact identities verified again in this diagnostic.
The new placement is limited to these seven never-verified actual V0003
obligations under D20 and [Bind M17 #41](https://github.com/snowdamiz/bind/issues/41).
No previously verified law, false law, binding error, proof hole, or
compiler defect is moved to pending.

Raw downloaded job log: SHA-256
`8195ee45ce5390cdaa0e7f2a1d09c70c7515d4c865acf776f7937b73ee5cd963`;
local receipt `/tmp/bind-pr22-749fab8e-hosted-law.EDRFTs/job-143448223474.log`.
Full inventory and report are at lines 858 and 868;
the seven matching diagnostics are lines 860–866. Reconciliation JSON:
SHA-256 `8b4a00f144b97d5b916d433604fbafb11959b5d32d64c85a84c0e38b9287996d`.

This is an actual unsupported verdict, **not a verified proof or a
passing law gate**. The pre-move diagnostic failed (exit 1) and had no
trusted base preservation input. Requalify all twelve task pending
targets with the actual strict pending gate on the post-move exact
candidate. When Mesh supports an obligation, return its unchanged law
to the active root and verify it. Keep all compiled regression tests.
