# Project deletion requests

`POST /v1/orgs/:org_id/projects/:project_id/deletion-requests` accepts a JSON object containing a single `request_id` UUID. It requires an organization owner, a sign-in within ten minutes, and the normal browser origin and CSRF checks. A successful response is HTTP 202 with the committed request ID, the deletion epoch as a decimal string, and `status: "accepted"`. Requests with different IDs for the same project return the first project tombstone's receipt. A request ID already used for a different deletion returns HTTP 409.

The transaction commits the project tombstone, the loader's deleted flag, and a chained audit entry together. The new journal epoch invalidates existing query cache entries. After commit, the gateway's key refresh omits the deleted project's keys. Cached keys can persist until the next refresh. The down migration refuses to remove the gateway gate while project tombstones exist.

HTTP 202 confirms journal admission. The worker still needs to run both physical deletion passes, purge stored data, and record completion.

## Verification

```sh
MESHC=.build/toolchain/bin/meshc python3 -B services/api/tests/verify_project_deletion.py
```

The fixture starts the assembled API and applies the full migration chain on disposable PostgreSQL 17.11. It exercises session authentication, owner and step-up denial, cross-tenant requests, JSON and CSRF validation, a commit-time audit failure, and eight concurrent requests. It checks one journal entry and one audit entry, project-scoped dashboard and gateway behavior, and migration rollback and reapply before deletion. It also verifies that the down migration preserves the gateway gate once a project is tombstoned. [Fixture](../../services/api/tests/verify_project_deletion.py)
