# T10.5 team and project nomination storage

**Local storage behavior PASS (2026-12-05 UTC).** This result covers the
storage dependency of T10.5 and T1.5.4. Neither task is complete. No routes,
token handling, effective-grant resolution, or environment creation action
changed.

## Source and contract

- Guard: `cea9a725e1d1cee71a889fdaca22208ac06e727d13b60eaa6c798fc0775a2194`.
- Bind parent: `955695d114374b168e6c101e38cf47170ad3cf9d`, tree
  `d37da7ee72327d21f053f4bf9c0d7586cf0228f7`.
- Mesh gitlink: `49be1d663c551694c16b42810f01e07805ee9c65`.
- Prior T1.5.4 HOLD receipt: `bind-t154-guard824a5651.VSl8j0/HOLD.md`
  under `~/.local/state/t3-pstack/review-receipts/`. Its SHA-256, manifest,
  and dependency preflight log match the requested hashes.
- New pair: [up](../../db/migrations/postgres/20261205014424_team_project_nominations.up.sql)
  and [down](../../db/migrations/postgres/20261205014424_team_project_nominations.down.sql).
  The UTC timestamp follows all 12 existing PostgreSQL pairs.

[Section 13](../plan/13-product-surface.md#organizations-own-projects-and-one-table-decides-every-permission)
defines teams as named sets of organization members. A restricted project
receives direct or team nominations with the role member or viewer.
[Section 14](../plan/14-privacy-security-compliance.md) requires forced
tenant RLS. The landed [authorization contract](../../lib/projects/authorization/README.md)
expects a resolved same-organization context and leaves multiple-nomination
resolution to its caller.

| Table | Identity | Parent relations |
| --- | --- | --- |
| `teams` | Organization UUID, team UUID | Organization |
| `team_members` | Organization UUID, team UUID, user UUID | Team, membership |
| `project_member_nominations` | Organization UUID, project bigint, user UUID | Project, membership |
| `project_team_nominations` | Organization UUID, project bigint, team UUID | Project, team |

A new unique constraint on `projects (org_id, id)` supports both project
foreign keys. The new tables use composite foreign keys with the same
organization key and cascading deletion. Indexes support deletion through
membership and team references. Team names must be nonblank. Names do not
define team identity.

The tables retain each raw nomination separately. The stored role is not
an effective role. For example, a member can have a direct viewer nomination
and belong to teams nominated with different roles. No precedence rule is
encoded. The existing membership role and `projects.access` remain the
canonical inputs. Changing either value does not rewrite raw nominations
at the storage layer. No implicit grant is created for any project or member.

All four tables enable and force RLS using the existing organization scope
expression. As with the existing organization and membership tables, the
migration owner owns the tables and the migration adds no runtime grants.
It changes no default privileges, security-definer functions, or existing
migration files. Service integration and its required privileges remain
separate work. No new Mesh decision function, policy, or law is introduced.
All existing tracked policy and law source remains unchanged, including
the 97 active declarations reported for the parent. The fixture does not
rerun the Mesh compiler, laws, or preservation gate.

## Actual fixture

The [component fixture](../../db/tests/migrations/team_project_nominations/verify.py)
uses the existing disposable cluster helper, canonical role bootstrap,
and real migration runner. The pinned PostgreSQL 18.7 image was not
present locally. The installed PostgreSQL 17.11 is an allowed version in
[section 17](../plan/17-testing-evaluation.md).

Command:

```sh
LC_ALL=C PG_BINDIR=/opt/homebrew/opt/postgresql@17/bin TMPDIR=<owned-scratch> \
  python3 -B db/tests/migrations/team_project_nominations/verify.py \
  --diagnostics-dir <owned-receipt>
```

The one invocation used a private Unix socket, disabled TCP listening,
and C/C database locale. The fixture used only synthetic rows.

| Check | Observed result |
| --- | --- |
| Canonical upgrade | PASS, all 12 prior pairs plus new pair, prior account and project rows preserved |
| Direct and team association | PASS, multiple raw roles read separately, including a nomination above current membership role |
| Catalog | PASS, identity and foreign keys, role checks, required columns, forced RLS, same scope expression, owner-only ACL and seven service-role ACL inventories |
| Canonical replay | PASS, rows, schema, migration hashes and recorded application times unchanged |
| Candidate down and reapply | PASS, exact prior schema and history restored, existing account and project rows preserved, new tables empty on reapply |
| Full reverse and clean apply | PASS, all 13 pairs reversed, empty schema matched, full reapply matched upgraded schema and hashes |
| Ordinary lifecycle | PASS, role and access changes, team departure, membership, user, team, project and organization deletion |
| Clean replay after lifecycle | PASS, surviving ordinary rows and migration history preserved |
| Independent review and hosted qualification | NOT RUN |

The fixture printed its terminal storage PASS and PostgreSQL logged its
shutdown. The outer zsh command failed after execution when it tried to
assign the read-only `status` variable. The Python process's numeric exit
code was not captured. The raw output has no traceback and contains every
named assertion result. The cluster and empty outer scratch directory were
removed, and no rerun was attempted. Observed cluster sizes were 49,564
and 50,948 KiB. The disk reserve stayed above 12 GiB.

Raw receipt: `~/.local/state/t3-pstack/review-receipts/bind-t105-storage-guardcea9a725.yNQ7gv/`.

- `component.log` SHA-256:
  `369a44f3c32db3843631e162ac568b2036eb1f3b235498c05adbe4815b6cdc2a`
- `postgres.log` SHA-256:
  `42842ebbb95b5170ef23ffe3cc72c8f2569f14519f0b5e5c91af01b355609751`

The receipt also records source identities, track ownership, and the final
reference check. No CI workflow changed. The existing generic migration
workflow still replays the canonical SQL. The dedicated fixture records
local component evidence, not hosted qualification.

## Remaining holds

T10.5 requires authorized resolution of competing nominations, service and
route integration, token handling, audit and role-route checks, including
the last-owner invariant. T1.5.4 also requires an explicitly canonical
environment creation action and complete route and audit-row qualification.
The storage gate does not satisfy those requirements. Neither checklist
entry changes.
