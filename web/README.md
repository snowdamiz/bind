# dipper web app and site

This package builds two surfaces from one design system. The SolidJS 2 single-page app in `src/` runs at `app.<domain>`. The Astro marketing site in `site/` runs at `<domain>`. The rest of this README is about the app unless a line names the site.

The app holds the sign-in pages, the project shell with its ten areas, and the project switcher (section 13 of the plan, task T1.8.1). Its design tokens and base components are in `design/`, which the site shares.

## Run it

All commands run from `web/` and need Node 22.23.4 or later, the floor of Astro 7.

| Command | What runs | Where `/v1` goes |
| --- | --- | --- |
| `npm run dev` | Vite dev server | Nowhere, unless you set `BIND_API_PROXY` |
| `npm run dev:fixture` | Vite dev server | The in-memory fixture API |
| `npm run dev:site` | Astro dev server for the site | Not applicable |
| `npm run build` | Production builds of the app into `dist/` and the site into `site/dist/` | Not applicable |
| `npm run preview` | `dist/` behind the production CSP | Nowhere, unless you set `BIND_API_PROXY` |
| `npm run preview:fixture` | `dist/` behind the production CSP | The in-memory fixture API |
| `npm run preview:site` | `site/dist/` with its `<meta>` CSP and a `frame-ancestors 'none'` header | Not applicable |
| `npm run typecheck` | `tsc` over `src/`, `design/`, the site's `.tsx` and `.ts` files, `fixture/`, `e2e/` and the configs. It cannot check `.astro` files. | Not applicable |
| `npm test` | Vitest unit tests for pure logic and the design-system rules | Not applicable |
| `npm run test:e2e` | Fresh builds of both surfaces, then Playwright in Chromium and WebKit | The fixture on port 4173, no API on port 4174, the site on port 4175, and the site built with a test waitlist form on port 4176 |

Run `npx playwright install chromium webkit` once before the first `npm run test:e2e`.

For concurrent runs, give each checkout four free consecutive ports. For example, `BIND_E2E_BASE_PORT=18773 npm run test:e2e` uses ports 18773 to 18776. The `site-chromium` and `site-webkit` projects run `site/e2e/`. The other two run `e2e/`, including `e2e/design-parity.spec.ts`, which compares the two builds.

The site scripts pass `--ignore-lock`. Without it, Astro 7.4.14 moves `astro dev` and `astro preview` into the background when an AI agent runs them, and the background server looks for `site/site/`.

To sign in against the fixture, open `/login` and click **Continue with GitHub**. You are signed in as Ada Lovelace at once. The email path also works. The fixture keeps each sign-in link it "sends" at `GET /__fixture/outbox?to=<address>`. An address whose local part contains `+ratelimited` gets the 429 answer.

## Open the site's waitlist

The site says dipper is coming soon, and every call to action leads to one waitlist form at `/#waitlist`. The form is a plain HTML form that the browser posts to [Formspree](https://help.formspree.io/articles/building-your-form/building-an-html-form/). Formspree receives and stores each address and shows its own thank-you page. The site has no backend and runs no script for the form.

The site reads one build variable, `PUBLIC_WAITLIST_FORM_ID`, from the build's process environment. `.env` files do not set it. The value is public, because it ends up in the page.

- Unset, the build says the waitlist opens soon and has no form. The site collects no email address until a build sets the variable.
- Set to a Formspree form ID, such as `xyzabcde`, the build renders the form, posts it to `https://formspree.io/f/<id>`, and adds `https://formspree.io` to the page's `form-action` CSP. It changes no other directive.
- Set to anything else, such as an empty value or the full endpoint URL, the build stops with an error. The error does not repeat the value.

To open the waitlist:

1. Create a form in Formspree. Its endpoint looks like `https://formspree.io/f/xyzabcde`. The ID is the part after `/f/`.
2. Set the build variable `PUBLIC_WAITLIST_FORM_ID` to that ID in the production build environment. If Cloudflare Pages runs the build, use the project's **Settings**. If GitHub Actions builds the site before uploading it to Pages, pass the variable to the GitHub Actions build step instead. Preview builds without the variable keep saying the waitlist opens soon.
3. Start a new deployment. A variable reaches the site only through a build.
4. After the deployment, submit one real address that you own. Check that it shows up in the form's submissions in Formspree.

To build the form locally, run `PUBLIC_WAITLIST_FORM_ID=<id> npm run build`. Leave the variable unset when you run `npm run test:e2e`. The tests build a second copy of the site with the fixture ID in `playwright.config.ts`, into a temporary directory. They answer the form's POST themselves and abort any request that leaves the machine, so they never send an address to Formspree.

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
| `GET /v1/auth/github/start?return_to=<path>` | A full-page navigation. The `api` runs the OAuth flow and redirects to `return_to`. |
| `POST /v1/auth/email` with `{ email, return_to }` | 2xx when a link was sent. A 4xx error envelope is shown to the user with its `message` and `fix`. |
| `POST /v1/auth/email/confirm` with `{ token }` | 200 with `{ return_to }` and the session cookie set. 4xx with code `login_link_other_browser` or `login_link_expired`. Any other 4xx envelope is shown with its `message` and `fix`. |
| `POST /v1/auth/logout` with `{}` | 2xx, with the session cookie cleared. |

Every request sends `credentials: "include"`. Every POST has a JSON body and `Content-Type: application/json`, so the `Origin` check and the JSON-only rule in section 13 hold. Errors use the envelope from section 19: `{ error: { code, message, fix } }`.

The magic link in the email must point at the app, as `https://app.<domain>/login/confirm?token=<token>`. That page sends the POST, because no GET may change state. The `api` stores `return_to` with the token and returns it on confirm.

Org slugs must not be `login`, `new` or `account`, and project slugs must not be `settings`. Section 13 gives those paths to the app: `/login`, `/new`, `/account` and the organization settings at `/:org/settings`.

## Layout

- `src/api/` is the only code that calls `fetch`. It parses each response into the app's types with valibot.
- `src/session/` owns the session memo. Pages read it through `SessionContext`.
- `src/pages/` holds the screens outside a project: sign-in, link confirmation, not found and failure.
- `src/shell/` holds the project frame, the switcher, the area placeholder pages and the redirects.
- `site/` is the Astro site. `site/src/pages/*.astro` list sections from `site/src/sections/`, whose product mocks draw from `site/src/sample.ts`. `site/src/waitlist.ts` parses `PUBLIC_WAITLIST_FORM_ID`, and `site/src/sections/waitlist.tsx` renders the form. `site/src/theme.js` is the page's only script: it applies the stored theme before the first paint and runs the theme toggle and the phone menu. `site/astro.config.ts` holds the build and CSP settings, and `site/CREDITS.md` records the brand-mark and license checks.
- `design/` is the design system: tokens, base and utility styles, their cascade layers, the base components on native elements (button, text field, notice, spinner, icon, logo and centered card), the brand files and the `design()` build plugin. Its [README](design/README.md) lists the entries and the rules the tests enforce.
- `design/public/brand/` holds the approved logo, icon and favicon SVGs described in [the brand guide](../docs/brand.md). `index.html` loads the favicon by `/brand/` URL. `design/ui/logo.tsx` inlines `logo.svg` and `icon.svg` and fills them with `--color-logo`, the brand ink on light surfaces and the inverse white on dark ones, so the logo follows the color scheme the page uses, including the site's theme toggle. Use these files as they are. Do not redraw the logo or copy it into a component.
- `design/tokens.css` holds every color, size and motion token. Each color is a `light-dark()` pair.
- `src/lib/areas.ts` is the table of the ten project areas. The router, the sidebar and the switcher all read it.

## Not built yet

- `/new`, which creates the first organization and project, is not built. A signed-in user with no project sees a message instead.
- The ten areas show an empty state until their own tasks land.
- The production CSP is set only by `vite preview`. The Cloudflare Pages headers file is deployment work.
- Firefox is not in the Playwright projects. Its Nightly build would not launch on the machine that wrote this, with "Could not find profile folder".
