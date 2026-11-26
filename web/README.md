# Bind web app

The SolidJS 2 single-page app at `app.<domain>`. It holds the sign-in pages, the project shell with its ten areas, the project switcher, the design tokens, and the base components (section 13 of the plan, task T1.8.1). It also holds onboarding: `/new` creates the first organization and project, and `/:org/:project/onboarding/install` shows the stack picker, the install snippet and a live wait for the first log (task T1.8.2).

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

The first record a project receives is pushed to every open install page. `POST /__fixture/drop-live` with the same `Authorization` header closes that project's live sockets, so you can watch the page reconnect. A public key only sends for the service and environment it was created with. `acme/storefront` and `night-shift/ios-app` start with a first record, one matched to a call site and one unmatched, and `acme/payments` starts empty.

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
| WebSocket `/v1/projects/{project_id}/onboarding/install/live` | Proposed. On open, and whenever it changes, the server sends `{ type: "install", first_record }`. Each message is the whole state, so a reconnect needs no replay. The app ignores other `type` values, so later onboarding steps can share the socket. The handshake carries the session cookie and the app `Origin` (section 13). The app reconnects after 1, 2, 5 and then every 10 seconds. |

A first record is `{ received_at, service, env, release \| null, severity, body, shape }`. `received_at` is an RFC 3339 time with a `T` and a `Z` or `±HH:MM` offset, such as `2026-11-26T15:20:01.123Z`. Postgres's default text form, `2026-11-26 15:20:01.123+00`, is refused, because browsers do not all parse it. `severity` is the OpenTelemetry number from 0 to 24, and `body` is the `RawRecord` body, a string or any JSON value. `shape` says whether the loader matched the record to the repo index: `{ kind: "matched", file, line }`, `{ kind: "unmatched" }`, or `{ kind: "no_repo" }` when the project has no connected repo.

Every request sends `credentials: "include"`. Every POST has a JSON body and `Content-Type: application/json`, so the `Origin` check and the JSON-only rule in section 13 hold. A POST made while signed in also sends `X-CSRF-Token` with the `csrf_token` from the session. Sign-in requests have no session yet, so they rely on the `Origin` and JSON checks alone. Errors use the envelope from section 19: `{ error: { code, message, fix } }`.

The app checks that `keys.server.key` is a `bsk_` key and `keys.public.key` a `bpk_` key in the section 13 format, `<prefix>_<8-character key ID>_<base62 secret>`, and that each `id` is the key ID inside its key. Any other answer is a contract failure, so a server key can never reach the device snippet. The keys from `POST /v1/onboarding` stay in the page's memory and nowhere else, as section 13 shows each key once. A reload of the install page drops them, and the snippets then show a placeholder.

The magic link in the email must point at the app, as `https://app.<domain>/login/confirm?token=<token>`. That page sends the POST, because no GET may change state. The `api` stores `return_to` with the token and returns it on confirm.

GitHub sign-in follows the same rule. The callback puts the code in the fragment, which the browser never sends to a server or in a `Referer`. `/login/github/confirm` reads the fragment once and removes it from the address bar and the history entry before it sends the confirm. The code is never stored or logged. If the fragment has no `code` and `state`, as when the user cancels on GitHub, the page says sign-in did not finish and sends nothing. The `api` stores `return_to` with the `state` and returns it on confirm.

Org slugs must not be `login`, `new` or `account`, and project slugs must not be `settings`. Section 13 gives those paths to the app: `/login`, `/new`, `/account` and the organization settings at `/:org/settings`.

## Layout

- `src/api/` is the only code that calls `fetch`. It parses each response into the app's types with valibot.
- `src/session/` owns the session memo. Pages read it through `SessionContext`.
- `src/pages/` holds sign-in, email and GitHub confirmation, `/new`, not found, and failure screens.
- `src/onboarding/` holds the install screen, the stack table that writes each snippet, the `/new` form rules, and the in-memory store for new keys.
- `src/shell/` holds the project frame, the switcher, the area placeholder pages and the redirects.
- `src/ui/` holds the base components on native elements: button, text field, notice, spinner, icon and logo.
- `src/styles/tokens.css` holds every color, size and motion token. Each color is a `light-dark()` pair.
- `src/lib/areas.ts` is the table of the ten project areas. The router, the sidebar and the switcher all read it.

## Not built yet

- Onboarding screens 3, 5 and 6 (repo connection, structuring and the first dashboard) and the sidebar checklist that resumes onboarding are not built. `/new` goes straight to the install screen, and nothing links back to it yet.
- A user who reloads the install screen loses the keys from memory. A rotate button there needs the key creation route from T1.5.4.
- The Swift step names the package without its URL, which the `bind-oss` repository decides.
- The snippets live in `src/onboarding/stacks.ts`. Section 19 wants the docs quickstarts and this screen to share one source, which can happen once the quickstarts exist.
- The ten areas show an empty state until their own tasks land.
- The production CSP is set only by `vite preview`. The Cloudflare Pages headers file is deployment work.
- Firefox is not in the Playwright projects. Its Nightly build would not launch on the machine that wrote this, with "Could not find profile folder".
