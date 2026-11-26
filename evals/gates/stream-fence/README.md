# T1.4.0 stream terminal fence

In `out-of-order-stream-and-late-put-after-idle`, ending the idle stream lets
the shard watermark move beyond a segment that can still land. In
`timed-out-put-lost-response-and-retry`, an original PUT and its retry may
both reach storage. The [loader model](../../loader-protocol/README.md)
assumes it can resolve that race. A negative HEAD, GET, or LIST observes
storage at one instant. It leaves an already submitted PUT free to commit.
R2's S3 API evaluates `If-None-Match: *` at write commit. The winner keeps
the losing requests out for as long as the key remains occupied.
[R2 consistency](https://developers.cloudflare.com/r2/reference/consistency/)
[R2 conditional operations](https://developers.cloudflare.com/r2/api/s3/conditional-operations/)

## Protocol

Use a unique, registered prefix per gateway boot and shard. Each key ends in
`<19-digit ordinal>.slot`. Data and the close sentinel both use signed
`If-None-Match: *` on the same numbered key. The prototype stores the segment
bytes in that object. Zero-byte sentinel and retirement objects carry a slot
kind in signed metadata. Segment bytes include a trailer, including on
heartbeats.

- The gateway starts at slot 1. It serializes logical appends and retries a
  slot with exactly the original bytes and a unique, stable write ID. It can
  advance on its own successful PUT. After a 412 it reads the exact key and
  checks the object kind, write ID, declared SHA-256, and a fresh SHA-256 of the
  returned bytes. This keeps an identical body from a different write ID,
  different bytes under the same ID, and either marker from advancing the
  writer. Any error leaves the cursor unchanged. A gateway that gives up
  starts a new registered stream for subsequent appends.
- The loader targets the slot after its last durably settled ordinal. If data
  wins, the loader discovers and settles it before trying the following slot.
  If the sentinel wins, the loader checks one ListObjectsV2 page on the same
  prefix with `start-after` set to the last settled key and `max-keys=1`. The
  page must contain exactly the sentinel key and have `IsTruncated=false`.
  The stream stays in the watermark calculation until then. A 412 on a close
  attempt can recover a sentinel already committed by another close attempt.
- After durable settlement and the replay retention period, the janitor can
  shrink a data slot to a zero-byte retirement marker with `If-Match` against
  its ETag. The key stays occupied throughout. Repeated cleanup retains
  existing markers. Keep data, sentinel, and retirement keys outside
  automatic expiration and bulk deletion. Deleting a sentinel or retirement
  marker can let an arbitrarily delayed original re-create its slot. The
  gate leaves one small object per historical slot, with indefinite retention
  absent a separate proof of request drain.

The one-in-flight assumption is one **logical** append at the gateway.
Multiple physical requests can still be pending for that slot. Once a sentinel
commits at the next unsettled key, the gateway either already confirmed an
earlier slot or must reconcile against the sentinel. In either case, a
conforming gateway has no authority to submit beyond it. The gateway and
loader supply their own cursor values. The services still need to enforce
serialization, persist loader settlement, and map the close result into the
watermark transaction. The prototype neither migrates the plan's segment keys
nor installs the storage retention policy. A 409 or other unexpected status
fails the step and leaves progress pending.

## Run locally

Use Python 3.10+, AWS CLI v2, and an existing Bind Mesh toolchain.

```sh
export MESH_RT_LIB_PATH=/path/to/.build/local-mesh/libmesh_rt.a
python3 -B evals/gates/stream-fence/run.py --meshc /path/to/.build/local-mesh/meshc
```

The model explores one contested slot with the original PUT, retry, and close
pending. Its controls show data arriving after a negative read or marker
deletion, and a writer advancing by trusting a conflict alone.

The integration gate starts a pinned Docker image or an executable supplied
with `--minio /path/to/minio`. Both run on loopback with random credentials
and disposable data. A loopback forwarder captures a real signed
Mesh PUT, drops the client connection, and submits the same request to MinIO
at the selected point. The gate covers loader-first and retry-first commits,
lost acknowledgements, wrong IDs and digests, mismatched body bytes, and the
exact LIST page and cursor behavior. It retires data while the original PUT
is still held, then checks the late request gets 412. The negative controls
show late success after an empty listing and after directly deleting either
marker from the disposable store.

This establishes the bounded model and local S3 behavior. Live R2
qualification remains pending. The gate never accesses a live bucket.
