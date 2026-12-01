# Hourly Mesh qualification (D19)

The `Hourly Mesh pin` workflow checks `snowdamiz/mesh-lang`'s upstream
`main` every hour (and on manual dispatch). Each run snapshots the exact
Bind base and upstream Mesh source SHA. It opens or reuses a pull request
containing **one gitlink change and no other files**. It then calls Mesh laws
CI with the candidate and trusted base commits. The candidate compiler is
built from Mesh source, all available Bind Mesh regression tests run, and the
law gate preserves trusted requirements. The golden-vector lane runs the
Mesh and ClickHouse parsers against the same pinned public corpus and
rechecks the parser under GC stress. The hourly workflow also calls Parser
differential with the exact same candidate commit, including strict goldens,
seeded mismatch controls, historical seeds and the bounded PR fuzz budget.
Both reusable qualification workflows must succeed before integration.

A workflow token can open a PR without causing ordinary PR-triggered
workflows to run. The explicit reusable qualification jobs therefore run in
the hourly workflow itself. A failed run leaves the PR open and creates an
open Mesh-track issue with the candidate, tested base and CI logs. A later
hour may retry the exact PR or qualify a new upstream revision. A different
tested base or Mesh revision always gets its own branch; prior work is never
force-pushed.

Successful qualification permits the workflow to integrate the exact tested
commit with a non-force fast-forward. If main advanced, the workflow leaves
the PR open and retries from a fresh base the next hour; it never synthesizes
an untested merge. GitHub records a PR whose head is integrated as merged.

## One-time founder activation

1. Merge the source compiler / newest-pin PR, then the Mesh laws and
   regression workflow, then Parser differential and this hourly workflow. Workflow changes require
   founder approval; the old pin predates the verification capabilities this
   workflow needs.
2. Enable **Settings → Actions → General → Allow GitHub Actions to create
   and approve pull requests** for the private Bind repository. Without this
   explicit permission, the schedule can inspect upstream but cannot create a
   bump PR. This setting is currently disabled. The workflow does not require
   a personal access token.
3. Confirm repository branch policy allows the workflow's normal,
   non-forced fast-forward of the gitlink-only candidate after those checks.
   Do not disable any other required approvals or deploy gates. If branch
   policy rejects integration, the workflow fails without bypassing the
   restriction.
4. Trigger `Hourly Mesh pin` once from main when upstream is ahead.
   Its run link is the acceptance evidence. A failing candidate must remain
   open and have an actionable Mesh track issue; do not intentionally break
   the production Mesh pin to simulate failure.

As new Bind suites land, extend the reusable qualification workflow to run
them before this workflow integrates future pins; no new feature may depend
only on the compile smoke. Production deploys remain a separate,
founder-approved process.
