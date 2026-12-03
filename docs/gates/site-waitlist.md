# Pre-launch waitlist

**2026-12-03: local web checks pass. Live email collection is not configured.**
The tested implementation is `26d02f297b5ccc4c637d90928979e5903ff8eaf7`.

The marketing site says dipper is coming soon. Its public sign-in links now
point to the waitlist, and pricing is labeled as planned. The application
itself is unchanged.

The static site accepts one email address through a plain HTML form when
`PUBLIC_WAITLIST_FORM_ID` is set. Without that variable, no form is rendered.
See [Open the site's waitlist](../../web/README.md#open-the-sites-waitlist) for
the Formspree setup and live submission check.

## Local evidence

From `web/`, with `PUBLIC_WAITLIST_FORM_ID` unset:

| Check | Result |
| --- | --- |
| `BIND_E2E_BASE_PORT=28851 npm run check` | Typecheck passed; 47 unit tests passed; 645 browser tests passed; 3 existing skips |
| `BIND_E2E_BASE_PORT=28921 npx playwright test --project=site-chromium --project=site-webkit site/e2e/waitlist.spec.ts` | Independent worktree replay: 36 passed |

The waitlist tests build the site in both states. They check all entry links,
phone anchor placement, keyboard focus, accessibility, native email validation,
the exact POST body, and the content security policy. The configured test form
uses a fixture ID. Playwright intercepts the submission, so no address is sent
to Formspree. The track ownership check passed for `query-and-web`.

Fresh independent web review passed for the implementation commit. The reviewer
built the base and both waitlist states and checked that the form is visible
below the fixed header on desktop, tablet, and phone. The review found no
blocking problems. Hosted Linux web qualification has not run.

## Remaining acceptance

Configure a real Formspree form ID in the site's build environment, deploy the
site, and confirm that an opted-in test address reaches the form's private
submission list. No live account or production configuration has changed.
