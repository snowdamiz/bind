# T3.4.1 — call-site index schema recovery

**Focused PostgreSQL migration gate PASS (2026-12-01).** This receipt covers
the index storage migration and its database contracts, not repository
connection or the index Jobs pipeline.

## Original migration identity

The integrated checkpoint `6459afa605a0cd822415079fd8a4e872e797e668`
contains one reversible migration pair for all four requested tables
(`callsites`, `repo_snapshots`, `services`, `releases`) and their
supporting `project_repositories` and `repo_file_indexes` tables.
The pair originated in `0cc6d5a5f564fbe55136e70233150f1ce61038c2`
and was integrated as `c980ffd66531e6d18e71263ea860ec561b1d3ea8`.

`cmp` against both the original commit and the integrated checkpoint
verified the exact bytes. The SHA-256 digests are:

| Migration | SHA-256 |
| --- | --- |
| [20261126234527_callsite_index.up.sql](../../db/migrations/postgres/20261126234527_callsite_index.up.sql) | `b70b1705ef0bc6f18c9e0a3ebb7723171afe4cef8131d7c89de71e3642340d0b` |
| [20261126234527_callsite_index.down.sql](../../db/migrations/postgres/20261126234527_callsite_index.down.sql) | `28f458026127072735e5eaaa0d5c75f4ec41884782a62765eb8a6d18654636bc` |

The recovery leaves the canonical tenant and registry migrations (#8 and
#51) intact. The pair references the existing project identity and uses
the existing project-scope convention. It neither redefines the tenant
or registry schema nor introduces a new migration runner.

## Storage and authority contract

- The GitHub App admission flow owns the decision to link a repository to
  a project. The initial schema reserves link creation for the migrator
  pending that flow; routine API and worker roles cannot insert project
  links.
- The project-scoped worker records a complete file, including files with
  no call sites, through `record_repo_file_index`. The key is
  `(project_id, repo_id, path, blob_sha, resolve_hash)`. The resolve hash
  must include the extractor version and cross-file resolution inputs.
  Retrying the same key returns the existing file index. The stored
  call-site ID and skeleton hash support the full UInt64 range.
- A manifest keyed by project, repository, commit and extractor version
  contains one packed array of file-index IDs, allowing commits to reuse
  previously resolved files. Every referenced file must be from that
  repository, project and extractor version, with at most one index per
  path. The file and manifest identities are immutable while linked.
- Service IDs are exact, case-sensitive keys within a project; include
  and exclude globs are repository-relative. Scoped foreign keys protect
  both service and release references. The migration grants the worker
  index access, and grants the API access to project links and service
  mappings, not raw call sites.
- All six tables enforce forced project RLS. The runtime must establish
  the authorized project scope in its transaction. Deployment must
  provision separate non-owner, NOBYPASSRLS runtime roles before applying
  the migration, because the historical grants are conditional on role
  existence.

The following release states must remain distinct in later resolution:

| Exact key `(project_id, service_id, release)` | Resolution contract |
| --- | --- |
| No row | Eligible for the pinned default-branch manifest. |
| Repository and commit recorded | Use that exact commit. If its manifest is missing, keep the lookup unresolved and schedule indexing. |
| Repository and commit both null | Stale exact release; keep the lookup unresolved. |

Before remapping a service or unlinking a repository, the worker must
retire affected releases in the same transaction by clearing both
repository and commit. The exact key remains reserved. Unlink cascades
to the repository's manifests, file indexes and call sites.

## Reproduce the focused gate

```sh
python3 -B db/tests/migrations/indexing/verify.py
```

The [fixture](../../db/tests/migrations/indexing/verify.py) retains
the assertions from the historical
`db/tests/migrations/callsite_index/verify.py` at the integrated
checkpoint. It replaces the dependency on the unrecovered loader test
harness with an inline PostgreSQL helper, switches from loopback TCP to
a private Unix socket, and adds explicit migration hash and unchanged
history assertions.

Run as a non-root user with Python 3 and existing PostgreSQL binaries
(`PG_BINDIR` or `pg_config --bindir`). The fixture starts and removes its
own disposable cluster, pre-provisions synthetic test roles, uses the
non-superuser migration owner for schema changes and seeds two synthetic
projects and an existing registry template. The fixture discards inherited
libpq connection settings and uses only empty local credential/config files.

As in the original test, the canonical PostgreSQL runner applies the
available migration prefix before this pair, then the pair itself twice.
The isolated rollback deliberately excludes later migrations (including
the independent audit-retention change). The gate compares the complete
pre/post-down schema and re-applies the pair. No old migration files are
replaced and no downstream dependent schema, source packages, or CI
changes are included.

## Current evidence

The focused gate exited **0** twice using the existing local PostgreSQL
16.15 (Ubuntu 16.15-0ubuntu0.24.04.1). The latest run applied 13 earlier
pairs, including canonical accounts/projects/audit, registry, and available
auth, registry-read/source and shape-cluster follow-ups, before applying
the recovered pair.

```text
PASS complete file publication, replay, UInt64, and immutable scoped commit manifests
PASS exact service/release scope, pending manifests, and stale transition before remap and unlink
PASS forced project RLS and runtime role privilege boundaries
PASS concurrent unlink and snapshot publication, plus project deletion cascades
PASS checksum replay, down schema equivalence, prior registry data, and reapply
```

These are real SQL checks of the recovered pair, including concurrent
same-key file publication and concurrent unlink/snapshot admission,
transactional rejection of invalid file payloads or manifests, and
preservation of another project's data after unlink or deletion. The
project-deletion check uses the fixture administrator to exercise FK
cascades; it does not qualify the future deletion authorization path.

The historical receipt at
`6459afa:docs/gates/callsite-index.md` recorded passes on PostgreSQL
17.11 and 18.7 on November 26, 2026. Those are historical results only.
No full migration suite, hosted database, actual tenant data, credentials,
Mesh build or external service was used for this recovery check.
