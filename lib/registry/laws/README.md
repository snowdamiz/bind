# Publication laws

The active verifier root contains the positive UInt32 identity and monotonic
version laws and three publication-result law candidates:

| Law file | Production function | Required result |
| --- | --- | --- |
| `identity.law` | `valid_publication_number`, `advances_version` | Positive UInt32 domain and strictly advancing new versions. |
| `projection.law` | `compare_projection` | Exact status, declared type, SQL-encoded typed value (or null), and status-specific detail. |
| `projection.law` | `compare_sql` | Matched row, exact cardinalities, ordered Mesh names, and all status/value/detail columns in agreement. |
| `draft.law` | `read_draft` | Acceptance iff document validators and Mesh compilation succeed; preserve identity, source, match, compiled parser, all tests and JSON-hole flag. |

The new candidates deliberately stay in the active root until the pinned
checker classifies them. They name the actual production functions and
exercise String, recursive JSON, the nominal parser/SQL-plan and String-error
result domains; support for those domains is not assumed. The 2026-12-01
attempt to run `meshc verify . --json` exited 127 (`meshc: command not found`).
No checker verdict was obtained, so none of these new laws has been
classified as unsupported or verified. No prior active law was removed or
moved.

Qualification with the recorded toolchain:

```sh
(cd lib/registry && meshc verify . --json)
meshc test lib/registry
```

For each new law, record its actual verifier verdict. Activate verified laws
(as they already are); move a new obligation to [laws-pending](../laws-pending/)
only if an actual `unverified` diagnostic identifies a genuinely unsupported
domain, retaining the exact diagnostic and source location under M17 (#41).
Do not classify a compile error, falsification, checker crash or absent
compiler as an unsupported domain. Preserve the compiled regressions in
every case.
