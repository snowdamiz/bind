# Project authorization foundation

`Authorization.authorize(principal, action, project)` is the pure Section 13
permission-table decision for an already-resolved authorization context.

- `Principal` is the authenticated person's resolved membership in the target
  organization, or absence of such membership.
- `Project` describes access for that same principal in that organization's
  target project. In restricted mode, `Grant` is the applicable, already
  resolved nomination (direct or through a team); `NoGrant` means neither
  nominated the person.
- `Action` names a Section 13 operation after the service has classified it.
  The names for personal tokens and non-owner membership changes include the
  constraints in the corresponding rows. Owner-role changes have separate
  actions. This library does not issue tokens or mutate memberships.

All three inputs are server-side facts, not request-body types. The caller
must authenticate and resolve membership, project, and grant facts for the
same target before invoking the policy. This package does not resolve IDs,
team membership, multiple nominations, credential scope, or storage state.
For organization-level operations without a project, the organization-role
check uses `OrgAccess` after the target organization is resolved.

A true result is permission under the table only, not complete operation
admission. The last-owner invariant, token scope enforcement, step-up,
audit logging, route integration, and persistence remain separate requirements.
No API handler or session response is changed in this foundation.

Every named table action is checked against all four organization roles,
unrestricted access and each resolved restricted grant state. The tests also
check absence of membership. The table and tests do not qualify T10.5's
remaining route, team and token requirements or T1.5.4's routes and audit rows.
