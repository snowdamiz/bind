# Web log stream gate (T1.8.3)

- **Check.** A browser test tails 1,000 lines per second without dropped frames in the list (`docs/plan/21-task-breakdown.md`, T1.8.3). The task brief adds three conditions: no fixture message is lost, the rendered rows stay bounded, and the filters stay usable under that load.
- **Verdict.** Pass against the fixture API in Chromium and WebKit. Chromium holds 60 frames per second for the whole run. WebKit holds its idle frame rhythm, with at most a few single long frames per run on a heavily loaded machine. Not yet run against the real `api`, which serves neither logs route yet. Qualifying the production live transport is tracked separately.
- **Commit.** `c471321`, measured 2026-11-26. The isolated runs below ran at `a51c1c1`, which has the same `web/src` and `web/fixture` and differs only in how the end-to-end specs are split.
- **Machine.** darwin 27.0.0 arm64, 15 cores, Node v26.13.1, Playwright 1.65.1 with Chromium 1255 and WebKit 2388. The machine was shared with other builds and a virtual machine during every run. Its load average stood between 68 and 108.

## What the test does

`web/e2e/logs-tail.spec.ts` runs against the production build served by `vite preview --mode fixture`, with the production Content Security Policy.

1. It creates a new organization and project through onboarding, so no other test writes to its log store, and reads the server key from the install page.
2. It opens `/<org>/storefront/logs?live=1`. The page loads the empty first page, opens `/v1/projects/{id}/logs/live` and sends its logs query.
3. It starts a `requestAnimationFrame` sampler in the page that records the gap between frames and the number of rendered list rows.
4. It calls `POST /__fixture/logs/stream` with `{ rate: 1000, seconds: 12 }`. The fixture appends 1,000 lines a second in one socket message per 10 ms tick, and answers with `{ sent, delivered }` when done.
5. It waits for the page to read "12,000 new lines received", then stops the sampler.
6. It asserts that the fixture sent 12,000 lines and delivered 12,000 to the one open socket, that the page counted 12,000 distinct lines, that the list holds its cap of 10,000, that the rendered rows are the newest lines in order, and that no more than 80 rows were ever in the DOM.
7. It asserts the median frame gap is at most 17.5 ms, the 95th percentile at most 34 ms, and that at most 2% of frames take longer than 50 ms. It writes the numbers to `tail.json` in its output folder.

The spec runs with Playwright tracing off. With tracing on, the tracer's frame captures and DOM snapshots ran in the measured page and raised WebKit's 95th percentile from 18 ms to between 25 and 29 ms.

## Results

**No line dropped.** In all 13 runs below, the fixture sent 12,000 lines, delivered 12,000 to the page's socket, and the page counted 12,000. The top rows were the newest lines in order.

**Bounded rows.** At most 26 list rows were in the DOM in any frame of any run, while the page held 10,000 lines.

**Frames, isolated.** `npx playwright test e2e/logs.spec.ts -g "tails 1,000" --workers=1 --repeat-each=5 --trace=off` at `a51c1c1`. Gaps in ms between animation frames over the 12-second stream.

| Engine | Run | Frames | Median | p95 | p99 | Worst | Over 50 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Chromium | 1 | 723 | 16.7 | 16.8 | 16.8 | 16.8 | 0 |
| Chromium | 2 | 722 | 16.7 | 16.7 | 16.8 | 16.8 | 0 |
| Chromium | 3 | 723 | 16.7 | 16.7 | 16.8 | 16.8 | 0 |
| Chromium | 4 | 722 | 16.7 | 16.7 | 16.8 | 16.8 | 0 |
| Chromium | 5 | 723 | 16.7 | 16.7 | 16.8 | 16.8 | 0 |
| WebKit | 1 | 720 | 17 | 18 | 24 | 63 | 1 |
| WebKit | 2 | 713 | 17 | 18 | 30 | 62 | 1 |
| WebKit | 3 | 693 | 17 | 26 | 46 | 80 | 6 |
| WebKit | 4 | 728 | 17 | 18 | 22 | 29 | 0 |
| WebKit | 5 | 737 | 17 | 18 | 22 | 29 | 0 |

**Frames, in the parallel suite.** `npx playwright test e2e/logs.spec.ts e2e/logs-tail.spec.ts --repeat-each=3` at `c471321`, 78 of 78 passed. The tail test shared the machine with the other log tests, two of which stream 1,000 lines a second of their own.

| Engine | Runs | Median | p95 | p99 | Worst | Over 50 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Chromium | 3 | 16.7 | 16.7 to 16.8 | 16.8 | 16.8 to 33.4 | 0, 0, 0 |
| WebKit | 3 | 17 | 18 | 25 to 28 | 47 to 71 | 0, 1, 1 |

The `npm run check` run at `c471321` recorded Chromium at p95 16.7 ms with a worst frame of 16.8 ms, and WebKit at p95 18 ms with a worst frame of 50 ms.

**Idle baseline.** The same sampler for 12 seconds on the logs page with no stream, at 1280 by 720, gave Chromium a 16.7 ms p95 and a 16.8 ms worst frame, and WebKit an 18 ms p95 and an 18 ms worst frame.

### Reading the numbers

Chromium shows no dropped frame at the 99th percentile in any run. Its worst frame, 33.4 ms in two runs, is one missed vsync.

WebKit's median and 95th percentile match its idle baseline in 7 of the 8 WebKit runs above, so steady tailing costs it no frames. Its long frames come one or a few at a time. A scratch build, timed before the merge moved to a single allocation, found the JavaScript work per frame, from the socket queue to the updated DOM, at a median of 1 ms in WebKit and 0.5 ms in Chromium, with a maximum of 7 ms and 2.7 ms. Each run records when its single worst frame fell. Of the eight WebKit runs this session whose worst frame passed 50 ms, four had it in the first 220 ms of the stream, which points at the cold first lines. The other four had it mid-run. Keeping the list mounted while empty did not remove the early outliers, so that change was not kept. What causes the mid-run outliers is a guess, not traced: machine contention or JavaScriptCore garbage collection. WebKit run 3 above, with six long frames, ran minutes before the session's highest load reading, 108.

The 2% limit on long frames holds with room in every run here. The limit exists so the suite stays green on a shared machine, while the median check still fails on a change that makes every frame slower.

## Filters and search under load

`web/e2e/logs.spec.ts`, test "keeps filters and search usable while 1,000 lines a second arrive", streams 8,000 lines into a new project at 1,000 a second.

1. Once more than 1,000 lines have arrived, it adds the filter "Service is checkout" through the form. It times from the first keystroke to the moment every rendered row shows checkout.
2. It types "000301" into the search, one key every 40 ms, and times until the page shows exactly that one line. This time includes 240 ms of typing and the 300 ms search debounce.
3. When the stream ends, it pages to the start of the range and expects exactly 2,667 lines, every third line of the run, each once and newest first.

Six runs per engine on this branch, from the first full run to the final `npm run check`:

| Engine | Filter applied (ms) | Search applied (ms) |
| --- | --- | --- |
| Chromium | 116, 123, 128, 167, 184, 383 | 590, 659, 674, 685, 716, 875 |
| WebKit | 216, 255, 258, 349, 452, 454 | 650, 651, 682, 687, 756, 870 |

Every run found the 2,667 lines.

## The rest of the log stream checks

Each runs in both engines.

- **Search, filters and the URL.** A whole-word search finds the one seeded refund line. The detail panel shows its template ID as an exact 20-digit decimal. "Only this" adds a service filter, the level picker adds `severity:gte:13`, and a reload restores the search box, the range, the level and the filter chips. Back undoes a removed filter.
- **Joined filters.** Two "is" values for one field become one "is search or inventory" filter. "Environment is not production" leaves only staging lines.
- **Stable paging.** All 3,000 seeded lines arrive over 15 pages. Scrolling the virtual list reads every key once, strictly newest first by `(ts_ns, rec_seq)`, across more than 50 timestamp ties. No more than 80 rows are in the DOM.
- **Phone.** At 390 by 844 the list stays virtual, with at most 40 rows in the DOM before and after a line opens below it.
- **Reconnect.** The fixture drops the live socket once more than 1,500 of 6,000 lines have arrived. The page says "Live tail disconnected. Retrying in 1 s (attempt 1)", reconnects from the newest line it holds, and ends with exactly 6,000 lines, each once and in order.
- **Pause.** Pause freezes the list while new lines wait behind "Show new lines". Showing them gives all 3,000 lines with the newest on top.
- **Empty states.** An empty project says no lines arrived in the last hour and links to the install page. A search with no match says the search matches whole words and offers to clear it.
- **Links.** An absolute range from a link selects the custom range and disables live tail. A filter the logs kind cannot run, `template:eq:7`, is named in a notice instead of being dropped silently.

## An API that is not fully there

- The logs query answering 404 with no error envelope shows "Bind can't reach its API" with the path and status, and no lines. Try again recovers once the route answers.
- A page whose `rec_seq` values come as JSON numbers is refused as a contract failure, since a number above 2^53 loses digits.
- A live socket closed with a reason shows "Live tail could not connect: <reason>", then backs off from 1 to 2 seconds.
- `e2e/real-api.spec.ts` loads `/acme/storefront/logs` from the production build with no API behind it, and expects the failure screen with no project data. It also checks that the shipped bundle holds no fixture marker.

## The rest of the suite

`npm run check` in `web/` at `c471321`.

- Typecheck: clean.
- Unit tests (Vitest): 12 files, 104 tests, all passed. The log stream adds the reducer, URL view, filter, time and API parser tests.
- End to end: 107 passed and 1 skipped. The skip is the clipboard read-back in WebKit, which cannot read the clipboard from a test.

## Accessibility

`web/e2e/accessibility.spec.ts` runs axe with the WCAG 2.0, 2.1 and 2.2 A and AA rules plus best practices, in light and dark themes, on the logs page with live tail on, a filter applied and a line open, and on the empty logs page. Every pass reports no violations. Screenshots land in `web/test-results/screens/`.

The list is a `list` of `listitem` rows with `aria-posinset` and `aria-setsize`, so a screen reader hears the position in all held lines, not only the rendered ones. Each row is a button. The detail panel takes focus when it opens and closes on Escape. A polite status region announces live tail turning on, pausing and disconnecting, but not the per-frame counters.

## Rerun

From `web/`, after `npx playwright install chromium webkit`:

```sh
npm run check
npx playwright test e2e/logs-tail.spec.ts --workers=1 --repeat-each=5
npx playwright test e2e/logs.spec.ts e2e/logs-tail.spec.ts --repeat-each=3
```

Each tail run writes `tail.json`, and each load run of the filters writes `busy.json`, to its folder under `test-results/`. Set `BIND_E2E_BASE_PORT` to run beside another checkout.
