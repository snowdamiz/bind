# Compression gate (T0.3.6)

**Ordinary Bind consumer tests pass locally. Full acceptance remains open.**

The dependency-free fixture in `evals/gates/compression` uses Mesh's
public `Gzip`, `Zstd` and `CodecDecoder` standard-library APIs. Each codec
round-trips a short UTF-8 sample, then independently encodes and decodes
the sample in two compressed chunks. The incremental tests require
successful finalization and exact equality of the concatenated decoded
bytes with the original bytes.

## Local evidence

- Bind base: `170a7e8539d1900168c5b4349bb92da291828ecf`.
- Mesh pin: `49be1d663c551694c16b42810f01e07805ee9c65`.
- Retained native Mesh 0.1.13, macOS arm64; compiler and both runtime
  archives matched their recorded SHA-256 hashes.
- The unchanged repository runner discovers the fixture exactly once
  from the full checkout. Scoped run (with the verified pinned toolchain):

  ```sh
  MESH_RT_LIB_PATH="$TOOLCHAIN/lib/libmesh_rt.a" \
  MESH_TEST_RT_LIB_PATH="$TOOLCHAIN/lib/libmesh_test_rt.a" \
  python3 scripts/ci/test-mesh --root evals/gates/compression --meshc "$TOOLCHAIN/bin/meshc"
  ```

  Exit 0: four tests passed, one test file passed.

## Outstanding qualification

The [upstream ordinary Linux x86_64 result](https://github.com/snowdamiz/mesh-lang/actions/runs/47430389319/job/145381904494)
is historical evidence of Mesh codec behavior, not a hosted run of this
Bind consumer. The current hosted Bind regression runner on Linux x86_64
and fresh independent review are still required. The prior upstream
bounded-refusal verdict remains historical; this fixture does not
qualify the named safety scenario. T0.3.6 and T1.2.1 gateway/segment
integration remain open.

## Hosted law inventory failure and packaging correction

[Bind #96, attempt 1, laws job](https://github.com/snowdamiz/bind/actions/runs/47484649480/job/145563604531)
at head `6818610f697637a3e327bbb332a8ad2e6c16e22c` built the trusted
base inventory successfully, then stopped on candidate inventory with
`X0002`: the configured `laws` directory in the compression package was
missing. Candidate law preservation and pending-law qualification were
not reached in that job.

The sole packaging correction tracks `laws/README.md` in the configured
root. The manifest, ordinary test source, and law gates are unchanged.
The root contains no active laws because the fixture adds no pure Bind
decision logic. Local ordinary tests and law inventory do not establish
hosted qualification or the full named safety acceptance.
