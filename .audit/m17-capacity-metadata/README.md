# Held Eq capacity-metadata-only prerequisite (#39)

**HOLD — local source candidate, not a dispatch authorization.** The
independently source-reviewed profile at Bind
`ab387bedb6d1e30abcd190052c88aa1e3a42d754` (tree
`3bf22f1fee47d304ad210be23be0eaabd63cdb11`) requires substantially
more than simply an advertised 16 GB runner. There is no retained actual
standard-runner observation. This separate probe asks the narrower question:
would one standard Ubuntu 24.04 hosted runner's observed initial capacity
satisfy the existing profile's arithmetic, without creating any workload?

## Exact unchanged admission

| Potential volume | Bytes |
| --- | ---: |
| Frozen target | 513 MiB |
| Nested receipt storage | 2 MiB |
| Journals | 256 KiB |
| Proof storage | 8 MiB |
| Build storage | 12 GiB |
| Outer storage | 80 MiB |
| Sum | 13,517,455,360 B |
| Plus host RAM margin (2 GiB) | **15,664,939,008 B (14.589 GiB)** |

Both host `MemTotal` and `MemAvailable`, as well as each finite observed
nonroot cgroup `memory.max` and `memory.high` headroom (limit minus
current, floored at zero), must meet that final threshold. Swap is recorded
but never credited. No previously allocated storage credit is taken. For
export fragment size `f` (power of two, 4–64 KiB), require the existing
`2*32 MiB + (1463+1465)*(f-1) + 4*f + 64 MiB` bytes available from
`f_bavail*f_frsize` (146,224,272 B at 4 KiB), and at least
`1463+1465+4+128 = 3060` inodes from `f_favail`.

`sample.py` records image and OS/kernel identity, bounded observation timing,
meminfo fields, the visible unified-cgroup membership/mount and nonroot
ancestor limits/current, and raw `statvfs(RUNNER_TEMP)` fields/device.
It distinguishes an observed absolute limit below the threshold from a
point-in-time availability failure. A different/missing/malformed input
is a refusal, not a favorable estimate. The parent profile source,
authority and consumer adapter are immutable hash pins in the sampler;
offline tests compare the duplicated pure arithmetic with the exact
reviewed profile. No runtime import or invocation of that profile.

## Isolated manual slot and publication

The generated candidate replaces only the existing manual diagnostic use
of `.github/workflows/mesh-toolchain.yml` (`Mesh toolchain`, historically
registered slot 432023335, not reverified here) on the separate local
`diagnostic/m17-eq-capacity-metadata-19adfd7d` branch. It is not for merge.
No checkout, ordinary producer, build, compiler, consumer, service,
mount, privileged operation, storage probe, workload allocator or writer.
Only small evidence files are written.

The workflow requires an externally reviewed exact head supplied as an
input, matching the workflow SHA and event SHA, repository ID and name,
exact branch/ref, event, first attempt and standard hosted image. The
sampler and guard run from embedded source in scrubbed environments;
`permissions: {}`, no repository credentials, no user secrets. The only
action is pinned platform-managed artifact upload; its platform transport
is not a credential read by the sampler. The coordinator must independently
verify the exact protected source, registered slot, head/ref/attempt and
one-shot authorization before any future publication or run.

A fully observed arithmetic PASS **or HOLD** is a complete sample
(`context.json`, `capacity.json`, `status.json`, `manifest.json`).
Payload caps are 4/48/4 KiB respectively, manifest 4 KiB, independent
failure reserve 4 KiB: at most 64 KiB of complete potential publication
plus reserve in total. The manifest binds the exact three payload names,
lengths and SHA-256s; the private stage is validated before rename.
Incomplete sampling uploads only the separate bounded HOLD marker; no
private partial observation is uploaded. Scope failure produces no
qualifying sample. These are source-enforced receipt byte bounds, not a
claim of hard kernel storage quota for receipt staging or uploading.

## Interpretation and controls

A green completed observation step only means evidence is complete;
read `sample_status` and independently recompute the decision from the raw
snapshot. Neither PASS nor HOLD here is a capacity reservation, a
34-stage recheck, an allocated-12-GiB test, a geometry/seal qualification,
a compiler qualification or full-profile admission. Host availability
can change, and a sample is limited to the observed image/process cgroup
and time. All consumer/profile activation remains null.

Offline command (synthetic inputs only):
`python3 -B .audit/m17-capacity-metadata/offline_controls.py -v`.
The checked-in receipt records five passing guard tests, arithmetic
parity and boundary checks, complete/incomplete publication controls,
and embedded workflow parity. No actual Linux sample, hosted run,
allocation probe, build or dispatch was performed.

If the unchanged requirement cannot fit a standard runner, leave HOLD.
A fixed-backed build-storage alternative would require separate design
and protected qualification after #59's ext4 prerequisite. No larger
runner, cloud fallback, cap relief or shared fallback is authorized.
