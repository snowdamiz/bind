# T7.4 frozen chat previews in the built app

The gate builds the API and the production web app from Bind
`23ac71e5eb783f9ec35edf18e3a73494c87014c1`. It uses PostgreSQL 17.11, ClickHouse
26.3.72.6, Playwright 1.65.1, and Mesh pin
`61f423a8a32eff8ab929df84c10411b17e5ff088` with Bind's strict WebSocket adapter.
[Python runner](../../services/api/chat/tests/verify_preview_browser.py) ·
[Browser assertions](../../web/fixture/chat-preview.live.spec.ts)

## Fixture and evidence

The runner seeds four synthetic ClickHouse events. Two make a checkout series
with values 12 and 36. One makes an exact scalar total of 9,007,199,254,740,993
with a count of 1. The fourth event belongs to a different project and has value
777. The `bind_chat` role runs two fixture-authored SQL statements with the
owner project's read-only scope. The runner stores the returned rows, elapsed
time, and executed SQL through the native PostgreSQL ledger fixture.

The runner supplies the question, the reply text, and the `ItemSpec` drafts.
The native listener commits the ask receipts in its default receipt-only mode.
The runner enrolls the fixture turn, then uses the real PostgreSQL claim and
publish functions to write its reference-only item frames. No model generates
content or receives a request. The frames use the earliest stored expiry in the
fixture turn. Production source-lifetime authority is outside this gate.

The runner publishes a third preview using the same series evidence, then ages
its payload in PostgreSQL while its item frame remains replayable. The native
GET returns the same `chat_result_not_found` response for that expired payload,
an incorrect result and preview pair, a noncanonical ID, and a different
user, project, or thread. The payload is still stored.

## Run the gate

Use the pinned `meshc`, the strict runtime archive, and PostgreSQL 17 binaries
via `MESHC`, `MESH_RT_LIB_PATH`, and `PG_BINDIR`. Use Python with
`websockets==16.0`, the cached ClickHouse image, and the Chromium and WebKit
versions installed for the web lockfile. [Strict runtime setup](../../services/api/tests/logs-live.md#run-the-gate)

```sh
npm --prefix web ci --offline --no-audit --no-fund
python3 -B services/api/chat/tests/verify_preview_browser.py
python3 -B services/api/chat/tests/verify_result_route.py
npm --prefix web run typecheck
```

## Local result

Chromium and WebKit passed on macOS arm64. Each browser replayed seven
contiguous frames, fetched the exact preview pairs over HTTPS, and rendered
the two-point chart and exact scalar. Inspect showed the stored query IR,
executed SQL, duration, and sample rows. Both browsers repeated those checks
after reload and showed the expired preview as unavailable.

The native listener rejected a duplicate Origin header and a binary command.
The ClickHouse proxy recorded zero requests during API replay, browser
rendering, inspection, and reload. The result-route regression and web
typecheck passed. The gate shut down its local services and removed the
temporary builds, stores, and browser output.
