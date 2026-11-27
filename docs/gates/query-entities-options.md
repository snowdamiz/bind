# T5.1.2 entities compiler verification

The entities fixture passed six Mesh tests and executed SQL from both compiler
entry points on ClickHouse `26.3.72.6` under `bind_dash_role`. The native
executable used Mesh `0.1.8` at `61f423a8a32eff8ab929df84c10411b17e5ff088`.
The fixture applied the committed migrations and used local PostgreSQL `17.11`
through `PG_BINDIR` for registry and visibility metadata.

- The standalone SQL and typed comparison SQL matched their goldens. The
  check preserved exact UInt64 event and deletion IDs, projected fixed and
  overflow parser slots, and executed under each of two tenants in turn.
- Published rows contributed to the results. Pending, unpublished,
  superseded, foreign-project, and journal-deleted rows stayed outside the
  results. Whole-project deletion returned no entities.
- The fixture checked typed text, severity, integer, float, boolean,
  timestamp and JSON filters, forward and nested formula references, a
  divide-by-zero result, and exact distinct counts. It exercised both
  built-in entity roles and a registry entity across two storage roles.
- The query ranked by named measure and seen timestamp with deterministic
  ties. The comparison preserved current ranks and attached previous
  measures by entity. A 1 ns shift across a millisecond boundary checked
  both half-open windows. A previous-only identity stayed outside the result.

The fixture removed its temporary PostgreSQL data directory, executable,
ClickHouse container, network, and volume. [Entities fixture](../../lib/query/kinds/entities/README.md#verification)
