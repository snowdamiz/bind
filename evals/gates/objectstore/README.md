# T0.3.4 object-store gate

Run from the repository root with Python 3.9+ on macOS or Linux and the Bind
Mesh toolchain on PATH. If using a separate compiler build, pass `--meshc`
and set `MESH_RT_LIB_PATH` to its matching runtime archive when needed.

## Disposable MinIO smoke

The smoke mode needs a local MinIO binary and AWS CLI v2. The CLI creates
the bucket on the disposable server. The Mesh client performs every
measured request.

```sh
meshc test lib/objectstore
python3 evals/gates/objectstore/run.py --minio /path/to/minio --smoke-count 8
```

The harness starts MinIO on loopback with generated process environment
credentials, then removes the server and its temporary data on exit.

## Live US R2 acceptance

T0.3.4 requires a separately provisioned, disposable bucket in Cloudflare
R2's US jurisdiction and bucket-scoped credentials with read, write, and
list access. Inject `BIND_R2_ACCOUNT_ID`, `BIND_R2_BUCKET`,
`BIND_R2_ACCESS_KEY_ID`, and `BIND_R2_SECRET_ACCESS_KEY` in the launcher
environment. The harness uses the US endpoint with signing region `auto`
and writes 1,000 objects of 8,000,000 bytes each under a unique prefix.
It prints the prefix in the report for cleanup. Plan to remove that prefix
or discard the test bucket after the run. [Cloudflare R2 jurisdiction documentation](https://developers.cloudflare.com/r2/reference/data-location/)

```sh
python3 evals/gates/objectstore/run.py --r2 --report docs/gates/r2.md
```

The writer and observer are separate Mesh processes. After each successful
PUT the harness immediately dispatches a single ListObjectsV2 request from
the observer, using the previous key as `start-after` and a page size of one.
The next PUT can proceed during that listing. The first response must
contain the acknowledged key. The writer then GETs every successful PUT
and verifies all bytes. The hot path uses reusable HTTP clients.
Nearest-rank P50 and P99 measure the Mesh calls, including signing and HTTP.
GET byte comparison and interprocess dispatch are outside the timing.
A missing listing, content mismatch, or request failure fails the run.

The client uses path-style requests and the ListObjectsV2 URL-encoded XML
response. It returns one page and the truncation flag. Use the last key as
`start-after` for a subsequent page. Mesh's HTTP URL parser normalizes
standalone dot path segments, so the client rejects keys with those
components.

Live R2 acceptance remains pending until the full gate runs in the US
jurisdiction. Local MinIO timing describes the smoke environment.
