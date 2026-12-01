# 7. Dashboard primitive library

A dashboard is data. This section lists every primitive, defines the spec format for pages and items, defines the query language items use, and describes rendering, validation and versioning. Section 8 covers how the agent decides what to build with these parts.

## Structure

```
Dashboard (one per project)
└── Page            "Revenue", "Signups", "Errors"
    ├── FilterBar   page-level controls
    └── Section     a titled group
        └── Item    one primitive bound to one query
```

A dashboard starts with zero pages. Nothing in the web app is hard-coded per project.

## Primitives

Each primitive is one SolidJS component with a typed configuration. The agent, the chat and the user all pick from this one list.

### Display primitives

| Primitive | Shows | Query kind | Key configuration |
| --- | --- | --- | --- |
| `metric_tile` | One number, its change against the previous period, and a sparkline | `scalar` or `series` | `format`, `compare`, `good_direction` |
| `timeseries` | One or more series over time, as lines, areas or stacked bars | `series` | `style`, `stack`, `y_format`, `annotations` |
| `bar` | A measure broken down by one field, top N | `breakdown` | `orientation`, `limit`, `other_bucket` |
| `funnel` | Ordered steps with conversion between them | `funnel` | `window`, `breakdown` |
| `retention` | A cohort grid of returning actors by period | `retention` | `period`, `periods_shown` |
| `distribution` | A histogram and percentile markers for a numeric field | `distribution` | `buckets`, `percentiles`, `scale` |
| `heatmap` | A measure across two dimensions, such as hour of day by weekday | `breakdown` with two fields | `x`, `y`, `scale` |
| `table` | Aggregated rows with sortable columns | `breakdown` or `rows` | `columns`, `sort`, `row_link` |
| `log_stream` | Matching log lines, live or historical | `logs` | `columns`, `live`, `wrap` |
| `entity_list` | Top entities, such as accounts, ranked by a measure | `entities` | `entity`, `columns`, `row_link` |
| `entity_timeline` | Every event for one entity in time order | `entity_timeline` | `entity`, `event_types` |
| `alert_list` | Open and recent incidents for chosen rules | none | `rules`, `states` |
| `note` | Short text written by the agent or the user. Plain text with links. No embedded numbers except bound query values | optional `scalar` bindings | `text`, `bindings` |

There is no pie chart. A `bar` with shares answers the same question and reads better at dashboard size.

### Control primitives

| Primitive | Does |
| --- | --- |
| `filter_bar` | Holds the page's controls and applies them to every item on the page |
| `time_range` | Relative and absolute ranges, with a comparison toggle |
| `field_filter` | Filters by a field value, with suggestions from observed values |
| `scope_filter` | Filters by `env`, `service` and `release` |
| `group_switch` | Lets the viewer change an item's breakdown field among allowed fields |

### Built-in behavior of every display primitive

- **Inspect.** A drawer shows the item's query, the compiled SQL, ten sample rows, who created the item and why, and when the data was last fetched. This is the brief's "shown with their underlying query and sample rows".
- **Drill-down.** A click on a bar, a point or a row opens a filtered `log_stream`, an `entity_timeline`, or another page, as the item's `link` says.
- **States.** Every primitive renders loading, empty, error, partial-data and stale states. An empty state says which filter removed the data.
- **Actions.** Pin, edit, duplicate, move, delete, and "ask about this" which opens chat with the item as context.

### Annotations

`timeseries` items can overlay three annotation sources: deploys (from GitHub deployment and push events, and from the first record of a new `release`), alert incidents, and parser changes that affected the item's event types.

## The query IR

Persisted items use a small declarative query language, the query IR. The `query` module compiles it to ClickHouse SQL.

The IR exists for three reasons. It references event types and fields by ID, so a renamed field or a moved slot never breaks an item. It is closed, so it can be validated before it runs. And tenant scoping is added by the compiler, not by whoever wrote the query.

### Query kinds

| Kind | Returns | Compiles to |
| --- | --- | --- |
| `scalar` | One value per measure | Aggregate over `events` or a rollup |
| `series` | Values per time bucket, optionally per group | `GROUP BY toStartOfInterval` |
| `breakdown` | Values per group for one or two fields | `GROUP BY` with top-N and an "other" bucket |
| `funnel` | Actors reaching each ordered step within a window | `windowFunnel` |
| `retention` | Returning actors per cohort and period | `retention` or a self-join on cohort |
| `distribution` | Histogram buckets and quantiles | `histogram` and `quantiles` functions |
| `rows` | Individual events with chosen fields | Bounded `SELECT` with `LIMIT` |
| `logs` | Log lines by filter and text search | `logs` table with the text index |
| `entities` | Entities ranked by measures | `GROUP BY actor` or `account` |
| `entity_timeline` | Events for one entity | Filter on `actor` or `account` across event types |

### Sources and grouping

| Source | Reads | Used for |
| --- | --- | --- |
| `{ "event": "evt_..." }` | One event type in `events` | Most items |
| `{ "events": ["evt_...", "evt_..."] }` | Several event types in `events` | Funnels, entity queries, comparisons across features |
| `{ "scope": "project" }` | Every visible record of the project. The compiler reads eligible clean buckets of `template_counts_1m` when the query needs only counts, and visible `logs` otherwise. | Error rate, ingestion health, the share of records with no parser |

`group_by` takes field IDs and six built-in dimensions: `event`, `template`, `env`, `service`, `release` and `severity`. Field IDs are valid only with an event source.

The `query` module also exposes five named shorthands for project-scoped queries over rollups: `log_count`, `error_count`, `error_rate`, `event_count` and `active_actors`. Alert rules use them (section 12). All reads, including IR, logical SQL, log search and drill-downs, apply the live deletion journal, retention rules and current privacy restrictions (section 14), and event reads hide pending generations and only the older parses covered by published replacement membership. Use rollups only for eligible clean buckets; bypass dirty ranges with the same visible base rows or wait for a verified rebuild (section 6). The longer-than-source retention semantics for log-derived rollups are not yet qualified.

### Measures and filters

- **Aggregations.** `count`, `count_distinct`, `sum`, `avg`, `min`, `max`, `p50`, `p90`, `p95`, `p99`, and `rate`.
- **Measure filters.** A measure can carry its own `where` list, which applies to that measure only. `{ "name": "errors", "agg": "count", "where": [{ "field": "severity", "op": "gte", "value": 17 }] }` counts error records beside an unfiltered `total`.
- **Formulas.** A measure can be an arithmetic formula over named measures, limited to `+`, `-`, `*`, `/` and constants. Error rate is `errors / total`.
- **Filters.** `eq`, `ne`, `in`, `gt`, `gte`, `lt`, `lte`, `contains`, `exists`, on fields and on `env`, `service`, `release` and `severity`.
- **Time.** Relative ranges such as `7d`, absolute ranges, `interval: auto`, and `compare: previous_period`.

### Example

```json
{
  "kind": "series",
  "source": { "event": "evt_01JD8Q2KZZ" },
  "measures": [
    { "name": "revenue", "agg": "sum", "field": "fld_01JD8Q2M9B" },
    { "name": "orders", "agg": "count" },
    { "name": "aov", "formula": "revenue / orders" }
  ],
  "filters": [{ "field": "env", "op": "eq", "value": "production" }],
  "group_by": [],
  "time": { "range": "30d", "interval": "auto", "compare": "previous_period" }
}
```

### Logical SQL

Some questions do not fit the IR. For those, an item or a chat answer can carry logical SQL. Logical SQL is written against named views of the project's own event types, such as `order_paid(ts, order_id, amount_usd, user_id)`. The `query` module generates those views as a prelude at execution time, so logical SQL also survives renames and slot moves. Section 9 defines its validation.

The dashboard agent emits only the IR. Logical SQL enters a dashboard only when a developer saves a chat result that needed it.

## Item spec

```json
{
  "id": "itm_01JDA0V7Q3",
  "primitive": "timeseries",
  "title": "Revenue per day",
  "description": "Sum of amount_usd on order.paid, production only.",
  "query": { "kind": "series", "...": "as in the example above" },
  "config": {
    "style": "area",
    "y_format": "currency_usd",
    "annotations": ["deploys"]
  },
  "link": { "to": "logs", "filters_from": ["time", "group"] },
  "layout": { "w": 8, "h": 4 },
  "ownership": {
    "origin": "agent",
    "pinned": false,
    "user_modified": []
  },
  "provenance": {
    "created_by": "dashboard-agent",
    "run": "run_01JDA0TZ11",
    "reason": "order.paid carries a money field and fires 1,240 times per day.",
    "archetype": "revenue_over_time"
  }
}
```

- `primitive` and `query.kind` must be a pair from the primitive table.
- `config` is validated against that primitive's schema. Unknown keys are rejected.
- `title` and `description` are text. Any number shown in a `note` comes from a `bindings` entry that names a query result.
- `ownership.origin` is `agent`, `user` or `system`. An item a developer builds by hand or saves from chat is `user`. Only alert rules use `system` (section 12).
- `ownership.user_modified` lists the paths a user changed, such as `title` or `query.filters`. Section 8 uses it to protect user edits.

## Page spec

```json
{
  "id": "pg_01JDA0V001",
  "title": "Revenue",
  "icon": "currency",
  "order": 2,
  "filter_bar": {
    "controls": [
      { "primitive": "time_range", "default": "30d" },
      { "primitive": "scope_filter", "default": { "env": "production" } },
      { "primitive": "field_filter", "field": "fld_01JD8Q2M9F" }
    ]
  },
  "sections": [
    { "id": "sec_1", "title": "Overview", "items": ["itm_01JDA0V7Q3", "itm_01JDA0V7Q4"] },
    { "id": "sec_2", "title": "By plan", "items": ["itm_01JDA0V7Q5"] }
  ],
  "ownership": { "origin": "agent", "pinned": false, "user_modified": [] }
}
```

Layout is a 12-column grid. Items carry a width and a height. The renderer places them in section order, so the agent never computes pixel positions.

## Validation

A spec passes six checks before it can be saved. The same checks run for the agent, for chat and for a user edit.

1. **Shape.** The spec matches the JSON Schema for its primitive and query kind.
2. **References.** Every event type, field and entity ID exists in the project's registry and is not retired. Field types fit their use. A `sum` needs a numeric field. A `funnel` needs steps that share an entity.
3. **Compilation.** The `query` module compiles the query. A compile error rejects the spec.
4. **Execution.** The query runs under the dashboard limits: 5 seconds, 500 million rows read, 10,000 result rows. A query whose time range reaches past the 60-day hot window runs under the long-range limits instead: 15 seconds and the same row limits (section 6).
5. **Health.** The result is fit to display. Agent-created items must return data, must not be a flat line of zeros, and must stay under a group count that the primitive can show. A user-created item only gets a warning.
6. **Budget.** The item's measured cost fits the page's refresh budget. An item that is too slow is saved with a longer refresh interval, or rejected for the agent.

The saved item stores the validation result: executed SQL, row count, duration and a sample of rows.

## Versioning

- **Revisions.** A dashboard is a sequence of immutable revisions in Postgres. Each revision is a full snapshot of pages and items. The live dashboard is a pointer to one revision.
- **Changelog.** Each revision has an entry: who made it (agent run, chat request, or user), which items were added, changed or retired, and the reason for each.
- **Revert.** Reverting an entry creates a new revision that undoes that entry's patches. A revert never deletes history. A reverted agent change is recorded as a signal, so the agent does not make the same change again.
- **Spec schema version.** Every spec carries `spec_version`. A migration function upgrades old specs on read. Old revisions are never rewritten.
- **Registry changes.** When a field an item uses is retired, the item is marked broken, shown with an explanation, and offered to the agent for repair as a suggestion.

## Rendering

- **Stack.** SolidJS 2 components in a Vite single-page app with `@solidjs/router` (A2).
- **Charts.** Apache ECharts core behind one thin wrapper component. It has no Solid dependency, so the nine-day-old Solid 2 ecosystem is not a risk for charts (`.audit/research/solid2-frontend.md`). It covers lines, areas, bars, funnels and heatmaps, and draws a histogram as bars over the buckets that a `distribution` query returns. The wrapper owns theme, number formats, resize and accessibility labels. The dashboard agent never writes an ECharts option. It emits an `ItemSpec`, and the wrapper maps each primitive to an option (`.audit/research/charts.md`).
- **Keyboard access to charts.** ECharts has no keyboard navigation, so the wrapper adds one shared layer for every chart. The chart container takes focus, arrow keys step through points with `dispatchAction`, Enter opens the drill-down, and a visually hidden table holds the same data for screen readers.
- **Tables and log lists.** Plain components over `virtua` for virtual scrolling, which has a stable Solid 2 release.
- **Edit mode.** Drag and resize use `gridstack`, which is framework-free. View mode is CSS grid.
- **Data loading.** Each item fetches through one client function keyed by the item's query hash, the page filters and the time bucket, with cache reuse subject to the visibility invalidation rules below. Solid 2's built-in async handles loading states. The page limits concurrent queries to six and loads items in viewport order.
- **Caching.** The `query` module caches results by project, query hash, effective filters, time bucket, registry snapshot version, published generation membership, the project's deletion epoch, current privacy restriction revision and the dirty-range revision. Verify that the metadata is current and complete under section 6 before serving any result, including a cache hit; restored or uncertain revisions do not authorize reads. The project is part of the key because two projects can run the same project-wide query. The deletion epoch rises with every entry in the project's deletion journal, so a durably recoverable deletion makes every cached result of that project unreachable at once. A new PII restriction likewise invalidates affected results before any further affected read. A `30d` series with daily buckets is cached at most until the next bucket closes or a known retention boundary, whichever comes first. Dirty ranges, including changes to closed buckets, bypass stale caches; do not publish a result if its visibility or dirty-range revision changed during the read. The response says how old the data is, and the item shows it.
- **Live data.** `log_stream` in live mode and auto-refreshing tiles use one WebSocket per page.
- **Theming.** One token file defines colors for light and dark. Chart palettes are fixed sets tested for color-blind contrast. The agent cannot choose colors.

## What the primitive library does not allow

- No generated HTML, CSS or component code.
- No free-form text that contains computed numbers.
- No query that bypasses the `query` module.
- No primitive outside this list. A new primitive is a product change with its own schema, component, tests and archetypes.
