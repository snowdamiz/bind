# Historical logs HTTP gate

The assembled Mesh API passed the HTTP gate with disposable PostgreSQL 17.11 and ClickHouse 26.3.72.6. The gate used the Bind Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`, the PostgreSQL auth and project migrations, and all 28 ClickHouse migrations. [Route gate](../../services/api/tests/verify_logs.py)

## Run the gate

With Docker Compose running, set `MESHC` to the pinned compiler and `PG_BINDIR` to the PostgreSQL 17 tools directory. Run this command from the repository root.

```sh
MESHC=/path/to/meshc PG_BINDIR=/opt/homebrew/opt/postgresql@17/bin \
	python3 -B services/api/tests/verify_logs.py
```

Set `MESH_RT_LIB_PATH` to the runtime archive if it lives outside the compiler's install layout.

The gate obtains a session through the assembled email sign-in routes and uses the cookie and CSRF token on the logs route. It checks the HTTP response and queries ClickHouse's own logs and quota counters.

- Rejected requests sent zero ClickHouse reads. The cases cover a missing session, a foreign origin, invalid content type or CSRF token, inaccessible projects, and invalid query input.
- A same-org viewer could read an org project. A restricted project became visible to an org admin. Removing membership or revoking the session blocked the next request.
- Rows preserved exact nanoseconds, full UInt64 values, and quotes, Unicode, and control characters. Pagination respected the exclusive upper bound, timestamp ties, and the 200-row limit.
- All successful reads used `readonly=1`. ClickHouse recorded query usage only for authorized project quota keys.

The standalone `Query.Logs` gate passed all seven tests, and the assembled health, email, session, onboarding, and GitHub HTTP regression gate passed. [Query gate](logs-query.md) [Auth gate runner](../../services/api/tests/verify_auth.py)

## Browser contract

Send `POST /v1/projects/{project_id}/logs/query` from the configured app origin with JSON, `credentials: "include"`, and the `X-CSRF-Token` from `GET /v1/session`.

```json
{
	"kind": "logs",
	"from_ns": "1795708800000000000",
	"until_ns": "1795712400000000000",
	"text": "restart timeout",
	"filters": [{"field": "severity", "op": "gte", "value": 17}],
	"limit": 100
}
```

The interval includes `from_ns` and excludes `until_ns`. Each query covers at most 30 days. The default limit is 100 and the maximum is 200. The optional `page_after` contains the previous response's `next_cursor`, with canonical decimal strings `ts_ns` and `rec_seq`. Keep the range and filters fixed while paging.

The response contains `rows` and `next_cursor`. Each row has `ts_ns`, `rec_seq`, `env`, `service`, `release`, `severity`, `template_id`, `event_id`, and `body`. Timestamps and IDs are decimal strings. The cursor is `null` on the last page.

Filters use `field`, `op`, and `value`. The supported fields are `env`, `service`, `release`, `severity`, and `template_id`. Use numbers for severity and decimal strings for template IDs. `in` takes an array, `contains` works on string fields, and `exists` accepts omitted, null, or true values. For `template_id`, `exists` selects rows with an assigned template.

The route accepts bodies up to 64 KiB and at most 16 filters. An `in` list takes 1 to 16 values. The query compiler caps each text value at 256 bytes and the combined ClickHouse HTTP bindings at 6,000 bytes.

The browser fixture opens `/v1/projects/{project_id}/logs/live` and sends the same request body as its subscription after the socket opens. It receives JSON messages shaped as `{"type":"logs","rows":[...]}`. Production WebSocket qualification is tracked separately.

## API configuration

`register_logs_route` mounts the historical route with the API's browser origin and PostgreSQL auth pool. It checks current session and project membership before calling ClickHouse.

The API uses `BIND_CLICKHOUSE_URL` and reads the dashboard login password from `$CREDENTIALS_DIRECTORY/clickhouse_password`. Use the `bind_dash` login with default role `bind_dash_role`. The route also accepts `BIND_LOGS_CLICKHOUSE_URL` and `BIND_LOGS_CLICKHOUSE_PASSWORD_FILE` overrides. An unavailable reader returns `503` to an authorized request.

The pinned Mesh HTTP client trusts Web PKI roots. The staging private-CA endpoint needs a TLS-verifying loopback proxy or an HTTPS endpoint with a trusted certificate. The route gate exercises a loopback ClickHouse connection. [Staging endpoint config](../../infra/config/inventories/staging/group_vars/app_hosts.yml)
