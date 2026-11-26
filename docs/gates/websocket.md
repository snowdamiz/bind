# WebSocket gate

**PASS on the local ARM64 host.** All 1,000 original connections received all 600 text frames and answered the final ping. The run recorded zero drops and zero sequence errors.

T0.3.11 requires 1,000 connections to receive text frames through Envoy for ten minutes with zero drops. The fixture uses the separate Mesh WebSocket listener from the architecture and sends numbered JSON text frames as described for chat. See the [task breakdown](../plan/21-task-breakdown.md), [local environment](../plan/06-ingest-storage.md#local-development), [chat protocol](../plan/09-chat-agent.md), and [Mesh roadmap](../plan/18-roadmap.md).

## Reproduce the run

Use a clean Mesh checkout at `61f423a8a32eff8ab929df84c10411b17e5ff088`, Rust, LLVM 21, Python 3.11 or later, and Docker Desktop with Compose. The host needs enough file descriptors for 1,000 sockets in each of the Mesh and Python processes. Build both toolchain artifacts from the pinned source.

```sh
cd /path/to/mesh-lang
git rev-parse HEAD
cargo build --locked --release -p meshc -p mesh-rt
```

From the Bind root, run the fixture. Set `MESH_PROFILE=debug` if you built the artifacts without `--release`. The launcher verifies the checkout, prints the compiler version, and explicitly links the runtime archive from the same profile. Set `CARGO_TARGET_DIR` to the absolute Cargo output directory if it differs from the checkout's `target`.

```sh
MESH_SOURCE=/path/to/mesh-lang evals/gates/websocket/run.sh
```

Envoy proxies the HTTP/1.1 `/ws` upgrade to the native `Ws.serve` process via `host.docker.internal`. Mesh binds an OS-assigned IPv4 port. Compose assigns loopback ports for Envoy and its admin listener and removes the per-run project on exit. The Mesh listener binds all host IPv4 interfaces while the fixture runs.

The client opens the 1,000 sockets once and waits for each socket to join the room. A `start` message on the first socket triggers 600 broadcasts, with a one-second sleep before each broadcast. Each client verifies sequences 1 through 600 and records the time of its last frame from the start trigger. The verifier requires the earliest last frame to arrive at or after 600 seconds. It also requires a final pong on every original socket before teardown, zero sequence errors, zero missing sequences, and zero Mesh broadcast failures. Envoy's active and total upgrades and active upstream connections must each equal 1,000 both before the start trigger and after the final pings.

The runner exits 1 on a failed gate. Its printed `.build/websocket.*` directory contains the Mesh and Envoy logs and `result.json` with a row per connection. The `GATE_CONNECTIONS` and `GATE_SECONDS` overrides let you run a smaller smoke check.

## Local run

The recorded run used an Apple M5 Pro MacBook Pro (`Mac17,9`), macOS 27.0.1 build `26A434`, 15 logical CPUs, 48 GiB of RAM, and a file descriptor soft limit of 1,048,575. Mesh and Python ran natively on ARM64. Envoy ran on Linux ARM64 in Docker Desktop with Docker Engine 29.8.2 and Compose v5.5.1. The Docker VM had 15 CPUs and 8,318,844,928 bytes of memory. Envoy reported `aacd0340210b536e99ec44ebe59ab9d16b259552/1.39.6/Clean/RELEASE/BoringSSL`. The client used Python 3.14.8 and websockets 16.0.

The timed run reused the verified Cargo debug compiler and runtime archive from the clean checkout at the pinned commit. It built the Mesh fixture with `--opt-level 2`. The compiler reports `meshc 0.1.8`. The source SHA disambiguates that version string. The compiler SHA-256 was `b22080a7ea78b26f72560e9bf1b53eef972062a22ecc3ea53b94373064bb8a01` and the linked runtime archive SHA-256 was `574d0763f849fea66b93e673862f863aa62ba2ff1958cb5a37faa287e3e631d5`.

```sh
MESH_SOURCE=/tmp/bind-rawrecord-mesh.1TSufH MESH_PROFILE=debug evals/gates/websocket/run.sh
```

The project was `bind-ws-umauwv`. Mesh listened on port `55527`. Envoy used `127.0.0.1:55571` for the client and `127.0.0.1:55572` for admin stats.

| Measurement | Recorded value |
| --- | --- |
| Start trigger | `2026-11-26T19:49:27.551261+00:00` |
| First and last receipt of sequence 600 | 604.707368 s and 604.762618 s after start |
| Longest gap between receipts on any client | 2.694901 s |
| Requested, upgraded, ready, and final pong | 1,000 each |
| Mesh broadcasts and broadcast failures | 600 broadcasts, 0 failures |
| Client text frames and payload bytes | 600,000 frames, 6,492,000 bytes |
| Drops, client errors, missing sequences, and sequence errors | 0 each |
| Envoy active upgrades, total upgrades, and active upstream connections | 1,000 each at both samples |
| Envoy upstream connection failures, connection overflows, and pending request overflows | 0 each at both samples |

The verifier exited 0. An independent check matched all 1,000 client rows against the pass criteria and found 600 consecutive publisher log lines with zero broadcast failures. The checked-in JSON preserves every value from the client output. Only the whitespace is compacted. [Raw per-connection results](../../evals/gates/websocket/result-2026-11-26.json)

## Control checks

- Mesh format and lint, ShellCheck, Bash syntax, Python compilation, and Envoy configuration validation all exited 0.
- A checkout with a different SHA exited 1 before fixture startup.
- The 12-connection, 3-second smoke passed with all 36 text frames, 12 final pongs, zero drops, and zero sequence errors. Last-frame receipts ranged from 3,024,655 to 3,025,759 microseconds.
- In a 12-connection, 8-second control, terminating Mesh after the third broadcast made the verifier exit 1. It recorded 12 drops with close code 1006, 36 frames, 60 missing sequences, and zero final pongs.
- In a second 12-connection, 8-second control, a temporary Mesh build sent sequence 2 again in place of sequence 3. The verifier exited 1 after 96 frames and 12 final pongs. It recorded zero drops, 12 missing sequences, and 12 sequence errors.

## Limits

This is one shared-host run with short synthetic JSON frames and a single room. Parallel workloads were active on the host. Its load averages at launcher start were 489.58, 368.37, and 207.34. The run covers steady fan-out through one Envoy instance and one Mesh process. The production Linux x86_64 build, TLS termination, Cloudflare, slow readers, authentication, and reconnect or replay remain unverified.
