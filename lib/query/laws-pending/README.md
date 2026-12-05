# Pending M17 laws: typed built-in rollup decoder

The exact nine complete requirements in these four files were inventoried
together in the active root and checked with the native verifier of Mesh
`ecae25a2b6817355a80b96096ee1de69e5310482`, recorded by the private pending
D19 base. All nine returned target-specific V0003 (contextual proof model
does not support the checked signature type); the 15 existing LogBounds
requirements verified. No decoder requirement was proved.

| Target | Unsupported signature type reported |
| --- | --- |
| `builtin_rollup_measure_name` | `String` |
| `closed_members` | `List<String>` |
| `decode_builtin_rollup_query` | `Result<BuiltinRollupQuery, String>` |
| `decode_dimension` | `Result<BuiltinGroupDimension, String>` |
| `decode_groups` | `Option<JsonValue>` |
| `decode_name` | `Option<JsonValue>` |
| `decode_scope` | `Option<JsonValue>` |
| `member` | `List<(String, JsonValue)>` |
| `scope_text` | `Option<JsonValue>` |

D20 keeps these executable obligations outside the active `laws` root,
without changing the full declarations, contexts, helpers or production
functions. M17 must support the reported contextual signature models and
the full requirements before promotion to `laws/`. Keep the ordinary
compiled `tests/builtin_rollup.test.mpl` regression and the canonical
pending-law diagnostic gate. This is not completed D19 adoption or
T5.1.2 SQL compilation acceptance.
