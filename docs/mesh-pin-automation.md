# Hourly Mesh qualification (D19)

The `Hourly Mesh pin` workflow checks `snowdamiz/mesh-lang`'s upstream
`main` every hour (and on manual dispatch). Each run snapshots the exact
Bind base and upstream Mesh source SHA. Its single candidate pull request
contains **one gitlink change and no other files**.

## Complete installed qualification

Every installed qualification workflow is classified in
`scripts/ci/mesh-bump-coverage.py`. The hourly workflow calls the existing
read-only reusable jobs with the same full candidate commit SHA; Mesh laws
and ownership also receive the exact trusted Bind base. The source compiler
checks the candidate's Mesh gitlink. No independent workflow dispatch,
floating ref, or unrelated run receipt substitutes for these calls.

This includes all the ordinary Mesh/toolchain, laws, conformance, parser
differential, service health, durable Jobs, ClickHouse replay, PostgreSQL TLS,
registry snapshot, session lifecycle, full loader protocol model, native
matcher throughput, bounded loopback MinIO objectstore, Logs v0 fixture and
local-stack gates. The landed parser conformance workflow runs normal
Mesh/SQL and three whole-suite GC stress workers within their original
40-minute bounds. The full GC join and mandatory conformance join retain
their direct check identities, and the receipt requires all four real
workers and both joins separately. The reviewed public selector,
publication-ready pin, exact candidate and trusted compiler references,
source/fixture identity checks, and the parent differential duration policy
are unchanged. The matcher lane retains the installed candidate-pinned
compiler, both simple and production matrix jobs, optimized build, smoke
and five full million-line rounds; the simple baseline cannot substitute
for production qualification. Objectstore uses its
existing separate source-pinned compiler job, checks the artifact checksums
and compiler Git revision, and runs only the installed eight-object
`--hosted-smoke` fixture with disposable local credentials, never live R2.
Its read-only workflow/step contract and both actual job identities are
mandatory; no live environment, external credentials or secrets are passed. The loader lane calls the installed gate without changing
its named/control checks, four 250,000-schedule shards starting at 0, 250000,
500000 and 750000, or aggregate acceptance. All three job definitions
verify the exact candidate HEAD and Mesh gitlink before the model work;
the aggregate checks all five input receipts against that revision. The
same-run receipt separately requires all four matrix leaves, the named/control
job and aggregate, not merely the reusable caller's result. It also runs the
otherwise path-filtered gates: database migrations, index schema (including
dashboard revisions), pure query schema, registry
migrations, tenant identity, staging OpenTofu, staging host configuration,
web, credentials, storage spike, local backup/restore and synthetic
deployment-controller rollback. Staging configuration qualification uses its
existing synthetic inventory, render/lint and disposable PostgreSQL gate,
not actual staging hosts. Deploy qualification runs only the installed
bounded disposable unittest and artifact receipt, with no deployment
environment, inherited secrets, host access or release. Its exact read-only
job contract is checked before preparation. Repository layout and ownership run against
the same candidate. The offline build-image gate consumes the exact
source-built artifact from the reused toolchain call; the coverage checker
compares its steps against the installed image-verification job. The
standalone compiler regression gate and image producer use this one equivalent
invocation. The main-only image publishing job is explicitly excluded;
no packages-write permission or publication is requested.

The workflow token may suppress ordinary PR-triggered jobs. The explicit
reusable qualification DAG does not depend on those events. The final
read-only qualification job requires every caller to succeed and verifies
the complete set of actual nested job names and successful conclusions from
the exact workflow run ID, attempt, repository, triggering main SHA and
workflow path. The run is attached to the triggering base SHA; each reusable
job's explicitly validated checkout input binds it to the candidate SHA
(or trusted base for the trusted law compiler). The receipt records both
commits, the Mesh SHA, PR, run/attempt and individual job IDs. No skipped,
missing, duplicate, truncated or foreign job receipt qualifies integration.
A partial rerun with prior-attempt job IDs does not qualify: rerun the whole
workflow when necessary. The workflow never dispatches or selects another
run by a mutable branch name.

A failing qualification leaves the candidate open and records an open
Mesh-track issue with its upstream revision, tested base, exact candidate,
lane results and CI logs.

## Keeping coverage current

The inventory matches the actual workflow files and job IDs, recursively
expands the local reusable job names, checks each source checkout and both
trusted-base inputs, rejects non-read-only calls, and compares the static
caller DAG and image verification against the installed definitions.
It runs for changes to workflow definitions and again before any automated
bump PR is created. The loader campaign and matcher throughput are the
only explicitly classified matrices; their exact typed values, fail-fast
policy, shard/campaign sizes, mandatory commands, revision checks and
aggregate dependencies are checked. The public checkout selector is
admitted only at the reviewed parser sites with the reviewed source/pin
identity. A new workflow or job, unclassified or changed matrix, changed
checkout route, changed reviewed source or drifted image gate blocks
qualification rather than silently omitting work. The hosted runner uses Ruby/Psych (no extra package
download) to parse the workflow YAML. The exact-attempt job response must
fit in the complete audited API page (currently well below the 100-job limit);
a truncated response is a hold.

When a new gate lands, add its original read-only workflow's exact
`workflow_call` input, caller, inventory entry and qualification/failure DAG
dependency in the same reviewed change. Run the inventory and offline
negative controls. Scope changes to release/deploy jobs need their own
explicit classification; do not automatically invoke write-enabled workflows
or classify a new regression gate as a release job to avoid testing it.

## One outstanding candidate

The schedule checks for an open gitlink-only candidate even if the coordinator
created it manually. It reuses that candidate only if its head is the exact
single-parent gitlink change from the triggering Bind base to the current
upstream SHA. The reserved D19 exception in section 18 allows this one
candidate while the ordinary integration backlog is being drained.

If another candidate is already open for an older base or upstream revision,
the schedule reports that it needs coordinator reconciliation, and does not
open a second one, force-push, close, or silently replace the existing PR.
Preserve its qualification and failure receipts, fix forward, and explicitly
reconcile any superseded candidate before a new one is created.

Before integration the workflow rechecks the PR's state, base branch and head,
the single-candidate inventory, the exact Git parent and gitlink, the complete
same-run qualification receipt and main's current SHA. At preparation,
receipt issuance and immediately before delivery, the PR API must identify
the same open PR, exact base branch and base/head SHAs as both advertised Git
refs. A stale or missing PR base SHA is a hold even if the branch names and
Git object graph otherwise look correct. The non-force
fast-forward cannot integrate an untested merge commit. If main has moved,
the PR remains open for reconciliation. The workflow refuses a direct push
when branch protection or any applicable repository branch rules are present;
integration must use the normal protected PR path and its required checks. It does not request
an exception or use an actor's bypass privilege.

## One-time founder activation

1. Merge the source compiler, Mesh law gate, and Parser differential
   qualification first. In particular, Parser differential must be on main
   before this workflow can call it. Independently review the automation
   against the actual landed dependencies. Local source qualification is
   not the independent protected-path approval or hosted schedule acceptance.
2. The repository's **Settings → Actions → General → Allow GitHub Actions to
   create and approve pull requests** setting is currently disabled. Founder
   authorization is required for enabling it; this workflow does not require
   a personal access token.
3. Confirm the repository permits the ordinary integration path after all
   qualification. Do not disable branch protections, required approvals or
   other acceptance gates to enable the schedule. The absence of configured
   branch protection is not itself approval or a qualification receipt. The
   workflow must still require every exact candidate result and the complete
   same-run receipt; if protection or a branch rule is present, direct
   integration refuses and the ordinary protected PR path remains necessary.
4. Run the schedule from main when an exact upstream candidate is available,
   and retain acceptance evidence of automatic success and of a real failing
   candidate staying open with an actionable issue. Do not intentionally break
   the production Mesh pin to simulate failure.

The disposable local harness runs the checked-in script and actual prepare,
qualification, integration and failure shell steps using local Git remotes and
a fake forge CLI. It supplies independent negative controls for new workflows,
missing nested jobs, skipped results and stale run/attempt identities. Its
passing results do not establish live Actions permissions, hosted
qualification, or automatic integration. The gitlink-only candidate is a separate PR from this automation.

Production deployments and image publication remain separate operations.
