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
