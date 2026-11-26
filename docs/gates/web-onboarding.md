# Web onboarding gate (T1.8.2)

- **Check.** The install page updates within 5 seconds of the first record (`docs/plan/21-task-breakdown.md`, T1.8.2).
- **Verdict.** Pass against the fixture API in Chromium and WebKit. Not yet run against the real `api`, which does not serve the install routes yet.
- **Commit.** `419d31a`, measured 2026-11-26.
- **Machine.** darwin 27.0.0 arm64, Node v26.13.1, Playwright 1.65.1 with Chromium 1255 and WebKit 2388.

## What the test does

`web/e2e/onboarding.spec.ts`, test "a new account names its organization and project, installs the SDK, and sees its first log within 5 seconds", runs against the production build served by `vite preview --mode fixture`, with the production Content Security Policy.

1. It signs in by email as a new account with no organization, and lands on `/new`.
2. It creates the organization and project through `POST /v1/onboarding`, with the session's `X-CSRF-Token`.
3. It reads the server key from the Node snippet and the public key from the Swift snippet, and checks the Swift snippet never holds the server key.
4. It sends one record to `POST /__fixture/ingest` with the server key. The fixture pushes it over the install page's WebSocket.
5. It starts a clock when the fixture answers 202 and stops it when the "First log received" panel is visible. The assertion fails past 5,000 ms.

The time covers the push, the parse, the render and Playwright's polling. It does not cover the real pipeline, where `gateway`, `loader` and the `api` poll of once per second (section 13) come before the push.

## Results

`npx playwright test e2e/onboarding.spec.ts -g "within 5 seconds" --repeat-each=10`, 20 of 20 passed. Each run writes `first-log.json` to its Playwright output folder.

| Engine | Runs | Min | Median | Max | Budget |
| --- | ---: | ---: | ---: | ---: | ---: |
| Chromium | 10 | 12 ms | 14 ms | 21 ms | 5,000 ms |
| WebKit | 10 | 6 ms | 12 ms | 27 ms | 5,000 ms |

Raw values in ms. Chromium: 12, 12, 14, 14, 14, 14, 19, 19, 21, 21. WebKit: 6, 9, 10, 11, 12, 12, 14, 15, 17, 27. Earlier runs had maxima of 34 and 41 ms at `a1da2bd` and 215 ms in Chromium at `4e96571`.

The spread is inferred, not traced. The push likely lands before Playwright's first look in most runs, so the median is the cost of one check. The slow runs would be the ones where the first check came just before the frame, and Playwright waited for its next retry, which comes 100 ms and then 250 ms later. Against the real `api`, the once-per-second progress poll of section 13 adds up to one second before the push. That part is not measured here.

A second test closes the page's live socket through the fixture, sends the record while the page is disconnected, and expects the record within the same 5,000 ms once the page reconnects. It passed 6 of 6 runs across both engines.

## The rest of the suite

`npm run check` in `web/` runs the typecheck, the unit tests and the end-to-end suite in both engines.

- Typecheck: clean.
- Unit tests (Vitest): 8 files, 59 tests, all passed.
- End to end, `npm run check` at `419d31a`: 58 passed, 1 skipped and 1 failed. With `--repeat-each=2` at `a1da2bd`: 117 passed, 2 skipped and 1 failed. The skips are the clipboard read-back in WebKit, which cannot read the clipboard from a test. Each failure is the known flake below.
- One known flake, outside this change: "the switcher works from the keyboard and gives focus back" in `e2e/project-switcher.spec.ts` fails in some runs at focus after `End`. On the base commit `a36f799` it failed 5 of 20 runs. With this change it failed 2 of 20 in one batch and 7 of 20 in another, which reads as the same flake under different machine load (a guess, not traced). This change does not touch `project-switcher.tsx`, and a separate follow-up owns that focus fix.

## Accessibility

`web/e2e/accessibility.spec.ts` runs axe with the WCAG 2.0, 2.1 and 2.2 A and AA rules plus best practices, in light and dark themes, on `/new`, on `/new` showing a taken URL name, and on the install page while waiting, after the first record and for a record matched to a call site. Every pass reports no violations. The test saves screenshots of each state to `web/test-results/screens/`.

Keyboard checks: the stack picker is a native radio group, so arrow keys move the choice and the URL follows. On a refused submit, focus moves to the first field with an error.
