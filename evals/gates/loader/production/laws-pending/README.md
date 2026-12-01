# Production gate adapter obligations (D20 / M17)

The active laws check the positive consecutive catalog ID and exact capture
arity predicates on the actual compiled adapter. The remaining obligations
require String, nominal results and hole classes, lists/maps and composition
with the real trie. The documented scalar checker model does not cover
these domains; the compiler is absent from the recovery machine and no new
checker verdict has been observed here. Tracked under
[Bind M17 issue #41](https://github.com/snowdamiz/bind/issues/41).

`adapter.law` contains concrete pending catalog-token, class projection
and field conversion obligations. The full obligations on the actual functions:

| Actual functions | Required law/theorem |
| --- | --- |
| `field_classes` | Project precisely the wildcard classes of the step list, in order, without literals. |
| `compile_catalog`, `add_catalog` | For a finite historical catalog, reject malformed rows or non-consecutive IDs and propagate any production insertion error. Otherwise insert each translated step list in order using `Matcher.add_template`, with an ordered class list indexed by each same ID. No expectations are consulted. |
| `render_field` | Integer and finite float conversions return type-tagged canonical numeric values, or an error when conversion fails/nonfinite; Word and Until return the exact original text with the string tag. All other classes fail closed. |
| `render_fields` | For equally sized class and capture lists append one converted tag in order per pair. Conversion failure and arity mismatch are errors, not a miss or partial row. |
| `render_row` | For the actual `Matcher.match_body` result, propagate errors; only a successful None emits `-`. A hit uses its ID's declared classes, requires exact arity and renders exactly the returned captures. A missing declaration or failed conversion is an error. |

The regression suite calls the actual production dependency and tests numeric,
word, literal and Until choices, Unicode and original separators, failure
paths, ID/arity checks and the no-joined-literal contract. The optimized
smoke and manifest replays check actual records, not an independent
implementation substituted for `lib/matcher`.

Qualify concrete candidates on the pinned compiler in a separate run
including the pending root, then move supported laws into the active root.
A failed law or checker defect is an upstream Mesh fix, never grounds for
moving a failing active law out of the root.
