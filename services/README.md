# Build and smoke-test the Mesh services

Run these commands from the repository root with Bind's pinned `meshc` on
`PATH`. To use a compiler at another path, set `MESHC` to its executable path.
The build writes `api`, `gateway`, `loader`, and `worker` to `.build/bin/`.

```sh
scripts/build-services
services/smoke-health
```

The smoke test uses `curl` to check HTTP 200 and the service name returned by
`GET /healthz`. Keep the default ports free while the test runs.

| Binary | Default port |
| --- | --- |
| `gateway` | 8081 |
| `api` | 8082 |
| `loader` | 8083 |
| `worker` | 8084 |

Set `HTTP_PORT` to an integer from 1 through 65535 to override a binary's
default. The smoke test also checks an override on port 18081. To use a
different port for that check, set `BIND_HEALTH_TEST_PORT`.
