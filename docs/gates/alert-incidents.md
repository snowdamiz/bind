# T8.3 / T8.2 incident storage foundation

**Local storage component PASS on the retained base (2026-12-05 UTC).**
The original gate returned exit 1 on ordinary project removal. The single
corrected successor gate returned exit 0. T8.3 acceptance and publication
remain held.

## Contract and scope

- Bind base: `363d9d8abfdc68cf9dd8b721d1eedc754762a9e4`, tree
  `a8ad92f3a6e64a54a32d00e9476c97a37481643f`.
- Recorded Mesh gitlink, local checkout and upstream tracking ref:
  `49be1d663c551694c16b42810f01e07805ee9c65`.
- Existing rule migration: `20261205031424_alert_rules` (landed #93).
- Candidate: [up](../../db/migrations/postgres/20261205061446_alert_incidents.up.sql)
  and [down](../../db/migrations/postgres/20261205061446_alert_incidents.down.sql).

[Section 12](../plan/12-alerts.md#incidents-group-firings-and-carry-acknowledgement)
defines incidents, their history and suppression schedules. The historical
`3f88de98884e5e4229cb23a56bf60b2e8d3c1ead` and
`67c1cdbd360de2f77cf055761a55ef6f74843110` migration copies establish the
same incident, instance, event and suppression shape. The canonical rule
identity is now the existing composite key of `alert_rule_versions`. The
candidate stores both the opening version and references to actual event
versions; acknowledgements need no evaluation version. A scoped event
foreign key also binds its rule identity to the incident.

Section 12 requires immutable rule versions and 13 months of incident
history; sections 13 and 14 require ordinary project removal and
customer-data purge. The landed rule schema cascades projects to rules
to versions. The held incident schema already cascades opening versions
to incidents and incidents to instances/events; suppression windows
cascade directly from the project. The successor changes only the
event-to-version foreign key to `ON DELETE NO ACTION DEFERRABLE INITIALLY
DEFERRED`. An ordinary project removal can finish the existing cascade
before the reference is checked at commit. A surviving versioned event
still must reference its exact project, rule and version. No new
version-delete cascade or version mutation path is introduced. The held
opening-version cascade is unchanged; independent version deletion is
not an ordinary operation under the immutable-version contract and is
not qualified here.

The project-wide rule fingerprint uses NULL for the instance part. Scoped
instance rows hold labels and firing facts. History holds recorded
transitions, values, acknowledgement actor and matched window identity
even after the window is removed. Suppression windows retain the
historical explicit `rule_ids` or `labels` matcher envelope, a required
silence end/reason or weekly ISO weekday, local time, duration in minutes
and time zone. No matching, calendar evaluation or authorization happens
in this storage. The historical separate test-incident store and
evaluator receipt table are not restored.

All four new tables use the landed forced project RLS expression with
no runtime grants. There are no new service functions, grants or role
decisions. The role boundary is the existing
[section 13 access table](../plan/13-product-surface.md#organizations-own-projects-and-one-table-decides-every-permission);
it remains unenforced by this storage-only component. There is no
notification queue or delivery history, no retention execution, no API
activation, and no evaluator state transition implementation.

## Actual disposable gate

The [fixture](../../db/tests/migrations/alert_incidents/verify.py) uses
the canonical migration runner and role bootstrap with PostgreSQL 17.11
(Homebrew), a private temporary Unix socket, no TCP, and C/C locale.
Only a synthetic organization, project, user and data are used. All
writes are ordinary storage operations with the scoped migration owner;
runtime role checks are catalog reads only.

One successor invocation, after reconstructing and authenticating the
original staged tree `703be2ba20e82c7e86253a5566d62b2ce12c1a99`.
The fixture changes exactly one catalog expectation to require
`DEFERRABLE INITIALLY DEFERRED`; all original ordinary assertions
and fixture operations are retained:

```sh
LC_ALL=C PG_BINDIR=/opt/homebrew/opt/postgresql@17/bin \
  gtimeout --signal=INT 300 python3 -B db/tests/migrations/alert_incidents/verify.py \
  --diagnostics-dir <owned-receipt>
```

| Actual stage | Result |
| --- | --- |
| Canonical upgrade | PASS: all 14 predecessor pairs, then candidate; prior rows/history preserved |
| Catalog | PASS: scoped primary/foreign keys, deferred event version FK, partial fingerprint uniqueness, forced canonical RLS, owner-only ACLs, seven runtime-role inventories |
| Lifecycle facts | PASS: opening version, later event version, grouped and per-instance fingerprints, instance list, exact values and timestamps, acknowledgement, resolution, reopening |
| Suppression facts | PASS: rule silence and label maintenance schedule; recorded match survives ordinary removal of silence |
| Upgrade replay | PASS: unchanged complete rows, schema, timestamps and migration history |
| Candidate down/reapply | PASS: exact predecessor schema/history/rows, restored empty incident tables |
| All down / clean all-up | PASS: all 15 reverse migrations restore empty schema; clean all-up matches upgraded schema and checksums |
| Clean lifecycle / replay | PASS: same ordinary fixture and unchanged history |
| Ordinary project removal | PASS: incident, instance, event, suppression and rule rows removed; organization and author preserved |
| Clean shutdown | PASS: fast shutdown and control data reports `shut down` |

The authenticated original terminal failure was:

```text
ERROR:  23503: update or delete on table "alert_rule_versions" violates foreign key constraint "incident_events_project_id_rule_id_rule_version_fkey" on table "incident_events"
DETAIL:  Key is still referenced from table "incident_events".
```

The original event-to-version reference was immediate; PostgreSQL
encountered a still-referencing event during the existing project
cascade. The original invocation returned **1**, without retry.
The original evidence is unchanged:

`~/.local/state/t3-pstack/review-receipts/bind-t83-storage-363d9d8a.wonSlBEO/`.

- Original `VERDICT.md` SHA-256:
  `070586db2405f7f7422642a4b56d9a4314f20da1e4b0220429c5bd6496dd2c4b`.
- Original `MANIFEST.sha256` SHA-256:
  `1ff8d76dd88d7f064c72e1602e3885619dd3d9bd045dbe6f924a2e65998096e1`.
- Original `fixture.log` SHA-256:
  `ea761e5b153eb9bf399b6c231074a69254cc71daa86c202cc97730d045e8981a`.

The corrected successor invocation returned **0**. The last measured
owned scratch was 51,500 KiB after clean shutdown; the owned temporary
cluster path was removed and free disk reserve remained above 12 GiB.
No independent version deletion, security-negative or cross-tenant
operations were tested.

Raw successor evidence:
`~/.local/state/t3-pstack/review-receipts/bind-t83-fk-ordering-363d9d8a.fsBo6AHz/`.

- `fixture.log` SHA-256:
  `6d28421e3f3a9e47c028ca2339782ddb1001f1ab027bedc92037c5a92f0d09d2`.
- `postgres.log` SHA-256:
  `15eb0e8eb6a89e312b1960aaef8f03b2129fb6a9cdc2436d80bc360deec62cad`.
- `fixture-inputs.sha256` SHA-256:
  `95d31de57f947069eff81162b9a59b85430bf2c132deba582390f836d1923aa7`.

Existing tracked source and all 97 active law declarations remain
unchanged. Law execution was not attempted. No new pure Mesh logic was
added.

## Remaining holds

T8.3 is not complete: its named check demands that actual evaluation
records silenced state while sending no notification, with state and
durable Jobs effects in the same transaction. T8.2 evaluator and laws,
T8.1 authorized rule save, routes, retention and hosted qualification
remain separate. A fixture-supplied match or state is not evidence of
actual matching or policy. Publication remains held pending current-base recomposition if needed,
fresh independent current-base review, hosted qualification and queue
capacity. The successor intentionally retains the exact original base.
