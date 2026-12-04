# Dashboard revisions migration gate

**Focused migration qualification: PASS (2026-12-04, guard09a2a290).** T5.4.1 stores the live dashboard pointer and its immutable revision history in PostgreSQL. The dashboard key is the project ID. This is schema storage only; no API, worker job, validation pipeline, or revert implementation is activated.

The [up](../../db/migrations/postgres/20261127001205_dashboard_revisions.up.sql) and [down](../../db/migrations/postgres/20261127001205_dashboard_revisions.down.sql) files are byte-for-byte recovery from `e0222a921fa02ee4499a5ef423a263a22999009e`, on landed Bind base `8b05672c4f5fc197c088b8ad4b81578fd2cebc2b` (tree `ee73dce7162747d17fa121c5355840f9ddddf341`) and unchanged Mesh pin `946f6a0c02c6966c40be03ca0f84cb4d2443444b`.

| Migration | SHA-256 |
| --- | --- |
| Up | `fc265fee9cb7a41c9dc6a4abe9acdf5020bb5d4207eb67424cf47b6081425cb5` |
| Down | `096e1d40f8d220e8208af9bcbf5b2546c82acc10701186259acae09db402e619` |

All landed migration files, including the later audit-retention pair, remain unchanged.

## Storage contract

`bind_api` and `bind_worker` set the authorized project's `bind.project_id` locally in the transaction. Both roles can read `dashboards`, `dashboard_revisions`, and `dashboard_changelog` for that project. An absent dashboard row represents a project with no publications.

The current snapshot joins `dashboards` to `dashboard_revisions` on project ID and head revision. Each snapshot is a JSON object with a positive integer `spec_version`, a `pages` array, and an `items` array. Pages contain their sections and item references. Items retain their version, ownership, provenance, and other spec fields in the full document. The database checks the snapshot envelope, not the individual ItemSpec schema or six-step save validation. The future publish caller supplies the validated document, including validation results where applicable. Future readers can upgrade older spec versions in memory without rewriting the original snapshots. [Dashboard primitives and versioning](../plan/07-dashboard-primitives.md#versioning)

`dashboard_publish_revision` is the runtime write entry point. Its first two arguments are the project ID and expected head. Pass SQL `NULL` as the expected head for the first publish. Pass the new snapshot, actor kind, actor ID, trigger, summary, and change array in that order. The actor ID identifies the user, chat request, or agent run. Each change carries the operation, its affected spec IDs, and the reason. The final two arguments are the suggestion count and the revision being reverted. They default to zero and SQL `NULL`.

The function is owned by the canonical non-superuser, NOBYPASSRLS `bind_migrator`; all three tables use forced project RLS. Only `bind_api` and `bind_worker` receive runtime read and publication privileges for the new objects, with no direct runtime mutation grants. Its use assumes the trusted service has already authorized the project and established the matching transaction scope. The function returns the new project-local revision number. It inserts the snapshot and one changelog entry and advances the head in the caller's transaction. At `READ COMMITTED`, SQLSTATE `55000` means the expected head is stale. Reload the current snapshot and revalidate the intended edit before retrying.

The changelog key `(project_id, revision)` also identifies the entry to revert. Its `base_revision` identifies the snapshot before that entry. For a revert, the caller uses the target entry and its snapshots to compute the inverse against the current head. Publish the resulting full snapshot with the current head as the expected head and the target as `p_reverts_revision`. The revert receives its own revision and changelog entry. [Dashboard agent ownership and changelog](../plan/08-dashboard-agent.md#user-edits-are-final-until-the-user-says-otherwise)

## Verification

```sh
python3 db/tests/migrations/dashboard_revisions/verify.py
```

Run as a regular user with local PostgreSQL binaries (`PG_BINDIR` can select them). The fixture reuses the indexing gate's private Unix-socket cluster and the current deployment role bootstrap. It runs the canonical `scripts/migrate` PostgreSQL phase as `bind_migrator`. It uses the landed T5.1.1 ItemSpec fixtures as sample items and checks that the original JSON is preserved, including distinct envelope versions. It does not qualify validation or old-version upgrade semantics.

The [existing index-schema workflow](../../.github/workflows/index-schema.yml) now also runs this gate in its pinned disposable fixture; the prior indexing step is unchanged.

### Actual local results

PostgreSQL 18.7 (`postgres@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328`), Linux arm64, Python 3.13.16 on the host. One finite local run used the already present read-only image with `--pull never --network none`, private Unix sockets, a read-only repository mount, and 768 MiB of temporary cluster storage. The native Python runner used the image's exact PostgreSQL 18.7 tools through a local `docker exec` bridge; no host PostgreSQL or external database was used.

| Gate | Exit | Result |
| --- | ---: | --- |
| `db/tests/migrations/dashboard_revisions/verify.py` | 0 | Clean full apply and replay; upgrade from all eight landed pairs preserving their history; competing initial and subsequent publications reject stale heads; invalid inputs and rollback are atomic; complete snapshots, head pointer, changelog and revert associations are retained; correct-role reads, forced RLS and immutable runtime ACLs; project deletion cascade; paired down with exact baseline schema and history, then reapply. |
| `db/tests/migrations/registry/verify.py` | 0 | Existing registry replay, integrity and rollback gate unchanged. |
| `db/tests/migrations/indexing/verify.py` | 0 | Existing call-site index replay, integrity and rollback gate unchanged. |
| `db/tests/migrations/tenant_identity/run.sh` | 0 | Existing tenant identity migration, concurrent append, account purge, rollback and reapply gate unchanged. |

The fixture's administrator seeds synthetic projects and exercises the declarative deletion cascade; this is not qualification of a project-deletion service. Runtime ACLs are inspected through PostgreSQL catalogs rather than attempting forbidden mutations. The test stores a caller-supplied revert snapshot with a changelog reference; computing the inverse belongs to T5.4.3. No hostile payloads or bypass attempts were added.

The general two-database migration-runner workflow requires published loopback ports for PostgreSQL and ClickHouse; it was not run under this local `--network none` constraint. The exact path ownership check passed without a `shared` label; the only owned paths are evaluation, and both migration additions are timestamped exemptions. Ownership self-tests passed 33/33. The CI workflow change is protected and awaits independent Sol review. Hosted CI and fresh independent review remain pending. No push, PR, dispatch, merge, or runtime activation is included.

Raw logs, exact input hashes, local runner, ref checks, exit codes and SHA-256 manifest are retained in the local receipt directory `~/.local/state/t3-pstack/review-receipts/bind-t541-guard09a2a290/`. The test container and its temporary data were removed after the run.
