# Alert list story

From `web/`:

```sh
npm run typecheck
npx playwright test --config fixture/primitives/alert_list/playwright.config.ts
```

The focused config inherits the repository's Chromium and WebKit projects and
runs the synthetic story on Vite's fixture-mode dev server. It does not require
an incident API. All six states are captured in both themes on macOS; other
platforms attach screenshots using the chart fixture convention.

Shared fixture integration handoff: register
`fixture/primitives/alert_list/index.html` in the shared fixture build input,
remove the focused config and the corresponding metadata-based skip in the spec,
and run the normal repository Playwright workflow. No shared config is changed
by this per-kind task.

The dashboard data adapter must supply typed incidents and a clock value; an
empty rules array means all rules, while an empty states array matches none.
Acknowledged incidents remain open. The incident detail route is provisional
until the alerts page owns that route.
