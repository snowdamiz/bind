# T3.5.3 — release-to-commit mapping

**Named local acceptance PASS (2026-12-04, Guard76f7f05d).** The compiled
fixture resolved an actual synthetic Git SHA from a linked repository
snapshot. Independent review, hosted qualification and integration remain
pending. This run does not qualify live provider ingestion.

## Bound inputs

- Parent: `a8b11a5fb37a30e2f7097dd92df2b4f09a1b46ea`, tree
  `26f9b59fc3f141be69cfa2a1324361d884858fd5`.
- Mesh: `946f6a0c02c6966c40be03ca0f84cb4d2443444b`, with meshc 0.1.13.
  The retained compiler and both runtime archives matched their expected
  SHA-256 checksums.
- Canonical schema: seven migration pairs through
  `20261126234527_callsite_index`, unchanged.
- Reconstructed input tree: `bfad21ec57eb70b151147d6aa57879e7a0c3f262`.
  The seed-corrected tree tested before this documentation update was
  `920fe5542b4cc92949cee3565a2f514511063079`.

## Candidate scope

The [release mapper](../../lib/indexing/release_mapping/release_mapping.mpl)
accepts trusted per-service normalized tracked-push and deployment facts
and the existing typed `RawRecord`. It uses the canonical project and
service repository link, existing exact release rows, and repository
snapshot membership or an independently confirmed repository commit for
new SDK SHA values. A SHA-shaped release is not proof of membership.
No environment or branch is inferred as a release label. Event writes
insert rather than replace, and retired mappings remain stale.

The mapper does not establish GitHub event authenticity, obtain provider
commit evidence, fetch repositories, route webhook jobs, publish deploy
annotations, or start indexing. Those dependencies remain outside this
candidate. No schema or shared record contract changed.

## Prior attempts

| Guard | Actual named result |
| --- | --- |
| 40514fc4 | HOLD, Mesh P0001 parsing the multiline import in `fixtures/main.mpl:3:14`. PostgreSQL did not start. |
| 759bc022 | HOLD, corrected import compiled, but PostgreSQL startup failed in the scrubbed environment without `LC_ALL`. |
| dcd63f5e | HOLD, `LC_ALL=C` allowed PostgreSQL 17.11 startup and canonical prefix replay. Seed setup failed with SQLSTATE 42804 because `projects.org_id` is UUID, not integer. |
| 76f7f05d | PASS on one invocation with the seed correction and `LC_ALL=C`. |

The last correction selects the generated organization UUID when inserting
its project, then checks that the linked project's generated bigint ID
is 1. The other ordinary seed statements matched the canonical schema.
The final correction did not change the mapper, Mesh runtime, migrations,
roles, protection controls, or compiled assertions.

## Local checks

| Check | Observed outcome |
| --- | --- |
| Retained exact compiler and runtime digests | PASS |
| Trusted parent law inventory | PASS, 90 active laws |
| Named fixture | PASS, exit 0, one invocation |
| PostgreSQL startup, literal loopback, canonical prefix and replay | PASS |
| RawRecord to exact linked commit, normalized push and deployment, immutable replay, stale retirement and persistence | PASS |
| SHA candidate compiled regression | PASS, 1 test |
| Candidate active-law verification and preservation | PASS, all 90 across 15 packages |
| New pending result law | V0003, unsupported `(String) -> Bool`; one inventoried target, no proof. The isolated classifier returned `qualified-unsupported`. |
| Track ownership and staged whitespace | PASS, structuring track only |

The pending obligation remains executable under `laws-pending/`, with its
compiled regression running. It needs M17 String-law support before it can
move into the active root. Repository-wide pending-law qualification was
not part of this targeted classification.

## Named run evidence

The [fixture driver](../../lib/indexing/release_mapping/fixtures/verify.py)
created four SHA-1 commits in an isolated empty-tree Git repository and
verified that they were commit objects reachable from HEAD. The actual
compiled consumer decoded `RawRecord` and resolved the indexed SHA
`817fb8be8ffd2d225a2ca531913aa50b566cc1a2` against the linked snapshot.
It also resolved the tracked push and deployment SHA values and verified
replay, independent commit confirmation, immutable labels and stale
retirement. The database contained four exact SHA mappings and the stale
`v1.2.3` row, with the original snapshot and migration history unchanged.

PostgreSQL 17.11 listened at `127.0.0.1:62844`. The driver checked both
`listen_addresses` and `inet_server_addr()`. The retained server log
records startup, readiness and final shutdown of the owned cluster.
The actual compiled fixture SHA-256 was
`e2b7133cd10390c492265e51773074575eea362f7c8bf3e5ab65a48c82772d46`.

Evidence is retained locally under
`~/.local/state/t3-pstack/review-receipts/bind-t353-guard76f7f05d/`.
The receipt manifest hashes the raw outputs, including:

| File | SHA-256 |
| --- | --- |
| `named-gate.log` | `4673ee653fd990b6b422a4cedfc54c9e93223bc3693c6e99d2d16e2042ce15f5` |
| `postgres-server.log` | `84ca4474df02e4cf1873d16d65aae0231497fd82c1d5974379e50b6100cb90bb` |
| `compiled-regression.log` | `bf50c228158ad34edf25b13bebcfcb1ea9beee0390518b48af806052f147869c` |
| `full-active-preservation.log` | `bbb1f2f7312bd40fced9162e9a2c83595aa645865169ad1038c0f7ed176e0e61` |
| `pending-classification.jsonl` | `886b3e7c97557320b06c8a3119af8c21a6fb5c248b4891a5090524443031a28f` |
| `seed-audit.md` | `1a0891bab1836dafba9e4947b61b3f3cb2a461e2bf98e8234a31545c99841fbb` |

Reproduction command, with the exact native compiler and PostgreSQL 17
available:

```sh
LC_ALL=C python3 -B lib/indexing/release_mapping/fixtures/verify.py --meshc /path/to/exact/meshc
```

No push, PR, dispatch, provider access, deployment, or release took place.
