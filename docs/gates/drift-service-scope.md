# T9.1 drift service scope

Call `DriftServiceScope.read_drift_service_scope(pool, request, snapshot)` with the authorized organization, project, and origin `RepositoryScope`. Use a `bind_worker` pool with row-level security and pass the `DriftSnapshot` from `DriftGithub`'s `DriftCurrent` result. The mapper checks the project link to that repository and matches the snapshot's origin to the authorized grant. It requires the fence to pin the same head SHA it carries. [Mapper](../../services/worker/drift/service_scope/drift_service_scope.mpl)

- `DriftServiceScoped(value)` carries the request, unchanged pull fence, optional merge base, current deletion epoch, and a list of services with `DriftPairing.MappedFile` inputs. Services sort by service ID and files by GitHub `filename`. A shared path can appear once per matching service. A result with no service files, including a linked repository without applied mappings, takes the empty-report path in §11. [Drift and monorepo paths](../plan/11-github-app.md#drift-analysis-runs-on-every-pull-request-with-read-access-only)
- `Renamed(previous_filename, filename)` supplies the base and head paths in order. A move into scope yields `Added(filename)` and a move out yields `Removed(previous_filename)`. `Modified(path)` supplies the same path to both sides. `Copied` supplies only the new destination as `Added`. The mapper applies the shared checkout source rules and the stored scope independently to each side. [Service mapping](../plan/04-code-analysis.md#monorepos-map-each-service-to-path-globs)
- `DriftServiceUnverified` stops the attempt when the link or deletion authority is unavailable, the project is deleted, or the epoch changes during the read. An `Err` also stops the attempt. It covers invalid snapshots, unrepresentable mappings, in-scope `Changed` or `Unchanged` statuses, exceeded limits, and database errors. Empty and unverified results have distinct variants.
- For base-side paths, require the verified merge-base SHA. Use the returned head SHA and preserve its repository identity for head-side access, including forks. Supply the returned project, origin repository, and deletion epoch to exact index reads under the authorized namespace. Recheck the pull fence and deletion authority at publication. [GitHub read](drift-github-read.md) · [Exact index read](drift-index-read.md)

The read is bounded to 3,000 changed files, 512 applied mappings, 512 globs per mapping, and a 1 MiB mapping payload. The number of eligible file changes times the total number of globs is capped at 1,536,000, and the result is capped at 12,000 service/file assignments across the pull request.

## Verification

The native fixture passed on Apple Silicon with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`, PostgreSQL 17.11, and the real migrations under `bind_worker`. It checked overlapping tenants and services, shared dependencies, linked and unlinked repositories, Unicode filenames, ignored paths, fork identity, and rename scope on both sides. Invalid mappings, ambiguous statuses, and oversized inputs returned errors. A record deletion committed while the mapping query waited on a lock and invalidated the read. The retry returned the new epoch, and project deletion denied subsequent reads. The shared service-glob tests and exact-index native gate also passed. [Service scope fixture](../../services/worker/drift/service_scope/tests/verify.py) · [Exact index gate](drift-index-read.md)

```sh
MESHC=/path/to/pinned/meshc \
MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a \
PG_BINDIR=/path/to/postgresql-17/bin \
python3 -B services/worker/drift/service_scope/tests/verify.py
```
