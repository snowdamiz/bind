# T0.2.1 local development stack qualification

**Latest result (2026-12-02): combined local stack PASS.** The complete
ordered schema, restricted migration roles and real loopback listeners pass
in the local Docker Desktop fixture described below. Fresh hosted Linux x86_64
qualification, the upstream D19 gate and fresh independent review remain
mandatory; T0.2.1 remains open.

**Historical result (original Mesh pin): FAIL.** The local development
commands and storage smoke passed, but the native Mesh health listeners
were not loopback-only.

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

At this historical stage, the D19 toolchain job's successful output was
not the full D19 qualification. The candidate was not published on PR #15
on this evidence alone. The ordered integration below inherits the pin
rather than introducing a second pin change.


## Ordered combined-schema qualification (2026-12-02)

**Local scope: PASS. Hosted qualification and merge: PENDING.**

- Original remote PR #15 head `f00cb4d1bceaf1811319066f9822ca56ae1278e9`;
  preserved exact-loopback candidate `18ada83770c94f022ad29591b39f0142d479bd87`.
- Ordered base `bind/redaction-catalog` at
  `4c3962b7c7383449e15d767a98dcd58fdfe28916` (#65, #24, #49, #19 and
  redaction catalog, with landed #43 and #53 coming from main
  `4b44d3dd7d9fa18f5eeaa11a2117a8040ccab648`).
- Tested implementation `90324ed0a523fa99f7b867dd9800818f3da11a01`.
  Both the original remote head and ordered parent are ancestors.
  All canonical migrations, slot/snapshot packages, storage fixture,
  redaction code, and Mesh gitlink are identical to the ordered parent.
  The three explicit native-loopback implementation/smoke files are
  identical to the previous candidate.
- Mesh pin `768c8edf54514d732982a986853ab7a8d55eeb86`, same exact
  Linux x86_64 artifact used above, mounted read-only. Six SHA-256 checks
  and exact compiler version passed. No second compiler build.
- Apple M5 Pro, Docker Desktop Linux arm64 engine; disposable Ubuntu 24.04
  x86_64 runner via Rosetta (2 CPUs, 1.8 GiB cap), Docker Compose 2.40.3
  and local host-network access to its own loopback-published databases.
  The PG, ClickHouse and MinIO containers used the original pinned image
  digests. Fixture project `bind-local-ci-pr15-combined-1796190796`.
  Database, ClickHouse HTTP/native and MinIO API/console ports: 35432,
  38123/39002 and 39000/39001. Direct Mesh ports: 38081–38084.
  No production services or credentials were used.

The local PostgreSQL entrypoint now creates seven nonadministrative Bind
roles on the initial empty data directory and transfers the fresh database
to `bind_migrator`. It does so before even the earliest canonical migration,
so the baseline registry's conditional grants apply and the snapshot
migration's unconditional loader grant succeeds. The local helper connects
as the restricted migrator, not the image's bootstrap administrator.
Existing data volumes are not re-owned or silently deleted. The local
guide documents the fresh-project path for volumes predating this setup.

| Combined exact-pin local check | Result |
| --- | --- |
| Actual fresh-volume `make dev` | PASS: all four real stubs compiled, three dependencies healthy, three private buckets initialized, seven canonical PostgreSQL pairs and 28 ClickHouse migrations applied. |
| PostgreSQL role authority | PASS: all seven roles are LOGIN, non-superuser, non-createdb, non-createrole, non-replication and non-bypass-RLS. Migrator owns the database, migration history and snapshot read function; loader has required execute and select grants without migrator membership. Non-default DB/admin names and a synthetic migrator password containing whitespace and a quote exercised Compose and psql quoting. |
| Canonical migration history and replay | PASS: exact PG up/down and CH DDL SHA-256 values; CH has exactly one started and one applied row per file. Re-running the local migration helper left complete histories, including timestamps, unchanged. |
| Actual standalone `make migrate`, twice | PASS: restarted the same retained PG/CH volumes, then ran the real target twice. Both reported up to date; all 7 PG and 56 CH full history rows before, between and after were byte-identical. |
| Actual `make smoke`, twice | PASS: four direct HTTP 200/name checks on each run; unique 36-byte MinIO smoke record stored, returned exactly and removed twice. |
| Socket scope | PASS: all five Compose ports published at `127.0.0.1`; actual native `ss` addresses were exactly `127.0.0.1:38081` through `127.0.0.1:38084`, despite inherited wildcard address. |
| Lifecycle | PASS: occupied IPv4/IPv6 ports refused, duplicate supervisor refused, graceful exit, child-exit and stuck-child failure statuses, and all ports released. |
| `make dev-down` and cleanup | PASS: containers removed, volumes retained for restart test, then only this disposable project's volumes removed. |
| `services/smoke-health`, compiled Mesh regression tests, laws | PASS: four default health checks, explicit address and port, invalid ports/address, 2 compiled tests, existing `valid_port` law verified. |
| Track ownership/self-tests | PASS against the exact ordered base using the existing `shared` label; 33 tests passed. No migration or protected-gate relaxation. |

The local runner invoked `infra/local/verify.py` through a fixture that
replaced only its Linux process-identity helper, accepting the Rosetta
interpreter solely for the supervisor's owned child with the exact binary
argument. The hosted gate retains its strict `/proc/PID/exe` identity
check. The checked-in gate now additionally checks restricted PostgreSQL
authority and compares **full** migration histories before and after replay.
The existing hosted workflow remains unchanged and must run fresh on this
stack; neither the translated local run nor the previous native-only
fixture substitutes for it.

Retained logs and local fixture source in this qualification worktree:
`.build/pr15-combined/{Dockerfile,local-gate.py,gate.log,bind-local-dev.log,bind-local-compose.log,replay.sh,replay.log,pg-*.tsv,ch-*.tsv,ownership-tests.log,mesh-health.log}`.
No new pull request or merge is authorized from this local receipt.
