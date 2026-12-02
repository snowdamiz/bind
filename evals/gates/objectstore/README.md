# T0.3.4 object-store gate

Recovered from `6459afa`. See the [gate report](../../../docs/gates/objectstore.md)
for historical evidence, recovery checks, and outstanding qualification.

Run from the repository root with Python 3.9+ on macOS or Linux and the Bind
Mesh toolchain on PATH. The harness compares `meshc --version` with the
recorded `vendor/mesh` gitlink. If using a separate compiler build, pass
`--meshc` and set `MESH_RT_LIB_PATH` to its matching runtime archive. For
Mesh tests also set `MESH_TEST_RT_LIB_PATH` when needed. Use the source-built,
checksum-validated compiler and runtime archives from the same revision
(D19); a version match alone does not attest the loaded runtime.

## Offline adapter checks

```sh
python3 -B -m unittest discover -s evals/gates/objectstore/tests -p 'test_run.py' -v
```

These checks use mocks for all worker operations and Docker startup,
and verify the fixed synthetic signature vector with Python's standard
library. They do not make signed HTTP requests or qualify Mesh.

## Disposable MinIO smoke

The smoke mode needs a local MinIO binary and AWS CLI v2. The CLI creates
the bucket on the disposable server. The Mesh client performs every
measured request.

```sh
meshc test lib/objectstore
meshc test evals/gates/objectstore/tests/gate_rules.test.mpl
(cd lib/objectstore && meshc verify . --json)
(cd evals/gates/objectstore && meshc verify . --json)
python3 -B evals/gates/objectstore/run.py --minio /path/to/minio --smoke-count 8
```

The harness starts MinIO on loopback with generated process environment
credentials, then removes the server and its temporary data on exit.

## Hosted bounded local fixture (separate from acceptance)

On a disposable Linux x86-64 CI runner, after validating the matching
source-built artifact and preparing AWS CLI v2 and the approved,
digest-pinned local MinIO image, run:

```sh
set -euo pipefail
pin=$(git rev-parse HEAD:vendor/mesh)
test "$(cat "$MESH_TOOLCHAIN_DIR/mesh-pin.txt")" = "$pin"
(cd "$MESH_TOOLCHAIN_DIR" && sha256sum -c SHA256SUMS)
export MESH_RT_LIB_PATH="$MESH_TOOLCHAIN_DIR/lib/libmesh_rt.a"
export MESH_TEST_RT_LIB_PATH="$MESH_TOOLCHAIN_DIR/lib/libmesh_test_rt.a"
meshc="$MESH_TOOLCHAIN_DIR/bin/meshc"
"$meshc" --version | grep -F "(git $pin)"
"$meshc" test lib/objectstore/tests/objectstore.test.mpl
"$meshc" test evals/gates/objectstore/tests/gate_rules.test.mpl
(cd lib/objectstore && "$meshc" verify . --json)
(cd evals/gates/objectstore && "$meshc" verify . --json)
python3 -B -m unittest discover -s evals/gates/objectstore/tests -p 'test_run.py' -v
timeout --kill-after=30s 12m python3 -B evals/gates/objectstore/run.py \
  --hosted-smoke --meshc "$meshc" --report "$RUNNER_TEMP/objectstore-smoke.md"
```

Here `MESH_TOOLCHAIN_DIR` is an absolute path to the extracted, validated
artifact and `RUNNER_TEMP` is the disposable runner's temporary directory.
The fixture only accepts the fixed 8 objects × 8,000,000 bytes (64 MB
written and 64 MB read). The image must already be present:
`cgr.dev/chainguard/minio@sha256:35c1d3c16b7c042cf841993813a59533ac5b05638bb0dde72ebef5af8c8104b0`.
The launcher uses the local Docker socket, `--pull=never`, a random
container name, a loopback-only API port and temporary storage. It
creates a fresh bucket with generated credentials and no shared AWS
configuration, and removes the container in its cleanup path. Discard
the whole runner on a forced timeout. Do not supply R2 account
configuration or credentials; the hosted mode refuses them. No workflow
changes or hosted run are included in this standalone recovery.

Retain the actual Mesh test and verify receipts, and the generated report
(including failures) with the gate's candidate commit and artifact
identity. Qualify the new pending laws via the repository's M17
qualification lane before activating supported ones. A local pass means
8 successful PUT, GET and LIST operations, exact bytes, no errors and
first-list visibility. It is never a pass for the 1,000-object R2 task.

## Founder-only live US R2 bulk component (pending)

T0.3.4 requires a separately provisioned, disposable bucket in Cloudflare
R2's US jurisdiction and bucket-scoped credentials with read, write, and
list access. Inject `BIND_R2_ACCOUNT_ID`, `BIND_R2_BUCKET`,
`BIND_R2_ACCESS_KEY_ID`, and `BIND_R2_SECRET_ACCESS_KEY` in the launcher
environment. The harness uses the US endpoint with signing region `auto`
and writes 1,000 objects of 8,000,000 bytes each under a unique prefix.
It prints the prefix in the report for cleanup. Plan to remove that prefix
or discard the test bucket after the run. [Cloudflare R2 jurisdiction documentation](https://developers.cloudflare.com/r2/reference/data-location/)

The historical 1,000-object bulk mode is retained for a separately authorized
founder qualification, not as part of the hosted fixture or recovery
checks. It must not run automatically or receive production credentials.
The founder owns the disposable bucket, credential grant and cleanup.
Supply the validated compiler and preserve a separate actual bulk
qualification receipt when the authorized run is scheduled.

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

A successful 1,000-object R2 run reports only a bulk PUT/LIST/GET pass.
Full T0.3.4 acceptance remains pending until the bulk component and the
conditional-write, exact-key confirmation, close-sentinel and
retirement-marker fence requirements are qualified. A failure in the
bulk component remains a failure. Local MinIO timing describes only
the smoke environment.

## Terminal stream fence

The recovered `lib/objectstore/stream_fence.mpl` keeps the historical
conditional-write primitives and strict terminal page decision required by
section 6. The bulk object-store gate calls only the basic PUT, GET and
LIST APIs; it neither qualifies closure races nor tests durable loader
cursor settlement/retirement. The separate historical
`evals/gates/stream-fence` source is not part of this standalone
qualification. Recover/requalify it under the loader protocol work,
including the current durable settlement/evidence contract and eventual
founder-authorized R2 storage semantics.
