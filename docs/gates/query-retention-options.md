# T5.1.2 retention compiler verification

The retention fixture passed with Mesh `0.1.8` from the repository pin
`61f423a8a32eff8ab929df84c10411b17e5ff088`. ClickHouse reported
`26.3.72.6` and ran natively on ARM64 in Docker. The fixture applied the
repository migrations and read the replicated `bind.events` table under
`bind_dash_role` with `readonly=1`, tenant and quota settings, and an
`America/Los_Angeles` session. It supplied visibility and deletion data
directly to Mesh and started only ClickHouse.

- The legacy and §7 entry points matched their SQL goldens and parameter
  bindings. The legacy fixture retained exact UInt64 IDs.
- Hour, day, week, and month results matched the expected UTC boundaries.
  Returns required a strictly later timestamp and counted once per entity
  and period.
- Query, cohort, and return filters produced the expected matrices with
  one, multiple, or all source events selected for returns. The fixture
  exercised a field that moved slots, an overflow JSON field, and an entity
  resolved to the account column.
- Published rows contributed to the matrix. Pending rows contributed after
  publication. Superseded, journal-deleted, and foreign rows stayed outside
  the scoped matrix. The same read role returned the foreign rows under
  their own project scope.

The fixture removes its executable, container, volume, and network on exit.
Run it with the pinned compiler and the local ClickHouse image. [Retention fixture](../../lib/query/kinds/retention/README.md#verification)
