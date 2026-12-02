# Template law qualification (T1.5.5 / D20 / M17)

The [section 17 law policy](../../docs/plan/17-testing-evaluation.md#mesh-laws-check-every-pure-decision-and-tests-still-run)
requires laws for the actual pure decisions and compiled regression tests.
The two scalar Int/Bool laws for `EmailTemplate.ascii_lower` and
`EmailTemplate.slot_tail` remain in `../laws/slot_characters.law`;
both were verified, including with `--verdict`, on Mesh
`f8050490b4c5729505fa6028deaa2dd2607fb789` and the unpublished D19
candidate pin `768c8edf54514d732982a986853ab7a8d55eeb86`. On the latter,
both exported proofs replayed with independent verdict and preserved the
published template requirement inventory.

## Qualified unsupported result laws

`template_contract.law` contains the following full result-law obligations
on actual functions, not scalar surrogates. On both pins the isolated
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

## Blocking nominal result-law obligation

The full `email_content` law is preserved, without changing the renderer or
the law body, in [`../laws/email_content.law`](../laws/email_content.law).
It requires a one-line `Subject: ` header, a blank separator line, and
trim-nonempty subject/body; rejects CR or NUL in the subject; and returns
the original untrimmed subject and body, including internal and trailing
newlines.

On the old pin, inventory failed with E0069 (unknown type
`EmailContent`). Mesh #75 introduced the distinct
`context from EmailTemplate import EmailContent` syntax, which this
unpublished candidate uses. However, `768c8edf5451` rejects this
context import with V0101 (binding unresolved): "expected a non-generic
data struct with Int, Bool or tuple fields". The unchanged public
`EmailContent` has two String fields. Even contextual signature admission
is limited to Int, Bool, tuples and explicitly imported local nominal
types; this law also needs String input and `Result<EmailContent, String>`.
The exact downloaded compiler verifies the upstream Int/Bool contextual
proof fixture; it cannot inventory this actual nominal requirement.

V0101 is not a target-specific V0003 unsupported-model verdict. Keep the
full result law active and failing, not pending, until the actual type
and signature can bind. The two verified scalar laws remain active.
The PR must not merge while this obligation is unclassified.

These obligations and the remaining String/Result contextual binding
and proof-model support are tracked by
[Bind M17 issue #41](https://github.com/snowdamiz/bind/issues/41). Qualify
the pending laws with the recorded compiler and promote them when
verified; never move previously verified laws out of the active root to
hide a regression. The compiled regression tests in
`../tests/email_template.test.mpl` exercise the same functions, including
the real file fixtures and unprojected map keys. The Node reference tests
are additional evidence, not a proof or a replacement for compiled tests.
