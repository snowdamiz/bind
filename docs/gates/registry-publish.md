# Registry publication gate (T2.4.2)

Recovery source: historical `6459afa`, registered-draft publication only.
The canonical registry and snapshot-read schema recovered in #51 and the
pure slot allocator contract in #43 remain unchanged. The publication gate
uses the current Mesh parser and SQL compiler (#47 private 7866959,
OSS ffc7870 and 12ccdcb); it does not change the public numeric contract
or decide its unresolved scale/timestamp/JSON domains (#45).

## Local evidence (2026-12-01)

Executed against a disposable loopback PostgreSQL 16.15 cluster:

```sh
python3 -B lib/registry/tests/verify.py --postgres-only
```

Exit 0:

```text
postgres (PostgreSQL) 16.15 (Ubuntu 16.15-0ubuntu0.24.04.1)
PASS exact historical publication migration pairs, rollback and reapply
PASS actual publication SQL, worker grants, legacy/live bundle, exact source, time and RLS
PASS production write statements roll back under a late SQL membership error
```

The SQL-only mode checks the historical SHA-256 digests, both up/down
pairs, direct execution of the locked authority and write statements
extracted from `publish.mpl` under `bind_worker`, exact original source
receipt and publication time, nullable legacy metadata, both versions'
storage projection including >2^53 identity strings, the source constraint
and cross-project RLS. A separate late SQL membership foreign-key error
rolls back attachment, parser, membership, bundle and clock. This is only
SQL source/migration evidence; it does not exercise the native Mesh
transaction or ClickHouse.

Restored migration SHA-256 receipts:

| File stem | Up | Down |
| --- | --- | --- |
| `20261126223000_registry_parser_spec_source` | `51feb9f6e982d4fb5942b5822976a782f08c718a49c9472b78c73be9f26ac896` | `8e0875d6f50a0365f79ab6f6b89e7a1dd7e9c37ae2750f6132f731da416f1757` |
| `20261127065424_registry_parser_publication_time` | `7e6af8124c4b977e5e7d60bb7801650fa68ea78fddbeb48fd0fddfed59b08a5b` | `5731dacb1136a1843d8f96ccc89767033c9f94a58c9ab132fa25c7e23ba91d11` |

## Required native qualification — pending

The recorded Mesh compiler and ClickHouse/Docker are not available in this
checkout. No native build, compiled regression, law verification, real SQL
agreement run, or full suite completed. Do not mark T2.4.2's check
passed on the basis of the SQL-only mode.

### R1 pure-decision law follow-up (#59, 2026-12-01)

Added concrete result laws in `lib/registry/laws/projection.law`
(`compare_projection`, `compare_sql`) and `lib/registry/laws/draft.law`
(`read_draft`). The compiled regressions in
`lib/registry/tests/publication.test.mpl` use a real compiled object parser,
a Mesh result with eleven fields (all seven types and five statuses), and
synthetic SQL row JSON. Only one field is asserted by the embedded test;
every projected field must match. They exercise wrong type/value, signed
zero, exact Int64 and timestamp encodings, structural JSON decimal equality,
status-specific details, match flag, missing, extra and duplicate columns,
and Mesh field cardinality/order. Draft cases check accepted source,
identity, match and tests, and rejection for invalid identity, source,
match, field, transform, duplicate members/IDs/names and test shape.

Static fixture inspection with Python passed: 11 distinct fields, 34
projected columns, seven value types, five statuses, and 24 individually
changed, syntactically valid JSON draft fixtures. The distinct duplicate-ID
and duplicate-name mutations and three named law declarations were also
inspected. This is not a compiled behavior test or a verifier result.

The targeted hermetic check commands were attempted from this checkout:

```text
$ (cd lib/registry && meshc verify . --json)
/bin/bash: line 7: meshc: command not found
exit 127

$ meshc test lib/registry
/bin/bash: line 10: meshc: command not found
exit 127
```

`meshc` was not on PATH and `vendor/mesh/target/debug/meshc` did not
exist. The three new laws remain in the active root as unclassified
candidates. No actual checker-reported unsupported domain, verified law,
or compiled regression pass is claimed. Obtain the recorded-toolchain
checker output before classifying any new law under M17 (#41); if it
actually reports an unsupported domain, retain that exact reason and
source location with the law in `laws-pending/`. A missing compiler is
not an unsupported verdict. No SQL fixture, database connection or live
infrastructure access was attempted in this follow-up.

Run with the recorded Mesh compiler and disposable databases:

```sh
meshc test lib/registry
(cd lib/registry && meshc verify . --json)
MESHC_BIN=/path/to/meshc PG_BINDIR=/path/to/postgres/bin python3 -B lib/registry/tests/verify.py --allow-local-run
```

The last command builds the standalone native `tests/publish` driver.
It requires PostgreSQL and the digest-pinned ClickHouse 26.3.72.6 fixture;
it uses the explicit local Docker Unix socket, requires the exact image already cached, and never uses production credentials. It exercises the actual publish
function and checks durable state after each rejection:

- Every embedded test must pass Mesh, and the full typed projection
  (not just named expectations) must agree against real SQL for each
  supported test. The second failing Mesh test and a second SQL-only
  disagreement must be refused. Numeric strings, exact Int64 numeric
  expectations and signed zeros are included.
- Only the actual compiler's `unsupported_json_hole:` refusal is accepted
  for an independently validated text or object message JSON hole.
  Unavailable ClickHouse and unexpected failures otherwise refuse.
- The gate consumes pre-registered field identities, including the #43
  primary string actor/account and secondary typed assignments. It does
  not allocate or modify fields. Old live parser versions, retired
  references, exact source receipts, publication times, immutable pinned
  bundles, and positive bigint storage IDs survive additional publication,
  PII changes, and idempotent replay.
- Tenant-mismatched authority, stale versions, missing event-scoped fields
  and suppressed final membership insertion refuse. The last two require
  actual transaction rollback, including the global snapshot clock.
  Concurrent successful publications must yield a complete later bundle.

See `lib/registry/laws-pending/README.md` for the real pending M17
obligations and their compiled regression coverage. Fresh native test,
verifier, and integration output are required before this gate is qualified.
