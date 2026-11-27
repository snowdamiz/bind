# Drift reads of published call sites

`DriftIndexRead.read_drift_index(pool, request)` reads one exact repository commit and extractor version from the published call-site index. The trusted worker supplies the authorized organization, project, linked repository, and current deletion epoch. The reader checks that authority before the query, in the manifest query, and again before releasing its result. Publication needs its own current pull request and deletion checks. [Reader](../../services/worker/drift/index_read/drift_index_read.mpl) · [Drift plan](../plan/11-github-app.md#drift-analysis-runs-on-every-pull-request-with-read-access-only)

`DriftIndexFiles` returns entries in requested path order and call sites in numeric ID order. An `IndexedDriftPath` includes the blob SHA, language, and stored call-site data. It can contain zero calls. `UnindexedDriftPath` and `DriftIndexManifestMissing` tell the worker when it needs to index the file at the supplied commit. Site IDs and skeleton hashes use exact decimal strings.

Each request takes up to 64 distinct relative paths. It returns `DriftIndexTooLarge` if the batch exceeds 1,024 call sites or the response byte budget. The worker can split the paths and retry. `DriftIndexUnverified` covers an absent repo link or a stale, unavailable, or deleted project. A database timeout returns an error.

## Verification

The native gate passed on Mesh `61f423a8` and PostgreSQL 17.11 under `bind_worker`. It applied the repository migrations and published real manifests for two projects with overlapping repository, file, and site identifiers. It checked exact commit and extractor selection, empty and unindexed files, numeric ID ordering, result bounds, and a deletion committed while the query waited on a lock. [Fixture](../../services/worker/drift/index_read/tests/verify.py)

The fixture also decodes the indexed base and head through `DriftSites` and
pairs a renamed file through `DriftPairing`. It reports a removed field and
an added call when the original statement survives on the new path.

```sh
MESHC=/path/to/pinned/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
	PG_BINDIR=/path/to/postgresql-17/bin \
	python3 -B services/worker/drift/index_read/tests/verify.py
```
