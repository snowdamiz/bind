# Call-site index migration gate

[T3.4.1](../plan/21-task-breakdown.md#e34-indexer-section-4) adds the call-site index, commit manifests, service mappings, and exact release mappings. The paired migration is [`20261126234527_callsite_index`](../../db/migrations/postgres/20261126234527_callsite_index.up.sql).

## Run the gate

```sh
python3 db/tests/migrations/callsite_index/verify.py
```

The gate starts a disposable PostgreSQL cluster. It uses the binaries from `pg_config --bindir` or `PG_BINDIR`. It applies the earlier migrations with `scripts/migrate`, seeds existing project and registry data, and exercises the migration through the existing database roles.

## Repository and file identity

`project_repositories` stores the project ID and numeric GitHub repository ID. The GitHub App flow owns link admission. Before inserting a link, that flow must verify the installation owner against `projects.org_id` and verify the connecting user's reach to the selected repository. The existing GitHub login identities cover sign-in. The App flow can add its installation and reach records around the project link when it implements [§11](../plan/11-github-app.md#installation-binds-one-github-account-to-one-organization). The migration stores only the two link IDs and reserves link creation for `bind_migrator` until the App admission path exists.

`bind_worker` records a complete file through `record_repo_file_index`. The key is `(project_id, repo_id, path, blob_sha, resolve_hash)`. The resolve hash must cover the extractor version as well as the cross-file inputs in [§4](../plan/04-code-analysis.md#postgres-stores-rows-per-file-content-not-per-commit). A retry returns the first committed file index for that key. The call-site payload stores source spans, logger and pattern fields, and exact UInt64 values. The file index supplies the path, language, and extractor version. Read the UInt64 values as decimal text in clients that use signed 64-bit integers or floating-point JSON numbers.

`repo_snapshots` stores one packed array of file-index IDs per repository, commit, and extractor version. A manifest accepts one file index per path, all in the same project, repository, and extractor version. Two commits can reference the same file index and call sites. Re-extraction can publish a new manifest for a new extractor version.

## Service and release authority

Service IDs compare exactly within a project. Service rows store repository-relative include and exclude globs for a linked repository. The same file can be in scope for several services. The service mapping supplies this scope when building the call-site routes.

| Exact key `(project_id, service_id, release)` | Call-site resolution contract |
| --- | --- |
| No row | Eligible for the pinned default-branch manifest. |
| Repository and commit recorded | Use that exact commit. If the manifest is missing, schedule indexing and keep the call-site lookup unresolved. |
| Repository and commit both null | The exact release is stale. Keep call-site lookup unresolved. |

To remap a service or unlink its repository, `bind_worker` clears both fields on the affected exact release rows in the same transaction before changing the service mapping. The stale rows retain the exact keys. The foreign keys reject a remap while an exact release still points to the previous mapping. A repository unlink removes its manifests, file indexes, and call sites.

The project-scoped worker is the index reader and writer. The API can read project links and manage service globs. A future loader publication path needs to pin the service mapping, release state, default-branch commit, and selected manifest alongside the registry version used for matching. It must keep an exact pending or stale release distinct from an absent key. Raw index access stays with the worker. The [current matcher](../../lib/registry/matcher_actor/README.md) still awaits that publication path.

## Verification

PostgreSQL 17.11 and 18.7 passed on November 26, 2026. The gate checked concurrent file replay, payload reuse across commits, full-range UInt64 values, immutable manifests, exact service and release keys in two tenants, stale release transitions, and concurrent unlink.

The down migration removes the new index data. The gate compared the complete schema with the pre-migration dump, checked the existing project and registry rows, and verified a fresh write after reapply.
