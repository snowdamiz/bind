# First-release deploy annotations

The native load finish and PostgreSQL authority checks passed on macOS arm64 with PostgreSQL 17.11 and Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`. The gate uses real Mesh-encoded segments and a dispatcher-role fixture that supplies exact manifest marks to PostgreSQL. [Gate source](../../lib/loadrun/tests/verify_deploy_observation.py)

- The loader published only marked log positions with valid release labels. The gate covered unmarked units, stale leases, age and batch drops, missing or oversized labels, a per-position deletion decision, and trailer rejects.
- Rolling back settlement also rolled back the annotation. Retrying a settled unit or observing the same release in another unit preserved the first annotation ID and timestamp.
- `bind_api` saw only the requested project under `bind.project_id`. Both `bind_api` and `bind_loader` lacked direct insert access.
- Rolling back a project deletion preserved its annotations. A finish waiting on the deletion journal published nothing for that project after the deletion committed. Physical project deletion cascaded to all deploy origins.
- The paired migration reversed and reapplied while preserving settled units. The existing load-finish gate also passed against the earlier schema.

## Publication semantics

Apply `20261127072500_deploy_release_observation` and run the loader built with the updated `LoadFinish` module. The producer starts at first settlement and does not backfill older units. It works with raw and hosted log manifests. Gateway or ClickHouse service execution is outside this PostgreSQL gate.

The producer joins per-record release evidence from the hash-verified source to the exact marked log positions. The manifest supplies the project ID. Each service and release must be nonblank and at most 1,024 UTF-8 bytes. Both labels retain their original spelling.

The first committed observation for a project, service, and release wins. Within that unit, the marker uses the minimum `RawRecord.observed_ts` among qualifying records. `occurred_at` is gateway receive time in UTC, truncated to PostgreSQL microseconds. `commit_sha` and `commit_url` are null for this origin. The schema also accepts trusted GitHub commits for `push` and `deployment_status`.

The project deletion authority removes markers and suppresses new ones. Individual record and person deletion are outside this producer's deletion scope.

## Reproduce

Prepare the native codec with `native/mesh-codec/build-native.sh` or reuse the pinned archive. Set `PG_BINDIR` to the PostgreSQL bin directory and `MESHC_BIN` to the pinned Mesh compiler. Set `MESH_RT_LIB_PATH` and `MESH_TEST_RT_LIB_PATH` to the matching runtime archives for a source build.

```sh
python3 -B lib/loadrun/tests/verify_deploy_observation.py
python3 -B db/tests/migrations/load_finish/verify.py
```
