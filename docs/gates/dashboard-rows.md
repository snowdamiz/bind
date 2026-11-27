# Live event rows on dashboards

The authenticated dashboard query route reads the selected event types and
columns through the project registry and shared visibility and deletion
predicates. It applies typed filters and sorts on native column values.
Timestamps and signed 64-bit values travel as decimal strings. Event IDs
use the public registry IDs. Dashboard saves use the same scoped query
and store up to ten returned rows as validation evidence.

The server defaults to 100 rows and accepts up to 10,000 within the shared
query budget. The table shows 50 rows per page. Column sorting applies to
the whole returned result, with exact integer ordering. A page without a
time control keeps the item's saved half-open time window.

```sh
MESHC=/path/to/pinned/meshc python3 -B lib/query/kinds/rows/fixture/verify.py
MESHC=/path/to/pinned/meshc python3 -B services/api/dashboard/tests/verify_saves.py
npm --prefix web run test:e2e -- e2e/dashboard-live.spec.ts e2e/primitive-table.spec.ts
```

The ClickHouse fixture checks the first page, continuation, and dashboard
SQL against goldens. The authenticated API fixture checks exact wide values,
tenant and deletion isolation, typed filters, tied timestamps, and the
exclusive millisecond upper bound. It persists a saved table and verifies
its immutable sample rows.
Chromium and WebKit also rendered, sorted, and reloaded the exact values
through the live API.
