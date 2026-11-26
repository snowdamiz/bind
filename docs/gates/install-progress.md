# Install progress API gate

The native Mesh API passed on macOS arm64 with PostgreSQL 17.11 and Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`.

- Real HTTP and WebSocket clients received the install wire shapes. The test covered two tenants, a member excluded from a restricted project, exact WebSocket Origin and path checks, and HTTP CORS.
- PostgreSQL rejected samples before loader settlement and from a different project's record position. The test exercised separate API, loader, and dispatcher roles, migration down and up, invalid timestamps, and credential redaction in nested JSON.
- Two sockets watching one project shared its one-second progress read. Both received the first record within five seconds of the commit command. The second tenant received only its own record. The test confirmed that polling stopped after the last disconnect and that a reconnect received the stored state on open.

## Reproduce the gate

Build `meshc` and `mesh-rt` from the version in [the Mesh pin](../mesh-pin.md). Use a Python environment with the WebSocket dependency from [the WebSocket gate](../../evals/gates/websocket/requirements.txt). The test starts disposable PostgreSQL using the binaries from `pg_config --bindir` or `PG_BINDIR`.

```sh
export MESHC=/path/to/mesh/target/debug/meshc
export MESH_RT_LIB_PATH=/path/to/mesh/target/debug/libmesh_rt.a
python -m pip install -r evals/gates/websocket/requirements.txt
python -B services/api/tests/verify_install.py
python -B services/api/tests/verify_auth.py
```

## Service boundaries

Set `BIND_INGEST_ORIGIN` to the bare ingest origin and `BIND_INSTALL_WS_PORT` to a separate, private listener port to enable the routes in the assembled API. Mesh binds the WebSocket port on all IPv4 interfaces. The ingress deployment must keep that port private, route the public install upgrade to it over HTTP/1.1, and reject requests with anything other than one Origin header equal to the app origin. Mesh sends HTTP 101 before the callback and collapses repeated header names with identical casing in its map. The callback closes rejected upgrades with code 1008 before sending install data.

The loader integration calls `loader_observe_install_record` as `bind_loader` with the first eligible, redacted sample and its settled segment and record position. The loader owns sample selection, the deletion check, and the repo-match result. The gate exercises PostgreSQL's dispatcher mark and finish with fixture membership evidence. Loader publication, live ClickHouse ingestion, and ingress routing remain outside the verified path.
