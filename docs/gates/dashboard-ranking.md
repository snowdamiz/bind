# Dashboard ranking and admission

The native component gate passed on macOS arm64 at Bind parent `4291dde`, using Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088`. The fixture generates candidates through the integrated archetype catalog and calls the production ranking, admission, and retirement functions with synthetic inputs. The fixture supplies execution health outcomes and starts no services. [Mesh pin](../mesh-pin.md) · [Fixture](../../services/worker/dashboard/ranking/tests/verify.py)

Run the gate from the Bind checkout with the installed pinned compiler and runtime. The gate removes its temporary sources and executable on exit.

```sh
MESHC=/path/to/pinned/meshc \
MESH_RT_LIB_PATH=/path/to/matching/libmesh_rt.a \
python3 -B services/worker/dashboard/ranking/tests/verify.py
```

```text
PASS score factors, app profile boosts, evidence boundaries and private-data-free reasons
PASS exact score cutoffs, additive novelty, dependency checks and active or expired suppressions
PASS canonical query hash, semantic similarity and tile-chart pairing
PASS live and suggested cutoffs, closed candidate choices and supplied execution health
PASS hard layout caps, smallest budgets, suggestion capacity and stable admission order
PASS duplicate precedence, tile-chart pairing and 10 unchanged iterations with zero additions
PASS retirement evidence boundaries and user, system, pin and edit protections
```

The fixture fills the blank-slate budget with 24 additions on four pages. It also tests an empty budget, a single slot, occupied pages, and inputs above each dashboard cap. The replay keeps both views of a revenue measure in the same visible revision for all ten iterations. A reverted candidate with a free slot admits in the control with its suppression lifted.

## Component contract

- `rank_candidates` takes the generated candidates and a project snapshot at one cutoff. Supply the app kind and business model from the profile, event statistics and role links from the authorized registry, project-wide observations for project queries, and usage aggregates per archetype. The caller supplies suppression records for deletions, reverts, and dismissals. An absent expiry means active until lifted. A timed suppression ends at its expiry. [Ranking](../../services/worker/dashboard/ranking/dashboard_ranking.mpl)
- Build identities from the visible items' validated Query IR and any available candidate key and archetype. The query hash normalizes object keys, omitted defaults, and aliases in formulas and sort references. It drops the selected range and keeps interval and comparison options. A tile and a timeseries with the same source, filters, and normalized measures can coexist. The pair still contributes to novelty. [Identity](../../services/worker/dashboard/ranking/rank_identity.mpl) · [Query normalization](../../services/worker/dashboard/ranking/ranking_query.mpl)
- `admit_additions` takes ranked candidates, resolved page and section references, execution health outcomes, and the same visible layout. Use the change budget for the run as an input. The catalogue's unresolved query and presentation dependencies exclude those choices from the shortlist. Admission keeps visible items and picks the highest-scoring eligible additions that fit. Live additions keep the planner's order. Suggestions use remaining inbox capacity, with one open suggestion per candidate key and a 30-day expiry. [Admission](../../services/worker/dashboard/ranking/dashboard_admission.mpl)
- `retirement_reason` takes ownership and observed history. It requires a full 14-day interval for a no-data streak and a full 30-day interval for no views. A broken reference without repair is eligible from day seven. If several reasons apply, broken reference takes priority, then no data, then no views. [Retirement](../../services/worker/dashboard/ranking/dashboard_retirement.mpl)

## Scoring interpretations

The catalog supplies base relevance, including its outflow override. Revenue affinity includes `top_accounts`. Technical affinity includes latency and error archetypes, including error rate by release. Funnel and retention evidence uses the first step or cohort event. A single-event query uses its own event observations. Health uses the first bound measure field, then a grouping field or the bound entity field. A fieldless candidate uses freshness as its health term. Missing freshness or field null rate yields zero health. Entity coverage uses the archetype's actor or account link, including the actor requirement for `feature_breakdown`. The score reasons serialize numeric factors and the profile boost flag. [Ranking plan](../plan/08-dashboard-agent.md#ranking)

The planner applies this component's decisions. Query execution, patch validation and persistence, activation, and the live blank-demo publish gate belong to the integration task.
