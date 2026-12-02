# T0.2.1 local development stack qualification

**Result (2026-12-02): FAIL.** The local development commands and storage
smoke pass, but the native Mesh health listeners are not loopback-only.
The existing hosted gate remains mandatory and T0.2.1 remains open.

## Source and environment

- [PR #15](https://github.com/snowdamiz/bind/pull/15), original head
  `b0b9cf8659e0b024c881d026514372cca59ee75b`.
- Integrated `main` at `aab712f180573ddeb6b3069c210e7307252b2c0d`.
  Tested code at `ab085ca5a09f5cc723bcefa9e473525fc2a23e76`.
- Clean Mesh submodule at `f8050490b4c5729505fa6028deaa2dd2607fb789`.
  `scripts/build-mesh` built the compiler and both runtime archives from
  source with Rust 1.99.0 and LLVM 21.1.8. `meshc --version` returned
  `meshc 0.1.13 (git f8050490b4c5729505fa6028deaa2dd2607fb789)`.
- Apple M5 Pro, macOS arm64; Docker Desktop Linux arm64 engine 29.10.1,
  Compose v5.8.1. All four container images used the digests in
  [`infra/local/compose.yml`](../../infra/local/compose.yml).
- Disposable Compose project `bind-local-ci-pr15-1796188874-139`.
  PostgreSQL, ClickHouse HTTP, ClickHouse native, MinIO S3 and MinIO console
  used loopback ports 25432, 28123, 29002, 29000 and 29001, respectively.
  Native service ports were 28081 through 28084. No proxy or Bind-owned
  native package path is present in the integrated tree.

## Actual checks

| Check | Result |
| --- | --- |
| `make dev` with fresh volumes | PASS: all three Compose dependencies healthy, private `segments`, `backups` and `exports` buckets initialized, six canonical PostgreSQL pairs applied, four compiled Mesh stubs healthy. |
| `make smoke`, twice with real stubs | PASS: each returned exact service names and HTTP 200; MinIO stored, returned and removed a unique 36-byte fixture. |
| `make migrate`, twice against a separate fresh fixture | PASS: PostgreSQL 18.7 and ClickHouse 26.3.72.6. First run applied six PostgreSQL pairs. Second run reported both engines up to date. |
| Migration history | PASS: all recorded PostgreSQL up and down SHA-256 digests match the canonical files. Full rows, including `applied_at`, were byte-identical after replay. No ClickHouse DDL files exist on this integrated tree; both ClickHouse histories were empty. |
| Port preflight | PASS: occupied IPv4 and IPv6 loopback ports reject startup; duplicate supervisor rejects an occupied real service port. |
| Real service shutdown | PASS: SIGTERM returned success, an unexpectedly exited loader returned failure and stopped its siblings, and a stopped loader was killed at the shutdown deadline. All four ports were released in each case. |
| Docker local guard, cleanup | PASS: refused a TCP Docker endpoint before connecting. `make dev-down` stopped and removed the disposable containers; explicit project-scoped cleanup removed only the disposable volumes. No project containers or volumes remained. |
| `meshc test lib/health/tests/port.test.mpl` | PASS: 2 tests. |
| `meshc verify lib/health --json` | PASS: `valid_port` law verified. |
| Track ownership and self-tests | PASS with existing `shared` label; 33 checker tests passed. |
| Native loopback-only listeners | FAIL: all four sockets bound to wildcard addresses. |

The first storage smoke failed because `mc find` returned an error for the
missing `_smoke/` prefix after deleting its last object. The fix lists the
existing private bucket for the unique fixture name instead. Two direct
storage smokes and two complete `make smoke` runs passed after the fix.

On macOS, an occupied specific loopback address did not prevent the old
wildcard probe using `SO_REUSEADDR` from succeeding. The supervisor now
probes the actual IPv4 and IPv6 loopback addresses before the wildcard
addresses. Both occupied-port regressions passed on the host.

The native runtime printed `[mesh-rt] HTTP server listening on [::]:PORT`.
`lsof -nP -sTCP:LISTEN` restricted to the four service ports confirmed:

```text
gateway  TCP *:28081 (LISTEN)
api      TCP *:28082 (LISTEN)
loader   TCP *:28083 (LISTEN)
worker   TCP *:28084 (LISTEN)
```

On the recorded Mesh pin, `compiler/mesh-rt/src/http/server.rs:1226`
constructs `format!("[::]:{}", port)` in `serve`. The current Mesh
`HTTP.serve` API accepts a port, not a bind address. The failure requires
an upstream Mesh bind-address capability or fix under D21, then a qualified
pin and a rerun. No Bind proxy, native workaround, or gate relaxation was
added.

## Reproduce

Follow the [local stack guide](../../infra/local/README.md) with a fresh
Compose project and free ports. Build the exact recorded pin, run `make dev`
in one terminal and `make smoke` twice in another. Inspect the actual
listener addresses, not only the health response. With resolved local
connection settings, run `make migrate` twice and compare the histories.
Run `make dev-down`, then remove only the fixture's disposable volumes.

The complete Linux gate in [`infra/local/verify.py`](../../infra/local/verify.py)
uses Linux `ss` and `/proc` for socket and child-process inspection. The
macOS run used `lsof` and `ps` to check the same native listener and child
lifecycle behavior. The hosted Linux x86_64 gate, fresh independent review,
and other required checks remain pending. The local gate exited 1 on the
native bind-address assertion. No hosted checks were awaited or waived.

The local logs remain in the qualification worktree under `.build/`:
`pr15-toolchain.log`, `pr15-dev.log`, `pr15-local-gate.log`,
`pr15-first-compose.log`, `pr15-dev-compose.log`, and the before/after
migration history JSONL files. The stubs are health-only; this is not an
end-to-end ingest pipeline test.

## Unpublished explicit-address candidate (2026-12-02)

**Native listener scope: PASS. Full T0.2.1 qualification: PENDING.**
The previous failure and its evidence above are retained. This candidate
addresses the specific native listener failure, not the complete hosted gate.

- Original feature source: `f00cb4d1bceaf1811319066f9822ca56ae1278e9`
  (PR #15). Unmerged D19 candidate: `3679671956a07493ab82ca4545d150108cbfc753`
  (PR #65). Tested implementation: `0884afc798691da9f7b9d9b779cf4984a7fff72c`.
- Exact pin: `768c8edf54514d732982a986853ab7a8d55eeb86`, using the
  [ClickHouse-replay toolchain artifact](https://github.com/snowdamiz/bind/actions/runs/46816311200).
  All six manifest entries passed SHA-256 verification in Linux x86_64.
  `meshc --version` reported the exact pin; its HTTP guide documents
  `HTTP.serve_on(router, address, port)`. No Mesh source was rebuilt.
- Apple M5 Pro, Docker Desktop Linux amd64 via Rosetta, Ubuntu 24.04
  disposable native-only runner, no published ports or network, 2 CPUs,
  1600 MiB cap for compilation and 768 MiB for the listener fixture.
  No database containers or production services were started for this run.
- GitHub main advanced during verification to
  `e1bd8002faab550a0f30a6369fc5478d24973550` (registry slots only;
  no local-stack, health, gate, or pin changes). It still recorded the old
  Mesh pin. Neither PR head changed. The candidate remains local.

All four stubs use the same `lib/health/health.mpl` implementation.
`HTTP_BIND_ADDRESS` defaults to `::` for direct service launches, preserving
the deployment wildcard. `scripts/dev-services` forces `127.0.0.1` in
each child environment; inherited values cannot widen local listeners.
Invalid explicit addresses and bind errors return a nonzero process status.

| Exact-pin native fixture check | Result |
| --- | --- |
| Pinned artifact SHA-256 manifest, API, version | PASS: six checks, documented explicit numeric address API, exact compiler version. |
| `scripts/build-services` | PASS: all four real Linux x86_64 executables. |
| `services/smoke-health` | PASS: four default HTTP 200/name checks, explicit loopback and port override, graceful SIGTERM, ten invalid port cases, invalid explicit address. |
| `meshc test lib/health/tests/port.test.mpl` and `meshc verify lib/health --json` | PASS: two tests, existing `valid_port` law verified. |
| Direct default native sockets (negative control) | PASS: all four wildcard sockets, IPv4 health reachable; unchanged loopback predicate rejects all four. |
| Local native sockets | PASS: all four actual `ss -H -ltn` addresses equal `127.0.0.1`; unchanged `native_bindings()` returns true even with an inherited wildcard override. |
| Failed direct binds | PASS: empty address, non-IP, bracketed IPv6, address with port, and occupied loopback each exit 1 without serving on a fallback address. |
| Supervisor collision and shutdown | PASS: occupied IPv4/IPv6 preflight, duplicate real supervisor refusal, exact health names, successful graceful shutdown and all ports released. |
| Lifecycle under Rosetta | Initial fixture cannot use the hosted `/proc/PID/exe` check (it resolves to `/run/rosetta/rosetta`); separate fixture identified only owned children by exact executable argv, then PASS: child exit and stuck-child shutdown both return failure and release every port. |
| Track ownership and self-tests | PASS with `shared`; all 33 checker tests passed. |
| Fresh hosted Compose, storage smoke, canonical migration replay, full Linux lifecycle gate | NOT RUN on this pin; required after D19 merges. |

The actual socket addresses from the local supervisor run were:

```text
gateway  127.0.0.1:28081
api      127.0.0.1:28082
loader   127.0.0.1:28083
worker   127.0.0.1:28084
```

The local fixture used `runpy.run_path("infra/local/verify.py")` to call
the existing native socket, port preflight, readiness and stop helpers.
It did not alter `infra/local/verify.py` or
`.github/workflows/local-stack.yml` (both are byte-identical to PR #15's
original head). The translation-specific child identity adjustment lives
only in the disposable fixture, not in the hosted gate.

Retained reproducible local evidence is in
`.build/pr15-bind-fixture/` of branch `t3/adapt-local-stubs-loopback-bind`:
`Dockerfile`, `docker-build.log`, `build-smoke.log`,
`native-listener-fixture-original.py`,
`native-listener-hosted-child-inspection-failure.log`,
`native-listener-fixture.py`, `native-listener.log`, and
`static-checks.log`. The clean archived source and compiled binaries are
under `source/`. The artifact directory was mounted read-only and retained.

The D19 toolchain job's successful output is not the full D19 qualification.
Do not publish the pin on PR #15 or close T0.2.1 on this evidence. After
D19 lands, integrate the qualified main, obtain fresh independent review
and run the unchanged hosted local-stack gate with fresh volumes.
