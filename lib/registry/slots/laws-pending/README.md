# Pending Mesh law obligations (T2.4.3 / M17)

Section 17 requires laws or proofs for every pure decision where the Mesh
checker supports the domain. Its automatic result-law model accepts Int and
Bool; String/Bytes are specifically listed as unsupported (M17). Here even
the slot keys, type labels, field IDs, equality of name/unit and entity
classification are String values. The executable allocation also uses
`Set<String>`, `Map<String, Assignment>`, and lists of structs containing
strings. Do not replace these domains with arbitrary numeric encodings simply
to prove a different function.

## Concrete pending result laws

The sibling `.law` files are written against the actual functions, not surrogate
numeric models. They use the upstream [result-law syntax and private imports](https://github.com/snowdamiz/mesh-lang/blob/f8050490b4c5729505fa6028deaa2dd2607fb789/website/docs/docs/laws-and-proofs/index.md#run-the-retry-law).
The upstream [law parser](https://github.com/snowdamiz/mesh-lang/blob/f8050490b4c5729505fa6028deaa2dd2607fb789/compiler/mesh-parser/src/law.rs)
parses the expected result as an ordinary Mesh function; the
[checker regression](https://github.com/snowdamiz/mesh-lang/blob/f8050490b4c5729505fa6028deaa2dd2607fb789/compiler/meshc/tests/e2e_laws.rs)
`automatic_laws_reject_non_scalar_checked_signatures_even_with_scalar_abi`
explicitly includes a String parameter. On the recorded Mesh pin, the landed
`scripts/ci/check-pending-laws.py` classified all 11 result laws as
**pending/unverified**: the isolated inventories succeeded and verification
returned exit 1 with one exact, target-specific V0003 (`law-unsupported`)
diagnostic per target. Each reason states that automatic result laws require
Mesh Int or Bool parameters and result, and identifies the unsupported
signature. No result law was verified or falsified; unsupported is not proof.

| File | Expected results | Preconditions for allocator interpretation |
| --- | --- | --- |
| `validation.law` | Name/ID validity and equality of optional units. | None beyond the types in the signatures; IDs have the exact `fld_` prefix and 4–64 suffix bytes from the ASCII alphanumeric alphabet. Name/unit trimming uses Mesh's `String.trim`. |
| `entity_roles.law` | Dedicated column selection, declared-string eligibility, compatibility of a slot with a requested role, and the first-primary normalization gate. | `index_desired` validates the field type/role before using these predicates. The normalization gate is used only for a new ID, with all historical and earlier new exclusive columns in `occupied`. A retired owner counts as occupied. The compatibility predicate alone does not validate arbitrary slot names. |
| `columns.law` | Exact ordered column families, first available column, reservation. | Candidate lists exclude `extra`, which is the overflow sentinel. For allocation, `occupied` contains only exclusive columns; reserving `extra` leaves even an arbitrary input set unchanged. The ordered-filter result law also defines `first_free` on arbitrary String lists, but the overflow interpretation assumes no `extra` candidate. |

The remaining obligations involve nominal records and histories. Current
ordinary result-law expected functions are type-checked in isolation (see
[`bind_law`](https://github.com/snowdamiz/mesh-lang/blob/f8050490b4c5729505fa6028deaa2dd2607fb789/compiler/meshc/src/verify.rs));
they cannot simply import `Field` or `Assignment` into an expected result body.
No dummy proof or non-binding result law stands in for those obligations.

## Full allocation obligations

The following are concrete proof obligations, not executed proofs:

| Functions | Required law / theorem |
| --- | --- |
| `nonblank`, `valid_id`, `validate_field` | Validation succeeds iff the field meets the documented ID, name, type, entity-role and optional-unit constraints. |
| `typed_columns`, `string_columns`, `dedicated_column`, `dedicated_eligible`, `candidate_columns` | Candidate list is exactly the DDL family, in increasing number order, prefixed by the exclusive role column only for a declared `string` with the matching role. Enums have only the shared `s01`–`s24` candidates; JSON has no typed candidate. |
| `compatible_role`, `needs_primary_normalization` | Only the matching role is compatible with a dedicated historical slot; other slots impose no role constraint. For a newly allocated field with an unreserved dedicated column, publication requires the declared type `string` (including normalization of enum or numeric primary IDs by the caller). |
| `first_free` | For every candidate list excluding the reserved string `extra` and every occupied set, the result is `extra` iff every candidate is occupied; otherwise the result is the earliest candidate not in the occupied set. |
| `reserve` | The resulting occupied set equals its input union the selected column when the column is exclusive, and equals its input for `extra`. In particular no reservation is removed. |
| `index_history` | Any accepted ledger has unique field IDs matching the public pattern, unique live names, valid type/role-compatible slots (only `string` in dedicated columns), and pairwise distinct exclusive slots for all historical assignments, live or retired. Its index records exactly those IDs, names and occupied exclusive slots. |
| `same_unit`, `index_desired` | Unit equality includes whether a unit exists. An accepted publication has unique IDs and names (including overlapping old/new parser versions); no existing ID is accepted with changed type or unit, and no dedicated-slot owner is accepted with an incompatible role, even after retirement. |
| `refresh_history` | Every historical input appears exactly once in the output with the same ID, type, unit, allocation role and slot (rename may change the name). It is live iff its ID is in the desired set. |
| `allocate_new` | Given a validated desired list and complete history index: if a new field has an unreserved dedicated column and its declared type is not `string`, or a historical ID requests such an unreserved primary role, allocation fails (irrespective of later fields). Otherwise each ID not in historical IDs appears once, in desired order, on its earliest free eligible slot or on `extra`. No historical exclusive slot or other new exclusive slot may be assigned to it. |
| `extra_key` | An assignment on `extra` returns `Some(field.id)` regardless of name and liveness; every exclusive slot returns `None`. Distinct field IDs yield distinct map keys. |
| `assign_slots` | Given a complete ledger for one event type and the complete ordered desired set: for every successful plan, any prior ID still exists with the same slot; any two distinct IDs (including retired) cannot have the same exclusive slot; live IDs are exactly the desired IDs and have unique names; `extra_field_ids` equals the live IDs assigned `extra`. Repeating the same publication on the resulting ledger is idempotent. |

The generated regression property in `tests/slots.test.mpl` passed on the
recorded pin, checking the compiled allocator's no-reuse invariant across 24
seeds with nine publications each. A passing finite set of generated histories
does not prove the above universal obligations.
To complete M17 coverage, extend/qualify the checker for the concrete String
and collection/struct domains, qualify these result laws and express the
remaining obligations in supported Mesh law/proof syntax. Use a disposable
qualification checkout to include the pending directory in the verifier's
law roots and run `meshc verify . --json` there. Move only qualified laws
into `laws/` and verify the ordinary package. The current `mesh.toml` remains
unchanged (`law_roots = ["laws"]`). If any obligation falsifies on a valid
executable model, do not mark it pending: diagnose the implementation/checker
mismatch first.

Tracked follow-up: [Bind M17 issue #41](https://github.com/snowdamiz/bind/issues/41).
