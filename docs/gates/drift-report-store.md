# T9.1 drift report store

## Worker contract

Add the `bind-drift-reports` path dependency and import `DriftReports`. Use a pool authenticated as `bind_worker`. Each store call has its own short PostgreSQL transaction.

| Mesh call | Result |
| --- | --- |
| `begin_report(pool, observed)` | `Some(DriftReportAdmission)` contains an attempt ID and the active deletion epoch. `None` means the project, repository link, or deletion authority is unavailable. |
| `publish_report(pool, admission, current, report)` | `Published(receipt)` inserts a report and sets the pull's published report ID. `AlreadyPublished(receipt)` selects the existing report for that revision and epoch. `PullChanged`, `Superseded`, and `AuthorityChanged` leave the published report ID untouched. |
| `read_report_receipt(pool, admission)` | `Some(DriftReportReceipt)` returns the durable ID for the admitted revision and epoch. `None` covers both an absent report and unavailable or changed authority. |

The results are wrapped in `Result<_, String>`. A database or transport error can leave the caller uncertain whether publication committed. To recover, read the receipt using the original admission. The lookup works after another revision publishes while the repository link and the original deletion epoch remain active. It confirms that a report for the admitted revision was stored, including when another attempt committed it. A receipt carries the report ID, deletion epoch, and pull observation. Downstream consumers use the report ID for idempotence and check current authority before acting.

### GitHub observation

`GitHubPullObservation` contains a `DriftReportPull` with the job's organization and project IDs and the GitHub base repository ID and pull number. It also contains the PR's `head.sha` and `base.sha`. Construct it from the authoritative pull endpoint under the linked installation. Verify the response's repository ID and pull number against the job.

1. Read the pull and pass its observation to `begin_report`. Use that admission's deletion epoch for index and reference evidence. Pin the analysis to the observed Git revisions. For a nonempty report, include the merge-base SHA used for the comparison. An empty report may omit the merge base.
2. After analysis, read the same pull again and construct a fresh observation. Pass that value as `current` immediately to `publish_report`. Both SHAs and the entire pull identity must match the admission. A failed GitHub read leaves the attempt without the observation it needs to publish.
3. On `PullChanged`, arrange analysis for the latest pair. On `Superseded`, the admission has lost write authority. If the work is still needed, start again from a fresh GitHub read. On `AuthorityChanged`, obtain a new admission and rebuild the evidence if the project and repository link are still active.

GitHub and PostgreSQL commit independently. A GitHub move after the final read and before the SQL commit can briefly leave the published report behind the live pull. Convergence depends on scheduling the new pair through a pull event, a base-branch push, or reconciliation. Include both SHAs in the scheduler's deduplication key or arrange an equivalent rerun when the base moves with the same head.

### Report history and facts

The report key is the project, repository, pull number, head SHA, base tip SHA, and deletion epoch. The first successful publication for that key fixes its facts and receipt. An exact replay returns the same report ID. A different admitted revision supersedes earlier attempt IDs. Admission leaves the previous published report selected until a replacement commits. A same-head analysis against a moved base creates another report and changes the pull's published report ID. If GitHub returns to an earlier pair in the same epoch, a fresh admission and matching final observation can select its existing report. The previous attempts stay superseded.

Publication locks the active deletion journal and the `project_repositories` link, then checks the attempt ID under the pull-row lock. Unlink cascades through the admissions and reports. Reinserting the link requires a new admission. A journal epoch change invalidates old admissions and receipt lookups. When reading the selected report through `drift_report_pulls.published_report_id`, check the report's own deletion epoch against the active journal. A project tombstone closes publication immediately. Physical project deletion cascades through the link.

`DriftReport.findings` takes a list of `ReportFinding` values. Each wraps the classifier's `Finding` and an optional `DriftReferences.ReferenceUsers`. Attach IDs from the same scoped analysis. A null registry target means the analysis did not resolve the registry. Null item and alert lists mean their impact was unresolved. Two empty arrays record a successful lookup with zero references. PostgreSQL accepts a fixed set of finding fields with closed kind, level, and PII class values. It stores stable IDs and hole ordinals. The report input has no fields for source, paths, expressions, commit messages, authors, or credentials.

## Native gate

Run from the repository root with the pinned Mesh toolchain and local PostgreSQL binaries.

```sh
MESHC=/path/to/meshc PG_BINDIR=/path/to/postgresql/bin \
  python3 services/worker/drift/reports/tests/verify.py
```

Passed on macOS arm64 against PostgreSQL 17.11 with Mesh built at
`61f423a8a32eff8ab929df84c10411b17e5ff088`. The fixture uses two projects
linked to the same repository ID. It runs the Mesh classifier and report store
against the migrated database and waits for PostgreSQL to confirm blocking
during the deletion and unlink races.

```text
PASS tenant scopes, link authority, empty/nonempty publication, exact replay and discarded acknowledgement
PASS overlapping admissions, concurrent publication, immutable history and closed finding facts
PASS stale base and wrong pull, moved-base convergence and prior-basis return
PASS blocked commits recheck epoch, project deletion, unlink and unlink/relink authority
PASS report-store down migration
```
