# Bind web app

The SolidJS 2 single-page app at `app.<domain>`. It holds the sign-in pages, the project shell with its ten areas, the project switcher, the design tokens, and the base components (section 13 of the plan, task T1.8.1). It also holds onboarding: `/new` creates the first organization and project, and `/:org/:project/onboarding/install` shows the stack picker, the install snippet and a live wait for the first log (task T1.8.2). `/:org/:project/logs` is the log stream: text search, filters, a time range, paging through history, a detail panel for one line, and live tail (task T1.8.3). `/:org/:project/registry` and `/:org/:project/registry/templates/:template` browse templates, their counts, first/last seen timestamps, and sample lines (task T2.6.1).

## Run it

All commands run from `web/` and need Node 22.12 or later.

| Command | What runs | Where `/v1` goes |
| --- | --- | --- |
| `npm run dev` | Vite dev server | Nowhere, unless you set `BIND_API_PROXY` |
| `npm run dev:fixture` | Vite dev server | The in-memory fixture API |
| `npm run build` | Production build into `dist/` | Not applicable |
| `npm run preview` | `dist/` behind the production CSP | Nowhere, unless you set `BIND_API_PROXY` |
| `npm run preview:fixture` | `dist/` behind the production CSP | The in-memory fixture API |
| `npm run typecheck` | `tsc` over `src/`, `fixture/`, `e2e/` and the configs | Not applicable |
| `npm test` | Vitest unit tests for pure logic | Not applicable |
| `npm run test:e2e` | A fresh build, then Playwright in Chromium and WebKit | The fixture on port 4173 and no API on port 4174 |

Run `npx playwright install chromium webkit` once before the first `npm run test:e2e`.

For concurrent runs, give each checkout two free consecutive ports. For example, `BIND_E2E_BASE_PORT=18773 npm run test:e2e` uses ports 18773 and 18774.

To sign in against the fixture, open `/login` and click **Continue with GitHub**. The fixture's stand-in for GitHub at `/__fixture/github/authorize` approves at once, and you are signed in as Ada Lovelace. The email path also works. The fixture keeps each sign-in link it "sends" at `GET /__fixture/outbox?to=<address>`. An address whose local part contains `+ratelimited` gets the 429 answer.

To walk through onboarding, sign in by email with an address whose local part contains `+fresh`, such as `you+fresh@acme.dev`. That account starts with no organization, so the app sends it to `/new`. The fixture creates the organization and project in memory, issues a server key and a public key, and refuses an organization URL name that already exists with a 409 and no keys. To play the app's part, send a record with a key from the snippet:

```sh
curl -X POST http://localhost:5173/__fixture/ingest \
  -H "Authorization: Bearer bsk_..." -H "Content-Type: application/json" \
  -d '{"service":"storefront","env":"production","release":"1.0.0","severity":9,"body":"Bind is connected"}'
```

The first record a project receives is pushed to every open install page. Every record also becomes a log line on the logs page, and on its live tail. `POST /__fixture/drop-live` with the same `Authorization` header closes that project's install and log sockets, so you can watch a page reconnect. A public key only sends for the service and environment it was created with. `acme/storefront` and `night-shift/ios-app` start with a first record, one matched to a call site and one unmatched, and `acme/payments` starts empty.

The fixture seeds 3,000 log lines into `acme/storefront` over the 6 hours before it starts, and 400 into `night-shift/ios-app` over the hour before. Every 25th storefront line shares the previous line's timestamp, and every record sequence and template ID is above 2^53, so paging and decimal IDs are exercised. To watch live tail under load, open `/<org>/<project>/logs?live=1` for a project you created and send:

```sh
curl -X POST http://localhost:5173/__fixture/logs/stream \
  -H "Authorization: Bearer bsk_..." -H "Content-Type: application/json" \
  -d '{"rate":1000,"seconds":10,"run":"demo"}'
```

It appends `rate` lines a second for `seconds`, in one socket message per 10 ms tick, and answers when done with `{ sent, delivered }`, where `delivered` counts the lines each open live socket was sent.

## The app never chooses the fixture

The shipped bundle talks to one API: `${VITE_BIND_API_ORIGIN}/v1/...`. `VITE_BIND_API_ORIGIN` is read at build time and defaults to empty, so the default build calls relative `/v1/...` on its own origin. A value must be a bare origin such as `https://api.example.com`, or the build fails. When the API is down or answers in an unexpected shape, the app shows a failure screen with a retry button. Nothing in `src/` knows the fixture exists.

The fixture is `fixture/api.ts`, a Vite plugin that answers `/v1/*` and `/__fixture/*` from memory. Vite loads it only under `--mode fixture`, and every response carries `x-bind-fixture: 1`. `e2e/real-api.spec.ts` checks both halves. It loads the build with no API behind it and expects the failure screen. It also reads `dist/assets/*.js` and fails if any fixture marker is there.

To run against the real `api`, choose one:

- Same origin through a proxy. `BIND_API_PROXY=http://127.0.0.1:<api port> npm run dev` forwards `/v1`, WebSocket upgrades included, to the `api` process. `npm run preview` accepts the same variable.
- Two origins, as in production. Build with `VITE_BIND_API_ORIGIN=https://api.<domain>`. The `api` must then allow the app origin in CORS with credentials (section 13). The preview CSP adds that origin, and its `wss:` form for the live sockets, to `connect-src`. A deployed CSP needs both, because an `https:` source does not match a `wss:` URL.

`--mode fixture` refuses to start when either variable is set.

## The API contract the app reads

Section 13 names `GET /v1/session`. `POST /v1/onboarding` and the CSRF header are agreed with the `api` task (T1.5.4). The other routes and the error codes below are the web app's assumption, written here so the `api` task can confirm them or send changes. `src/api/session.ts`, `src/api/auth.ts` and `src/api/onboarding.ts` hold the parsers. A response that does not match is reported on screen as a contract failure, with the failing path.

Every ID on the wire is a JSON string, including the numeric project ID that matches ClickHouse's `UInt32`.

| Request | Answers the app handles |
| --- | --- |
| `GET /v1/session` | 200 with `{ user: { id, name \| null, email }, orgs: [{ id, slug, name, projects: [{ id, slug, name }] }], csrf_token }`. 401 when signed out. Extra fields, such as `role`, `actions` and `flags`, are ignored for now. |
| `POST /v1/auth/github/start` with `{ return_to }` | 200 with `{ authorization_url }` and the pre-login `state` cookie set. The app navigates there only when it is `https://github.com/login/oauth/authorize` or a page on the app's own origin. Any other value is a contract failure. A 4xx error envelope is shown with its `message` and `fix`. |
| `GET /v1/auth/github/callback?code=&state=` | Called by GitHub, never by the app. It changes nothing and redirects to `/login/github/confirm#code=<code>&state=<state>` on the app. |
| `POST /v1/auth/github/confirm` with `{ code, state }` | 200 with `{ return_to }` and the session cookie set. A 4xx error envelope is shown with its `message` and `fix`. |
| `POST /v1/auth/email` with `{ email, return_to }` | 2xx when a link was sent. A 4xx error envelope is shown to the user with its `message` and `fix`. |
| `POST /v1/auth/email/confirm` with `{ token }` | 200 with `{ return_to }` and the session cookie set. 4xx with code `login_link_other_browser` or `login_link_expired`. Any other 4xx envelope is shown with its `message` and `fix`. |
| `POST /v1/auth/logout` with `{}` and `X-CSRF-Token` | 2xx, with the session cookie cleared. |
| `POST /v1/onboarding` with `{ org: { name, slug }, project: { name, slug }, service, env }` and `X-CSRF-Token` | 201 with `{ org: { id, slug, name }, project: { id, slug, name }, env, keys: { server: { id, key }, public: { id, key } } }`. The public key is bound to `service` and `env`. 409 when a slug is taken, with no key material, shown under the organization URL name with its `message` and `fix`. Any other 4xx envelope is shown above the button. 401 sends the user to sign in. |
| `GET /v1/projects/{project_id}/onboarding/install` | Proposed. 200 with `{ ingest_origin, first_record }`. `ingest_origin` is the bare origin of the ingest host, used in the OpenTelemetry endpoint. `first_record` is `null` or the record described below. |
| `POST /v1/projects/{project_id}/logs/query` with a logs query and `X-CSRF-Token` | 200 with `{ rows, next_cursor }`, described below. 401 sends the user to sign in. A 4xx error envelope is shown with its `message` and `fix`. Any other answer, a 404 with no envelope included, is shown as a failure with a retry button. |
| WebSocket `/v1/projects/{project_id}/logs/live` | After the socket opens, the app sends one logs query as a text message. The server answers with `{ type: "logs", rows }` messages, each holding one or more matching rows, and the app ignores other `type` values. A server that refuses the query closes the socket with a reason, which the app shows. The app reconnects after 1, 2, 5 and then every 10 seconds, and starts again from the first step once a socket has delivered a message or stayed open 10 seconds. |
| WebSocket `/v1/projects/{project_id}/onboarding/install/live` | Proposed. On open, and whenever it changes, the server sends `{ type: "install", first_record }`. Each message is the whole state, so a reconnect needs no replay. The app ignores other `type` values, so later onboarding steps can share the socket. The handshake carries the session cookie and the app `Origin` (section 13). The app reconnects after 1, 2, 5 and then every 10 seconds. |

The Registry read contract (T2.6.1) uses the existing session transport. The runtime parser in `src/api/registry.ts` accepts responses from the native Mesh API. [HTTP contract check](../services/api/tests/verify_registry.py)

- `/v1/projects/{project_id}/registry/templates` returns `{ templates: Template[] }`.
- `/v1/projects/{project_id}/registry/templates/{template_id}` returns `{ template: Template & { samples: string[] } }` (up to 20 sample lines). A 404 with code `template_not_found` shows the missing-template state; other failures show retry.

A template contains `id`, `status` (dormant/provisional/active/retired), `event_type` (null for dormant, otherwise `{ id, name }`), `source` (`{ kind: "callsite", path, line }`, `{ kind: "sdk_template" }` or `{ kind: "mined" }`), `match_kind` (text/object/args), `skeleton` (literal or typed hole parts), `record_count` (unsigned 64-bit decimal string), and `first_seen_at` and `last_seen_at` (RFC 3339 timestamps, both null when the count is zero). A template with zero records must have no samples, and the detail ID must match the request. The API must supply project-scoped, appropriately redacted samples. The fixture server supplies synthetic examples only; the production bundle does not import it.

A first record is `{ received_at, service, env, release | null, severity, body, shape }`. `received_at` is an RFC 3339 time with a `T` and a `Z` or `±HH:MM` offset, such as `2026-11-26T15:20:01.123Z`. Postgres's default text form, `2026-11-26 15:20:01.123+00`, is refused, because browsers do not all parse it. `severity` is the OpenTelemetry number from 0 to 24, and `body` is the `RawRecord` body, a string or any JSON value. `shape` says whether the loader matched the record to the repo index: `{ kind: "matched", file, line }`, `{ kind: "unmatched" }`, or `{ kind: "no_repo" }` when the project has no connected repo.

A logs query is `{ kind: "logs", from_ns, until_ns, text?, filters?, limit?, page_after? }`, the `logs` kind of section 7 as `lib/query/logs.mpl` compiles it. `from_ns` and `until_ns` are Unix nanoseconds as decimal strings and bound a half-open range. The app resolves a relative range such as the last hour once, when the view opens, and reuses the same bounds for every page. `text` is a whole-word search of up to 256 bytes. Each filter is `{ field, op, value }`, where `field` is `env`, `service`, `release` or `severity`. Text fields take `eq`, `ne`, `gt`, `gte`, `lt`, `lte` and `contains` with a string, and `in` with 1 to 16 strings. `severity` takes the comparisons with an integer from 0 to 255, and `in` with 1 to 16 of them. A query holds up to 16 filters. The app asks for 200 rows a page.

A row is `{ ts_ns, rec_seq, env, service, release, severity, template_id, event_id, body }`. `ts_ns`, `rec_seq`, `template_id` and `event_id` are decimal strings, so a `UInt64` keeps every digit, and the app refuses one sent as a JSON number. `body` is a string. Rows come newest first by `(ts_ns, rec_seq)`, each once, inside the requested range. `next_cursor` is `null` on the last page, or `{ ts_ns, rec_seq }` of the last row. The next page sends it back as `page_after` with the same bounds, and holds only rows older than it. The one exception is a cursor taken from a live line, which lies past the history range. That page ends one nanosecond after the cursor instead, which selects the same older rows. The app refuses a page that breaks any of these rules as a contract failure.

The live tail sends the view's text and filters with `from_ns` at the end of the history range and `until_ns` at `9223372036854775807`, the largest `Int64`, meaning no end. After a reconnect, `from_ns` is the newest line the page holds. The app therefore expects the server to send the stored rows from `from_ns` on first, then new rows as they arrive. The app drops a row it already holds, so the overlap is harmless. A row stored late with a timestamp older than `from_ns` would be missed across a reconnect. A resume token from the server would close that gap, and is the `api` task's call.

The URL holds the whole view, so a link opens the same lines for a teammate: `q` is the search, `range` a preset (`15m`, `1h`, `6h`, `24h` or `7d`, with `1h` left out), `from` and `until` an absolute range as RFC 3339 times to the nanosecond, each `f` one filter as `field:op:value` with one `f` per value of an `in` filter, and `live=1` turns on live tail. The page names any part of a link it could not read instead of dropping it silently.

The page holds at most 10,000 lines. While live tail follows the top, new lines join the list once per animation frame and the oldest fall off the end, where paging reaches them again. When the reader scrolls down or presses Pause, new lines wait in memory, up to the same 10,000, behind a "Show new lines" button, so the list does not move under the reader. If more than that arrive, Show replaces the list with the newest 10,000 and paging fills the gap.

Every request sends `credentials: "include"`. Every POST has a JSON body and `Content-Type: application/json`, so the `Origin` check and the JSON-only rule in section 13 hold. A POST made while signed in also sends `X-CSRF-Token` with the `csrf_token` from the session. Sign-in requests have no session yet, so they rely on the `Origin` and JSON checks alone. Errors use the envelope from section 19: `{ error: { code, message, fix } }`.

The app checks that `keys.server.key` is a `bsk_` key and `keys.public.key` a `bpk_` key in the section 13 format, `<prefix>_<8-character key ID>_<base62 secret>`, and that each `id` is the key ID inside its key. Any other answer is a contract failure, so a server key can never reach the device snippet. The keys from `POST /v1/onboarding` stay in the page's memory and nowhere else, as section 13 shows each key once. A reload of the install page drops them, and the snippets then show a placeholder.

The magic link in the email must point at the app, as `https://app.<domain>/login/confirm?token=<token>`. That page sends the POST, because no GET may change state. The `api` stores `return_to` with the token and returns it on confirm.

GitHub sign-in follows the same rule. The callback puts the code in the fragment, which the browser never sends to a server or in a `Referer`. `/login/github/confirm` reads the fragment once and removes it from the address bar and the history entry before it sends the confirm. The code is never stored or logged. If the fragment has no `code` and `state`, as when the user cancels on GitHub, the page says sign-in did not finish and sends nothing. The `api` stores `return_to` with the `state` and returns it on confirm.

Org slugs must not be `login`, `new` or `account`, and project slugs must not be `settings`. Section 13 gives those paths to the app: `/login`, `/new`, `/account` and the organization settings at `/:org/settings`.

## Layout

- `src/api/` is the only code that calls `fetch`. It parses each response into the app's types with valibot.
- `src/session/` owns the session memo. Pages read it through `SessionContext`.
- `src/pages/` holds sign-in, email and GitHub confirmation, `/new`, not found, and failure screens.
- `src/logs/` holds the log stream: the URL view model in `view.ts`, filters in `filters.ts`, time ranges in `time.ts`, the list state machine in `stream.ts`, the controller that ties the first page, paging and the live socket together in `use-log-stream.ts`, and the toolbar, virtual list and detail panel. The list renders with `virtua`.
- `src/onboarding/` holds the install screen, the stack table that writes each snippet, the `/new` form rules, and the in-memory store for new keys.
- `src/registry/` holds the Registry templates list (`registry-page.tsx`), template detail (`template-page.tsx`), sorting and formatting helpers (`templates.ts`), and shared skeleton, status badge, and seen-time parts (`parts.tsx`).
- `src/shell/` holds the project frame, the switcher, the area placeholder pages and the redirects.
- `src/ui/` holds the base components on native elements: button, text field, notice, spinner, icon and logo.
- `src/styles/tokens.css` holds every color, size and motion token. Each color is a `light-dark()` pair.
- `src/lib/areas.ts` is the table of the ten project areas. The router, the sidebar and the switcher all read it.

## Not built yet

- Onboarding screens 3, 5 and 6 (repo connection, structuring and the first dashboard) and the sidebar checklist that resumes onboarding are not built. `/new` goes straight to the install screen, and nothing links back to it yet.
- A user who reloads the install screen loses the keys from memory. A rotate button there needs the key creation route from T1.5.4.
- The Swift step names the package without its URL, which the `bind-oss` repository decides.
- The snippets live in `src/onboarding/stacks.ts`. Section 19 wants the docs quickstarts and this screen to share one source, which can happen once the quickstarts exist.
- The other eight areas show an empty state until their own tasks land.
- The logs page does not yet filter by template, show a line's parsed fields and template text, link to the call site, open the event type, or save the view as a dashboard item. The `logs` kind has no template filter, and the rest needs the registry and dashboard APIs.
- The assembled `api` serves historical logs at `POST /v1/projects/{project_id}/logs/query`. Browser fixture builds provide the live logs WebSocket while the API route is in development. [Historical API checks](../docs/gates/logs-http.md)
- A link opens a view, not one line. A permalink to a line could reuse `page_after` with a one-nanosecond range.
- The production CSP is set only by `vite preview`. The Cloudflare Pages headers file is deployment work.
- Firefox is not in the Playwright projects. Its Nightly build would not launch on the machine that wrote this, with "Could not find profile folder".
