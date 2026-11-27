# Dashboard archetype catalog

T6.3 passed on the local parent `6389fda` with the Bind Mesh compiler and runtime at `61f423a8a32eff8ab929df84c10411b17e5ff088`. The fixture builds one native executable, checks generated payloads against both checked-in JSON Schemas, and passes the Query IR through the current Mesh decoders and SQL compilers using synthetic authorized bindings. It starts no services. [Mesh pin](../mesh-pin.md) · [Gate fixture](../../services/worker/dashboard/archetypes/tests/verify.py)

Run from the Bind checkout with Node and the schema package's locked Ajv dependencies installed or cached. The fixture uses a temporary directory for the executable, schema dependencies restored from npm's cache, and emitted JSON files.

```sh
MESHC=/path/to/pinned/meshc \
MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a \
python3 -B services/worker/dashboard/archetypes/tests/verify.py
```

```text
PASS 29 archetypes across 20 scenarios, including trigger boundaries, rename identity and deterministic replay
PASS 233 Query IR and 245 ItemSpecs validated against the closed JSON Schemas
PASS current SQL compilers accepted executable candidates and reproduced the entity-role series and breakdown formula rejections
```

The 29 archetypes cover all 24 named rows and the five generic semantics in section 8. The negative controls leave only the two unconditional archetypes on an empty snapshot. The fixture covers income exclusions and currency units, missing statistics, null-rate and volume boundaries, actor and account coverage, signup thresholds, shared-actor funnel ordering, retention history, release volume, cardinality, and the top-three throughput fallback. It checks keys independently with SHA-256 and reverses and renames the registry inventory while preserving the trigger evidence. [Dashboard agent plan](../plan/08-dashboard-agent.md#metric-archetypes-propose-every-candidate)

## Adapter contract

Call `generate_candidates(ArchetypeInput)` with one authorized, active registry snapshot and any observations available at the same cutoff. Use stable field and event IDs, names suitable for display, and the approved actor and account links. Populate group eligibility under the caller's field policy. T6.1 supplies seven-day field and event statistics. Signup and funnels additionally need first-event counts, actor reach and median time from first event. Retention needs history depth and distinct actors. Error and release triggers use project log observations. The repo app profile can feed later ranking and arrangement. [Typed input](../../services/worker/dashboard/archetypes/archetype_input.mpl) · [Generator](../../services/worker/dashboard/archetypes/archetypes.mpl)

Keys hash the archetype ID and the sorted unique IDs it binds. Multiple presentation choices share one key. Renames affect display copy and can change the income or name-based signup trigger. `item_spec` takes the candidate's requested primitive and caller-owned item and run IDs. It can materialize a schema-valid draft when the compiler dependency is outstanding. Consumers check the query and presentation readiness before scheduling an item. [Candidate payload](../../services/worker/dashboard/archetypes/candidate_payload.mpl)

## Dependencies at the parent commit

| Candidate or presentation | Current status |
| --- | --- |
| `signups`, `active_users`, `feature_usage`, `active_accounts` | The schema accepts `count_distinct` on `actor` or `account`. The aggregate decoder accepts those role references only for `entities`. The series path and the signup tile's scalar path need authorized role projections over event rows. |
| `release_comparison` | The bar reads the first measure and the draft puts `error_rate` first. Breakdown rejects its references to the later `errors` and `total` measures. The compiler needs forward references for acyclic formulas, or the bar needs named-measure selection with the operands first. |
| Fallback `throughput` | The catalog selects up to three event IDs by observed seven-day volume. A project-scope `rate` has `event` grouping, but the closed project filters cannot restrict that read to those event IDs. The candidate carries the selected ID and waits for the project event filter contract. |
| `unparsed_share` | The project scalar needs a measure predicate for records without an active parser spec and a way to resolve coverage against the authorized registry. The current IR exposes neither. |
| `error_rate` timeseries | The SQL compiles and the metric tile can display `error_rate`. The timeseries renderer plots the two count operands as well. It needs measure projection to display only the percentage. |
| `top_errors` table drill-down | The breakdown compiles and the draft carries the row link. The live table and logs path need to pass the clicked registry-field group to a scoped log read. |

The gate checks query compilation and shape. Registry reads, query execution, dashboard publication and live rendering require their own integration checks.
