# T3.1.6 terminal GitHub installation uninstall

The trusted lifecycle worker supplies the exact installation ID after verifying current terminal uninstall authority. A webhook payload, webhook ordering, or ambiguous loss of access cannot establish that authority. Suspension keeps repository proofs and code data and blocks branch admission until the installation resumes. [Lifecycle plan](../plan/11-github-app.md#lifecycle-events-stop-work-and-delete-code-derived-data) · [Installation authority](github-installation-authority.md)

## Worker integration

Add `bind-github-uninstall` as a path dependency and import `GithubUninstall`. Use a `bind_worker` pool.

| Mesh call | Contract |
| --- | --- |
| `record_verified_terminal_uninstall(pool, installation)` | `UninstallRecorded` means the terminal observation and repository-scoped database cleanup committed together. Repeat the same installation ID after a rollback or lost response. `UninstallLegacyRevoked` means it was revoked before the new ledger captured its links. An unknown positive installation ID can receive an empty terminal receipt. `UninstallInvalid` covers invalid IDs. |
| `uninstall_checkout_targets(pool, installation)` | Lists the captured installation, organization, project and repository tuples and their completion flags. The targets survive proof cascade and project deletion. Enumerate again after retries or an uncertain response. |
| `remove_uninstall_checkout(pool, target, remove_owned)` | Claims the exact pending target in a writable transaction and invokes the supplied callback while the row is locked. Complete only after every checkout copy owned by the tuple is deleted or its absence is verified. The callback must be bounded and idempotent. Its error rolls the claim back. `CheckoutRemoved`, `CheckoutAlreadyRemoved` and `CheckoutTargetMissing` distinguish a committed effect, a replay, and an unknown tuple. |

The SQL equivalents are `github_record_verified_uninstall`, `github_uninstall_checkout_targets`, and `github_lock_uninstall_checkout` with `github_finish_uninstall_checkout`. Run lock, effect, and acknowledgement on one transaction and use READ COMMITTED. An acknowledgement from a different transaction fails. The existing `github_observe_installation(installation, 'revoked')` entry point performs the same database effects. [Mesh adapter](../../services/worker/github_uninstall/github_uninstall.mpl) · [Migration](../../db/migrations/postgres/20261127170000_github_installation_uninstall.up.sql)

## Database effects and ownership

Under the existing installation lock, revocation records the exact live project/repository links before their proofs cascade. It retires their exact release keys as tombstones, detaches the service mappings while retaining the globs, and deletes the scoped repository anchors. The cascade removes CallSites, file indexes, snapshots, chat code indexes, drift report facts and cursors, staged specs and closures, and app profiles and source evidence. It also removes the optional index blob facts and parse ledger when their schema is installed. A committed revocation closes the old installation's branch admission and removes the repository anchor used by the code stores. A replacement installation can link after commit. Replaying the old receipt leaves its index alone.

A database error rolls back both the revocation and the purge. Retry the verified operation on the same installation ID. The down migration restores the previous schema and drops the checkout ledger. It cannot recover data deleted by a committed uninstall.

These effects preserve other tenant and repository scopes, including overlapping numeric repository IDs. Templates, published ParserSpecs and their evidence, event types, dashboards, and logs remain project-owned. The following stores have narrower deletion authority or need additional provenance.

- The current checkout cache uses `<repo_id>/<sha>` on each worker and has no installation, organization, or project ownership record. The target authorizes cleanup only for storage independently proven to belong to its full tuple. Native removal, host coverage and a scoped checkout layout are integration work. The fixture calls a fake removal function and leaves the shared cache untouched. [Checkout cache layout](../../services/worker/repo_maintenance/README.md)
- `dashboard_suggestions` and their suppressions are project/run scoped. Their patch, reason and candidate keys carry no installation/repository provenance. Rewrite suggestions from §11 have no dedicated durable store in this checkout. The drift report store holds scoped structural facts and has no separate raw excerpt store. [Dashboard suggestions](dashboard-suggestions.md) · [Drift report store](drift-report-store.md)
- `deploys` retains project/service/release history, including first observations from logs. Its optional code metadata lacks an authoritative numeric repository and installation key. `loader_hosted_release_authority` carries project/service/release parser-version pins without repository ownership. Both stores remain intact. [Deploy observations](deploy-release-observation.md)
- Previously removed links and pre-migration revocations have no recoverable installation-to-repository proof here. Their unscoped data is outside this cleanup receipt.

Queued GitHub attempts must recheck the installation before accessing code and keep that authority through publication. Queue-row cancellation and lifecycle dispatch are separate integration. Generic `index.extract` and `index.resolve` jobs carry a project, repository, and commit. They lose their repository row at revocation. After a replacement link recreates the row, those jobs need a separate installation check to distinguish work queued before the uninstall. The sibling target-authority slice owns the `repo.sync` lookup and fence.

## Native gate

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin python3 -B services/worker/github_uninstall/tests/verify.py
```

The fixture passed with PostgreSQL 17.11 and Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`. It covers dedicated database roles, terminal versus suspended behavior, duplicate and rolled-back receipts, competing link and release writes, overlapping tenant repository IDs, replacement link fencing, stale checkout acknowledgement, concurrent claim and retry, retained project rows, and migration replay and rollback. The installation-authority and CallSite migration gates also passed on PostgreSQL 17.11. [Fixture](../../services/worker/github_uninstall/tests/verify.py)
