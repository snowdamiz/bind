# One reusable containment preflight for temporary hosted diagnostics

Status: unqualified pending a separately reviewed, actual Linux synthetic preflight. This is not a production gate change or permission to execute any held compiler/registry diagnostic. Do not represent a monitoring threshold as an enforced hard limit.

## Inputs and observed counterexamples

- #59 R2 held: nested subprocess buffers, detached PG/container ownership, aggregate proof scratch, missing receipt inventory.
- T2.1.3: nested verifier temporary stdout 2 MiB escaped a 1 MiB outer pipe; scratch monitor allowed 2 MiB against 64 KiB; oversized toolchain metadata could suppress the failure artifact.
- Derived Eq: 2 MiB+1 scratch proof retained before posthoc rejection; nested Rust E2E capture; missing mandatory receipts sealed successfully; interruption exposed partial unsealed upload.
- #59 R3 offline probes: standalone per-file OS limits work; additional files defeat aggregate caps. Direct retained pipes and sequential aggregate capture work but are insufficient for nested and concurrent output.

## Smallest separately observable preflight

Use only synthetic first-party bounded writer/reader/child fixtures on a disposable Linux GitHub-hosted runner; no compiler, dependencies, database, container, live service, secrets, external network beyond approved runner action checkout/upload. No existing workflow or policy on main may change. No actual dispatch until fresh independent source review and exact coordinator authorization.

1. Demonstrate exact OS enforcement for nested temporary stdout/stderr files with inherited per-file ceiling and dedicated owned temp directory; distinguish file count, logical file length and allocated storage. Enforce dedicated scratch aggregate live occupancy with an actual kernel-enforced bounded filesystem or equivalent; polling alone is insufficient. Inspect filesystem identity/capacity and fail closed if unavailable. Demonstrate simultaneous multiple file writers and oversized individual files, including sparse/logical length behavior. Scope to known producers, not arbitrary adversarial code. Keep hard caps at or below each held lane's approved bounds.
2. Demonstrate direct stdout/stderr retained prefix and atomic total accounting for concurrent children; nested buffered streams and native HTTP client output require explicit bounded capture at their own boundary, not just outer subprocess piping. Do not pretend the outer cap constrains memory used by nested calls.
3. Demonstrate complete owned child teardown on overflow, timeout and failure, including a first-party harmless descendant that creates a separate session. A process-group kill alone is insufficient for independently detached services; prove owned teardown mechanism or fail closed. PG/ClickHouse exact external ownership remains a separate later real disposable-service test; preflight must not launch either.
4. Require a deterministic expected command/phase receipt ledger: expected, executed, successful, refused, skipped with reason, failed, missing, cleanup and bounds. Success requires exactly all required receipts and no incomplete/overflow/cleanup failure. Missing expected evidence must not seal as success. Reserve fixed failure and manifest bytes; cap metadata before copying, not after. Atomic publication: staging/copy/hash/manifest in private staging; a complete manifest-bound directory is the only uploadable target; if interrupted, upload only an independently generated bounded failure marker, never partial unsealed evidence. Verify final cap includes manifest and status.
5. Emit actual raw, small hash-bound preflight receipts for all positive and negative scenarios and exact runner/OS/limits identity. Synthetic success means only resource-mechanism qualification, not actual Mesh, laws, registry, language, service, proof, or PR qualification.

## Follow-up

Independent audit of exact hosted preflight receipts; only after that, reuse the proven small helper or generator in separately reviewed task diagnostics. Require each consumer to attest exact limits/live filesystem/teardown/receipt set and its own nested call boundaries; do not apply synthetic preflight success to a different immutable artifact. No permissive fallback. Each temporary workflow is never merged. No user data, vulnerability exploitation, fuzz target, live infrastructure, or policy exception.
