# 8. Dashboard agent design

The dashboard agent turns a project's structured events into pages of dashboard items, starting from zero pages. This section covers what the agent reads, how it proposes and ranks metrics, what the model may do, how the agent keeps a dashboard small and stable, and what one run costs. Section 7 defines the parts the agent builds with.

## The agent is a deterministic pipeline with one model call

The agent is a durable job in `worker`. Code does every step that has a right answer. It proposes candidate metrics, builds their queries, scores them, executes them and checks the results. The model does the work that needs judgment about the customer's product. It ranks candidates, groups them into pages and sections, and writes titles and descriptions.

Two rules follow from that split.

- The model never writes a query. An item's `query`, `primitive` and `config` come from a candidate that code generated. The model names the candidate by ID.
- The model is optional. If the model call fails, or the redaction guard in `llm` fails closed, the agent publishes a layout built from scores and archetype defaults. A dashboard still appears.

## Inputs

| Input | Content | Source |
| --- | --- | --- |
| Schema catalog | Event types and fields with type, semantic, unit, PII class and entity | `registry` snapshot |
| Field statistics | Per event type: events in 7 days and last-seen time. Per field: null rate, approximate distinct count, minimum, maximum, p50 and p95 for numeric fields, and the top five values for fields with at most 20 distinct values | `event_counts_1m` for volume, `field_stats` for the rest |
| Entity links | `Entity` objects, the fields mapped to each one, and which fields fill `actor` and `account` | `registry` |
| App profile | What the product is and how it earns money | `app_profiles` in Postgres |
| Current dashboard | The live revision: pages, sections, and items with `ownership` and `provenance` | Postgres |
| Usage signals | Views, pins, edits, deletions and reverts per item, plus the suppression list | `dashboard_signals` and `dashboard_suppressions` |

**Field statistics.** The two rollups in section 6 hold counts and distinct actors, not per-field statistics. A daily `worker` job fills the `field_stats` table in Postgres. For each event type it runs one aggregate query through `query` over the last 7 days, capped at 50 million rows read. The first run for a project computes the statistics inline. Top values are stored only for fields with PII class `none`.

**App profile.** The worker writes the profile once per repo, at repo connect, with one call on the `fast` tier. It rewrites the profile when the hash of the README or the package manifest changes. The input is the first 6,000 characters of the README, the package metadata (`package.json` or `Package.swift`: name, description, dependency names), and up to 100 route paths. Route paths come from route files in the indexed file list. When the repo has none, the top 50 values of fields with semantic `url.path` stand in. The output is closed JSON:

```json
{
  "summary": "Checkout and order management for small online shops.",
  "app_kind": "ecommerce",
  "business_model": "transactional",
  "primary_entities": ["user", "order"]
}
```

`app_kind` is one of `saas_web`, `ecommerce`, `marketplace`, `mobile_app`, `api_service`, `developer_tool`, `game`, `internal_tool`, `other`. `business_model` is one of `subscription`, `transactional`, `ads`, `free`, `unknown`. `summary` is capped at 80 words and reaches the model only. It is never shown as a fact about the customer.

**Usage signals.** The web app reports a view when an item stays in the viewport for 2 seconds, and reports each drill-down and each open of the inspect drawer. Each signal row carries the item ID, the archetype and the candidate key, so a signal outlives the item it was recorded on.

## Metric archetypes propose every candidate

An archetype is a row in a table in code. It holds a trigger condition over field semantics and statistics, a query IR template, a primitive, default configuration, a title template, a reason template and a base relevance. The generator walks the catalog and emits one candidate per match. A candidate key is the hash of the archetype ID and the sorted IDs it binds. The key identifies the same idea across runs.

| Archetype | Proposed when | IR kind | Primitive | Relevance | Example |
| --- | --- | --- | --- | --- | --- |
| `revenue_total` | A `money` field with a null rate under 10%, on an event that is income | `scalar` | `metric_tile` | 1.00 | Revenue in the period against the previous period |
| `revenue_over_time` | Same | `series`, `sum` | `timeseries` | 1.00 | Revenue per day from `order.paid.amount_usd` |
| `order_value` | Same | `series`, formula `revenue / orders` | `metric_tile` | 0.80 | Average order value |
| `order_value_distribution` | Same, with at least 200 events | `distribution` | `distribution` | 0.55 | Order amounts with p50 and p95 markers |
| `revenue_by_dimension` | A `money` field and a field on the same event with 2 to 20 distinct values | `breakdown` | `bar` | 0.75 | Revenue by plan |
| `signups` | The signup event exists | `series`, `count_distinct` on `actor` | `timeseries`, `metric_tile` | 0.90 | New users per day |
| `activation_funnel` | The signup event and at least two later event types that share `actor` | `funnel` | `funnel` | 0.90 | Signup, project created, first deploy |
| `retention` | At least 14 days of history and 200 distinct actors | `retention` | `retention` | 0.85 | Weekly cohorts of returning users |
| `active_users` | `actor` is set on at least half the rows of one event type | `series`, `count_distinct` on `actor` | `timeseries` | 0.85 | Daily active users |
| `feature_usage` | An event type with `actor` that is not the signup event and not at error severity | `series`, `count_distinct` on `actor` | `timeseries` | 0.70 | Users who exported a report, per day |
| `feature_breakdown` | Such an event with a `flag` field or a field with 2 to 20 distinct values | `breakdown` | `bar` | 0.60 | Exports by format |
| `account_activity` | `account` is set on at least half the rows of one event type | `entities` | `entity_list` | 0.75 | Accounts by event count and last seen |
| `active_accounts` | Same | `series`, `count_distinct` on `account` | `timeseries` | 0.70 | Active accounts per day |
| `top_accounts` | `account` and a `money` field on the same event | `entities` | `entity_list` | 0.80 | Accounts by revenue |
| `error_rate` | Records at severity 17 or higher exist | `series`, formula `errors / total` | `timeseries`, `metric_tile` | 0.70 | Share of records at error severity |
| `top_errors` | A field with semantic `error.type` or `error.message` | `breakdown` | `table` | 0.65 | Error types by count, each row linked to its logs |
| `recent_errors` | Records at severity 17 or higher exist | `logs` | `log_stream` | 0.45 | The latest error lines |
| `latency_percentiles` | A `duration` field with at least 1,000 values in 7 days | `series`, `p50`, `p95`, `p99` | `timeseries` | 0.60 | Checkout duration percentiles |
| `latency_by_route` | A `duration` field and a `url.path` field with at most 200 distinct values, on one event | `breakdown`, `p95` | `table` | 0.55 | Slowest routes |
| `throughput` | An event with `http.method`, `http.status` or `url.path`. Without one, the three event types with the most events | `series`, `rate` | `timeseries` | 0.50 | Requests per second |
| `status_breakdown` | An `http.status` field | `series` grouped by the field | `timeseries`, stacked | 0.50 | Responses by status code |
| `release_comparison` | At least two `release` values in 14 days with 1,000 records each | `breakdown` by `release` | `bar` | 0.60 | Error rate by release |
| `ingestion_health` | Always | `series` grouped by `service` | `timeseries` | 0.40 | Records per minute by service |
| `unparsed_share` | Always | `scalar`, formula | `metric_tile` | 0.40 | Share of records with no active parser spec |

Severity 17 is the first OpenTelemetry error level (research: platform-facts.md). Fields with semantic `count`, `bytes`, `ratio`, `geo.country` or `version` each get one generic archetype at relevance 0.35. A field with semantic `unknown` proposes nothing.

Three trigger conditions use rules beyond field semantics.

- **Income.** A `money` field counts as income unless the event name or the field name contains `refund`, `chargeback`, `cost`, `fee`, `discount` or `tax`. Those fields get the same archetypes at relevance 0.40, and their totals are never added to revenue.
- **The signup event.** It is the event type that is the first event for the largest share of actors, if that share is at least 60%. A name that contains `signup`, `sign_up`, `register`, `account.created` or `user.created` breaks a tie. Below 50 actors, the name match decides alone.
- **Funnel steps.** Steps after signup are the event types with the widest actor reach, ordered by the median time from an actor's first event. The generator emits at most three funnels of three to five steps. The model picks one.

### What the archetypes use from the query IR

Three features of the query IR in section 7 exist for this table.

- `error_rate`, `recent_errors`, `ingestion_health`, `unparsed_share` and the fallback form of `throughput` read all of a project's records through `source: { "scope": "project" }`.
- `errors / total` uses a `where` list on the `errors` measure.
- Grouping by the built-in `event` dimension lets one chart rank event types. `feature_usage` stays one item per event, because each feature gets its own trend line.

## The blank-slate procedure

1. **Before any log arrives.** Repo connect writes the app profile. Call-site skeletons are already known shapes, and section 10 enriches a budgeted top set at onboarding. The first event types with fields exist when traffic starts.
2. **Trigger.** `first_structured_events` fires when the project has three event types that each have a published parser spec, and 200 events in total, or 10 minutes after the first event, whichever comes first. These are starting values.
3. **Load.** The job loads the inputs and computes field statistics inline.
4. **Propose.** The archetype generator emits candidates. The job removes every candidate whose key is on the suppression list.
5. **Score.** The job scores each candidate (see "Ranking") and keeps the top 40 that reach the minimum score.
6. **Arrange.** One call on the `fast` tier receives the app profile, the 40 candidates and the budgets. It returns patches. If the call fails twice, the job groups candidates by each archetype's default page, orders them by score and uses the title templates.
7. **Execute.** The `query` module runs every chosen candidate through the six checks in section 7, under the dashboard limits. The job drops an item that returns no data, a flat line or a duplicate.
8. **Fill.** A dropped item is replaced by the next candidate by score in the same section. No second model call runs.
9. **Publish.** The job writes one revision and one changelog entry in a single Postgres transaction. The first publish holds at most 4 pages and 24 items.

The target is a published dashboard within 2 minutes of the trigger. Every stage stores its output in `dashboard_runs`. A retried job reads the stored stage and continues from it. The publish transaction checks that the live revision still equals the run's `base_revision` and that no revision carries the run ID, so a second attempt writes nothing.

## The model's job is to rank, arrange and name

The model receives candidates under short IDs (`c01` to `c40`). It returns a list of patch operations. This list is closed.

| Operation | Arguments | Effect |
| --- | --- | --- |
| `add_page` | `ref`, `title`, `icon`, `after` | Adds a page. `icon` comes from a fixed set. |
| `add_section` | `page`, `ref`, `title`, `after` | Adds a section to a page. |
| `add_item` | `section`, `candidate`, `title`, `description`, `size` | Creates an `ItemSpec` from the candidate. `size` is `s`, `m`, `l` or `wide`, mapped to `layout` by a table per primitive. |
| `set_text` | `target`, `title`, `description` | Renames a page, a section or an item. |
| `set_option` | `item`, `option`, `value` | Picks from a list the candidate offers: breakdown field, `time.range` of `7d`, `30d` or `90d`, comparison on or off, chart style. |
| `replace_item` | `item`, `candidate`, `title`, `description` | Swaps an item in place, for a repair. |
| `move_item` | `item`, `section`, `after` | Moves an item. Automatic runs convert this operation to a suggestion. |
| `retire_item` | `item`, `reason_code` | Removes an item. `reason_code` is `no_data`, `no_views`, `duplicate`, `superseded` or `broken_reference`. |
| `add_note` | `section`, `text`, `bindings` | Adds a `note`. Each binding names a scalar candidate. At most one note per page. |
| `set_filter_bar` | `page`, `controls` | Sets the page's controls. A `field_filter` names a field ID from the candidates on that page. |

```json
{
  "run": "run_01JDA0TZ11",
  "base_revision": "rev_01JDA0S000",
  "ops": [
    { "op": "add_page", "ref": "p1", "title": "Revenue", "icon": "currency" },
    { "op": "add_section", "page": "p1", "ref": "s1", "title": "Overview" },
    { "op": "add_item", "section": "s1", "candidate": "c03", "size": "wide",
      "title": "Revenue per day", "description": "Sum of amount_usd on order.paid." }
  ]
}
```

The call uses a JSON schema as `response_format`, with `provider.require_parameters: true`, because schema enforcement varies by endpoint (research: openrouter-deepseek.md). The schema lists the run's candidate IDs and the existing item, section and page IDs as enums. The worker validates the reply against the same schema again, since some providers treat the schema as a hint.

The model does not write `provenance.reason` or the changelog summary. Code fills both from the archetype's reason template and bound statistics, as in "order.paid carries a money field and fires 1,240 times per day."

## Ranking

Code computes the score. Each term is between 0 and 1.

```
score = 0.30·R + 0.15·V + 0.20·H + 0.10·E + 0.15·N + 0.10·U
```

| Term | Meaning | Computation |
| --- | --- | --- |
| R | Business relevance | The archetype's base relevance, times 1.15 when the app profile favors the archetype's group, capped at 1. `transactional` and `subscription` favor revenue. `api_service` and `developer_tool` favor latency and errors. |
| V | Volume | `min(1, log10(1 + events_7d) / 5)`. An event type reaches 1 at 100,000 events in 7 days. |
| H | Data health | `(1 - null_rate) × spread × freshness`. `spread` is 1 when the field has at least three distinct values, else 0.3. `freshness` is 1 under 24 hours since the last event, 0.5 under 7 days, else 0. |
| E | Entity coverage | The share of the event's rows with `actor` or `account` set. 0.5 for archetypes that use no entity. |
| N | Novelty | 1 minus the highest similarity to an item already on the dashboard (see "Clutter control"). |
| U | Usage | Starts at 0.5. Plus 0.15 per pin on an item of the same archetype, up to 0.30. Plus 0.10 when such an item was viewed in the last 14 days. Minus 0.30 per user deletion of the same archetype. |

The weights are starting values, tuned against keep rate. A candidate needs 0.45 to be published and 0.35 to be suggested. The score decides which candidates the model sees. The model decides which of those appear and in what order. When the model's choice exceeds a budget, the job cuts the item with the lowest score.

## Clutter control

| Rule | Starting value |
| --- | --- |
| Items per page | 12 |
| Sections per page | 4 |
| `metric_tile` items per section | 4 |
| Pages per dashboard | 8 |
| Agent-owned items per dashboard | 60 |
| Open suggestions per project | 10, expiring after 30 days |

**Deduplication by query.** The normalized query hash is the hash of the IR as canonical JSON, with keys sorted, defaults filled in, and the time range and measure names removed. Two items with the same hash are the same item.

**Deduplication by meaning.** Similarity is computed by code, not by a model. It is 1.0 for the same query hash, 0.8 for the same archetype on the same event and primary field, 0.5 for the same event and primitive, and 0 otherwise. At 0.8 or above, the candidate with the lower score is dropped. A user-owned item always wins. A tile and a chart of the same measure are a pair and do not count as duplicates.

**Retirement.** The agent retires only items with `origin: agent`, `pinned: false` and an empty `user_modified`, and only after the item is 7 days old. An item is retired when it returns no data for 14 days in a row, when it has no views in 30 days while its page had at least 10, or when a field it uses is retired and no repair candidate exists. A retired item leaves the live revision. A revert brings it back.

## Hallucination control

| Layer | Check | On failure |
| --- | --- | --- |
| Closed IDs | Every candidate, item, section and page ID in a patch exists in this run. Enums in the schema, then a lookup. | The operation is dropped. |
| Compile | The `query` module compiles the candidate's IR. | The candidate is dropped and the archetype bug is logged. |
| Execute | The query runs under the dashboard limits in section 7. | Dropped. |
| Health | The result has data, is not a flat line of zeros, and fits the primitive's group count. | Dropped, or replaced in the fill step. |
| Text | A title or description may contain a digit only inside a token from the candidate's own spec, such as `p95`, `30d` or a limit. A `note` shows numbers only through `bindings`. | The text is replaced by the archetype's title template. |

A model-written title cannot change what a chart computes, because the query is fixed before the model sees the candidate.

## When the agent revisits the layout

| Trigger | Fires when | Debounce |
| --- | --- | --- |
| `first_structured_events` | See the blank-slate procedure. | Once per project. |
| `schema_change` | An event type gets its first `active` parser spec, or gains a field whose semantic is not `unknown`, and has at least 100 events. | 30 minutes after the last change, 6 hours at most. |
| `registry_break` | A field that an item uses is retired or replaced. | 5 minutes. The run touches only the broken items. |
| `weekly_review` | A cron per project, staggered across the week. Monthly when the dashboard had no views in 14 days. | None. |
| `user_request` | A developer clicks "Suggest items" or asks in chat. | 6 runs per hour. |

A deletion or a revert does not start a run. The agent stores it and the next run obeys it. Job uniqueness on the project ID allows one run at a time (research: mesh-lang.md), and automatic runs are capped at four per project per day.

Each run has a change budget for the live dashboard. Changes beyond the budget become suggestions.

| Run | Adds | Retires | Renames | Moves |
| --- | --- | --- | --- | --- |
| Blank slate | 24 items on 4 pages | 0 | 0 | 0 |
| `schema_change` | 3 items, 1 page | 0 | 0 | 0 |
| `registry_break` | Replacements in place | Broken items with no repair | 0 | 0 |
| `weekly_review` | 4 items | 3 | 3 | 0 |

The agent never moves or resizes an existing item on its own. New items go at the end of a section or into a new section, so nothing above them shifts. A page that a developer has open does not change under them. The web app shows a notice with the count of changes and applies them on click. No automatic change applies while a dashboard is in edit mode.

## User edits are final until the user says otherwise

| Item or page state | What an agent patch may do |
| --- | --- |
| `origin: agent`, `pinned: false`, `user_modified: []` | Any operation within the change budget. |
| `origin: agent`, `user_modified` lists paths | Operations on other paths only. An operation on a listed path, and `retire_item`, become suggestions. |
| `pinned: true` | Nothing. Every operation becomes a suggestion. |
| `origin: user`, which includes items saved from chat | Nothing. Every operation becomes a suggestion. |

A suggestion is a stored patch with its reason and score. A developer accepts or dismisses it in the web app.

Negative signals live in `dashboard_suppressions`.

- A developer deletes an agent item. Its candidate key is suppressed until someone lifts it in settings.
- A developer reverts a changelog entry. Every candidate key that the entry added is suppressed, and so is every rename in it.
- A developer dismisses a suggestion. Its candidate key is suppressed for 90 days.
- Two deletions of one archetype in one project suppress that archetype for 90 days.

Suppression is a filter before scoring, not a weight. No score can override it.

## Changelog and autonomy

```json
{
  "id": "chg_01JDB2M4C1",
  "revision": "rev_01JDB2M4A0",
  "base_revision": "rev_01JDA0S000",
  "actor": { "kind": "agent", "run": "run_01JDB2KX9P" },
  "trigger": "schema_change",
  "summary": "Added 2 items to Revenue after refund.issued appeared.",
  "changes": [
    { "op": "add_item", "item": "itm_01JDB2M4B7", "page": "pg_01JDA0V001",
      "archetype": "revenue_over_time", "score": 0.71,
      "reason": "refund.issued carries a money field and fires 85 times per day." }
  ],
  "suggested": 1,
  "created_at": "2026-11-26T14:02:11Z"
}
```

`actor.kind` is `agent`, `chat` or `user`. Reverting an entry follows section 7.

| Autonomy setting | Behavior |
| --- | --- |
| `automatic`, the default | Patches apply within the change budget. The rest become suggestions. |
| `suggest_only` | Every patch becomes a suggestion. The blank-slate run offers its whole layout as one suggestion to accept. |
| `off` | No trigger starts a run. A `user_request` still runs and returns suggestions. |

## Evaluation hooks

Every run writes its inputs hash, candidates, scores, model output, applied patches and dropped items with their reasons to `dashboard_runs`. A stored run can be replayed against a new prompt or model. Section 17 owns the rubric and the thresholds.

| Metric | Definition |
| --- | --- |
| Keep rate | The share of agent-added items that a user saw at least once and that are still on the dashboard 14 days later, with no user deletion or revert. Items the agent retired leave the denominator. Section 17 uses the same definition. |
| Pin rate | The share pinned within 14 days. |
| Delete rate | The share deleted or reverted by a user within 14 days. |
| View rate | The share viewed on at least two days in the first 14. |
| Suggestion acceptance | Accepted suggestions over accepted plus dismissed. |
| Time to first useful dashboard | From the first accepted record to the first revision with at least four healthy items. A stricter variant ends at the first pin or the first view over 30 seconds. |

## Cost per run

Token counts are estimates for section 16. Reasoning is on by default at `high` for the `fast` model, and its typical token count is unmeasured (research: openrouter-deepseek.md). The agent sets reasoning effort `low`, and the table assumes 1,000 reasoning tokens per call.

| Run | Model calls | Input tokens | Output tokens, with reasoning | Queries |
| --- | --- | --- | --- | --- |
| App profile, per repo | 1 | 3,600 | 1,300 | 0 |
| Blank slate | 1 | 4,000 | 2,300 | Up to 40 |
| `schema_change` or `registry_break` | 1 | 4,500 | 1,300 | Up to 10 |
| `weekly_review` with changes | 1 | 5,500 | 1,400 | Up to 15 |
| `weekly_review` with no eligible candidate and no retirement | 0 | 0 | 0 | Refresh of statistics only |
| Repair after an invalid reply | 1 more, at most once | Same as the run | Same as the run | 0 |

A project uses about 12 calls in its first month and 5 to 8 per month after that. The dashboard agent never calls the `strong` tier. Its fallback is the scored layout. It uses no OpenRouter plugin, because zero retention covers provider inference only (research: openrouter-deepseek.md).

## Mesh limits that shape the job

- The HTTP client caps a request at 120 seconds (research: mesh-lang.md). The arrange call sets a 110 second timeout and caps output at 4,000 tokens, reasoning included. At the p90 throughput of a healthy US endpoint, 54 tokens per second, that output takes about 74 seconds (research: openrouter-deepseek.md).
- A durable job handler times out at 60 seconds by default (research: mesh-lang.md). The arrange stage sets 150 seconds. If the newest Mesh `main` has no per-job timeout, adding one is a task for the Mesh track (M16).
- The run is three chained jobs: plan, execute and publish. The execute stage runs candidates in batches of eight, four at a time, so one attempt needs at most 10 seconds of query time.
- Each attempt is a fresh OS process (research: mesh-lang.md). The run keeps no state in memory between stages.
