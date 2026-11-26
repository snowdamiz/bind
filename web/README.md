# Bind web app

The SolidJS 2 single-page app at `app.<domain>`. It holds the sign-in pages, the project shell with its ten areas, the project switcher, the design tokens, and the base components (section 13 of the plan, task T1.8.1).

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

## The app never chooses the fixture

The shipped bundle talks to one API: `${VITE_BIND_API_ORIGIN}/v1/...`. `VITE_BIND_API_ORIGIN` is read at build time and defaults to empty, so the default build calls relative `/v1/...` on its own origin. A value must be a bare origin such as `https://api.example.com`, or the build fails. When the API is down or answers in an unexpected shape, the app shows a failure screen with a retry button. Nothing in `src/` knows the fixture exists.

The fixture is `fixture/api.ts`, a Vite plugin that answers `/v1/*` and `/__fixture/*` from memory. Vite loads it only under `--mode fixture`, and every response carries `x-bind-fixture: 1`. `e2e/real-api.spec.ts` checks both halves. It loads the build with no API behind it and expects the failure screen. It also reads `dist/assets/*.js` and fails if any fixture marker is there.

To run against the real `api`, choose one:

- Same origin through a proxy. `BIND_API_PROXY=http://127.0.0.1:<api port> npm run dev` forwards `/v1` to the `api` process. `npm run preview` accepts the same variable.
- Two origins, as in production. Build with `VITE_BIND_API_ORIGIN=https://api.<domain>`. The `api` must then allow the app origin in CORS with credentials (section 13). The preview CSP adds that origin to `connect-src`.

`--mode fixture` refuses to start when either variable is set.

## The API contract the app reads

Section 13 names `GET /v1/session`. The other routes and the error codes below are the web app's assumption, written here so the `api` task can confirm them or send changes. `src/api/session.ts` and `src/api/auth.ts` hold the parsers. A response that does not match is reported on screen as a contract failure, with the failing path.

| Request | Answers the app handles |
| --- | --- |
| `GET /v1/session` | 200 with `{ user: { id, name \| null, email }, orgs: [{ id, slug, name, projects: [{ id, slug, name }] }] }`. 401 when signed out. Extra fields, such as `role`, `actions` and `flags`, are ignored for now. |
| `POST /v1/auth/github/start` with `{ return_to }` | 200 with `{ authorization_url }` and the pre-login `state` cookie set. The app navigates there only when it is `https://github.com/login/oauth/authorize` or a page on the app's own origin. Any other value is a contract failure. A 4xx error envelope is shown with its `message` and `fix`. |
| `GET /v1/auth/github/callback?code=&state=` | Called by GitHub, never by the app. It changes nothing and redirects to `/login/github/confirm#code=<code>&state=<state>` on the app. |
| `POST /v1/auth/github/confirm` with `{ code, state }` | 200 with `{ return_to }` and the session cookie set. A 4xx error envelope is shown with its `message` and `fix`. |
| `POST /v1/auth/email` with `{ email, return_to }` | 2xx when a link was sent. A 4xx error envelope is shown to the user with its `message` and `fix`. |
| `POST /v1/auth/email/confirm` with `{ token }` | 200 with `{ return_to }` and the session cookie set. 4xx with code `login_link_other_browser` or `login_link_expired`. Any other 4xx envelope is shown with its `message` and `fix`. |
| `POST /v1/auth/logout` with `{}` | 2xx, with the session cookie cleared. |

Every request sends `credentials: "include"`. Every POST has a JSON body and `Content-Type: application/json`, so the `Origin` check and the JSON-only rule in section 13 hold. Errors use the envelope from section 19: `{ error: { code, message, fix } }`.

The magic link in the email must point at the app, as `https://app.<domain>/login/confirm?token=<token>`. That page sends the POST, because no GET may change state. The `api` stores `return_to` with the token and returns it on confirm.

GitHub sign-in follows the same rule. The callback puts the code in the fragment, which the browser never sends to a server or in a `Referer`. `/login/github/confirm` reads the fragment once and removes it from the address bar and the history entry before it sends the confirm. The code is never stored or logged. If the fragment has no `code` and `state`, as when the user cancels on GitHub, the page says sign-in did not finish and sends nothing. The `api` stores `return_to` with the `state` and returns it on confirm.

Org slugs must not be `login`, `new` or `account`, and project slugs must not be `settings`. Section 13 gives those paths to the app: `/login`, `/new`, `/account` and the organization settings at `/:org/settings`.

## Layout

- `src/api/` is the only code that calls `fetch`. It parses each response into the app's types with valibot.
- `src/session/` owns the session memo. Pages read it through `SessionContext`.
- `src/pages/` holds the screens outside a project: sign-in, email link and GitHub confirmation, not found and failure.
- `src/shell/` holds the project frame, the switcher, the area placeholder pages and the redirects.
- `src/ui/` holds the base components on native elements: button, text field, notice, spinner, icon and logo.
- `src/styles/tokens.css` holds every color, size and motion token. Each color is a `light-dark()` pair.
- `src/lib/areas.ts` is the table of the ten project areas. The router, the sidebar and the switcher all read it.

## Not built yet

- `/new`, which creates the first organization and project, is not built. A signed-in user with no project sees a message instead.
- The ten areas show an empty state until their own tasks land.
- The production CSP is set only by `vite preview`. The Cloudflare Pages headers file is deployment work.
- Firefox is not in the Playwright projects. Its Nightly build would not launch on the machine that wrote this, with "Could not find profile folder".
