# T3.2.1 streaming GitHub tarball transport

Run the gate with Python 3.10 or later, Rust 1.99.0, and the pinned Mesh compiler and runtime. Set `MESHC` to the compiler and `MESH_RT_LIB_PATH` to `libmesh_rt.a`. The gate builds two native Mesh executables and `mesh-archive` in disposable directories. [Bind Mesh pin](../mesh-pin.md)

```sh
python3 lib/github_app/tarball/tests/verify.py
```

The gate checks signed and unsigned downloads, byte-exact source output, and archive path filtering. Rejected destinations produce zero requests. A codeload redirect produces one request even when its body is a valid archive. Status, response framing, short HTTP transfers, truncated gzip, and corrupt gzip all fail and leave an empty staging directory. The loopback server checks the request target and headers. The gate also checks that a production build rejects a literal loopback Location.

On Apple Silicon, downloads of 8,393,347 and 75,539,001 compressed bytes used 19,841,024 and 19,693,568 bytes of peak extractor RSS. The gate runs one download at each size and verifies every extracted file by SHA-256. `/usr/bin/time` measures extractor RSS, with a gate limit of 48 MiB per download and less than 16 MiB growth between sizes. The earlier 500 MB check covers `mesh-archive` in isolation. [Archive gate](../../native/mesh-archive/README.md)

Pass `--full-size` to replace the 72 MiB case with a 500 MiB archive. On Apple Silicon, one loopback download transferred 524,576,354 compressed bytes and verified all 1,000 extracted files by SHA-256. The extractor used 20,004,864 bytes of peak RSS. The measurement covers the extractor process with the loopback fixture enabled.

## Extractor contract

`lib/github_app/tarball/build.sh /absolute/path/to/extractor` builds the production executable. Its only argument at run time is the absolute path to a private, existing staging parent created for this attempt. Send six UTF-8 lines terminated by LF through a private stdin pipe, then close the pipe. The input limit is 4,608 bytes.

```text
302
<verified positive int64 repository ID>
<verified owner>
<verified repository name>
<verified lowercase 40-digit commit SHA>
<single Location header from the scoped response>
```

The executable accepts `https://codeload.github.com/<owner>/<repo>/legacy.tar.gz/<sha>` with an optional single `token` query parameter. It compares owner and repository names without regard to ASCII case and requires an exact commit SHA. The test build alone maps that validated path and query to its fixture's literal loopback port. [GitHub App download contract](../plan/11-github-app.md#the-worker-gets-code-over-https-with-no-git-binary)

The GET uses certificate-verified HTTPS in production, with proxies and redirects disabled. It sends no bearer, cookies, or referrer. A `200` response must carry a single `Content-Length` or complete chunked framing. The native Hyper HTTP/1 adapter feeds at most 8 KiB per call to `mesh-archive`. It caps download size at 4 GiB and the response head buffer at 16 KiB. The HTTP deadline is 120 seconds, with limits of 10 seconds for TCP connection establishment and 15 seconds for the response head. The pinned `Http.stream_bytes` API exposes a stream handle with no status or completion result. The adapter checks both before the checkout can be returned.

On success, stdout contains a JSON receipt with `repository_id` as a decimal string, `commit_sha`, and `checkout_directory` as one directory name under the staging parent. The caller owns the staged checkout. On failure, the executable exits with code 1 and writes a fixed `TARBALL_*` or `ARCHIVE_*` code to stderr. The receipt and error omit the Location.

## Production handoff

The trusted caller owns the protected, bounded API GET to the verified repository and commit. It must check for exactly one Location header before launching the extractor. A header map that collapses duplicates cannot establish that check. The caller passes the approved Location only through the private stdin pipe. Keep it out of durable jobs, process arguments, environment variables, and logs.

### Caller contract

The trusted `bind-worker` sends the six lines above to `/run/bind-worker-tarball.sock` over `AF_UNIX` `SOCK_STREAM`. Use one connection per request. Call `shutdown(SHUT_WR)` after the final LF and read one LF-terminated JSON object, up to 512 bytes, followed by EOF. The socket belongs to `bind-worker` and has mode `0600`. The service allows two active connections.

A success receipt contains `repository_id`, `commit_sha`, `attempt_id`, and `checkout_directory`. The caller checks that `repository_id` and `commit_sha` equal the authorized target. `attempt_id` is 32 lowercase hex digits. `checkout_directory` matches `bind-checkout-[A-Za-z0-9]{6}`. Neither name is supplied in the request.

An error receipt has one `error` field with a fixed `TARBALL_HANDOFF_*` code. Input, deadline, extractor exit, receipt validation, I/O, and cleanup failures have distinct codes. Treat EOF without a complete valid receipt or a connection failure as a failed handoff. Allow for up to 145 seconds of service runtime plus manager startup and stop time. The launcher allows five seconds for request EOF and 135 seconds for the entire request and extraction. The launcher caps each response write at one second. `TarballClient.request_tarball_checkout` implements the typed socket protocol. [Trusted client](../../lib/github_app/tarball/client/README.md)

### Sandbox launch and staging

Systemd starts one `bind-worker-tarball@.service` as `bind-worker-sandbox` per accepted connection. The unit loads zero credentials and masks `/run/credentials`, the credential stores, and `/proc`. Its syscall filter blocks direct process inspection of the long-running sandbox worker under the same UID. The launcher inherits only systemd's invocation metadata. It gives the extractor an empty environment, one private input socket, bounded stdout, and discarded stderr. The extractor checks the Location, HTTP status, and framing. [Systemd execution environment](https://www.freedesktop.org/software/systemd/man/249/systemd.exec.html)

The encrypted root is `{{ disk_encryption_mount_point }}/worker-sandbox`, which the sandbox worker already uses. The role prepares the `0700` `.tarball-attempts` directory under that root. The launcher creates a `0700` attempt directory using systemd's invocation ID and gives that path to the extractor. The checkout remains sandbox-owned at the following path.

```text
<sandbox root>/.tarball-attempts/<attempt_id>/<checkout_directory>/
```

The launcher checks the receipt against the request and verifies that the attempt contains exactly one real, private, sandbox-owned checkout directory. It passes only the stage's directory lease to the extractor alongside the private input socket and stdout. On failure it kills and reaps a timed-out extractor, then renames the attempt before unlinking its files. Systemd stops the service cgroup and calls `ExecStopPost` to retry cleanup after an abnormal exit. A clean exit preserves the attempt for sandbox admission. The hourly sweeper removes unclaimed stages after 24 hours and skips held leases. If the authorized host loses an unpublished stage, the caller can request a fresh extraction. [Sandbox checkout API](../../services/worker/repo_maintenance/README.md#staged-tarball-admission) · [GitHub credential isolation](../plan/14-privacy-security-compliance.md#github-credentials)

### Verification and deployment status

```sh
python3 -B infra/config/tests/verify_tarball_handoff.py
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a CARGO_NET_OFFLINE=true \
    python3 -B infra/config/tests/verify_tarball_handoff.py --compiled
docker run --rm --init --pull=never --network none \
    --mount type=bind,source="$PWD",target=/source,readonly \
    --entrypoint /usr/bin/python3 node:22.23.5-bookworm \
    -B /source/infra/config/tests/verify_tarball_handoff.py --distinct-uids
```

The Apple Silicon socket gate covers malformed and oversized requests, tainted process output, invalid receipts, stalled input and extraction, client disconnect, reaping, and stop-hook cleanup. The compiled lane uses Mesh `61f423a8`, Rust 1.99.0, and a synthetic loopback HTTP provider. It checks source bytes, zero calls for a rejected Location, redirect rejection, and cleanup after an incomplete response. The standalone extractor gate also passed at the same pin.

The cached Linux container verified socket permissions, credential file permissions, distinct process UIDs, and sandbox ownership using existing `daemon` and `nobody` accounts. The staging inventory rendered all 44 templates. `systemd-analyze verify` accepted the rendered socket and service on cached Ubuntu systemd 249, with `/usr/bin/true` in place of the image's missing Python interpreter. The container exposed a read-only cgroup and could not start a systemd manager. Live socket activation, credential masking, and service cgroup cleanup still need an authorized Linux qualification run.

`scripts/build-services` builds the production extractor. The staging release inventory includes `github-tarball-extractor` in the archive and checksum manifest. Both systemd units resolve their executables through `/opt/bind/slots/worker-sandbox`, so a slot switch or rollback selects the worker and extractor together. Outside the staging inventory, `bind_services_worker_sandbox_release_link` defaults to `bind_current_release_link`.

The pinned Mesh release build on Apple Silicon excluded the loopback fixture even when the caller set `BIND_TARBALL_BUILD_FIXTURE=1`. `bind-node-apply install` verified the archive and installed the executable. The installed extractor rejected invalid input and left its staging directory empty. A clean `scripts/build-services` run built all five artifacts, packaged the staging manifest, and passed service health checks. The deploy regression exercises a missing extractor, two successive releases, and rollback. [Deploy regression](../../infra/deploy/tests/test_deploy.py)

`bind_services_enable_tarball_handoff` defaults to `false`. Enable it after installing a release that contains the extractor. Keep such a release available for rollback while the socket is enabled. Production wiring still needs the protected GitHub request and a durable receipt tied to the authorized sandbox admission on the same host.

### Staged checkout admission

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  PG_BINDIR=/path/to/postgresql@17/bin CARGO_NET_OFFLINE=true \
  python3 -B services/worker/repo_maintenance/tests/verify.py --tarball
```

The native gate passed on Apple Silicon at Mesh `61f423a8`. It races two
matching publications and checks that the cache keeps the winning directory
inode. It exercises a reader lease, expiry, immediate eviction, replay after
interrupted cleanup, and rejection of out-of-scope receipts and unsafe
filesystem entries. The `--tarball` lane sends the request with the pinned
Mesh socket client. The launcher invokes the pinned extractor against a
loopback provider and the sandbox admission call consumes the client's receipt.
The gate checks one exact provider request and the extracted file paths and
bytes. The `--worker` lane also runs the assembled sandbox worker's sweep.
The gate holds a download open during an expiry pass and verifies that the
sweeper skips the active attempt. Separate fixtures verify the exact 24-hour
boundary, protection from a lease held by an extractor after the launcher
closes its copy, and replay of an interrupted removal.
