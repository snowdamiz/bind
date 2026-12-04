# T5.1.1 — Query IR and ItemSpec shape gate

**Local result: PASS for the named check.** Independent protected-path review, publication and hosted CI are not part of this receipt.

- Base: `9625821c01a84fd1ab50115f1ffebaa5d7fb2f1f` (local `origin/main`).
- Recorded Mesh pin: `946f6a0c02c6966c40be03ca0f84cb4d2443444b`, unchanged. This declarative package does not invoke Mesh.
- P5 source eligibility: the base contains `db/migrations/clickhouse/20261126000003_create_events.sql`, the registry migrations, and `lib/registry/{resolution,slots,snapshot}`. No `lib/query` existed at that base.
- Selective recovery: `6459afa605a0cd822415079fd8a4e872e797e668` supplied the schema sources and fixture corpus. No historical runtime, generator, native rules, dashboard-save code or other historical changes are included.

## Acceptance evidence

Executed in `lib/query/schema`:

| Command | Actual result |
| --- | --- |
| `npm ci --ignore-scripts --no-audit --no-fund` | 6 packages installed; historical lock unchanged |
| `npm test` (Node 26.14.0, npm 11.21.3) | 90/90 tests in 10 suites; no failures or skips |
| `npm test` (installed Node 22.23.3, npm 10.9.9) | 90/90 tests in 10 suites; no failures or skips |
| `npm run validate -- --schema query-ir fixtures/valid/query-section7-series.json` | PASS |
| `npm run validate -- --schema item-spec fixtures/valid/item-section7-timeseries.json` | PASS |

Both test runs derive the section 7 examples directly from the current Markdown. The first is unmodified; the second replaces the explicitly documented query placeholder with the first. Both must match their checked-in fixtures as parsed JSON. The section 12 alert query without a time field and its built-in rollup shorthand also validate. The test suite covers 31 valid and 36 invalid fixtures, all ten kinds, all thirteen display primitives, the complete primitive/query-kind matrix and the closed structural catalogs. It distinguishes unversioned authored examples from the versioned persisted shape, and checks the current field-ID pattern and source-dependent restrictions.

Node 22.23.5 was not present in the inspected local toolchains. The new path-filtered workflow pins 22.23.5 and the checkout/setup-node action SHAs already used in the web workflow; exact hosted execution remains outstanding. No new toolchain was installed.

## Locked development dependencies

The lock SHA-256 is `81055e37741c9ca5cfed48622a765e60a3638ca72eeaebce77b7e6745268f0a7`, byte-identical to the historical lock. All six installed packages match the locked version and declared license; every entry is `dev: true` with an npm registry URL and SHA-512 integrity. The package is private, with no runtime dependencies.

| Package | Locked version | License |
| --- | --- | --- |
| ajv | 8.20.0 | MIT |
| ajv-formats | 3.0.1 | MIT |
| fast-deep-equal | 3.1.3 | MIT |
| fast-uri | 3.1.9 | BSD-3-Clause |
| json-schema-traverse | 1.0.0 | MIT |
| require-from-string | 2.0.2 | MIT |

The receipt includes the installed manifest and license-text checks, per-license-file hashes, source inventory, per-source SHA-256 hashes and raw test logs. Source inventory before this gate document: 77 added files, comprising three schemas, 67 fixtures, six schema support files and one dedicated CI workflow. Existing files and workflows are unchanged.

## Local evidence hashes

| Artifact | SHA-256 |
| --- | --- |
| Source SHA-256 manifest (excluding this gate document) | `bfe614e8a6fd28ff44f316170944ee6cd2a01c17ebe85fae6c7a1445c105503d` |
| npm ci log | `1d6967312c1148f67d1ef517b67b30a2ab7b39ef8c61d2d421742c775a72dc9d` |
| Node 26 conformance log | `3f9cf92ff4b698730e908fe8dcebd57cffa164e39df98f96f99373cd87c3468c` |
| Node 22.23.3 conformance log | `19f9a55caf88226fb8b96031a1d16629d8f4d7e64981631bd2836989664c6774` |
| CLI example log | `6004354f3cf271514ae386e33132231bdea341c5657bcd56a1b2ee41f070413e` |
| Installed license inventory log | `d16baeb359c6b7112406195bd11a21ee18d29154cce053574b4460493f28c9f8` |
| Source inventory check log | `aeb1d468ba9a77cb44461692567d77b423051db045a83afa4d95829957251004` |
| Track ownership self-tests (33/33 passing) | `bb3c3b07108208870133864f103ae44caeca08440b34ddb75947eedb00cdd46b` |

## Integration boundary

The PR must carry the exact `shared` label (`lib/query/` is query-and-web; `.github/workflows/` is evaluation). The new protected workflow requires a fresh independent Sol source review before publication under the task's handoff. The local ownership check does not substitute for that review.

Shape is check 1 of section 7, not authorization to read data or save an item. Reference resolution, compilation and current visibility, execution, health, budget, logical-SQL chat-save representation and migration of old specs remain separately gated. No runtime or tool integration is introduced, no Mesh laws are changed, and no live evaluation or hosted dispatch is claimed.
