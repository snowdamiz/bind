# Solid 2.0 frontend fact sheet

Researched 2026-11-26. `V` = verified, read on the source this session. `U` = unverified. `I` = my inference from verified facts.
Versions, peer ranges and publish dates come from the npm registry JSON at `https://registry.npmjs.org/<package>`, written below as `npm:<package>`.

## Sources

| ID | URL |
|---|---|
| S1 | https://github.com/solidjs/solid/releases/tag/solid-js%402.0.0 |
| S2 | https://www.solidjs.com/blog/solid-2-0-the-long-hold/ |
| S3 | https://docs.solidjs.com/migration/from-solid-1 |
| S4 | https://docs.solidjs.com/migration/from-solid-start |
| S5 | https://docs.solidjs.com/migration/from-solid-router |
| S6 | https://github.com/solidjs/solid-router/releases |
| S7 | https://github.com/solidjs/solid/raw/refs/heads/main/packages/solid/CHANGELOG.md |
| S8 | https://github.com/solidjs/solid/issues (open, created after 2026-11-15) |
| S9 | https://github.com/solidjs/solid-vite-plugin/blob/main/README.md |
| S10 | https://github.com/TanStack/router/releases |
| S11 | https://tanstack.com/blog/tanstack-start-solid-v2 |
| S12 | https://raw.githubusercontent.com/TanStack/query/solid-query-v6-pre/packages/solid-query/CHANGELOG.md |
| S13 | https://github.com/solidjs/solid-start/releases and the GitHub repo API for `solidjs/solid-start` |
| S14 | https://github.com/kobaltedev/kobalte/releases |
| S15 | https://github.com/chakra-ui/ark/pull/4266 |
| S16 | https://github.com/corvudev/corvu/issues/106 |
| S17 | https://github.com/stefan-karger/solid-ui (README on `main`) |
| S18 | https://github.com/TanStack/table/pull/6648 |
| S19 | https://github.com/TanStack/virtual/pull/1350 |
| S20 | https://github.com/TanStack/form/pull/2464 |
| S21 | https://workos.com/docs/reference/authkit/session-tokens |
| S22 | https://clerk.com/docs/quickstarts/javascript |
| S23 | https://tanstack.com/router/latest/docs/framework/solid/overview |

## 1. Solid 2.0

| Fact | Mark | Source |
|---|---|---|
| `solid-js@2.0.0` published 2026-11-17 05:19 UTC. Blog post dated 2026-11-16. GitHub release "v2.0.0 - The Long Hold" dated 17 Nov. | V | npm:solid-js, S2, S1 |
| `latest` is 2.0.4, published 2026-11-25. Four patch releases in 8 days (2.0.1 Nov 18, 2.0.2 and 2.0.3 Nov 19, 2.0.4 Nov 25). | V | npm:solid-js |
| Solid 1 continues as `solid-js@v1-latest` = 1.9.20 (2026-11-19), docs at v1.solidjs.com. | V | npm:solid-js, S1 |
| Removed: `createResource`, `batch`, `startTransition`, `on`, `produce`, `createComputed`, `createMutable`. | V | S1, S2 |
| Packages. `solid-js/web` becomes `@solidjs/web`. `solid-js/store` is gone, `createStore` imports from `solid-js`. `jsxImportSource` is `@solidjs/web`. | V | S3 |
| Async. A `createMemo` may return a Promise or async iterator. `createResource` becomes an async memo. `refetch()` becomes `refresh(x)`. `resource.loading` becomes `isPending(() => x())`. `.latest` becomes `latest(x)`. | V | S3 |
| Boundaries. `Suspense` becomes `Loading`. `ErrorBoundary` becomes `Errored`. `SuspenseList` becomes `Reveal`. After first render, later updates are held and old content stays on screen. | V | S3 |
| Held updates. A write to an async computation's input waits for its next answer, with the other writes of that update. Shared inputs can wait for the slowest fetch. | V | S3 |
| Writes. Setters are staged and commit on the next microtask. A read right after a set returns the old value. `flush()` forces a sync commit. Dev mode rejects writes in component bodies and memos. | V | S3 |
| Effects. `createEffect(compute, effect)` is split. Compute tracks and must not write. `onMount` becomes `onSettled`. `on(...)` is gone. | V | S3 |
| Stores. Setters take a mutable draft. Path arguments and `produce` are gone. `unwrap` becomes `snapshot`, `mergeProps` becomes `merge`, `splitProps` becomes `omit`. | V | S3 |
| Mutations. `action` takes a generator. Optimistic state uses `createOptimistic` and `createOptimisticStore`. Transitions (`useTransition`) are gone. | V | S3 |
| JSX. `classList`, `use:`, `on:`, `attr:`, `bool:` are removed. `Index` becomes `For keyed={false}`. `Context.Provider` becomes the context component. Lowercase `onclick` no longer binds an event. Props read at the top level of a component body lose reactivity and warn. | V | S3 |

Rough edges reported since release.

| Fact | Mark | Source |
|---|---|---|
| 20 open issues were opened between Nov 20 and Nov 26. Several name 2.0.3 or 2.0.4. | V | S8 |
| Non-keyed `<Show>` halts with a "Stale read" error during an async close (#5160, 2.0.3). | V | S8 |
| Keyed `reconcile` gives matched rows new proxies, so a reference-keyed `<For>` remakes them (#5220). Rows never render when a memo from `latest(asyncMemo)` feeds a second async memo (#5211). Both on 2.0.4. | V | S8 |
| Optimistic ("guess") rows have several open bugs: empty rows, remounts, a crash before the first answer (#5118, #5136, #5192, #5202). | V | S8 |
| Lowered `<Show>`, the production default, can show a different screen than dev `<Show>` (#5092). | V | S8 |
| Optimistic writes always revert when the action settles. The first 2.0 examples implied otherwise and were corrected in 2.0.4. 2.0.1 fixed frozen objects in stores. 2.0.4 fixed SSR hydration of projections and async iterables. | V | S7 |
| Explicit `undefined` now overrides defaults in `merge`. Kobalte had to patch several components for this. | V | S3, S14 |

## 2. Routers

| | `@solidjs/router` | `@tanstack/solid-router` |
|---|---|---|
| Latest stable | 2.0.1, 2026-11-20. V, npm | 1.170.43, 2026-10-22. V, npm |
| Solid 2 in stable | Yes. Peers `solid-js ^2.0.0`, `@solidjs/web ^2.0.0`. `filesystem-routing` peer is optional. V, npm | No. Stable peers `solid-js ^1.9.10`. V, npm |
| Solid 2 pre-release | n/a | `rc` tag 2.0.0-rc.12, 2026-11-23, peers `solid-js >=2.0.1 <3.0.0`. V, npm, S10 |
| Stable date for Solid 2 | Shipped 2026-11-17. V, S6 | Not found. Releases page gives no date. V, S10 |
| Route type safety | `Router.paths` typed path proxy from the route tree. `defineRoutes` keeps literal paths. Params typed as `string`. V, S5, S6 | "100% inferred TypeScript support", typed navigation. V, S23 |
| Search params | Optional synchronous Standard Schema validator types them. Without it they are raw strings. Async validation unsupported. V, S5 | Typed, validated, JSON parsed and serialized, "first-class". V, S23 |
| Nested layouts | `children` arrays, pathless layout routes, parent renders `props.children`. V, S5 | Nested and pathless layout routes. V, S23 |
| Lazy routes | `children` thunk `() => import(...)`. V, S5 | Code splitting. U, not read this session |
| Data loading | `query` (keyed cache, dedup, `.key` revalidation) read inside `createMemo`. Route `preload`. `createAsync` removed. V, S5 | Route loaders with built-in SWR cache. V, S23 |
| Preloading | Link preloading is off by default. Enable with `preloadLinks: intentPreload()`. V, S5 | Automatic route prefetching. V, S23 |
| Maintenance | Repo pushed 2026-11-20, 32 open issues. 2.0.1 patch three days after 2.0.0. V, GitHub API, S6 | Repo pushed 2026-11-26, 847 open issues, RC cut 2026-11-23. V, GitHub API, S10 |
| Risk | Whole API is new. Setup moved from JSX `<Route>` to `createRouter({ routes })`. `<A>`, `Navigate`, `useSubmission` removed. V, S5 | rc.12 depends on `@solidjs/meta ^0.29.4` and `@solid-primitives/refs ^1.0.8`, both Solid 1 lines. V, npm. Whether that breaks is not tested. |

Other routers. Not found. Searched npm and the solidjs org for a third maintained Solid 2 router and found none.

Recommendation. `@solidjs/router` 2.0.1. It is the only router with a stable Solid 2 release, and it now has typed paths and schema-typed search params, which was the old reason to prefer TanStack. Its `query` is the keyed cache the docs point to for data. Revisit TanStack Router when its 2.0 goes stable, since its search-param handling is richer (I).

## 3. Meta-frameworks

| Fact | Mark | Source |
|---|---|---|
| Blog says "We retired our metaframework SolidStart". | V | S2 |
| "Released SolidStart 2 runs on Solid 1 and does not support Solid 2." "Do not install Solid 2 into an existing SolidStart application." | V | S4 |
| `@solidjs/start` latest is 2.2.3, 2026-11-16, peers `solid-js ^1.9.15`. Repo is not archived and was pushed 2026-11-18. | V | npm:@solidjs/start, S13 |
| "SolidStart will keep getting maintenance releases." Seen only in secondary coverage. | U | search summary, no primary source found |
| "Start mode" is a serving mode of `@solidjs/vite-plugin` 3 (`start: true`, plus `ssr: true` for streaming SSR). It "is not SolidStart". It picks no router and has no sessions or auth. Without `ssr` it is "client mode (experimental)". | V | S4, S9 |
| For a client-rendered app without server functions the docs point to the `solid-v2/bare` template. | V | S4 |
| So all three reports are partly right. SolidStart is retired as the path for Solid 2, still published for Solid 1, and replaced by a plugin mode. | I | S2, S4, S13 |
| `@tanstack/solid-start` for Solid 2 is `rc` 2.0.0-rc.12, 2026-11-23. Stable is 1.169.7 on the Solid 1 line. | V | npm:@tanstack/solid-start, S10 |
| A plain Vite SPA is the right call here. Nothing in the app needs SSR, the backend is separate, and both server options are experimental or RC. Use plain `solidPlugin()` with an `index.html`, not start mode. | I | S9, S4 |

## 4. Data fetching

| Fact | Mark | Source |
|---|---|---|
| `@tanstack/solid-query` stable is 5.108.4, peers `solid-js ^1.6.0`. No stable Solid 2 adapter. | V | npm:@tanstack/solid-query |
| Solid 2 adapter is `rc` 6.0.0-rc.6, 2026-11-18, peers `solid-js ^2.0.0`, `@solidjs/web ^2.0.0`. | V | npm, S12 |
| v6 docs on the pre-release branch still describe `createResource` and `Suspense`. Docs are stale. | V | TanStack/query branch `solid-query-v6-pre`, `docs/framework/solid/overview.md` |
| Solid core has async memos, `refresh`, `isPending`, `latest`, `action`, optimistic stores. It has no stale-time or garbage-collected query cache. | V for the APIs, I for the absence | S3 |
| Router `query` gives keyed dedup and revalidation by key. | V | S5 |
| Same-input `refresh()` and polling re-asks reveal silently and do not read as pending. | V | S7 (2.0.0 notes) |
| A memo can return an async iterator, so a stream is a first-class reactive source. | V | S1, S3 |
| Pattern. Router `query` plus async memos for request data. `refresh` on a timer for polling. An async-iterator memo, or a store appended from an SSE or WebSocket handler, for the log stream and chat tokens. `action` plus `createOptimisticStore` for mutations. Add TanStack Query 6 only if stale times, infinite queries or persistence are needed, and only once it is stable. | I | S3, S5, S12 |

## 5. UI components

| Library | Stable | Solid 2 status | Mark | Source |
|---|---|---|---|---|
| Kobalte `@kobalte/core` | 0.13.14, peers `solid-js ^1.9.8` | Alpha only. 2.0.0-alpha.5, 2026-11-20, peers `^2.0.0`. | V | npm, S14 |
| Ark UI `@ark-ui/solid` | 5.40.1, 2026-11-23, peers `solid-js >=1.6.0` | Not released. v6 branch moved to Solid 2 only (PR merged). Published `next` 6.0.0-next.0 predates it and peers Solid 1. Its base `@zag-js/solid` has `next` 2.0.0-next.4 peering `solid-js >=2.0.0-rc.19`. | V | npm, S15 |
| corvu | 0.7.2, 2025-01-24, peers `solid-js ^1.8` | No. Third-party fork `@corvu-next/*` 0.1.5 pins `solid-js 2.0.0-beta.19` exactly, so it does not install on stable. | V | npm, S16 |
| solid-ui (shadcn port) | v1 at tag `v1-final`, built on Kobalte and Solid 1 | v2 targets Solid 2 on `@ui-sdk/solid`. README warns it "should not yet be treated as a stable production release". | V | S17 |
| `@ui-sdk/solid` | none | 0.1.0-beta.17, 2026-11-24, peers `^2.0.0`. Beta. | V | npm |
| `solid-sonner` (toasts) | 1.0.0, 2026-11-19, peers `^2.0.0` | Yes. | V | npm |
| `@solid-primitives/*` | utils 7.0.1, resize-observer 4.0.0, storage 5.0.0, all peer `^2.0.0` | Yes. | V | npm |
| `lucide-solid`, `solid-transition-group` | 1.81.0 (2026-11-26) peers `^1.4.7`. 0.3.0 peers `^1.6.12` | No. Import SVGs directly, use CSS transitions. | V | npm |

No headless component kit has a stable Solid 2 release. Kobalte alpha is the nearest.

## 6. Charts

| Library | Version | Solid peer | Fits | Mark | Source |
|---|---|---|---|---|---|
| Apache ECharts | 6.1.0, 2026-05-19 | none | time series, bar, funnel, heatmap, sparkline | V for version and no peer. U for chart types | npm:echarts |
| uPlot | 1.6.32, 2025-03-14 | none | fast time series and sparklines. No funnel or heatmap built in | V for version. U for chart types | npm:uplot |
| Observable Plot | 0.6.19, 2026-11-05 | none | bar, heatmap (cell marks), line. Static SVG | V for version. U for chart types | npm:@observablehq/plot |
| Chart.js | 4.6.2, 2026-11-23 | none | line, bar. Funnel and heatmap need plugins | V for version. U for chart types | npm:chart.js |
| Unovis `@unovis/ts` | 1.8.1, 2026-11-10 | none | framework-free core | V | npm |
| Unovis `@unovis/solid` | 1.8.1 | `solid-js ^1.9.0` | Solid 1 only | V | npm |
| `solid-chartjs`, `echarts-solid`, `solid-echarts` | 1.3.11 (2024-07), 0.2.0 (2024-09), 0.0.4 (2023-08) | `^1.7.5`, `^1.8.22`, `*` | Solid 1 only, stale | V | npm |

No Solid-native chart library supports Solid 2. ECharts, uPlot, Plot, Chart.js and `@unovis/ts` have no Solid dependency, so they carry no Solid version risk (V, registry shows no peers). A wrapper is a `ref`, an `onSettled` that creates the chart, a split effect that calls `setOption` or `setData`, and a cleanup. I did not run one this session (I).

## 7. Other building blocks

| Need | Library | Stable | Solid 2 status | Mark | Source |
|---|---|---|---|---|---|
| Table | `@tanstack/solid-table` | 9.3.1, 2026-10-12, peers `solid-js >=1.3` | No. Solid 2 port is open PR #6648, planned as v10. The `>=1.3` range lets it install on Solid 2 but it is not ported. | V | npm, S18 |
| Virtual list | `@tanstack/solid-virtual` | 3.13.55, 2026-11-22, peers `^1.3.0` | No. Open PR #1350. | V | npm, S19 |
| Virtual list | `virtua` | 0.56.0, 2026-11-25, peers `solid-js >=2.0` | Yes. | V | npm |
| Virtual list | `@solid-primitives/virtual` | 1.0.1, 2026-11-19, peers `^2.0.0` | Yes. | V | npm |
| Grid | `gridstack` | 14.1.1, 2026-11-17, no peers | Framework-free. | V | npm |
| Grid | `solid-gridstack` | 0.0.4, 2022-10-31 | Abandoned. | V | npm |
| Drag | `@atlaskit/pragmatic-drag-and-drop` | 4.0.0, 2026-09-24, no peers | Framework-free. Drag only, no resize. | V | npm |
| Drag | `@thisbeyond/solid-dnd`, `@dnd-kit/solid` | 0.7.5 (2023), 0.5.3 (2026-10-31) | No. Both peer Solid 1. | V | npm |
| SQL viewer | `codemirror` 6.0.2, `@codemirror/lang-sql` 6.10.0 | no peers | Framework-free. | V | npm |
| SQL viewer | `solid-codemirror` | 3.0.0, 2026-11-18, peers `solid-js ^2.0.0` | Yes. | V | npm |
| Forms | `@formisch/solid` | 1.3.0, 2026-10-31, peers `>=1.6 <2 \|\| >=2.0.0-0 <3` | Yes by peer range. | V | npm |
| Forms | `@tanstack/solid-form`, `@modular-forms/solid`, `@felte/solid` | 1.33.6 peers `^1.9.9`. 0.25.1 (2025-03). 1.2.14 (2024-10) | No. TanStack port is open PR #2464 on `alpha`. | V | npm, S20 |
| Markdown | `solid-markdown` | 2.1.1, 2025-11-29, peers `^1.6.0` | No. | V | npm |
| Markdown | `marked` 18.3.0, `markdown-it` 15.0.3 | no peers | Framework-free. Render to HTML, sanitize, set `innerHTML`. | V for versions. I for the pattern | npm |
| Chat client | `@ai-sdk/solid`, `@tanstack/ai-solid` | 1.2.13 (2025-05), 1.1.1 (2026-11-20) | No. Both peer Solid 1. | V | npm |
| Head tags | `@solidjs/meta` | 2.0.0, 2026-11-17, peers `^2.0.0` | Yes. | V | npm |
| Errors | `@sentry/solid` | 11.19.0, 2026-11-26, peers `solid-js ^1.8.4 \|\| ^2.0.0` | Yes. | V | npm |

## 8. Testing and tooling

| Tool | Fact | Mark | Source |
|---|---|---|---|
| Vite plugin | `@solidjs/vite-plugin` 3.0.1, 2026-11-17. Replaces `vite-plugin-solid`. Peers `vite ^8 \|\| ^9`, `solid-js ^2.0.0`. Needs Node `>=22.12.0`. Vite is at 8.4.0. | V | npm, S3, S9 |
| Old plugin | `vite-plugin-solid` latest 2.11.17 peers `solid-js ^1.7.2`. Do not use on Solid 2. | V | npm |
| Vitest | 5.1.2, 2026-11-25. Plugin injects Vitest config but no longer sets `test.environment`. Set `jsdom` or `happy-dom`. Call `flush()` after setters before asserting. | V | npm:vitest, S3, S9 |
| Testing library | `@solidjs/testing-library` latest 0.8.10 (2024-09-25) peers `solid-js >=1.0.0`. Solid 2 line is `next` 1.0.0-rc.2, 2026-10-21. No stable. README does not mention Solid 2. | V | npm, repo README |
| Playwright | `@playwright/test` 1.65.1, 2026-11-13. Framework-free. | V | npm |
| Devtools | `solid-devtools` 0.34.5, 2026-01-21, peers `solid-js ^1.9.0`. Repo last pushed 2026-01-21. No Solid 2 support. | V | npm, GitHub API |
| Devtools | `@solidjs/start-devtools` 1.0.1, 2026-11-20, peers `^2.0.0`. A dev toolbar for errors and server function calls. Detected by start mode only. | V | npm, S9 |
| Diagnostics | Dev builds report reactive mistakes with stable codes and a repair guide shipped in `node_modules/solid-js/skills/`. | V | S7 |

## 9. Auth on the client

No provider ships an official Solid SDK. `@clerk/solid`, `@clerk/solidjs`, `@auth0/auth0-solid` and `@workos-inc/authkit-solid` return 404 on npm (V).

| Provider | Browser package | Fact | Mark | Source |
|---|---|---|---|---|
| WorkOS AuthKit | `@workos-inc/authkit-js` 0.20.5, 2026-10-29, no peers | Access token is a JWT. Any backend verifies it against `https://api.workos.com/sso/jwks/<clientId>`. Docs show JWKS helpers for Go, Python, Ruby, PHP, Java. The client-only guide documents `authkit-react` only, so `authkit-js` usage was not read. | V | npm, S21 |
| Clerk | `@clerk/clerk-js` 6.48.0, 2026-11-25, no peers | Quickstart covers a plain Vite vanilla app. Backend JWT verification by JWKS was not read (U). | V | npm, S22 |
| Clerk | community `clerk-solidjs` 2.0.10, 2025-01-07 | Peers Solid 1 and SolidStart. Not usable. | V | npm |
| Auth0 | `@auth0/auth0-spa-js` 2.30.0, 2026-10-29, no peers | "Authorization Code Grant Flow with PKCE" for SPAs. Backend verifies JWT by JWKS. | V for package. U for backend | npm |
| Stytch | `@stytch/vanilla-js` 6.4.0, 2026-11-16, no peers | Framework-free client. | V for package. U for backend flow | npm |
| Supabase Auth | `@supabase/supabase-js` 2.119.2, 2026-11-19, no peers | Framework-free client. Fits best when Supabase is also the database. | V for package. I for the fit | npm |

All five work from a plain SPA through a framework-free package. A small Solid context around the client is the whole integration (I).

## 10. Not ready for Solid 2.0 in a stable release

| Library | State on 2026-11-26 | Workaround |
|---|---|---|
| `@tanstack/solid-router`, `@tanstack/solid-start` | 2.0.0-rc.12 | Use `@solidjs/router` 2.0.1 in a plain Vite SPA |
| `@solidjs/start` | Solid 1 only, retired for Solid 2 | Plain Vite SPA, or plugin start mode later |
| `@tanstack/solid-query` | 6.0.0-rc.6 | Router `query` plus async memos, or pin the RC |
| `@kobalte/core` | 2.0.0-alpha.5 | Pin the alpha, or write the few primitives needed |
| `@ark-ui/solid`, `@zag-js/solid` | v6 unreleased, zag `next` | Wait, or use Kobalte alpha |
| corvu | Solid 1 only, fork pinned to a beta | Kobalte alpha has Dialog, Popover, Resizable |
| solid-ui | v2 marked not production-ready | Copy components and own them |
| `@tanstack/solid-table` | open PR | Drive `@tanstack/table-core` directly, or plain `<For>` tables |
| `@tanstack/solid-virtual` | open PR | `virtua` or `@solid-primitives/virtual` |
| `@tanstack/solid-form`, `@modular-forms/solid`, `@felte/solid` | open PR, Solid 1 only | `@formisch/solid` |
| `@unovis/solid`, `solid-chartjs`, `echarts-solid` | Solid 1 only | Framework-free core with an own wrapper |
| `@thisbeyond/solid-dnd`, `@dnd-kit/solid`, `solid-gridstack` | Solid 1 only | `gridstack` directly |
| `solid-markdown` | Solid 1 only | `marked` or `markdown-it` plus a sanitizer |
| `@ai-sdk/solid`, `@tanstack/ai-solid` | Solid 1 only | Read the stream with `fetch` and an async iterator |
| `lucide-solid`, `solid-transition-group` | Solid 1 only | Raw SVG imports, CSS transitions |
| `@solidjs/testing-library` | 1.0.0-rc.2 | Pin the RC. Lean on Playwright |
| `solid-devtools`, `clerk-solidjs` | Solid 1 only | Built-in dev diagnostics. `@clerk/clerk-js` directly |

## Assumptions

| Assumption | Verdict |
|---|---|
| Solid 2.0 is stable as of November 2026. | True, with a caveat. Stable since 2026-11-17, nine days old, at 2.0.4, with 20 fresh open bugs in async, optimistic and `Show` paths. |
| A Vite SPA with a client router is the conventional setup. | True. The docs name a bare client-rendered template. The plugin's own "client mode" under start mode is experimental, so use the plain plugin. |
| Framework-free chart libraries work through a thin wrapper. | Partly verified. None has a Solid dependency. The wrapper was not built or run this session. |
