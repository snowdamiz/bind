# T8.1 alert-rule storage foundation

**Local storage component PASS (2026-12-05 UTC).** The rule API and semantic
save validation remain open. This gate does not authorize runtime access,
rule evaluation, or notifications.

## Source and contract

- Guard: `7e12d30c18ee39232e7bfcf4d37d3b3c43421ae4a25aec24139f03fdd5d3777a`.
- Bind parent: `e7463fdf42237d8405521002a54f4053dc6c1129`, tree
  `2f6a53c5952612ebf0f35e62bb3288958cb661b6` (landed #92).
- Recorded and live Mesh main: `49be1d663c551694c16b42810f01e07805ee9c65`.
- New migration: [up](../../db/migrations/postgres/20261205031424_alert_rules.up.sql)
  and [down](../../db/migrations/postgres/20261205031424_alert_rules.down.sql).
  The UTC timestamp follows all 13 prior PostgreSQL pairs.

[Section 12](../plan/12-alerts.md#a-rule-is-data-built-on-the-query-ir)
defines a rule as canonical JSON, with each edit creating an immutable
version. [Section 7](../plan/07-dashboard-primitives.md#versioning)
defines the related revision and validation contract. The storage follows
the project identity and forced RLS policy used by the landed dashboard
migration and required by [section 14](../plan/14-privacy-security-compliance.md#tenant-isolation-at-each-layer).

| Table | Identity | Stored data |
| --- | --- | --- |
| `alert_rules` | Project bigint, rule ID | Current positive version |
| `alert_rule_versions` | Project bigint, rule ID, positive version | Full JSON spec and validation/cost envelope, optional user UUID, creation time |

The historical `cf3c776c` and `2cb875cf` migration copies have identical
alert-table shapes. The foundation retains their composite identity,
eight-type and version-1 JSON envelope, execution-result vocabulary,
deferred composite head foreign key, and cascade from the project.
The spec retains ownership and provenance as JSON; the actor UUID can be
absent for a non-user author. Validation JSON is carried as data: a value
of `measured` or `not_applicable` is not proof that a validator ran.

The owner-only `alert_append_rule_version` operation uses caller rights
and the existing transaction project-scope setting. It creates version
one for a new identity, locks an existing head when editing, compares the
expected version, then appends and advances the head in the same
transaction. The historical storage outcomes are the version as text,
`alert_head_conflict`, and `alert_not_found`. Reverting a spec is another
append. The operation never rewrites a past version. The migration owner
remains trusted; these are not restrictions on arbitrary owner DDL or DML.

The old security-definer writer depended on authorization and save-basis
functions absent from this parent. It is not restored. The new migration
adds no service grants, role decisions, save authorization, audit writer,
rule limit enforcement, quota protection, or tombstone behavior. Logical
rule deletion and authorized authorship remain integration work. Both
tables enable and force RLS with the canonical project scope expression.
No existing or default privileges change.

## Actual component check

The [fixture](../../db/tests/migrations/alert_rules/verify.py) uses the
existing disposable cluster helper, actual role bootstrap and migration
runner. The pinned PostgreSQL 18.7 image was not present locally. The
permitted fallback was installed PostgreSQL 17.11 (Homebrew), using a
private Unix socket, no TCP, and C/C locale. All rows and cost values
were synthetic. The first spec is the exact canonical threshold JSON in
section 12; the other seven rule types are stored as data, not semantically
validated.

One bounded invocation:

```sh
LC_ALL=C PG_BINDIR=/opt/homebrew/opt/postgresql@17/bin \
  gtimeout --signal=INT 300 python3 -B db/tests/migrations/alert_rules/verify.py \
  --diagnostics-dir <owned-receipt>
```

| Check | Observed result |
| --- | --- |
| Canonical upgrade | PASS, all 13 prior pairs then the new pair, exact previous history and account/project rows preserved |
| Storage round trip | PASS, all eight types, full JSON spec, fixture validation/cost and actor through each current head |
| Version history | PASS, duplicate create and missing/stale edit outcomes, current edit, caller rollback, concurrent edits and revert via a third version |
| Catalog | PASS, composite keys, checks, column types, forced scoped RLS, owner-only table/function ACLs, invoker function and seven runtime role inventories |
| Replay | PASS, exact rows, schema, checksums and application times retained |
| Candidate reversal and reapply | PASS, exact prior schema/history/rows restored; reapply restores empty alert tables |
| Full reversal and clean apply | PASS, all 14 pairs reversed, empty schema matched, clean application matches upgraded schema and checksum pairs |
| Ordinary project deletion | PASS, both alert relations cascade; organization and author remain |
| Clean replay | PASS, unchanged history/schema and empty alert tables after deletion |
| Dedicated hosted or independent qualification | NOT RUN |

The fixture's actual numeric exit is **0**, captured by Bash. PostgreSQL
logged startup, its private socket, ready status, immediate shutdown
request and completed shutdown. Owned cluster sizes were 49,660 and
50,964 KiB. Temporary cluster files were removed; the disk reserve stayed
above 12 GiB. No repeat invocation was made.

Raw receipt:
`~/.local/state/t3-pstack/review-receipts/bind-t81-storage-guard7e12d30c.LmerKe/`.

- `fixture.log` SHA-256:
  `a59e8440914eac92131f91337f85e409c5765a6f889d4f4a4d85d2b8b4b060f7`
- `postgres.log` SHA-256:
  `e99c33b11bc1b8352951b7f1a6d25ec8898c32999124e133062222b74062cd16`
- `fixture-inputs.sha256` SHA-256:
  `cd2f034e5167f4567654c889ccd93f12a8f0fff6732c34ad0a0e000513fd0965`

No prior migration, Mesh source, or law source changed, including the 97
active declarations reported on the parent. No new Mesh decision logic
was added; no law execution or preservation result is claimed here. No CI
workflow changed. The generic migration workflow covers the canonical SQL
prefix; the dedicated component evidence is local.

## Remaining holds

T8.1's named check requires every rule type to validate through the
actual authorized save path. Current main contains the logs v0 compiler,
not the alert query and save pipeline. Shape, references, compilation,
execution under alert limits, measured cost, backtest, save-basis and
route authorization remain unqualified. This foundation does not
implement them, and T8.1 remains unchecked.
