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
and verify it. The seven provisional tokenizer laws remain active; their
cross-module binding refusal is not a V0003 classification.
