# T3.1.6 GitHub repository picker browser gate

The GitHub step opens after project creation at `/:org/:project/onboarding/repo`. **Connect later** opens SDK installation. Owners and admins can return from the SDK screen. New projects can copy their ingest keys on the GitHub step before the browser leaves Bind.

The browser uses the organization role from the active session. It accepts a single positive decimal installation ID and keeps both installation and repository IDs as strings. It reads the repository list for the current project and submits only the explicitly selected repository IDs. Linked rows reflect the list and the server's link receipt. A callback query alone triggers a read.

## Verification

Verified on 2026-11-27 on Apple Silicon, macOS 27.0.1, Node 26.13.1 and Playwright 1.65.1. Run from `web/` with Playwright's Chromium and WebKit installed.

```sh
npm run typecheck
npm test
npm run build
npx playwright test e2e/github-connection.spec.ts e2e/onboarding.spec.ts e2e/accessibility.spec.ts \
  e2e/primitive-heatmap.spec.ts e2e/primitive-log_stream.spec.ts --workers=2
```

The picker spec uses the production bundle in Vite preview with intercepted API responses and a synthetic GitHub navigation. The cases cover keyboard start, selection, submit and continue, the closed request bodies and CSRF header, malformed provider URLs and callback IDs, and adjacent repository IDs above JavaScript's safe integer limit. They cover denied roles, a server refusal, a caller change, a held result after project navigation, read and link retries, a mismatched link receipt, and a singleton that requires manual selection in the browser. Axe checks the picker. The fixture onboarding and accessibility specs cover the skip path and the ingest key disclosure.

A separate loopback HTTP check served the production bundle in both engines. The server received the fixture's HttpOnly, SameSite=Lax session cookie on the start, callback, list and link requests. It checked the mutation Origin and CSRF headers, sent a real HTTP 303 from its callback fixture, and verified the exact request bodies. GitHub navigation was intercepted. All provider and API data in these checks was synthetic.

Typecheck and the production build passed. All 186 unit tests passed. The focused browser run passed 91 tests, including all 14 picker runs. The WebKit clipboard read-back check was skipped. The full four-worker browser run passed 373 tests and skipped the same check. Two WebKit fixtures timed out in that run, `heatmap states in dark` and `live data, wrapping and older cursor`. Both passed in the focused rerun. The two fixture specs also passed on the unchanged `2c88c8d` base in a focused WebKit run.

## Scope

This receipt covers the browser contract. Live GitHub, production cookie and CORS configuration, callback authorization, trusted singleton linking, repository indexing, and uninstall cleanup require server or live integration evidence. The SDK screen is the return path for this patch. Project Settings belongs to the commercial track.
