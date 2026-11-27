# Saved dashboard log streams

A saved `log_stream` item reads history from `POST /v1/projects/{project_id}/logs/query`. It uses the saved window, text search, and typed filters, plus applicable page controls. Loading older rows uses the original history bounds and the exact decimal nanosecond and `UInt64` cursor. A live tile follows a relative window through one shared socket per dashboard page. Absolute windows show history. The socket can follow up to six tiles and polls them in turn under the existing read quota. [Native socket protocol and reconnect limits](../../services/api/tests/logs-live.md)

Dashboard saves compile the scoped history query and store up to ten log DTOs as validation samples. The samples exclude the pagination lookahead row. PostgreSQL JSONB cannot store NUL bytes, so the persisted display samples show `␀`. The history and live responses preserve the text.

## Verification

- The authenticated save gate passed on the pinned Mesh compiler, PostgreSQL 17.11, and ClickHouse 26.3.72.6. It saved a filtered log item, checked the exact ordered cursor on tied timestamps, and compared the persisted validation samples with the HTTP rows. [Save fixture](../../services/api/dashboard/tests/verify_saves.py)
- The native socket gate verified two filtered feeds with independent positions, duplicate stream-ID rejection, tenant scope, and cancellation on revocation or deletion. The production browser build also rendered the two filtered feeds against the native socket in Chromium and WebKit through a loopback test proxy. The listener still requires the strict runtime adapter and explicit activation. [Native fixture](../../services/api/tests/verify_logs_live.py)
- The browser suite passed 70 checks across Chromium and WebKit, including saved history, exact pagination, staggered history responses before subscribing, row deduplication, socket disposal on navigation, the standalone Logs reconnect test, and production bundle isolation. Typecheck and 185 unit tests passed. [Dashboard browser fixture](../../web/e2e/dashboard-live.spec.ts)

```sh
MESHC=/path/to/pinned/meshc PG_BINDIR=/path/to/postgresql-17/bin \
  python3 -B services/api/dashboard/tests/verify_saves.py
cd web
npm run typecheck
npm test
npm run test:e2e -- e2e/dashboard-live.spec.ts e2e/logs.spec.ts \
  e2e/primitive-log_stream.spec.ts e2e/real-api.spec.ts
```
