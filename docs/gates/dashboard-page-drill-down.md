# Filtered dashboard-page links

A saved table or ranked entity row can link to another dashboard page. The link carries the context requested by `filters_from`. The destination keeps its own query sources and intersects the linked predicates with its saved and current filters. The URL preserves boolean and numeric operands and exact nanosecond time bounds. The destination time control starts at the selected range and can still be edited.

For links that select an entity, the destination applies the identity to timeline items with a matching role. Items that cannot apply a linked field or entity show an error before making a query. Malformed links show a path back to the saved page. Clearing a link restores the page defaults without saving the override.

## Verification

Chromium and WebKit passed 64 tests covering the saved dashboard, table, timeline, and production bundle. The linked-page test checks the actual destination request for a typed boolean group and a start time with a one-nanosecond offset. It also verifies that an incompatible project-wide item makes no request, that clearing the link restores both saved queries, and that an invalid project predicate produces no query or write. [Browser gate](../../web/e2e/dashboard-live.spec.ts)

```sh
cd web
npm run typecheck
npm test
npm run test:e2e -- e2e/dashboard-live.spec.ts e2e/primitive-table.spec.ts e2e/primitive-entity_timeline.spec.ts e2e/real-api.spec.ts
```
