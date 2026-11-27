# Native logs WebSocket gate

The API has an opt-in WebSocket listener for `/v1/projects/{project_id}/logs/live`. The upgrade uses the browser session cookie and exactly one `Origin` equal to `BIND_APP_ORIGIN`. Send one typed logs query in a text message after opening the socket. The API sends `{"type":"logs","rows":[...]}` as matching rows become available. It uses the same row encoding, typed parameters, ClickHouse read role, and project quota as the historical query.

Mesh sends HTTP 101 before admission. The listener either admits the session or closes the socket before sending any rows. The project in the URL fixes the read scope. The listener checks the session and project before each read and again before sending a nonempty result. A policy failure closes the socket with a reason. Data queued before the server observes a revocation can still reach the client.

A dashboard page can send `{"type":"dashboard_logs","streams":[{"id":"itm_Example","query":{...}}]}` as its first message. Each `query` uses the existing wire format, and the one to six distinct item IDs identify streams on that socket. The listener cycles through streams under the same per-socket read limit. Each stream advances its own read position. Dashboard frames add an `item` key to identify the receiving tile.

Each socket has its own polling actor and bounded reactor queue. When a client disconnects, the actor stops scheduling reads and discards any returned page. An in-flight ClickHouse HTTP request has a three-second transport timeout.

## Limits

| Limit | Value |
| --- | --- |
| Subscription | One text message, up to 64 KiB, within five seconds |
| Time range | Half-open and within one day on either side of the server clock at subscription. `9223372036854775807` selects the upper end of that window. |
| Filters and page size | The HTTP compiler's limits, up to 16 filters and 200 rows per read |
| Outbound frame | Up to 256 KiB. A row too large to send closes the socket with a history fallback. |
| Reads | At least five seconds between reads per socket. Up to two reads per project and 32 total per five-second period, per API process. |
| Upgrade authorization | Up to 32 attempts per second per API process |
| Sessions | Up to two per project and 32 total per API process, with a 30-minute subscription lifetime |

## Catch-up and reconnect

Each subscription starts at the inclusive `from_ns`, including for reconnects. It reads matching rows in ascending `rec_seq` order. Each successful frame advances the in-memory read position to its last `rec_seq`. A new row with a lower event timestamp can still arrive while the socket is open if its timestamp falls inside the original range and its `rec_seq` exceeds that position.

The existing web client sends the newest timestamp it holds on reconnect and deduplicates by `rec_seq`. That hook replays visible ties at the inclusive boundary. A late arrival before that boundary requires an HTTP refresh of the affected history. A lower sequence that first becomes visible after a higher one has been sent can also be missed while connected. The ClickHouse read position is valid only if matching rows become visible in ascending sequence order.

A durable cursor needs a PostgreSQL frontier that covers all preceding settled units for the project and a ClickHouse reader that can see every write through that frontier. Loader claims allocate ordinals before settlement. The highest visible sequence alone cannot prove that earlier units are visible. A future resume token must bind the project, original filter scope, settled frontier, and read target or restore generation. The browser would return the last applied token with the original query on reconnect.

## Run the gate

The stock Mesh pin collapses repeated headers with identical casing, exposes binary messages through the text callback, and provides no application close operation for an accepted socket. The local adapter preserves raw Origin cardinality through admission, checks the frame opcode, and permits the API to close revoked or invalid subscriptions. It applies only to the private loopback listener selected by the negative port argument. The positive-port install listener uses the existing runtime path. The API fails startup if you enable the live listener on the stock runtime.

Build the adapter from the pinned Mesh SHA `61f423a8a32eff8ab929df84c10411b17e5ff088` in a disposable Mesh checkout. Use a stock compiler with its matching stock archive installed alongside it. Set `BIND_REPO` and `MESH_CHECKOUT` to absolute paths, and set the other two variables for your installed tools.

```sh
git -C "$MESH_CHECKOUT" apply --unidiff-zero "$BIND_REPO/services/api/tests/mesh-strict-ws.patch"
(cd "$MESH_CHECKOUT" && cargo +1.99.0 build --locked -p mesh-rt)
cd "$BIND_REPO"
export MESHC=/path/to/pinned/meshc
export PG_BINDIR=/path/to/postgresql-17/bin
python -m pip install -r evals/gates/websocket/requirements.txt
MESH_RT_LIB_PATH="$MESH_CHECKOUT/target/debug/libmesh_rt.a" \
	python -B services/api/tests/verify_logs_live.py
```

The gate starts PostgreSQL 17 and ClickHouse 26.3 with the repository's test migrations. It writes fixture rows directly to ClickHouse and uses real WebSocket clients against the native API. Public ingress, live loader throughput, and the browser's 1,000 lines per second target are outside this gate. The live listener remains off unless `BIND_LOGS_WS_PORT` is set.

When enabled, `BIND_LOGS_WS_PORT` must differ from `HTTP_PORT` and `BIND_INSTALL_WS_PORT`. Use the historical route's ClickHouse reader credentials. A public proxy would need to forward the logs upgrade path to the loopback listener.

## Local result

The gate passed on macOS arm64 with PostgreSQL 17.11 and ClickHouse 26.3.72.6. It held a ClickHouse response while removing project membership and confirmed that the revoked socket received a close without rows. The second tenant received its rows while that response was held. The historical logs, sign-in, install WebSocket, and seven compiler query checks also passed. The adapter passed 129 Mesh WebSocket runtime tests.
