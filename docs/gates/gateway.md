# Gateway gzip and grouped acknowledgement gate

**Local functional proof passed. Throughput qualification is open.** T0.3.1 requires 2,000 requests per second for 600 seconds, with regular P99 below 250 ms and zero HTTP 503s. The grouped run measures the highest tested rate that sustains 600 seconds without a refusal. [Task breakdown](../plan/21-task-breakdown.md), [gate targets](../plan/18-roadmap.md), [grouping contract](../plan/06-ingest-storage.md#gateway)

## What the fixture measures

Envoy sends HTTP/1.1 posts to a Mesh HTTP handler. Each timed body is a 65,536-byte gzip stream containing four JSON records. The decoded bodies range from 87,041 to 87,053 bytes. The client rotates 16 deterministic bodies. Mesh calls `Bindings.Codec.gzip_decode` with a 128 KiB output cap, parses the JSON, and returns the record count, byte lengths, and SHA-256 of the decoded body. The client checks each reply against its own source bytes and count.

Regular mode acknowledges after decode, parse, and digest. Grouped mode holds each request in one of eight shards until a shard's oldest request reaches 500 ms, its decoded bytes reach 8,000,000, or the node holds 350 requests. The last trigger flushes all open shards. The client reconciles group membership and decoded bytes across replies. The grouping code models the wait up to a flush. The gate excludes R2, authentication, quotas, scrubbing, and TLS.

The client schedules arrivals independently of replies. The report shows P50 and P99 from scheduled arrival to receipt of the full response for verified requests. It also records dispatch lag, actual starts per second, response codes, group flushes, and Envoy counter deltas. The 503 percentage uses all started requests as its denominator. A rate qualifies only if every scheduled request starts within 10 ms, returns a valid receipt, and matches the Envoy request count. Regular mode also checks P99. Each grouped candidate has its own result, and the highest passing candidate is a lower bound on the maximum.

## Reproduce the runs

Use Go 1.25 or later, Python 3, Rust, a local Docker engine, and the compiler and runtime from the pinned Mesh source. The gate uses the gzip binding added by T1.2.1 in `6febb8a37332ea3adb058e90cc04f61f2f3d900e`. [Mesh toolchain pin](../mesh-pin.md), [codec build](../../native/mesh-codec/README.md)

From the Bind root, set `MESH_SOURCE` to a clean checkout of the pinned Mesh revision. Build the release compiler and runtime in that checkout, then build the codec in Bind and provision the pinned Envoy image.

```sh
export MESH_SOURCE=/path/to/pinned/mesh
(cd "$MESH_SOURCE" && cargo build --locked --release -p meshc -p mesh-rt)
native/mesh-codec/build-native.sh
docker pull envoyproxy/envoy@sha256:1fde8efee875e4e4f6a39a90fe49d9338e1caacce5762034ef9fb4bbb9ad6aed
```

Run the small proof, or run the 600-second workloads on a dedicated Linux x86-64 host.

```sh
evals/gates/gateway/run.sh
evals/gates/gateway/run.sh -mode controls
evals/gates/gateway/run.sh -mode regular -rates 2000 -seconds 600
evals/gates/gateway/run.sh -mode grouped -rates 900,1100,1300,1500,1750,2000 -seconds 600
```

The default smoke sends 24 requests per mode and checks their receipts without applying the throughput latency or dispatch deadlines. The controls send six rejected inputs, one timer request, and bursts of 92 and 350 requests to exercise the byte and held-count gates. The burst controls require Mesh to receive the complete burst within 500 ms. They can load 350 sockets at once.

Each invocation leaves `result.json`, `environment.txt`, and service logs in its own `.build/gateway.*` directory. The launcher publishes Envoy's listener and admin ports on loopback. The pinned Mesh listener binds an ephemeral host port on all interfaces. Use an isolated host for the throughput run. Docker caps Envoy at two CPUs and 256 MiB. Envoy configures upstream connection, active request, and pending request limits of 400 each. Mesh defaults to four scheduler workers, and the client caps local in-flight requests at 512. The runner removes its own container and stops its Mesh process on exit. [Envoy circuit breaker fields](https://www.envoyproxy.io/docs/envoy/v1.40.0/api-v3/config/cluster/v3/circuit_breaker.proto)

## Local evidence

The loopback smoke exited 0. Envoy counted 24 upstream requests in each stage. Every response matched the expected decoded byte length, four records, and the SHA-256 digest.

| Mode | Offered load | Verified | P50 | P99 | HTTP 503s |
| --- | --- | ---: | ---: | ---: | ---: |
| Regular | 8 req/s for 3 s | 24/24 | 154.654 ms | 1776.350 ms | 0 (0%) |
| Grouped | 8 req/s for 3 s | 24/24 | 537.493 ms | 620.736 ms | 0 (0%) |

Grouped requests produced 24 timer flushes, with a peak of 5 held requests. These latencies describe the local smoke. [Smoke results](../../evals/gates/gateway/local-smoke.json)

The Mesh group tests exercised the real coordinator and reply channels. They verified the 500 ms timer for one request, all 92 acknowledgements at the 8 MB limit on one shard, and all 350 acknowledgements across eight shards at the node limit.

```sh
export MESH_SOURCE=/tmp/bind-rawrecord-mesh.1TSufH
export MESH_PROFILE=debug
evals/gates/gateway/run.sh
MESH_TEST_RT_LIB_PATH="$MESH_SOURCE/target/debug/libmesh_test_rt.a" \
  MESH_SCHEDULER_MIN_WORKERS=4 MESH_SCHEDULER_MAX_WORKERS=4 \
  "$MESH_SOURCE/target/debug/meshc" test evals/gates/gateway
```

In an earlier Envoy control run, all six invalid inputs received the expected rejection and the single timer request passed. The 92-request burst returned 92 valid replies across six timer flushes, and the 350-request burst returned 221 replies and 129 connection errors. The byte and held-count burst checks through Envoy remain open. [Control results](../../evals/gates/gateway/local-controls.json)

Both runs used an Apple Silicon MacBook Pro with 15 logical CPUs and 48 GiB of RAM, a debug Mesh runtime from `61f423a8a32eff8ab929df84c10411b17e5ff088`, a release codec, and Envoy 1.39.6 running on Docker Desktop Linux arm64. The one-minute load average was 115.80 at smoke launch. Qualification still requires the two 600-second workloads on Linux x86-64.
