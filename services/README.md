# Build and smoke-test the Mesh services

Run these commands from the repository root with Bind's pinned `meshc` on
`PATH`. To use a compiler at another path, set `MESHC` to its executable path.
The build writes `api`, `gateway`, `loader`, and `worker` to `.build/bin/`.

```sh
scripts/build-services
services/smoke-health
meshc test lib/health/tests/port.test.mpl
meshc verify lib/health --json
```

The smoke test uses `curl` to check HTTP 200 and the service name returned by
`GET /healthz`, then requires each process to exit successfully after
SIGTERM. Keep the default ports free while the test runs.

| Binary | Default port |
| --- | --- |
| `gateway` | 8081 |
| `api` | 8082 |
| `loader` | 8083 |
| `worker` | 8084 |

Set `HTTP_PORT` to an integer from 1 through 65535 to override a binary's
default. The smoke test also checks an override on port 18081. To use a
different port for that check, set `BIND_HEALTH_TEST_PORT`.
Invalid overrides (including empty, nonnumeric, fractional, out-of-range, and
overflowing values) must exit with status 1 and a diagnostic instead of
starting a server. The Mesh regression tests exercise the valid range's
boundaries, and the law checks the port predicate over the full signed
`Int` domain.

The stubs use Mesh's native `HTTP.serve_on` with a numeric IP literal from
`HTTP_BIND_ADDRESS`. Direct launches retain the previous wildcard default
(`::`), including launches in service containers. To restrict a direct
launch to IPv4 loopback, set `HTTP_BIND_ADDRESS=127.0.0.1`. Invalid addresses
and bind failures exit with status 1, without falling back to a wildcard.
The local development supervisor always supplies `127.0.0.1`, overriding
any inherited bind address.
