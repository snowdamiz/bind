# Dashboard planner response contract

The native component gate passed on macOS arm64 at Bind parent `ff7ffd9` using a compiler and runtime built from Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`. The fixture generates and ranks candidates through the archetype catalog, decodes synthetic planner responses, and hands a resolved addition to admission with synthetic execution health. It starts no services. [Mesh pin](../mesh-pin.md) · [Native fixture](../../services/worker/dashboard/planning/tests/verify.py)

```sh
MESHC=/path/to/pinned/meshc \
MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a \
python3 -B services/worker/dashboard/planning/tests/verify.py
```

```text
PASS all ten typed operations, preceding refs, scalar resolution, text fallback, and ranked admission handoff
PASS exact run and revision fences, first-run null base, closed envelopes, and response bounds
PASS duplicate and unknown keys, guessed IDs, injected query/config/tenant authority, notes, and option/control allowlists
PASS final page evidence after move and replace, stale/duplicate anchors, and one note per page
PASS response schema closure, authorized enums and option values, including empty and 40-candidate runs
```

## Calling the package

Add `bind-dashboard-planning` as a Mesh path dependency. Build a `PatchTypes.PlannerInput` from a single project's scoped ranking, run ID, live layout and revision. Represent the current revision as a string and use `None` when no revision exists, encoded as JSON `null`.

1. Call `PlannerContext.prepare_planner(input)`. It assigns `c01` through `c40` in rank order and chooses the first eligible presentation of each ranked candidate. Use the returned candidates when constructing the model input. Present only the short IDs, permitted display evidence and caller-approved choices.
2. Call `PlannerSchema.planner_response_schema(ctx)` for the JSON Schema body. The closed schema enumerates the assigned candidate IDs, actual snapshot IDs and available patch-local slots `p1`–`p8` and `s1`–`s32`. Item operations use snapshot item IDs. Page and section references can also name successful earlier adds. Size presets are `s`, `m`, `l` and `wide`. Page icons are `overview`, `currency`, `growth`, `usage`, `accounts`, `reliability` and `ingestion`.
3. Call `PlannerResponse.decode_planner_response(ctx, raw)` with the same context and the original model content string. A malformed envelope or fence mismatch returns an error. A rejected operation is excluded from the typed operation list and reported by zero-based index. Item copy with unsupported numeric tokens uses trusted fallback text. Page and section text edits have a title.
4. Resolve local refs and use the selected candidate's `ranked.candidate` and `primitive` to build admission requests once execution health is available. A scalar note binding carries its selected candidate and measure. Notes use an object mapping names to scalar candidate IDs, with matching `{{name}}` tokens in the text. Each bound query must have exactly one named measure.

## Caller evidence

- The arrangement caller supplies optional `CandidateOffer` values keyed by `RankIdentity.CandidateKey`, and `ItemEvidence` for current items. Evidence must come from the same scoped catalog and revision. Supply fields usable by the candidate, compatible per-item choices for `breakdown`, `time.range`, `compare` and `chart.style`, and allowlisted scope defaults. For current items, also supply groupability from the query kind, note occupancy, numeric copy tokens and fallback copy. Missing candidate offers grant no fields or option choices.
- Field filters require an authorized field on the proposed page. Group switches require authorized choices on each explicit current target or on every groupable item on the proposed page when targets are omitted. Recheck control applicability and note occupancy against the admitted layout, including existing controls and any moves routed to suggestions. The apply stage assigns durable IDs, maps size presets to primitive layouts and validates materialized specs. The publish stage owns the transactional live-revision and run-id fences.
- The transport needs to pass raw content before the existing LLM client normalizes it to `Json`, which can erase duplicate keys. Provider acceptance of the schema, model retries and fallback, actual query compilation and health, the saved revision, and the first-run demo remain integration checks. [LLM reply decoder](../../lib/llm/client/llm_reply.mpl) · [T6.4 plan](../plan/08-dashboard-agent.md#the-blank-slate-procedure)
