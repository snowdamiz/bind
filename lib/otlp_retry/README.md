# OTLP retry eligibility

The pure policy for Bind's internal OTLP/HTTP log exporter (plan sections 6,
15 and 17). Import it from `OtlpRetry`:

```mesh
from OtlpRetry import should_retry
```

`should_retry(status, attempts_left)` is true exactly for HTTP 429, 502, 503
and 504 with at least one additional send remaining. A non-positive budget
never permits another send. HTTP 200 is terminal, including a response with
`partial_success`. This function decides only HTTP response eligibility;
network failures, delay, jitter, `Retry-After`, batch identity and actual
sending belong to the exporter.

From this package directory, run both checks:

```sh
meshc verify . --json
meshc test .
```

The law specifies the result for every integer input; the regression suite
calls the compiled function across HTTP statuses and budget boundaries.
