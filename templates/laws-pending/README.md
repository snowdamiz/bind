# Template law qualification (T1.5.5 / D20 / M17)

The [section 17 law policy](../../docs/plan/17-testing-evaluation.md#mesh-laws-check-every-pure-decision-and-tests-still-run)
requires laws for the actual pure decisions and compiled regression tests.
The two scalar Int/Bool laws for `EmailTemplate.ascii_lower` and
`EmailTemplate.slot_tail` remain in `../laws/slot_characters.law`;
both were verified, including with `--verdict`, on Mesh
`f8050490b4c5729505fa6028deaa2dd2607fb789` and the unpublished D19
candidate pins `768c8edf54514d732982a986853ab7a8d55eeb86` and
`26acb0a048f590ed79d419cdee3caa04f71e621c`. On both candidate pins,
both exported proofs replayed with independent verdict and preserved the
published template requirement inventory.

## Qualified unsupported result laws

`template_contract.law` contains the following full result-law obligations
on actual functions, not scalar surrogates. On all three pins the isolated
inventory succeeds for all three with identical target identities and
requirement digests; each checks as `unverified` with its own V0003
diagnostic (automatic result laws require Mesh Int or Bool parameters
and result).

| Function | Required result |
| --- | --- |
| `valid_slot_name` | Accept exactly the anchored ASCII grammar `[a-z][a-z0-9_]*`. |
| `valid_slot_value` | Accept precisely nonempty UTF-8 strings with no byte 0, 10 or 13. Preserve braces and all allowed literal values. |
| `render_template` | Process literal fragments in order; reject malformed delimiters, missing and extra keys, and invalid values. The reference fold tests every supplied key for membership in the names visited, and appends values verbatim. Repetition of a name adds no new required key. |

The recursive private helper `render_parts` also needs an inductive proof:
starting with the empty visited set and the literal prefix, after each
successful fragment the visited names are a subset of the original map's
keys and the output fragments are exactly the original prefix plus each
validated slot value followed by its unchanged literal tail. Error returns
are terminal and contain no partially rendered message. At the empty-list
base case the subset and equal cardinality imply equality of the key sets,
so concatenation succeeds iff no supplied key remains unused. This relates
the actual recursive helper to the fold in the pending result law.

## Qualified unsupported nominal result law

The full `email_content` law is preserved, without changing the renderer or
the law body, in [`email_content.law`](email_content.law).
It requires a one-line `Subject: ` header, a blank separator line, and
trim-nonempty subject/body; rejects CR or NUL in the subject; and returns
the original untrimmed subject and body, including internal and trailing
newlines.

On the original pin, inventory failed with E0069 (unknown type
`EmailContent`). Mesh #75 introduced the distinct
`context from EmailTemplate import EmailContent` syntax, which this
unpublished candidate uses. However, `768c8edf5451` rejected this
context import with V0101 (binding unresolved): "expected a non-generic
data struct with Int, Bool or tuple fields". The unchanged public
`EmailContent` has two String fields. Even contextual signature admission
is limited to Int, Bool, tuples and explicitly imported local nominal
types; this law also needs String input and `Result<EmailContent, String>`.
That exact downloaded compiler verified the upstream Int/Bool contextual
proof fixture but could not inventory this actual nominal requirement.

Mesh #78, at the exact D19 #67 candidate pin
`26acb0a048f590ed79d419cdee3caa04f71e621c`, now binds the actual public
target `bind-templates::EmailTemplate.email_content/1 (String) -> Result<EmailContent, String>`.
Its inventory succeeds; ordinary verification and independent verdict
each report only `unverified`, with a target-specific V0003:
`` contextual proof model does not support checked signature type `String` ``.
The identical target, access and requirement digest
`7ee0c8d0acb6d6b149ec74d44e0ab7bdfcfaab2bceb58fc38fcdeeea7499db73`
are retained after moving the law intact to this root. The unchanged
committed pending gate accepts the actual compiler diagnostics.

Because that law has never verified, this is the genuine unsupported
model case described by AGENTS section 8, not a regression or a proof.
Both previously verified scalar laws remain active and independently
replayable. The unpublished candidate still requires the full hosted
D19 qualification, its landing, and independent feature review.

These obligations and the remaining String/Result contextual
proof-model support are tracked by
[Bind M17 issue #41](https://github.com/snowdamiz/bind/issues/41). Qualify
the pending laws with the recorded compiler and promote them when
verified; never move previously verified laws out of the active root to
hide a regression. The compiled regression tests in
`../tests/email_template.test.mpl` exercise the same functions, including
the real file fixtures and unprojected map keys. The Node reference tests
are additional evidence, not a proof or a replacement for compiled tests.
