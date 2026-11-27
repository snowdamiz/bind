# T8.6 starter rule gate

The loader's first finish provisions two enabled system rules when its usage ledger records a project's first qualified log. The finish, both initial versions, and their audit entries commit together. Production ingestion stopped uses the 15-minute production log count. Error rate spike groups by service and sets `min_delta` to 2 percentage points. Both use project notification defaults and the existing owner email fallback.

Run from the repository root with the pinned Mesh compiler and runtime.

~~~sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql/bin python3 services/api/alerts/tests/verify_starters.py
~~~

The fixture passed with Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` and PostgreSQL 17.11. It drove the real loader finish with a disposable segment and matching write receipt. The API and worker decoders accepted both stored definitions. Two concurrent finishes produced exactly two initial versions. Rollback, replay, subsequent logs, an existing user rule, a starter edit, and a starter tombstone produced the expected version counts. An untouched tenant, a project with earlier qualified logs, and a deletion that won the race with first finish received no starters. Physical deletion removed the live project's rule history. The fixture also verified owner routing and an empty notification outbox. The existing T8.1 HTTP fixture passed with the same toolchain and ClickHouse 26.3.72.6. [Starter fixture](../../services/api/alerts/tests/verify_starters.py)

## Remaining work

- Agent suggestions need the save checks, a 14-day backtest, and publication that fences the accepted rule. The dashboard agent's backtest can open at most three incidents.
- The starter pair takes precedence when a project already has 99 or 100 live rules before its first qualifying log. In that case, edits resume after deletions bring the project back to its 100-rule cap. A rule capacity policy for these projects remains open.
- Migration rollback is available before provisioning and refuses to erase an existing starter version's system attribution.
