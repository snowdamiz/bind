# T9.3 durable staged parser drafts

Add `bind-drift-staged-specs` as a path dependency and import `DriftStagedSpecs`. Run the store with the `bind_worker` role. The typed inputs use `U64` for both site IDs and skeleton hashes. At the PostgreSQL boundary those values travel as exact decimal text.

| Mesh call | Input and outcome |
| --- | --- |
| `stage_draft(pool, scope, report, head, raw) -> StageResult!String` | Supply a `StagedSpecScope`, `StagedReportBasis`, `StagedIndexSite`, and agent draft JSON. `StageStored(receipt)` records a distinct draft. `StageReplayed(receipt)` returns the original ID for identical JSON bytes at the same report, service, and site. `StageUnavailable` covers a missing or stale prerequisite. `StageDraftMismatch` covers a valid draft whose source or match differs from the indexed site. `StageCompeting` means two distinct drafts already occupy that report, service, and site. Eligibility fails closed once a second draft is stored. |
| `read_landing(pool, request) -> StagedLandingResult!String` | Supply `StagedLandingRequest { scope, landed }`. `LandingFound(evidence)` returns the stage receipt, original JSON bytes, exact landed pin, and authoritative landed line, symbol, and logger. `LandingUnavailable` covers a missing prerequisite or a mismatch. `LandingAmbiguous` covers competing drafts and service-scoped index collisions. |
| `read_landing_in_transaction(conn, request) -> StagedLandingResult!String` | The same lookup inside the caller's writable READ COMMITTED transaction. It sets transaction-local org/project scope and retains the authority locks until commit. Put a bounded statement timeout on the caller's transaction. |
| `observe_closed_unmerged(pool, report, closed_at_unix) -> StagedClosureResult!String` | Supply the verified close time as Unix seconds for the exact selected report. Returns `ClosureRecorded`, `ClosureReplayed`, `ClosureUnavailable`, or `ClosureConflict`. A different timestamp conflicts with the first recorded observation. |

`StagedSpecScope` carries the actual `org_id`, `project_id`, `repo_id`, `service_id`, and `deletion_epoch`. Copy `StagedReportBasis` from the report store receipt, including the observation's org, project, repo, pull number, head and base SHAs, plus the receipt's report ID and epoch. A `StagedIndexSite` carries the commit SHA, extractor version, repo-relative path, blob SHA, site ID, and skeleton hash. A `StagedSpecReceipt` includes the stage ID, scope, report, head pin, template ID, and proposed parser version. A staged receipt identifies immutable draft bytes. The publisher issues the registry snapshot receipt separately.

## Authority and matching

Stage after an authoritative open-pull check and report publication. The receipt must still be the selected report for the latest admitted head, base, and epoch. Its facts must identify the indexed head site as an added or changed site. The database verifies the site, blob, path, and extractor in the linked repository's exact published head manifest. A fork-only or on-demand extraction needs a linked-origin manifest with independently verified source identity before it can supply this pin. The caller checks the draft's canonical GitHub repository name and supplies only authorized, synthetic test data. Drafts are limited to 64 KiB and 64 tests. The existing registry reader validates and compiles the JSON. The staged shape check binds the source path and line and checks literal runs, hole positions, and structured payload keys against a full indexed site. For an object message, the caller verifies the runtime message key for that logger. The index records the message skeleton but carries no authoritative payload key for the emitted message.

Landing selects on project, repository, service, and the full skeleton hash. The caller must supply the exact landed pin from a newly indexed commit on an authorized tracked branch. Published manifest membership proves what the worker indexed. Branch tracking, commit reachability, and whether the skeleton is new are caller decisions. The head and landed pins may have different commit, blob, site ID, and line. They must have the same repo-relative path and extractor version, plus equal indexed kind, skeleton, hole evidence, payload keys, symbol, and logger. A rename or changed hole evidence requires fresh staging. The current applied service's include/exclude globs must cover the site. A second live staged receipt for the same key makes the lookup ambiguous, even when its draft bytes match or its source path was later excluded. A second indexed occurrence of the hash inside the current service also makes the lookup ambiguous. The lookup fails closed when over 128 other occurrences would need scope checks.

A verified closed-unmerged observation stops new draft writes for that report. Existing drafts remain eligible until 14 days after the supplied close time and remain in history for receipt replay. Repository unlink and project deletion cascade their durable rows. The current GitHub reader emits a closed outcome without the merge flag or close time, and the webhook job retains only installation, repository, and pull number. The caller must independently verify `closed`, `merged == false`, and `closed_at` for the same pull and report basis from the linked GitHub source. The store has no reopen or re-close ordering authority. A reopened pull with the same report basis keeps the original close cutoff. A different close timestamp calls for lifecycle reconciliation.

## Publication integration

Use the scoped evidence to authorize the project, event/template, field mapping, and consent status. Build deterministic publish JSON with the authoritative landed repo/path/line and `source.valid_from_commit = evidence.landed.commit_sha`. Preserve the staged template ID and version. The template's registry source and match pattern must agree with the published draft. Run the existing Mesh runtime tests and ClickHouse parity gate through the registry publisher.

A standalone `read_landing` releases its locks when it returns. Re-read the same evidence with `read_landing_in_transaction` in the final registry write transaction after the external test checks and compare the full receipt and landed pin. The lookup locks the journal, repository link, and applied service mapping. The caller binds consent and branch authority at the publication boundary. A separate publisher transaction leaves a gap for a newer report, a competing draft, a closure, a service remap, or deletion. The current `Publish.publish_draft` entry point owns separate transactions and has no hook for the final staged lookup.

The staged package can compile with `bind-registry`. At the pinned compiler version, a single graph that also imports `bind-drift-reports` through the analyzer fails E0103 on the existing public `byte`, `digit`, and `run` symbols from the parser and redaction packages. The staged API uses the copied report basis so the analysis and staging/publishing workers can pass that identity across a job or process boundary. In-process composition needs the symbol collision resolved.

## Native gate

Run with the repository's pinned Mesh toolchain and local PostgreSQL binaries.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin python3 services/worker/drift/staged_specs/tests/verify.py
```

The fixture compiles the Mesh worker and uses real report and index publication functions under `bind_worker`. Its main case creates a two-commit topic, advances the base branch, and runs `git merge --squash`. It indexes fixture call-site facts with the actual head and landed Git commit and blob IDs and different site IDs. It checks overlapping projects, repository and service scope, exact wide IDs, report and draft races, observed expiry, registry contents, and migration rollback and reapply. The full publish-to-loader check belongs to the activation integration. [Native fixture](../../services/worker/drift/staged_specs/tests/verify.py) · [Report store contract](drift-report-store.md)

Passed on macOS arm64 with PostgreSQL 17.11 and Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`. The existing native report-store gate also passed on the same toolchain.

```text
PASS current report and scoped exact head membership, bounded draft and source correspondence
PASS concurrent exact replay, independent tenants and services, real squash with different commit/blob/site IDs
PASS full-shape and service-scoped hash collision checks, competing report exclusion, 14-day observed expiry
PASS indexed args and structured object message correspondence
PASS concurrent competing drafts, immutable receipts, fresh report and mapping, deletion races, zero live registry writes
PASS migration down/up through the migration runner
```
