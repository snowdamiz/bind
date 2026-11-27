# T3.2.1 streaming GitHub tarball transport

Run the gate with Python 3.10 or later, Rust 1.99.0, and the pinned Mesh compiler and runtime. Set `MESHC` to the compiler and `MESH_RT_LIB_PATH` to `libmesh_rt.a`. The gate builds two native Mesh executables and `mesh-archive` in disposable directories. [Bind Mesh pin](../mesh-pin.md)

```sh
python3 lib/github_app/tarball/tests/verify.py
```

The gate checks signed and unsigned downloads, byte-exact source output, and archive path filtering. Rejected destinations produce zero requests. A codeload redirect produces one request even when its body is a valid archive. Status, response framing, short HTTP transfers, truncated gzip, and corrupt gzip all fail and leave an empty staging directory. The loopback server checks the request target and headers. The gate also checks that a production build rejects a literal loopback Location.

On Apple Silicon, downloads of 8,393,347 and 75,539,001 compressed bytes used 19,841,024 and 19,693,568 bytes of peak extractor RSS. The gate runs one download at each size and verifies every extracted file by SHA-256. `/usr/bin/time` measures extractor RSS, with a gate limit of 48 MiB per download and less than 16 MiB growth between sizes. The earlier 500 MB check covers `mesh-archive` in isolation. [Archive gate](../../native/mesh-archive/README.md)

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

Production still needs a launcher that runs the executable under the sandbox account, with a clean environment and only the intended file descriptors. The launcher owns the wall-clock deadline, crash cleanup of the attempt directory, and receipt validation against the verified repository, commit, and staging parent before use. This gate covers the standalone process over synthetic loopback. Live GitHub redirect compatibility and the sandbox launcher remain unqualified. [GitHub credential isolation](../plan/14-privacy-security-compliance.md#github-credentials)
