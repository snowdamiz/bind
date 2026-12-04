# T1.8.4: compiled logs v0 fixture

Local component acceptance: **PASS** (2026-12-04). Independent review and hosted qualification remain pending.

- Bind base: `0314b40366bc3db2f52c81fb7327570663ebd9a4` (landed closed Query IR schema).
- Mesh gitlink and compiler source: `946f6a0c02c6966c40be03ca0f84cb4d2443444b`.
- ClickHouse: `26.3.72.6`, image digest `sha256:19e2bfe7b6509662a1e92d53d6e5bd818525dab1211cb9717f1fd822134d96b7`.
- Local arm64 compiler built with Cargo offline, locked release and two build jobs because the previously retained toolchain was absent. LLVM 21.1.8; Rust 1.100.0. The fresh compiler reported the recorded commit; hashes observed:
  - `meshc`: `577f949b7bc02681f9ee81c4019cac400c712d7194274d1d14a03429d662f24d`
  - `libmesh_rt.a`: `86df34a0293ccf2de1a30dc1e20a05c09b20c3f5c8c0043ee41ec6293ca526f1`
  - `libmesh_test_rt.a`: `c71613ed0e4e78ffd4a5b27f14ab207a2beed195890e3511dd200006379d6e0e`

## Witness

Run the commands in [the query package](../../lib/query/README.md). The fixture uses the canonical server configuration, tables and access roles without the unrelated rollup materialized view. Only the disposable fixture is seeded: 210 ordinary synthetic records. Both requested and observed Docker HTTP bindings were `127.0.0.1` before access; the fixture was not privileged. The fixture compiler produced and ran a native Mesh executable through the SELECT-only `bind_chat_role` reader.

The named acceptance checks an ordinary query for project 101 and another ordinary query for project 202 against the same time window:

| Independently scoped query | Expected exact returned `rec_seq` membership (descending) | Observed assertion |
| --- | --- | --- |
| A (101) | `18446744073709551615`, `103`, `102`, `101` | PASS |
| B (202) | `203`, `202`, `201` | PASS |

The executable also passed ordinary row-field decoding, case-insensitive token search, dimension and severity and template filters, half-open nanosecond bounds, tie-breaking, empty results, nonvisibility of the expired record, continuation without duplicates and a 200-row cap with one remaining row. The fixture does not establish independent TTL cleanup timing or full deletion/privacy visibility.

Earlier fixture setup attempts included the unrelated materialized view and failed because its migration definer had no matching row policy and was XML-managed. The final scoped fixture applies the canonical tables and roles unchanged and uses a distinct fixture loader account for seeding. It does not change row policies, grant a production identity, or exercise rollup execution.

## Regression and laws

- `meshc test lib/query/tests/log_bounds.test.mpl`: 5 passed.
- `meshc test lib/query/tests/logs_input.test.mpl`: 5 passed.
- `meshc verify lib/query --list --json` and `meshc verify lib/query --json`: all 15 active laws listed and verified, no new pending laws.
- Trusted base inventory and candidate verification using the base's `scripts/ci/mesh-laws.py`: 83 active laws verified in 14 packages; all 68 base laws preserved across 13 packages.

The dedicated [`query-logs-v0.yml`](../../.github/workflows/query-logs-v0.yml) workflow runs the real fixture independently of global Mesh unit-test discovery. No existing workflow or acceptance requirement is modified. The query and evaluation tracks require the exact `shared` label and fresh independent Sol review of the new protected workflow.

## Holds

This is only the T1.8.4 local component witness. There is no service admission or activation, and no coverage claim for complete T5.1.2, full Query IR generation/execution, current deletion-journal or privacy visibility, event generations, rollup selection, or production authorization. Do not expose this fixture reader until the applicable production controls are qualified.
