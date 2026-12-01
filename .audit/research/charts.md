# Chart library fact sheet

Researched 2026-12-01. `V` = verified, read on the source this session. `U` = unverified.
Versions, dates, licenses and Solid peer ranges come from the npm registry. Commit counts come from the GitHub API. Bundle sizes were measured by bundling each library with esbuild, minified and gzipped at level 9, importing only what Bind's seven chart primitives need.

Primitives: MT `metric_tile` sparkline, TS `timeseries` with annotations, BAR `bar`, FUN `funnel`, RET `retention`, DIST `distribution`, HEAT `heatmap`.

## Comparison

| Library | Latest and license | Solid 2 binding | Covers the seven | API and agent fit | Click with datum, tooltip, annotations | Rendering and live updates | Bundle, gzip | Accessibility | 2026 activity |
|---|---|---|---|---|---|---|---|---|---|
| Apache ECharts | 6.1.0, 2026-05-19, Apache-2.0 (V) | None. `@amad3v/solid-echarts` needs Solid ^1.9, 13 downloads a week (V) | All. Funnel and heatmap series are built in (V). DIST is a bar series over buckets binned elsewhere | JSON-like `option`, typed by `EChartsOption` (U). No official JSON Schema (U). DV-World score 44.45 (V). A third-party `mcp-echarts` exists (V) | `chart.on('click')` gives `params.data` and `dataIndex` (V). Tooltip built in (U). `markLine` and `markArea` (U) | Canvas or SVG (U). `setOption` merge and large mode (U). Version 6 switches themes at run time (V) | 209 KB, 373 KB for the whole library | Generated `aria-label` and decal patterns. No keyboard navigation (V) | One release in 2026. Over 100 commits and 163 pull requests since June (V) |
| Vega-Lite with vega-embed | Vega-Lite 6.5.0, 2026-10-08. vega-embed 7.4.0, 2026-11-20. BSD-3 (V) | None (V) | All except FUN, which has no mark (V). Bin and quantile transforms exist (V) | Pure JSON with an official draft-07 JSON Schema (V). DV-World 46.31, with the highest layout error rates (V) | `view.addEventListener(type, (event, item))` (V). Tooltip plugin and rule layers (U) | Canvas or SVG (U). Incremental `view.change` change sets (V) | 298 KB, including the run-time compiler | ARIA roles, and `description` becomes the label. No keyboard (V) | About 150 commits since June (V) |
| Observable Plot | 0.6.19, 2026-11-05, ISC (V) | None (V) | All except FUN (U) | JavaScript calls with accessor functions, not JSON (U) | No click API. A pointer `input` event and `plot.value` (V). `tip` mark (V) | SVG only. A full redraw on each update (U) | 92 KB | ARIA options (U). No keyboard (U) | Still 0.x. 14 commits since June (V) |
| AG Charts Community | 14.3.0, 2026-11-04. MIT, Enterprise is commercial (V) | None. React only (V) | Heatmap, funnel and histogram are Enterprise only (V). Cross lines are in Community (V) | JSON options (U). An official AI coding skill and Markdown docs since 14.1 (V) | Node click and tooltip (U). Cross lines (V) | Canvas (U). Version 13 added high-frequency updates (V) | 411 KB, all Community modules | Keyboard and screen reader support in Community (V) | 12 releases in 2026 (V) |
| Unovis | 1.8.1, 2026-11-10, Apache-2.0 (V) | `@unovis/solid` needs Solid ^1.9 (V) | Heatmap, annotations and plot lines. No funnel or histogram component (V) | TypeScript config with accessors (U). `@unovis/mcp` exists (V) | Event map (U). Tooltip and crosshair (V) | SVG (U) | 67 KB | Pattern fills in 1.7. Keyboard support is the app's job (V) | 54 releases in 2026 (V) |
| Chart.js | 4.6.2, 2026-11-23, MIT (V) | Wrappers need Solid ^1.8 or ^1.9 (V) | Line and bar. Heatmap, funnel and annotations need plugins (U). `chartjs-chart-matrix` 3.1.0 (V) | JSON-like config with many examples (U) | `onClick` and an element lookup (U) | Canvas (V) | 62 KB without plugins | The app adds labels and fallback content (V) | Active (V) |
| uPlot | 1.6.32, 2025-03-14, MIT (V) | `@dschz/solid-uplot` declares `>=1.6.0`, untested on Solid 2 (V) | TS only (U) | Imperative (U) | Hooks (U) | Canvas, the fastest here (U) | 22 KB | Minimal (U) | No npm release in 2026 (V) |
| Plotly.js | 4.3.1, 2026-11-27, MIT (V) | None (V) | All, including a funnel trace (U) | JSON data and layout (U). DV-World 49.76 (V) | `plotly_click` (U) | SVG and WebGL (U) | 361 KB for the basic partial bundle (V) | Weak (U) | Active (V) |
| Highcharts | 13.1.1, 2026-09-20. A paid license for public apps (V) | None (V) | All, through modules (V) | JSON options with many examples (U) | Point events (U) | SVG, with a WebGL boost module (U) | 154 KB | Keyboard, screen reader and sonification (V) | Active (V) |
| AntV G2 | 5.4.9, 2026-12-01, MIT (V) | None | Broad (U) | Spec-style options. AntV runs an MCP chart server (V) | (U) | Canvas or SVG (U) | Not measured | Weak (U) | Active (V) |

Solid 2.0.0 was published on 2026-11-17 (V). No chart library has an official Solid 2 adapter. Recharts 3 is React only and LayerChart is Svelte only.

ECharts has the most adoption among the framework-free libraries: 10.5 million downloads a week, against 2.4 million for Vega-Lite and 2.3 million for AG Charts (V).

## Conclusions

- Keep ECharts. It is the only free library that draws all seven primitives without a plugin or a paid tier, and its typed option object is familiar to coding agents.
- The dashboard agent emits Bind's own `ItemSpec`, not a chart library's spec, so a library's JSON spec does not help the run-time agent. The wrapper maps each primitive to an ECharts option.
- The DV-World benchmark of 2026 shows no clear winner for model-written chart code: 44.45 on ECharts, 46.31 on Vega-Lite and 49.76 on Plotly for Gemini-3-Pro (V).
- ECharts has no keyboard navigation (V). The wrapper needs one shared keyboard layer: a focusable container, arrow keys that step through points with `dispatchAction` and `showTip` or `highlight`, Enter for the drill-down, and a visually hidden data table.
- `setOption` merge rules, `notMerge` and `replaceMerge`, can go wrong in live updates. The wrapper fixes one rule and tests it.
- ECharts shipped one release since 6.0 in July 2025, while its repository stays active. That is a pace risk, not an abandonment risk.
- Do not use a community Solid wrapper for ECharts. None supports Solid 2. The project's own wrapper is about 100 lines of `onMount` and `ResizeObserver`.

## Sources

- npm registry and the npm downloads API
- https://echarts.apache.org/handbook/en/basics/release-note/v6-feature
- https://echarts.apache.org/handbook/en/best-practices/aria
- https://echarts.apache.org/handbook/en/concepts/event
- https://vega.github.io/schema/vega-lite/v6.json
- https://vega.github.io/vega/docs/api/view/
- https://vega.github.io/vega/docs/marks/
- https://raw.githubusercontent.com/observablehq/plot/main/docs/interactions/pointer.md
- https://raw.githubusercontent.com/observablehq/plot/main/CHANGELOG.md
- https://www.ag-grid.com/charts/javascript/community-vs-enterprise/
- https://www.ag-grid.com/charts/javascript/funnel-series/
- https://www.ag-grid.com/charts/javascript/histogram-series/
- https://www.ag-grid.com/charts/javascript/axes-cross-lines/
- https://www.ag-grid.com/charts/javascript/accessibility/
- https://blog.ag-grid.com/whats-new-in-ag-charts-13/
- https://blog.ag-grid.com/whats-new-in-ag-charts-14-1/
- https://community.f5.com/t/unovis-1-7-0-ai-powered-chart-generation-server-side-rendering-and-new-chart-components/77405
- https://unovis.dev/docs/intro
- https://www.chartjs.org/docs/latest/general/accessibility.html
- https://shop.highcharts.com/faq
- https://www.highcharts.com/docs/accessibility/accessibility-module
- https://app.unpkg.com/plotly.js@3.3.1/files/dist/README.md
- https://arxiv.org/html/2604.25914
