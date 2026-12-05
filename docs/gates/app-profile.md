# T6.2 app profile storage foundation

**Local storage component PASS (2026-12-05 UTC).** This evidence covers
only the persisted output of the app profile job. T6.2 remains open.

## Source and contract

- Bind parent: `95f9178a7c3c67a8f0ffe9368dfe6a448487ac4a`, tree
  `76a862069395a123997eb1f0f6b108ec6b67eb23`.
- Mesh gitlink and local checkout: `a0976a77994457891b9fbe28bec1944a43669b46`.
- New pair: [up](../../db/migrations/postgres/20261205112732_app_profiles.up.sql)
  and [down](../../db/migrations/postgres/20261205112732_app_profiles.down.sql).
  Its UTC timestamp follows all 14 existing PostgreSQL pairs.

[Section 8](../plan/08-dashboard-agent.md#inputs) defines one app profile
per connected repository, replaced when the README or package manifest
hash changes. The profile's summary reaches the model only and is not
shown as a customer fact. [Section 14](../plan/14-privacy-security-compliance.md#tenant-isolation-at-each-layer)
requires forced project RLS and separates the guarded model call from
stored data.

The canonical `project_repositories` relation has the composite key
`(project_id, repo_id)` and already cascades from `projects`. The new
`app_profiles` table references that key with cascading deletion. It
stores only that identity, a lowercase SHA-256 hex digest, the closed
four-field JSON output, and `updated_at` (a timestamp with time zone,
defaulting to the current clock time).

The output check requires the documented nine app kinds and five business
models, a string summary of at most 80 whitespace-delimited words, and
an array of strings for primary entities. It does not impose additional
entity spelling, uniqueness or cardinality rules. The old migration at
`b623fb86` is a reference for the output identity and representation,
not for the old evidence table or permissions. No README, repository
contents, prompts, evidence, source cursor, or claim state is stored.

The table uses the canonical forced project RLS expression. The SQL
validator uses caller rights; the migration adds no service grants and
changes no existing or default privileges. Storage does not establish
authorization, source freshness, or that any model call occurred.
A later authorized writer must compute the digest and provide the new
output and timestamp when replacing the row.

## Actual component check

The [dedicated fixture](../../db/tests/migrations/app_profiles/verify.py)
uses the existing disposable cluster helper, canonical role bootstrap
and real PostgreSQL migration driver. The local server was PostgreSQL
17.11 (Homebrew), a version permitted by
[section 17](../plan/17-testing-evaluation.md). The private Unix socket,
no TCP listener, and C/C database locale were checked directly.
All rows were synthetic. Only ordinary positive data operations were
executed; ACLs and RLS were inspected through the catalogs.

Command:

```sh
LC_ALL=C PG_BINDIR=/opt/homebrew/opt/postgresql@17/bin TMPDIR=<owned-scratch> \
  python3 -B db/tests/migrations/app_profiles/verify.py \
  --diagnostics-dir <owned-receipt>
```

| Check | Observed result |
| --- | --- |
| Canonical upgrade | PASS: 14 prior pairs and one new pair; exact prior history and existing organization, project and repository rows preserved |
| Output round trip | PASS: exact JSON and SHA-256 for nine kinds, five business models, separate repositories, and an ordinary independent project with the same repository ID |
| Replacement | PASS: source digest, closed profile and timestamp replaced at the same key, with the 80-word summary boundary; remaining rows unchanged |
| Catalog | PASS: five required columns, keys and checks, repository and project cascade, forced RLS, owner-only ACLs, invoker validator and seven runtime-role ACL inventories |
| Replay | PASS: exact rows, schema, checksums and application times retained |
| Candidate reversal and reapply | PASS: exact prior schema, history and rows restored; reapply starts with an empty output table |
| Complete reversal and clean apply | PASS: all 15 pairs reversed, empty schema matched, clean application matched upgrade schema and checksum pairs |
| Ordinary project deletion | PASS: profile and repository rows cascade; organization, other project and its profile remain |
| Clean replay after deletion | PASS: unchanged schema, migration history and surviving data |
| Independent review, hosted qualification and T6.2 named check | NOT RUN |

The fixture's actual numeric subprocess exit was **0**, captured by
Python. PostgreSQL logged startup, readiness on the private socket and
completed shutdown. Observed owned cluster storage was 49,620 and
51,044 KiB; the scratch directory was removed. Available disk remained
above the 12 GiB reserve. There was one fixture invocation and no retry.

Raw receipt:
`~/.local/state/t3-pstack/review-receipts/bind-t62-app-profiles-private.ro82v7i4/`.

- `fixture.log` SHA-256:
  `556ac0c93c11c5bb7387f483cc9328552e9fdd21be1092e63d78fe45da294524`
- `postgres.log` SHA-256:
  `58af46102b8e7b89e50372ce4c3c4fe79a644a25f34e41e11419e155283ea206`
- `fixture-inputs.sha256` SHA-256:
  `a1d25390f8a31bf3a43bf455d3cbeb9f38066888f8e7b7540523a34f661c8316`
- `fixture-exit.json` SHA-256:
  `7a0e3e9bfd6693ca53337ab2c533a1805e766568553ecd741da05133f9f99d2b`

No existing migration, Mesh source, law or policy source, CI workflow,
or task checklist changed. No compiler or law gate ran, and no law
execution result is claimed.

## Remaining integration

T6.2 still needs a qualified guarded fast-tier client, the repository
indexing/connect trigger and source-change detection, an authorized
durable worker integration, and the named demo check that the generated
profile describes the app and its main entities. Runtime permissions,
model processing and source handling are outside this storage component.
