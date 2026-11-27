# T9.1 drift pairing and classification

Run from the repository root with Mesh built at the Bind pin.

```sh
"${MESHC:-meshc}" test services/worker/drift/analysis
```

On November 27, 2026, the gate passed **11 tests in one file** on macOS arm64 with Mesh pin `61f423a8a32eff8ab929df84c10411b17e5ff088`. The fixtures cover a checkout statement that loses a referenced amount and changes severity, reordered and duplicate sites, rename paths, equal-score candidates, the strict half threshold, service token frequencies, field replacement evidence, PII evidence, dynamic messages, and incomplete inputs. A separate synthetic caller built the package as a local path dependency and ran the decoder, pairing and classification to emit `callsite_added`.

## Worker contract

Add the `bind-drift-analysis` Mesh path dependency and call these functions for each mapped service and changed file.

1. `DriftSites.decode_callsites(text)` takes the resolved call-site array as original JSON text. It accepts decimal strings and exact JSON integers for `site_id` and `skeleton_hash`, including the full UInt64 range. Pass the index row fields `line`, `end_line`, `column`, `symbol`, optional `level`, `skeleton` and `holes`. Each hole supplies `n`, `expr` and optional `type_hint`.
2. `DriftPairing.pair_file(change, base_files, head_files, corpus)` takes path-keyed decoded arrays for the exact base and head snapshots. Use `Modified(filename)`, `Renamed(previous_filename, filename)`, `Added(filename)` or `Removed(filename)`. Provide an entry with an empty array for a present file whose index contains zero sites. A missing required snapshot or a skeleton beyond the loader tokenizer limit during similarity scoring returns an error. The result carries both paths and the one-to-one pairs, including unmatched sites.
3. `DriftAnalysis.classify_file(pairs, facts)` takes the pairs and reference facts for that file and service. Key base registry facts and head PII classes by their respective site IDs. Key projected field references and confirmed PII classes by hole number. Supply any confirmed field replacement with both site IDs and both hole numbers. Findings carry the kind, level, affected site and hole IDs, and available registry target or PII class. The `finding_kind_name` and `finding_level_name` functions return the report spellings.

Equal skeleton hashes pair first. For competing exact pairs, prefer a shared symbol and matching holes and level, then matching holes, then matching expressions, then a shared symbol. Source line, column, end line and UInt64 site ID break remaining ties. Unmatched sites with the same known symbol compete by weighted longest common subsequence of loader literal tokens, with the harmonic-mean score strictly above 0.5. Pass `Some(DriftSimilarity.token_corpus(base_service_sites))` for base service document frequencies or `None` for uniform weights. A new head token takes the base singleton weight. Both inputs are source skeletons, so holes delimit literal tokens and carry zero literal weight. A literal-free head can pair after literal matches if its single nonempty hole retains an exact base expression in the same symbol. [Plan §4](../plan/04-code-analysis.md#alignment-compares-tokens-then-checks-samples) · [Plan §11](../plan/11-github-app.md#drift-analysis-runs-on-every-pull-request-with-read-access-only)

Hole pairing preserves expression and type matches first, then expression matches, then pairs residual equal ordinals. The classifier covers all nine table rows in §11. An unmatched call emits its call-site finding, and an unmatched head can also emit confirmed PII findings. Severity requires two known, different levels and defaults to `info` without evidence that an enabled alert filters the event on severity. A removed field defaults to `warning`. A removed call or changed field defaults to `info`. Elevating those findings requires the corresponding caller-supplied reference facts. Set `event_referenced` when the event has a live dashboard or enabled alert reference or appears in `protect`. [Plan §11 severity table](../plan/11-github-app.md#each-finding-gets-one-of-three-levels)

## Remaining worker wiring

The attempt must supply the mapped paths and pinned indexes, resolve registry assignments and live references, check the PII catalog, and attach affected dashboard item and alert IDs. It also owns parser-spec staging, the current-head fence, persistence and report publication.
