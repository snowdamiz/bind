# Pending template laws (T1.5.5 / D20 / M17)

The [section 17 law policy](../../docs/plan/17-testing-evaluation.md#mesh-laws-check-every-pure-decision-and-tests-still-run)
requires laws for the actual pure decisions and compiled regression tests.
The configured `../laws/` root contains the two scalar Int/Bool laws
for `EmailTemplate.ascii_lower` and `EmailTemplate.slot_tail` that the
renderer uses when validating the UTF-8 bytes of each slot name.

`template_contract.law` states further result-law obligations on actual
functions, not a scalar surrogate:

| Function | Required result |
| --- | --- |
| `valid_slot_name` | Accept exactly the anchored ASCII grammar `[a-z][a-z0-9_]*`. |
| `valid_slot_value` | Accept precisely nonempty UTF-8 strings with no byte 0, 10 or 13. Preserve braces and all allowed literal values. |
| `render_template` | Process literal fragments in order; reject malformed delimiters, missing and extra keys, and invalid values. The reference fold tests every supplied key for membership in the names visited, and appends values verbatim. Repetition of a name adds no new required key. |
| `email_content` | Require a one-line `Subject: ` header, a blank separator line, and trim-nonempty subject/body; reject CR or NUL in the subject. Return the original untrimmed subject and body, including internal and trailing newlines. |

The recursive private helper `render_parts` also needs an inductive proof:
starting with the empty visited set and the literal prefix, after each
successful fragment the visited names are a subset of the original map's
keys and the output fragments are exactly the original prefix plus each
validated slot value followed by its unchanged literal tail. Error returns
are terminal and contain no partially rendered message. At the empty-list
base case the subset and equal cardinality imply equality of the key sets,
so concatenation succeeds iff no supplied key remains unused. This relates
the actual recursive helper to the fold in the pending result law.

These obligations need String, Bytes, Map, lists, Result and the nominal
`EmailContent` struct (and Regex in the name reference). The currently
documented automatic result-law domain is Int/Bool. Track the broader
checker/proof support under [Bind M17 issue #41](https://github.com/snowdamiz/bind/issues/41).
The selected compiler is unavailable here; neither the active nor pending
laws have been parsed or verified by Mesh on this host. This is the
documented model limitation, not a reported compiler verdict.

Qualify these laws with the recorded compiler in an isolated run including
the pending root, and move them into the normal root when supported.
Never move a failing previously active law here to conceal a regression.
The compiled regression tests in `../tests/email_template.test.mpl`
exercise the same functions, including the real file fixtures and
unprojected map keys. The Node reference tests are additional evidence,
not a proof or a replacement for those compiled tests.
