# Mesh language fact sheet

Source and docs review, 2026-11-26. Nothing was built or run.

- Repo: `github.com/snowdamiz/mesh-lang`, `main` at `9fc9031` (2026-11-22). `hyperpush-org/mesh-lang`, which the README badge and installer name, resolves to the same repo (`gh api`, verified).
- Docs: `website/docs/docs/**` in the repo is the source of `meshlang.dev/docs/`. The live `/docs/web/` page matched the repo copy on every limit quoted below (verified by fetch). Other pages were read from the repo copy.
- Paths below are repo-relative. `rt/` means `compiler/mesh-rt/src/`. `docs/X` means `website/docs/docs/X/index.md`, served at `meshlang.dev/docs/X/`.
- Every row is `verified` (read this session) unless it says `unverified` or `not found`.
- **Release gap.** The latest release is `v0.1.8` (2026-09-29). `main` is 652 commits ahead. Durable `Jobs` (`rt/jobs/`, first commit 2026-11-19) and blind RSA are on `main` only. The installer ships `v0.1.8`. The docs site describes `main`.

## 1. The 12 needs

| # | Need | Status | Short reason |
|---|---|---|---|
| 1 | Ingest gateway | Supported with caveats. gRPC has no path inside Mesh | HTTPS/1.1 works. 1 MiB body cap, no chunked, no keep-alive, no gzip, zstd or protobuf, no HTTP/2 |
| 2 | Hot path per line | Supported with caveats. FFI likely needed for the target | `Regex` wraps Rust `regex` behind a process-wide mutex and a 64-pattern cache |
| 3 | ClickHouse HTTP and S3 | Supported with caveats | HTTP client and the SigV4 primitives exist. No request compression, no S3 or ClickHouse package |
| 4 | Postgres | Supported with caveats | TLS, SCRAM, pool, transactions, migrations. No public LISTEN/NOTIFY, no named prepared statements |
| 5 | GitHub App | Mixed. Webhook verify supported. RS256 and repo download need FFI | No RSA PKCS#1 v1.5 signing, no subprocess, no tar, zip or gzip |
| 6 | tree-sitter | Missing but reachable through FFI | `@native` static archive. No package exists |
| 7 | LLM calls with streaming | Supported with caveats | `Http.stream` exists. Total timeout caps at 120 s. SSE parsing and retries are yours |
| 8 | Jobs, schedulers, queues | Supported on `main`, not in `v0.1.8` | Postgres-backed `Jobs` with retries, cron, uniqueness. Days old |
| 9 | JSON API, WebSocket, SSE | JSON and WebSocket supported with caveats. SSE server missing | Responses are fixed `Content-Length`. WebSocket sends text only |
| 10 | Stripe, email, Slack | Supported with caveats | HMAC-SHA256 and HTTP client cover it. No SMTP found |
| 11 | Same logic in Node and iOS | Supported with caveats | Library builds give a C ABI and Swift bindings. One call at a time, 1 MiB per call. No WASM |
| 12 | Containers, metrics, CI | Supported with caveats | Linux x86_64 and arm64 glibc. No metrics exporter, tracing, coverage, debugger or profiler |

### Evidence and smallest closure per need

**1. Ingest gateway**
- TLS: `HTTP.serve_tls(router, port, cert, key)` with rustls (`docs/web` "TLS"; `rt/http/server.rs:76-104`).
- HTTP/1.1 only, hand-rolled parser (`rt/http/server.rs:1-19`). HTTP/2, ALPN, gRPC: `not found` in `rt/http/`, `rt/Cargo.toml`, or any docs page.
- Limits are compile-time constants: 8 KiB headers, 100 headers, **1 MiB body** (`rt/http/server.rs:870-871`, `:943-963`). Any `Transfer-Encoding` request is rejected (`:951-953`).
- Every response carries `Connection: close`. One request per TCP connection (`rt/http/server.rs:1065`).
- Socket I/O is blocking with 30 s read and write timeouts, on a scheduler worker (`rt/http/server.rs:17-19`, `:873-877`). A slow client holds one worker thread.
- Backpressure: admission queue of 512 connections or 64 MiB, then `503` with `Retry-After: 1` (`docs/environment-variables` "Admission and routing"; `rt/http/server.rs:1311-1323`). A refused TLS connection is closed without a reply.
- Shutdown: `Process.install_shutdown_signals()` makes `HTTP.serve` stop accepting and drain (`docs/web` "Graceful Shutdown"; `rt/http/server.rs:1151-1163`). The drain has no deadline.
- API key auth: middleware with `HTTP.use`, plus `Crypto.sha256` and `Bytes.secure_equals`. Per-tenant rate limit: no built-in. The SQLite starter shows an actor-backed limiter (`docs/tooling` line 648).
- gzip, zstd, protobuf: `not found` in runtime exports or docs. `flate2` is a dependency of `meshpkg` and the registry only (`Cargo.toml:45`).
- Closure:
  - Put Envoy or an OpenTelemetry Collector in front. It terminates TLS and HTTP/2, accepts OTLP/gRPC, decompresses, splits batches under 1 MiB, and forwards OTLP/HTTP. This closes gRPC, keep-alive and compression with no Mesh change.
  - Decode protobuf through a native package (Rust `prost` or hand-written decoder behind `Bytes -> Bytes!String`).
  - Raising the 1 MiB cap means patching one constant and carrying a runtime fork.
  - "No accepted data lost" is application work: reply `200` only after a durable write.

**2. Hot path**
- `Regex.compile`, `is_match`, `captures`, `replace`, `split` (`docs/stdlib` "Regular Expressions"). Backed by the Rust `regex` crate, so linear time (`rt/Cargo.toml` "Phase 119").
- Every call locks one process-wide `Mutex`, scans a 64-entry cache comparing pattern strings, and clones the compiled regex. A 65th distinct pattern evicts and recompiles (`rt/regex.rs:20`, `:55-72`, `:88-93`).
- `captures` returns the first match as `List<String>`. Named groups, match offsets, find-all, regex sets: `not found` (`rt/regex.rs:137-176`).
- Prefix tree: writable in Mesh with `Map` and sum types. No trie in the stdlib (`not found`).
- Performance statement: the project's own CPU loop scored 3.51 M records/s on one core, integer work over pre-decoded JSON (`tools/performance/results.md:1-9`, `:56-66`). No regex or string benchmark exists (`not found` in `tools/performance/`). Whether pure Mesh reaches tens of thousands of lines per second per core with regex is `unverified`.
- Closure: put matcher, extractor and redactor in one Rust crate and call it per batch through `@native` (`Bytes` in, `Bytes` out). The same crate then serves need 11.

**3. ClickHouse and S3**
- Client: `Http.build`, `body_bytes`, `header`, `timeout`, `stage_timeout`, `send`, keep-alive `Http.client()` and `send_with` (`docs/web` "HTTP Client"). Built on `ureq` 3, HTTP/1.1 (`rt/Cargo.toml`; `rt/http/client.rs:11-15`).
- Each request runs on a new OS thread while the calling actor yields (`rt/http/client.rs:754-764`).
- SigV4 pieces: `Crypto.sha256`, `Crypto.hmac_sha256` (returns `SecretBytes` usable as the next key), `hmac_sha256_tag`, `Bytes.to_hex`, `Secret.from_bytes` (`docs/stdlib` "Crypto").
- Gaps: no request-body compression, no streaming request body, no multipart helper. `BytesBuilder` caps at 64 KiB (`rt/bytes.rs:28`), so large bodies are built with `Bytes.concat` or as `String`.
- Closure: write SigV4 and a ClickHouse inserter in Mesh. Add zstd or lz4 through a native package only if network cost demands it.

**4. Postgres**: see section 6.

**5. GitHub App**
- Webhook signature: `Request.body_bytes`, `Crypto.hmac_sha256_tag`, `Bytes.secure_equals` (`docs/web` "Request Accessors"; `docs/stdlib` "Crypto"). Payloads over 1 MiB are rejected by the server cap.
- RS256: `not found`. The only RSA is blind RSA, profile RSABSSA-SHA384-PSS (`docs/stdlib` "Blind RSA"; exports listed in `rt/crypto.rs`, no PKCS#1 v1.5 symbol).
- REST API: HTTP client. Response cap 8 MiB default, 64 MiB maximum (`rt/http/client.rs:28-29`).
- Clone or download: no subprocess API (`not found` in `docs/reference`, `docs/stdlib`, `docs/concurrency`). No tar, zip or gzip. `File.write_bytes` writes 64 KiB per call and only within the first 16 MiB of a file (`docs/stdlib` "Input, Environment, and Files").
- Closure: one native package for RS256 (Rust `ring` or `aws-lc`). For repos, a native package wrapping `libgit2` or tar plus gzip, or a small sidecar that clones and hands paths to the analysis worker.

**6. tree-sitter**: see section 4. `not found` as a package. The docs say Mesh ships no Tree-sitter grammar for itself (`docs/tooling` line 1601), which is unrelated to using the library.

**7. LLM calls**
- `Http.stream` and `Http.stream_bytes` deliver 8 KiB chunks to a callback, one at a time. Return `"stop"` or call `Http.cancel` (`docs/web` "Streaming").
- The callback runs on a dedicated OS thread, not on the calling actor, and has no error channel. Failures show only in `Http.metrics()` (`docs/web` "Streaming"; `rt/http/client.rs:945-961`).
- Timeouts: total and per-stage, each 1 to 120,000 ms (`docs/web` line 578; `rt/http/client.rs:26`, `:1446`). A stream longer than 120 s being cut is `unverified`: the builder applies the global timeout at `rt/http/client.rs:529`, and the stream path was not traced end to end.
- No automatic retries. `Http.retry_class` classifies errors (`docs/web` "Retries and Metrics"). SSE framing: parse `data:` lines yourself.

**8. Jobs**
- In-memory `Job.async`, `await`, `map`. Lost on restart (`docs/concurrency` "Jobs").
- Durable `Jobs` on Postgres: transactional enqueue (`Jobs.enqueue_in`), retries with backoff (default 20 attempts, 60 s handler timeout), priorities, uniqueness, request keys, queue control, pruning, five-field cron with time zones and misfire policy (`docs/concurrency` "Durable jobs", "Recurring jobs"; `docs/concurrency/jobs-operations.md`).
- Each attempt runs in a fresh OS process started from the same executable (`docs/concurrency` line 543; `rt/jobs/worker.rs:45`, `:146`). That isolates crashes and native-code faults.
- Supervisors: `one_for_one`, `one_for_all`, `rest_for_one`. `simple_one_for_one` has no dynamic child API (`docs/concurrency` "Supervision Strategies").
- Caveat: landed 2026-11-19 to 2026-11-22 (PRs 36 to 40), not in any release. Proof matrix is Linux x64 and macOS arm64 (`docs/concurrency` line 499).

**9. JSON API and streaming**
- JSON: `json { }` literals, `Json.parse` with checked accessors, `deriving(Json)` (`docs/web` "JSON").
- Router: exact, `:param`, wildcard. `on_get`, `on_post`, `on_put`, `on_delete`, and `HTTP.route` for any method (`docs/web` "Routing").
- WebSocket server: `Ws.serve` and `Ws.serve_tls`, actor per connection on a non-blocking reactor, rooms and broadcast (`docs/web` "WebSocket"; `rt/ws/server.rs:1-27`). Limit 16,384 connections per process (`rt/ws/reactor.rs:50-58`). It listens on its own port.
- `Ws.send` is text only. No server-side binary send (`rt/ws/server.rs:437`, export list).
- SSE or chunked responses: `not found`. `write_response` writes a whole body with `Content-Length` (`rt/http/server.rs:1048-1067`).
- Doc conflict: `docs/reference` line 677 says inbound WebSocket TLS is not exposed, while `docs/web` documents `Ws.serve_tls`. Treat as `unverified` until compiled.
- Closure: use WebSocket for live tail. If SSE is required, serve it from the front proxy or patch the runtime.

**10. Stripe, email, Slack**
- Stripe signature: same HMAC-SHA256 calls as GitHub. Slack webhook: one `Http` POST.
- SMTP: `not found`. Send email through a provider's HTTP API.

**11. Node and iOS**: see section 4, "Library Builds".

**12. Containers, metrics, CI**: see sections 7 and 8.

## 2. HTTP server and client

| Topic | Server (`HTTP`) | Client (`Http`) |
|---|---|---|
| Protocol | HTTP/1.1 only (`rt/http/server.rs:1-7`) | HTTP/1.1 via `ureq` 3 |
| TLS | rustls, PEM files (`docs/web` "TLS") | rustls with `webpki-roots` (`rt/Cargo.toml`) |
| Body limit | 1 MiB request, constant (`server.rs:871`) | Response 8 MiB default, 64 MiB max (`client.rs:28-29`). Request limit `not found` |
| Streaming | None in either direction | Response streaming by callback. Request streaming `not found` |
| Compression | `not found` | `ureq` built with `gzip` (response decode). Request compression `not found` |
| Keep-alive | None, `Connection: close` (`server.rs:1065`) | `Http.client()` keeps a pool per handle |
| Timeouts | 30 s read, 30 s write (`server.rs:873-877`) | Total 30 s default, stages 5 to 30 s, all capped at 120 s (`client.rs:42-53`, `:26`) |
| Concurrency | Actor per connection. Queue 512 connections, then `503` | One OS thread per request. 4,096 open handles (`client.rs:25`) |
| Redirects | n/a | 10 default, 0 to 20 (`docs/web` line 578) |

- The project's HTTP test tops out at 1,500 requests/s offered, one connection per request, p99 about 1.1 ms on 1 and 4 cores (`tools/performance/results.md:68-93`). No higher load is published.
- Concurrent in-flight requests are bounded by blocking I/O on scheduler workers. Worker count defaults to the CPU count and can autoscale to `MESH_SCHEDULER_MAX_WORKERS` (`docs/environment-variables` "Scheduler"). A designed connection ceiling: `not found`.

## 3. Runtime

- **Scheduler.** M:N. Worker threads default to the CPU count. Spawn requests are distributed through `crossbeam-deque`. A coroutine never moves after it starts, because `corosensei` coroutines are `!Send` (`rt/actor/scheduler.rs:1-26`, `:569`).
- **Preemption.** Cooperative by reduction count, 4,000 per slice, checked at compiler-inserted points (`rt/actor/process.rs:255`; `rt/actor/mod.rs:434-468`). A blocking native call or blocking socket read is not preempted.
- **Blocking I/O.** HTTP server sockets and the Postgres driver use blocking `std::net::TcpStream` on the worker (`rt/http/server.rs:17-19`; `rt/db/pg.rs:14-16`). The pool waits on a `Condvar` (`rt/db/pool.rs:3`, `:20`). The HTTP and WebSocket clients and the WebSocket server are scheduler-aware.
- **Memory.** One heap per actor, conservative mark-sweep, 64 KiB pages, first collection threshold 256 KiB (`rt/actor/heap.rs:1-17`, `:113`). Messages are copied between heaps (`docs/concurrency` line 800).
- **Main thread.** Allocations outside an actor go to a process-lifetime bump arena that is never collected (`rt/gc.rs:5-6`, `:118-120`). Keep long-running loops inside actors.
- **Stacks.** 512 KiB virtual per actor (`rt/actor/process.rs:257-263`). The server header comment still says 64 KiB.
- **Mailboxes.** Bounded at 1,024 messages and 8 MiB (`rt/actor/mailbox.rs:17-18`). `send` returns `2` when full and `3` when the message is too large (`docs/concurrency` line 141). Senders never block.
- **Channels.** `Channel.bounded` and `bounded_bytes` with `try_send` (`docs/concurrency` "Bounded Channels"). The README says channels carry `Int` only, the guide says any type. `unverified` which is current.
- **Crash isolation.** A panic or runtime error ends only its actor and prints `R0001`. Supervisors restart. An HTTP handler panic returns `500` (`docs/concurrency` "Runtime Errors and Panics"; `rt/http/server.rs:1125-1150`). A panic in `main` exits with status 101.
- **Process-fatal cases.** Stack overflow from deep non-tail recursion aborts the process with `R0002` (`rt/stack_overflow.rs:1-7`). Any native-code crash is a process failure (`docs/native-packages` "Ownership and failure rules").
- **Benchmarks.** `tools/performance/results.md`, run 2026-11-18 on 4-vCPU Linode hosts: 6.80 M actor round trips/s (64 pairs, 4 CPUs), 3.51 M records/s CPU loop, supervisor recovery 179 µs on 1 CPU. These are the project's own numbers and were not reproduced.

## 4. FFI, library builds, `Host`

**`@native` packages (Mesh calls C)**, `docs/native-packages`, `docs/native-packages.md` in the repo.
- `mesh.toml` gets `[native] abi = 1`, a `bindings` list, and one `[[native.libraries]]` entry per exact target triple with `path` to a `.a` and its `sha256`. `meshc` verifies the hash and links the archive. It never runs a build script.
- ABI types: `Int` (`int64_t`), `Float` (`double`), `Bool` (`uint8_t`), and opaque pointers for `String`, `Bytes`, `U64`, `U128`, `I128`. Returns may be `Option` or `Result` as `{ uint8_t tag; void *value; }`.
- Structs, tuples, collections, closures and generics are rejected. **Callbacks into Mesh are not possible.**
- `Bytes` ownership: parameters are borrowed for the call. Returned pointers become Mesh-owned and must come from `mesh_bytes_copy_from`, `mesh_string_new` or `mesh_gc_alloc_actor`. Layout is a `u64` length followed by the bytes (`rt/bytes.rs:21-25`; `packages/mesh-borsh/native/lib.rs:15-33`, `:118-129`).
- Native resources cross as `Int` handles with an explicit close.
- Targets: any triple you supply an archive for. No fallback matching.
- Precedent: `packages/mesh-borsh` wraps a Rust `staticlib` with 39 `@native` functions. `examples/native-math` is the C sample.
- Effort to wrap tree-sitter, a protobuf decoder, or zstd: a C or Rust shim that exposes `Bytes -> Bytes!String` functions, built for `x86_64-unknown-linux-gnu`, `aarch64-unknown-linux-gnu` and the developer's Mac. The shim must serialize results, since no struct crosses. Estimated at days per library, as a judgment and not a measurement.
- A native call blocks its scheduler worker. Run heavy calls inside durable `Jobs` attempts, which are separate OS processes.

**Library Builds (C calls Mesh)**, `docs/library-builds`.
- `meshc build --artifact staticlib|cdylib` emits the library plus `.h`, `.swift`, `.kt`, `.jni.c`, `.ts`, `.abi.json`.
- Exports are `@export("symbol") pub fn f(request :: Bytes) -> Bytes!String`. No other signature is accepted.
- Hard limits: one exported call at a time per process (a second call returns `3` at once), 1 MiB per request and response, the runtime cannot restart after shutdown, every library carries its own runtime.
- iOS: `*-apple-ios` and `-sim` static archives through `xcrun libtool`, with generated Swift bindings. Supported by the docs. The repo test covers macOS Swift and a C host, not an iOS device (`docs/library-builds` "Targets", last paragraph).
- Node: no generated N-API addon. The `.ts` file targets an Expo native module. A Node addon must be hand-written against the C header. Feasible, `unverified`.
- `Host` module: nine fixed callbacks the embedding app registers (secure store put, get, delete, push token, background schedule, network state, monotonic clock, wall clock, redacted log). It is for mobile hosts. It is not a general callback mechanism.
- WASM: `not found` as a target. A codegen test expects `wasm32-unknown-unknown` to be rejected (`compiler/mesh-codegen/src/link.rs:1487`).

## 5. Crypto

| Primitive | Present | API |
|---|---|---|
| SHA-256, SHA-512 | Yes | `Crypto.sha256`, `sha512`, `*_hex` |
| HMAC-SHA256 | Yes | `Crypto.hmac_sha256` (secret out), `hmac_sha256_tag` (public tag). Key is `SecretBytes` |
| HMAC-SHA512 | Legacy | `Crypto.hmac_sha512(String, String)` returns hex |
| Constant-time compare | Yes | `Bytes.secure_equals` |
| Secure random | Yes | `Crypto.random_bytes`, `Secret.random`, `Crypto.uuid4`. `Random` is deterministic |
| Ed25519 | Yes | `Crypto.signing_generate`, `sign`, `verify` |
| X25519, HKDF, ChaCha20-Poly1305, HPKE, Argon2id, ML-KEM-768 | Yes | See `docs/stdlib` "Crypto" |
| RSA PKCS#1 v1.5 (RS256) | **No** | Only blind RSA, RSABSSA-SHA384-PSS, 2,048-bit |
| ECDSA P-256 (ES256), AES-GCM, SHA-1, MD5 | `not found` | Not in the `Crypto` export list in `rt/crypto.rs` |
| JWT, X.509 parsing | `not found` | |

Secrets and private keys are move-only, actor-owned, zeroized, and cannot cross mailboxes (`docs/stdlib` "Crypto" intro).

## 6. Postgres

| Feature | State | Source |
|---|---|---|
| Wire protocol | Own v3 client | `rt/db/pg.rs:1-16` |
| TLS | Always verified. `sslmode` and `sslrootcert` in the URL | `docs/databases` lines 78-85 |
| Auth | SCRAM-SHA-256, md5, cleartext | same |
| Pool | `Pool.open(url, min, max, checkout_timeout_ms)` | `docs/databases` "Pool API" |
| Transactions | `Pg.begin`, `commit`, `rollback`, `Pg.transaction`, `Repo.transaction` | `docs/databases` |
| Prepared statements | Unnamed statement per call, parameters bound server-side. No named statement cache | `rt/db/pg.rs:450-509` |
| Results | Every column as text, `bytea` as `Bytes`. 16 MiB per value, 100,000 rows and 64 MiB per result | `rt/db/pg.rs:49-54`; `docs/databases` lines 170-180 |
| JSONB | Sent and read as text. `Pg.jsonb` cast and `Pg.jsonb_contains` helpers | `docs/databases` "PostgreSQL-Specific Helpers" |
| LISTEN and NOTIFY | Internal to the `Jobs` runner. No public API | `rt/db/pg.rs:197-271`; `not found` in `compiler/mesh-typeck` |
| Client statement timeout | None. Use server `statement_timeout` | `docs/databases` lines 86-87 |
| Migrations | `meshc migrate generate|up|down|status`, `Migration.*` DDL helpers | `docs/databases` "Migrations" |
| Query layer | `Query`, `Repo`, `Changeset`, `deriving(Row, Schema)` | `docs/databases` |
| Tested servers | 17.11, 18.7, 19.0 with TLS and SCRAM | `docs/databases` lines 56-59; `docs/concurrency` line 499 |
| COPY, pipelining | `unverified`, not read | |

## 7. Targets and deployment

- Release targets: macOS x86_64 and arm64, Linux x86_64 and arm64 (glibc), Linux x86_64 musl, Windows x86_64 (`.github/workflows/release.yml:61-81`; `docs/tooling` "Install the CLI tools"). No arm64 musl.
- Cross-compilation: `meshc build --target <triple>`. You supply the cross linker, sysroot, and a runtime archive built for the target (`docs/tooling` lines 869-890).
- Linking: through `cc`, runtime as a static archive plus `-lm` (`docs/library-builds` line 210). Fully static binaries: `not found` in docs.
- Docker: the starters copy a prebuilt binary into `ubuntu:24.04` with `ca-certificates` (`examples/todo-postgres/Dockerfile`). No multi-stage build guidance (`not found`).
- Binary size: `not found`.
- For arm64 containers the simplest route is to build natively on an arm64 runner.
- Building `meshc` from source needs Rust and LLVM 21 (`docs/getting-started` lines 70-78).

## 8. Tooling

| Tool | State | Source |
|---|---|---|
| Test runner | `meshc test`, `*.test.mpl`, each file compiled and run on its own, `describe`, setup, mock actors, `assert_receive`, `--json` | `docs/tooling` "Test Runner"; `docs/testing` |
| Coverage | Unsupported, exits non-zero | `docs/testing` "Coverage" |
| Formatter | `meshc fmt`, `--check` | `docs/tooling` "Formatter" |
| Linter | `meshc lint`, `L` codes, exit 1 on any finding | `docs/tooling` "Linter" |
| LSP | Diagnostics, quick fixes, hover, go-to-definition in the current document, completion, symbols, formatting, signature help. No references, rename, workspace symbols, semantic tokens | `docs/tooling` "LSP capabilities" |
| Editors | VS Code and Neovim | `docs/tooling` "Editor Support" |
| REPL | `meshc repl` | `docs/tooling` "REPL" |
| Debugger | `not found`. No debug-info emission in `compiler/mesh-codegen/src` | grep for `DIBuilder`, `dwarf` |
| Profiler | `not found` | `docs/tooling` |
| Policy proofs | `meshc verify` with Z3 and Lean on `.law` files | `docs/tooling` "Verify a pure policy" |
| Agent help | `meshc guide` offline, and `meshc skills setup` installs a skill for Codex, Claude Code, Cursor, Gemini CLI, Copilot CLI. Source in `tools/skill/mesh/` (17 reference files, 5,916 lines) | `docs/tooling` lines 98-141 |
| `llms.txt` | `not found`. `meshlang.dev/llms.txt` returns 404 | fetched |
| Single-file spec | `not found`. Closest are `docs/reference` (684 lines) and `docs/errors` (4,637 lines) | |

`meshc guide` and `meshc skills` are on `main`. Whether `v0.1.8` has them is `unverified`. `mesh-ai-readiness-plan.md` (2026-11-20) proposes them against `v0.1.8`, which suggests it does not.

## 9. Clustering

- `Node.start_from_env`, remote spawn and link, node monitors, `Global.register` and `Global.whereis` over a registry replicated to every node (`docs/distributed`).
- `@cluster(N)` marks a public zero-argument function as replicated work. `HTTP.clustered(N, handler)` routes a request to a chosen node and records it for replay, keyed by `Idempotency-Key` (`docs/web` "Clustered Routes"; `docs/autonomous-clusters`).
- Autonomous mode adds mutual TLS, signed node identity, an embedded Raft controller quorum (`openraft`), adaptive routing, and capacity drivers for Process and Docker (`docs/autonomous-release-notes`).
- Maturity: the release notes call it a "candidate". The required 24-hour continuity soak is listed as not yet done, and they say not to infer GA. The Docker proof passed 36 of 36 assertions with p99 5,307 ms against a 6,000 ms budget (`docs/autonomous-release-notes` "Release gates").
- The README says the autonomous-cluster protocol can change before a stable release (`README.md:23-25`).
- This service does not need Mesh clustering. Stateless gateway nodes behind a load balancer, with Postgres and ClickHouse as shared state, avoid it.

## 10. Project health

| Measure | Value | Source |
|---|---|---|
| Repo created | 2026-04-08 | `gh api repos/snowdamiz/mesh-lang` |
| Stars, forks | 3, 2 | same |
| Commits, all time | 2,016 | `git log` |
| Commits since 2026-08-26 | 1,809 (Sep 1,402, Oct 2, Nov 404) | `git log --since` |
| Distinct human authors | 3 all time. `snowdamiz` wrote 1,997 of 2,016. Two others with 5 each, last in April | `git log`, `gh api contributors` |
| Authors in last three months | 1 person, two identities | `git log` |
| Tags | 9, `v0.1.0` (2026-09-20) to `v0.1.8` (2026-09-29) | `git tag` |
| Releases | 7 published, all within ten days | `gh api releases` |
| Versioning policy | `not found`. Docs also say "Mesh 14" for the cluster candidate while tags say 0.1.x | `docs/autonomous-release-notes` |
| Breaking changes | No changelog (`not found`). README warns language, runtime, package format and cluster protocol can change | `README.md:23-25` |
| Open issues | 8 (7 issues from 2026-04-10, 1 PR). All issues and PRs opened by the owner except four early PRs | `gh api issues` |
| Registry packages | 1, `snowdamiz/mesh-registry-proof`, a test fixture | `api.packages.meshlang.dev/api/v1/packages` |
| In-repo packages | `mesh-borsh`, `mesh-anchor`, `mesh-solana`, `mesh-binary`, not published | `packages/` |
| Production users | None found. Issues name "Hyperpush", the owner's own product (`hyperpush-org/hyperpush`, 5 stars) | `gh api` |

Registry search for `redis`, `s3`, `clickhouse`, `protobuf`, `jwt`, `stripe`, `opentelemetry`, `tree-sitter`: each returned `[]` (verified, 2026-11-26).

## 11. Three largest risks

**Risk 1. One maintainer, no stable release, no ecosystem.**
One person wrote 99% of the code. The features this plan leans on most (`Jobs`, library builds, the agent skill) are weeks or days old and partly unreleased. The registry is empty, so every integration is first-party work. A compiler or runtime bug has no second fixer.
- Cheapest mitigation: pin a commit of `main`, build `meshc` and the runtime from source in CI, and vendor the repo. Keep Mesh at the edges it handles well (HTTP handlers, orchestration, Postgres control plane, jobs). Put the logic that is expensive to rewrite in a Rust crate behind `@native`, so it survives a language change.

**Risk 2. The ingest path does not fit the HTTP server as built.**
1 MiB bodies, no chunked requests, no keep-alive, no HTTP/2, no compression, blocking socket I/O on scheduler workers, and published load evidence only to 1,500 requests/s. OTLP senders commonly use gzip, keep-alive and gRPC.
- Cheapest mitigation: a front proxy (Envoy or OpenTelemetry Collector) that owns TLS, HTTP/2, gRPC, decompression and batch splitting, and forwards small plain OTLP/HTTP posts to Mesh. Then load-test Mesh behind it at the target rate before building further. If it falls short, the gateway alone moves to Rust and Mesh keeps the rest.

**Risk 3. Hot-path throughput and FFI safety are unproven.**
`Regex` serializes every call through one mutex and thrashes past 64 patterns. FFI passes only scalars and byte buffers, cannot call back, blocks a worker, and a native fault kills the process. Protobuf, zstd, RS256, tree-sitter and repo download all depend on it.
- Cheapest mitigation: one Rust crate for match, extract and redact, called once per batch with `Bytes` in and out, benchmarked in week one against the lines-per-second target. Run tree-sitter and repo handling inside durable `Jobs` attempts, which are separate OS processes, so a native crash costs one retry and not the gateway.
