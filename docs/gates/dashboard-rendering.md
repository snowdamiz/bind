# Live dashboard rendering

The project dashboard reads the authorized revision at `/:org/:project/dashboards`.
Each published page has a URL under `/dashboards/:page`. The view uses the
same saved layout and filter controls as the builder. A page without a time
control keeps the time window from each query.

The view starts queries as cards enter the viewport and caps concurrent requests
at six. Scalar, Series, and breakdown results render metric tiles, time series,
bars, heatmaps, and breakdown tables. Notes resolve their scalar bindings.
Metric sparklines request the period total and bucket values separately.
Breakdown tables preserve wide integer cells as decimal text.

The browser tests run against the production build. They check page navigation,
response mapping, the six-request cap, offscreen loading, time-filter refresh,
and accessibility. [Browser checks](../../web/e2e/dashboard-live.spec.ts)

```sh
cd web
npm run typecheck
npm run test:e2e -- e2e/dashboard-live.spec.ts
```

An assembled API smoke also rendered real saved charts in Chromium and WebKit
with PostgreSQL 17.11 and ClickHouse 26.3.72.6.
