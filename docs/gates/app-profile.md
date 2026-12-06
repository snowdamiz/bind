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

## Prospective 18-pair local storage qualification (2026-12-06 UTC)

**PASS, prospective storage component only.** The earlier observations
above remain historical: the author fixture returned 0 for 14→15 pairs.
The first independent wrapper returned 1 during disk-accounting
bookkeeping, leaving that child exit unknown despite its terminal marker
and server shutdown. A separate independent numeric recovery returned
0 (child, capture and monitor) on the unchanged 14→15-pair source. The
failed wrapper observation is not replaced by either later result.
The independent recovery receipt is
`bind-t62-numeric-recovery.UYQsw6c8` (report SHA-256
`63815a2683f20d332768cab6d6b8262a0e04a4ba80028a6f4b1c47c91962bc7f`).

The private normal merge `f591cd143d35789cf77c30adcade68ea18729fdf`
has ordered parents `b30d7f4bfc86d16f0a5d5afa3ddb5d60f7efe109`
(prior app-profile storage) and `bc4d2431697aacb4167843ead87f1b27fad26d75`
(prospective T3.1.4 receipt storage). The latter is not actual main.
The recorded Mesh pin is `af2c65e226fd8f557c5949c48a79224948703bcc`.
Both app-profile SQL files are byte-identical to the prior reviewed pair.
The fixture changes only four chronology counts or labels.

The current reproduction uses the command above with PostgreSQL 17.11
and a private physical TMPDIR, and expects 17 prior pairs, 18 after
upgrade, and 18 reversed and cleanly reapplied pairs. On 2026-12-06
one actual ordinary synthetic fixture ran against that exact
prospective prefix, with an isolated Unix socket, no TCP listener,
and C/C locale. The numeric child, monitor and wrapper exits were
**0/0/0**. No retry or security-negative operation ran.

- The 17-pair history and base rows survived upgrade; the 18-pair
  schema, checksums and ordinary closed profile output matched.
- Both upgrade and clean paths retained the prior catalog and output
  checks, including nine app kinds, five business models, replacement
  at the same key and the 80-word summary boundary.
- No-op replay, candidate reversal and empty reapply, complete reversal
  and clean application, ordinary project cascade and survivor replay
  all passed. All 48 logged assertion identities match the independent
  prior run, except the expected 15→18 reversal label; the two history
  values changed as expected.
- PostgreSQL logged readiness and completed immediate shutdown. The
  monitor observed 39 owned cluster samples, scratch removal, peak
  cluster-plus-receipt allocation of 53,297,152 bytes, and minimum
  available space of 101,788,913,664 bytes, within the 1 GiB cap and
  12 GiB floor.

Raw receipt:
`~/.local/state/t3-pstack/review-receipts/bind-t62-prospective-t314.TInUnQks/`.

- `ordinary-pg17.stdout` SHA-256:
  `39030332e97dba73574697569d0b8d05b3050dda475bd00ec495d3cfc76b3c01`
- `ordinary-pg17.stderr` SHA-256:
  `b72962a51e1e1e3605d379e7349cca68936ef444cf632f23631c6de397ef55aa`
- `postgres.log` SHA-256:
  `d75a575c1a3d354de33e5ba6d7b34b57196a0235ff80de622d7d4b3b64f3a411`
- `fixture-inputs.sha256` SHA-256:
  `57a0d99bf0e1b555e0832cc22a0234da612529d85106caf72fdeea98a1bb50aa`

This is new local author evidence for the exact unpublished source,
not transferred qualification or an integration claim. Actual-current
source qualification, fresh independent review, hosted checks and the
remaining T6.2 worker, model, source-change and demo acceptance are open.
No law or CI test ran, no task was checked off, and no publication
occurred.
