# Pending service path law obligations

The active root is `../laws/`. All three recovered requirements are new to
the integration parent. The pinned compiler inventories both files in
isolation and reports a unique target-specific `V0003` diagnostic for each
requirement. `scripts/ci/check-pending-laws.py` accepts these as
`qualified-unsupported`. None is verified or falsified.

| File and target | Unsupported model |
| --- | --- |
| `decisions.law`: `PathGlobs.valid_repo_path/1` | Automatic result laws require Int or Bool parameters and result. Actual signature: `(String) -> Bool`. |
| `decisions.law`: `ServicePaths.compare_text/2` | Same restriction. Actual signature: `(String, String) -> Int`. |
| `scope.law`: `path_in_scope_matches_reference/2` | Native logic model reports `missing checked source owner for kernel model type String` at the import of the actual `PathGlob` type. |

The original scope result-law body could not bind through the legacy
context mechanism, which admits only Int, Bool, and tuple constructor
fields. Do not classify that `V0101` binding error as unsupported.
The `logic` theorem imports the actual compiled scope type, glob type,
path validator, glob predicate, and scope predicate. It states the full
scope result equality against an independent recursive reference.
The checker stops before proof checking. No proof is claimed.

The two scalar-shaped result-law bodies are unchanged from the recovered
source. Both compiled fixture files remain active. The associated
[proof obligations](../laws/README.md) also record the other pure
decisions that the current model cannot express.

Tracked follow-up: [Bind M17 issue #41](https://github.com/snowdamiz/bind/issues/41).
Extend support for String, Regex, and collections. Qualify each obligation
against the actual compiled declaration, then move verified laws into
the active root. A binding error, falsification, or checker crash does not
qualify as a pending law.

[Exact-pin gate receipt](../../../../docs/gates/service-paths.md)
