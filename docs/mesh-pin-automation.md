# Hourly Mesh qualification (D19)

The `Hourly Mesh pin` workflow checks `snowdamiz/mesh-lang`'s upstream
`main` every hour (and on manual dispatch). Each run snapshots the exact
Bind base and upstream Mesh source SHA. Its single candidate pull request
contains **one gitlink change and no other files**.

The source compiler and Bind Mesh regressions, trusted law preservation,
Mesh/ClickHouse golden vectors and GC stress, strict three-runtime parser
differential checks (including the seeded controls, historical seeds and
bounded PR fuzz), service health, durable Jobs soak, ClickHouse insert replay,
offline toolchain image verification, repository layout and ownership gates
must all pass on the same candidate. The workflow does not publish an image.

A workflow token can open a PR without causing ordinary PR-triggered
workflows to run. The explicit qualification jobs therefore run inside the
hourly workflow. A failing qualification leaves the candidate open and records
an open Mesh-track issue with its upstream revision, tested base, lane results
and CI logs.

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
the single-candidate inventory, the exact Git parent and gitlink, and main's
current SHA. The non-force fast-forward cannot integrate an untested merge
commit. If main has moved, the PR remains open for reconciliation. If branch
protection is enabled, the workflow refuses the direct push; integration must
use the normal protected PR path and its required checks. It does not request
an exception or use an actor's bypass privilege.

## One-time founder activation

1. Merge the source compiler, Mesh law gate, and Parser differential
   qualification first. In particular, Parser differential must be on main
   before this workflow can call it. Independently review the automation
   against the actual landed dependencies.
2. The repository's **Settings → Actions → General → Allow GitHub Actions to
   create and approve pull requests** setting is currently disabled. Founder
   authorization is required for enabling it; this workflow does not require
   a personal access token.
3. Confirm the repository permits the ordinary integration path after all
   qualification. Do not disable branch protections, required approvals or
   other acceptance gates to enable the schedule.
4. Run the schedule from main when an exact upstream candidate is available,
   and retain acceptance evidence of automatic success and of a real failing
   candidate staying open with an actionable issue. Do not intentionally break
   the production Mesh pin to simulate failure.

The disposable local harness runs the checked-in script and actual workflow
shell steps using local Git remotes and a fake forge CLI. Its passing results
do not establish live Actions permissions, hosted qualification, or automatic
integration. The gitlink-only candidate is a separate PR from this automation.

As new Bind Mesh-dependent suites land, include them in the reusable
qualification before integrating subsequent pins. Production deployments and
image publication remain separate operations.
