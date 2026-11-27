# T6.7 manual dashboard suggestions in the browser

The production web build passed four cases in Chromium and four in WebKit on
macOS arm64 with Playwright 1.65.1.
[Browser spec](../../web/e2e/dashboard-suggestion-request.spec.ts)

- A project editor with autoplay off used the keyboard to request suggestions,
  follow the inbox link, and open and close the existing review dialog. The
  dashboard stayed blank. Axe reported zero violations on the dashboard after
  the request finished.
- The browser sent `POST /v1/projects/:project_id/dashboards/runs` with the
  app Origin, the session CSRF token, and a body containing one request UUID.
  Repeated key presses during admission produced one initial POST. The queued,
  enqueued, and finished receipts used the same UUID.
- When the fixture admitted the request but dropped the response, a retry after
  reload recovered the existing run. The same UUID survived quota, busy, and
  unavailable responses. Zero offers, expiry, and deletion changes stopped
  polling.
- A project switch aborted a held replay. The browser offered no request action
  in a viewer project and sent no run request for a project outside the
  session. Returning to the editor project resumed the admitted UUID.

Playwright intercepted the HTTP contract on a production Vite preview. The
fixture supplied the session, dashboard head, run receipts, and suggestions
inbox. The existing native gate exercises the production API and worker with
real sessions and confirms durable admission, replay, and publication without
a dashboard head change. [Native API and worker gate](dashboard-user-request.md#local-gate)

From `web/`, with the locked dependencies and Playwright browsers installed,
run the browser spec with two free consecutive loopback ports.

```sh
BIND_E2E_BASE_PORT=37216 npm run test:e2e -- dashboard-suggestion-request.spec.ts
```

Type checking and all 186 Vitest cases passed. The full Playwright suite had
360 passes, one skip, and one timeout in the standalone WebKit log-stream
fixture. The log-stream case passed three isolated reruns on both the browser
change and its base, `23ac71e`.
[Log-stream spec](../../web/e2e/primitive-log_stream.spec.ts)
