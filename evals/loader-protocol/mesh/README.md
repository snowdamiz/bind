# Scalar loader transition theorem package (T1.4.0)

This package is the Mesh projection of the pure decision functions
executed by the Python simulator in [decisions.py](../decisions.py)
and called by [model.py](../model.py). The Python schedule runner
does not launch Mesh for each decision; [mesh_vectors.py](../mesh_vectors.py)
generates checked-in test vectors from the same named Python functions
so the compiled Mesh implementation can be tested against the
simulator projection. The independent oracle imports neither implementation.
The active laws use the contract clauses (reject cases or bound
conditions), not values computed from those functions.

| Laws / transition guards | Model call sites | Invariant scope |
| --- | --- | --- |
| `stream_can_end`, `watermark_after` | close_stream, publish_watermark | I4 no early closure under stated pending facts; monotonic publication and restore floor |
| `writer_fenced`, `finish_allowed` | fenced (inspect/submit/mark/finish), finish | I1–I4 no stale epoch, undrained predecessor or premature finish under stated facts |
| `first_charge` | finish | I3 already billed or deleted never admits a charge |
| `source_live`, `generation_member`, `cutover_allowed`, `generation_visible` | visible, begin_generation, cutover | I1/I2 TTL/start/frontier boundaries, edge/template/project exclusion, completeness gate, selection of one generation number per identity |
| `snapshot_refresh_allowed` | refresh_snapshot | I2 new refresh cannot fall below the prior claimed or fetched pin, or exceed the published version |
| `read_allowed` | visible | I6 journal match or restoring target forbids read |
| `rollup_install_allowed` | install_rollups | I5 stale revision, restore, missing packet or an unresolved write affecting a packet key forbids install |

These are scalar universal law obligations for transition functions,
**not proofs of the six global invariants**. In particular, comparing
two generation IDs cannot establish uniqueness of stored rows; the
simulator checks exact payload membership and multiplicity of each
hidden chunk against pinned inputs at fill and mark, then checks the
full physical generation (including unexpected day chunks) against
mark-time expectations at cutover. The scalar cutover guard alone
does not establish this collection invariant. Likewise the
scalar guards cannot prove that the snapshot floor includes the last
implicit claim, dirty intent was committed before admission, or the
unresolved-write fact actually describes all affected buckets. The
[pending structural theorems](laws-pending/README.md) state those
stronger obligations. The checker must qualify these 12 active
laws against the D19 compiler before any proof claim.

Run from the repository root with the pinned toolchain:

```sh
python3 -B evals/loader-protocol/mesh_vectors.py --check
meshc test evals/loader-protocol/mesh
(cd evals/loader-protocol/mesh && meshc verify . --json)
(cd evals/loader-protocol/mesh && meshc verify . --verdict --emit-proof /tmp/loader-protocol-proofs)
# Replay emitted proofs using the same pinned meshc and its --project option.
```

The checked-in Mesh regression test covers 211 vectors: every combination
of Boolean inputs and sampled integer relations (less, equal, greater) at
the epoch, revision, TTL, start, snapshot and strict frontier boundaries. Regenerate
only after intentional transition changes. Vector agreement alone is
not proof; the independent oracle and full relational schedule checks
remain necessary. During the restack, the exact-pin compiler and runtime passed all 12
compiled regression tests, all 12 active laws, and all 12 project-bound
dual-verdict proof replays. See the [Mesh receipt](../evidence/restack-mesh.txt)
for the full checks and pin. Hosted qualification on the final checkout remains
required. These laws do not cover the new metadata-rollback and superseded-PII
obligations in current §6.
