# T9.1 composed native drift attempt

`DriftAnalyze.run_drift_analysis` takes an authorized project and origin installation grant, pull number, optional expected head, extractor version, and trusted fork policy. Use a `bind_worker` pool and the GitHub governor's dedicated database URL for the same deployment. The origin GET callback must enforce repository identity, response bounds, and redirect policy. Supply the fork policy from the trusted base configuration. The attempt never loads policy from the proposed head. [Attempt entry point](../../services/worker/drift/analyze/drift_analyze.mpl) · [Plan §11](../plan/11-github-app.md#drift-analysis-runs-on-every-pull-request-with-read-access-only)

1. Read the pull under the origin installation budget. After pagination, the GitHub reader checks that the metadata still matches. The mapper reads applied service paths under RLS. The report admission must agree with the mapper's deletion epoch.
2. For each mapped service and file, read only its required sides. A rename reads the old path at the merge base and the new path at the head. An added file has only a head side, and a removed file has only a base side. The origin's published index is keyed by commit, extractor version, and path. A missing manifest or path calls the trusted source indexer. A fork head has its own source identity and always uses that callback because the origin manifest carries no fork provenance. [Pinned reads](../../services/worker/drift/analyze/drift_pinned_index.mpl)
3. Pair and classify the indexed calls. When the registry lookup confirms a base-site projection, the native reference reader verifies the event and field IDs under RLS and returns live dashboard and enabled-alert usage. Field findings use the affected base hole's exact field references. Site-level findings use event references. A removed field with a live reference becomes breaking. An absent projection or hole mapping leaves references null. Successful zero-reference reads produce empty arrays. A failed live reference read stops before publication. [Impact resolution](../../services/worker/drift/analyze/drift_impact.mpl)
4. Recheck the GitHub fence after admission and analysis. A closed or changed pull and a rate limit each return a distinct outcome. A stable pull can publish through the report store's attempt, link, and deletion fences. PostgreSQL returns the durable receipt, including on replay. If publication returns an error, the attempt reads the receipt using the same admission. [Report store](drift-report-store.md)

An unmapped pull uses zero source, index, or impact reads. Once its changed-file snapshot is complete, it still takes one metadata GET for the final publication fence after report admission. An absent merge base is allowed for this empty report. For mapped paths, an indexed zero-call file is valid evidence. A missing source result, oversized index, or unverified authority stops the attempt without a report.

Known forks can be skipped or analyzed deterministically. The analyzer has no model, spec-staging, or author-notification capability. A missing fork-head file yields unavailable evidence so the scheduler can defer to merge. Qualification of live fork-head access through the origin installation remains open.

## Assembly dependencies

- Build with the Bind Mesh pin and the checkout filesystem binding from `services/worker/repo_maintenance/build-native.sh`. Apply the PostgreSQL migrations for repository links, the call-site index, GitHub budget, the deletion journal, registry, dashboards, alert rules, and drift reports.
- Wire an origin grant resolver and read-only GitHub transport. Compose a bounded source callback that verifies the exact source repository, commit, path, blob and extractor version. It must honor the project and deletion pin before accessing private source, use governed GETs, propagate retry deadlines, and return an extracted file only after a successful static extraction. For a fork, the source ID is an identity check and conveys zero grant authority. The native fixture supplies synthetic pinned extraction results.
- Publish the template-to-site links from repository indexing or template registration. The attempt now reads those links from the registry through the scoped worker pool. It checks the merge-base manifest, file blob, extractor version, site ID, service, and deletion epoch. It requires one live parser version recorded for the exact base commit and matches its text literal and hole sequence against the indexed skeleton before attributing a field. Unmapped or ambiguous parser versions leave impact unknown. Fields from object and argument parsers and ambiguous one-to-many hole bindings also remain unknown. [Registry lookup](../../services/worker/drift/analyze/drift_registry.mpl)
- Supply confirmed last-template and base-policy protection facts. The attempt uses uniform token weights. Service-wide token frequencies, confirmed field replacement facts, and PII evidence remain separate inputs.
- Jobs and worker startup still need to supply the attempt and handle its outcomes. The scheduler must revisit moved base tips even when the head stays the same. GitHub and PostgreSQL are independent, so a pull can move after the last GET and before the report transaction commits. The inbox and spec staging have their own assembly.

## Native gate

The report store uses `DriftReportPull` for its scoped publication identity.
The GitHub reader uses `DriftPull` for the authenticated remote read. These
distinct names let the pinned compiler load both packages in one executable.
Run the gate from the repository root.

```sh
MESHC=/path/to/pinned/meshc \
MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a \
PG_BINDIR=/path/to/postgresql-17/bin \
python3 -B services/worker/drift/analyze/tests/verify.py
```

The fixture builds one native executable in a temporary checkout, applies the real migrations to a private PostgreSQL cluster, and scripts every HTTP GET on loopback. It uses the analyzer's normal registry reader against the published index, template-site link, and parser publication rows. It checks ambiguous and partial parser bindings and reads the selected report and history directly in PostgreSQL. [Native fixture](../../services/worker/drift/analyze/tests/verify.py)

The build passed on macOS arm64 with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` and PostgreSQL 17.11. Pull 42 published report 1 at epoch 0 and replayed receipt 1. The renamed log statement removed base hole 0. The report marked the removal breaking and recorded `fld_Price` and live item `itm_Amount`. It also recorded a severity warning with enabled alert `alr_Severity`. The gate confirmed that stale head, moved base, closed pull, and deletion preserved the publication fence.

The classifier's 11 Mesh tests passed. The native GitHub, service-scope, exact-index, reference, and report-store gates also passed on the same toolchain.
