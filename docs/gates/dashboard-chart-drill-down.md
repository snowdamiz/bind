# Saved chart drill-down

Click a bar or time series point, or open **Drill down** beneath the chart and select the corresponding link. Both actions open the configured Logs view or dashboard page. The selection narrows the effective query's scope filters to the selected group when the link requests group context.

A bar uses the exact `window` from the query response. A time series uses the intersection of the plotted bucket and `window`, based on the returned `interval_seconds`. The series query shifts previous-period events forward before it calculates buckets. The link subtracts the exact window duration from both clipped bounds for a previous-period point.

Other bars and empty points have no destination. A link that requests group context requires fields and values the target can represent. A link that requests time requires the server window, and a time series point also requires a bucket interval and period. Entity timeline links require a selected event-row identity.

## Verification

The production web build ran against loopback API mocks on macOS arm64 with Node 26.13.1 and the pinned Playwright 1.65.1 browsers, Chromium revision 1255 and WebKit revision 2388. The chart tests click real SVG marks and activate native links by keyboard. They assert the `/v1/projects/42/logs/query` body for both chart types, including scoped service equality, clipped nanosecond bounds, and both ends of the previous-period window. They also cover Other, missing groups and measures, and a response that omits `interval_seconds`. [Browser tests](../../web/e2e/dashboard-chart-drill-down.spec.ts)

Type checking, 186 unit tests, and all 102 browser tests passed on the combined branch. The additional live dashboard checks verified that a bar click transfers a typed group to a saved page and that parser annotations render alongside scoped chart data. The browser command uses one worker because concurrent Vite fixtures can share the optimizer cache. A four-worker run returned HTTP 504 `Outdated Optimize Dep` for the dark table fixture in each browser. [Integrated browser tests](../../web/e2e/dashboard-live.spec.ts)

```sh
cd web
npm ci --offline --no-audit --no-fund
npm run typecheck
npm test
BIND_E2E_BASE_PORT=46341 npm run test:e2e -- \
	e2e/dashboard-chart-drill-down.spec.ts e2e/dashboard-live.spec.ts \
	e2e/primitive-bar.spec.ts e2e/primitive-timeseries.spec.ts \
	e2e/primitive-table.spec.ts e2e/primitive-entity_timeline.spec.ts \
	e2e/dashboard-inspect.spec.ts e2e/real-api.spec.ts --workers=1
```
