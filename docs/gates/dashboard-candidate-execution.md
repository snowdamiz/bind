# T6.4 dashboard candidate execution gate

The worker fixture passed with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`,
PostgreSQL 17.11, and ClickHouse 26.3.72.6 on macOS arm64. It uses
`bind_worker`, the dashboard ClickHouse reader roles, and the committed database
migrations. [Fixture](../../services/worker/dashboard/execution/tests/verify.py)

The fixture checks real Series results with data, an empty window, zeros, and
25 groups where the display limit is 24. It rejects a nonnumeric sum, a missing
field, a retired field that is active in another project, a foreign field, a
caller-supplied project ID, and a window past the cutoff before ClickHouse runs.
The observed SQL binds the saved cutoff and excludes the journaled record, the
foreign project's row, and the row exactly at the cutoff.

A loopback reader forwards requests to ClickHouse and holds responses to test
the four-query limit and both waves of eight candidates. It also verifies the
long-range reader and the five-second client deadline for a held response.
When either PostgreSQL epoch changes during the first wave, the batch returns an
error and the second wave opens no connections. The gate tears down its temporary
builds, database, and ClickHouse container and volume.

```sh
MESHC=/path/to/pinned/meshc PG_BINDIR=/path/to/postgresql/bin \
  python3 -B services/worker/dashboard/execution/tests/verify.py
```

## Worker contract

`read_candidate_query_scope` reads the scoped registry and deletion epochs.
The caller passes the captured scope, organization, and persisted run cutoff to
`execute_candidate_batch` with up to eight candidate and primitive pairs. The
batch checks the PostgreSQL basis before compiling, before sending queries, and
after each wave. It uses uncached scoped queries with the dashboard read and result
limits. The long-range server profile retains its 15-second limit while the client
uses the same five-second wave deadline for both reader profiles.

The returned list preserves request order. Each entry carries its candidate key,
primitive, exact Query IR when present, and health. Its field lists describe the
compiled query's registry fields and grouping fields. The result also carries any
warnings and the measured query duration if execution completed. The assembler can
copy entries with a Query IR into `CandidateAdmission`. [Worker package](../../services/worker/dashboard/execution/dashboard_candidate_execution.mpl)

The worker gate exercises Series directly. The assembled dashboard save gate
covers the shared compiler and result handling for the other supported query
kinds. Per-run shortlist limits, fill selection, checkpointing, and publication
belong to the stage coordinator. A fixed cutoff bounds event time, so later
uploads with earlier event times can affect a subsequent batch.
[Dashboard save gate](../../services/api/dashboard/tests/verify_saves.py)
