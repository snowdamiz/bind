# Dashboard chart wrapper gate (T5.3.1)

**Verdict:** Pass for representative line and bar rendering, labels, formatting, live theme changes, resize, reactive data updates and remounting in Chromium and WebKit on macOS arm64, 2026-11-26.

Run from `web/`:

```sh
npm ci
npm run test:e2e -- e2e/charts.spec.ts
npm run check
```

- Typecheck passed; 132 unit tests passed.
- Full Playwright run: 127 passed, one skipped (128 total).
- The first parallel full-suite run had a Chromium log-filter assertion failure; the final full run passed without a change to the log code.
- Four browser-specific light and dark snapshot baselines are checked in under [charts.spec.ts-snapshots](../../web/e2e/charts.spec.ts-snapshots/). On non-macOS hosts the same functional assertions run and screenshots are attached to the report; pixel comparison requires a platform-specific baseline.
- The fixture build is isolated in `dist-fixture`; the production `dist` contains no chart fixture page.

The wrapper registers the ECharts core modules for lines (including areas), bars (including histograms), funnels and heatmaps. The visual gate qualifies line and bar fixtures only; multi-series color-blind distinguishability and the other chart kinds have not been separately qualified.
