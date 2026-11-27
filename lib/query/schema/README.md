# Bind Query IR & `ItemSpec` Schemas

Closed JSON Schemas (Draft 2020-12) and conformance tests for the Bind Query IR and dashboard `ItemSpec` contracts defined in [section 7](../../../docs/plan/07-dashboard-primitives.md) (task **T5.1.1**).

## Schemas

| File | `$id` | Purpose |
| --- | --- | --- |
| [`schemas/query-common.schema.json`](./schemas/query-common.schema.json) | `https://schemas.bind.dev/v1/query-common.schema.json` | Shared identifier formats (`evt_`, `fld_`, `tpl_`, `ent_`, `itm_`, `pg_`, `run_`, `alr_`, `thr_`), wire-compatible Int64/UInt64 decimal strings and strict RFC 3339 timestamps, closed source/dimension/aggregation/filter catalogs, measures, and display value formats. |
| [`schemas/query-ir.schema.json`](./schemas/query-ir.schema.json) | `https://schemas.bind.dev/v1/query-ir.schema.json` | Closed declarative Query IR covering all ten query kinds (`scalar`, `series`, `breakdown`, `funnel`, `retention`, `distribution`, `rows`, `logs`, `entities`, `entity_timeline`), plus the five named rollup shorthands (`BuiltinRollupQuery`) in `$defs`. |
| [`schemas/item-spec.schema.json`](./schemas/item-spec.schema.json) | `https://schemas.bind.dev/v1/item-spec.schema.json` | Closed `ItemSpec` covering all thirteen display primitives, primitive-to-`query.kind` pairing (including `bar` 1D and `heatmap` 2D breakdown arity and `alert_list`/`note` query prohibitions), per-primitive closed `config` schemas, drill-down links, 12-column layout, ownership, and provenance. |

## Verification

```bash
npm --prefix lib/query/schema install --ignore-scripts
npm --prefix lib/query/schema test
```

Validate individual JSON documents with the CLI:

```bash
node lib/query/schema/scripts/validate.mjs --schema query-ir \
  lib/query/schema/fixtures/valid/query-section7-series.json \
  lib/query/schema/fixtures/valid/query-01-scalar.json \
  lib/query/schema/fixtures/valid/query-02-series.json \
  lib/query/schema/fixtures/valid/query-03-breakdown.json \
  lib/query/schema/fixtures/valid/query-04-funnel.json \
  lib/query/schema/fixtures/valid/query-05-retention.json \
  lib/query/schema/fixtures/valid/query-06-distribution.json \
  lib/query/schema/fixtures/valid/query-07-rows.json \
  lib/query/schema/fixtures/valid/query-08-logs-ir.json \
  lib/query/schema/fixtures/valid/query-08b-logs-wire.json \
  lib/query/schema/fixtures/valid/query-09-entities.json \
  lib/query/schema/fixtures/valid/query-10-entity-timeline.json

node lib/query/schema/scripts/validate.mjs --schema item-spec \
  lib/query/schema/fixtures/valid/item-section7-timeseries.json
```

## Native dashboard save validation

The save pipeline checks parsed ItemSpecs with Mesh rules generated from these schemas. After editing a schema, regenerate the rules and run the differential gate. The standard schema tests also check that the generated data is current.

```sh
npm --prefix lib/query/schema run generate:native
MESHC=/path/to/pinned/meshc npm --prefix lib/query/schema run test:native
```

The generator rejects unsupported schema keywords, formats, or references. The differential gate compared the compiled Mesh validator and Ajv on 934 cases, including all checked-in valid and invalid ItemSpecs, signed nanosecond bounds, dates and leap seconds, and property and type mutations.

## Scope Boundary: JSON Schema vs Compiler, Registry & Execution Checks

Section 7 defines six validation checks before a spec can be saved. These schemas own **check 1 (Shape)**.

### Enforced by JSON Schema (`lib/query/schema/schemas/`)

- **Closed document shape**: `additionalProperties: false` across all objects; no caller-controlled tenant or project authority (`project_id`, `tenant_id`, `org_id`, `SQL_bind_project`) is permitted anywhere in the Query IR or `ItemSpec`.
- **Closed catalogs**:
  - 10 query kinds: `scalar`, `series`, `breakdown`, `funnel`, `retention`, `distribution`, `rows`, `logs`, `entities`, `entity_timeline`.
  - 11 aggregations: `count`, `count_distinct`, `sum`, `avg`, `min`, `max`, `p50`, `p90`, `p95`, `p99`, `rate`.
  - 9 filter operators: `eq`, `ne`, `in`, `gt`, `gte`, `lt`, `lte`, `contains`, `exists`.
  - 6 built-in `group_by` dimensions: `event`, `template`, `env`, `service`, `release`, `severity`.
  - 4 built-in filter fields: `env`, `service`, `release`, `severity` (plus `template_id` as a UInt64 decimal string exclusively on the resolved logs read wire form).
  - 13 display primitives: `metric_tile`, `timeseries`, `bar`, `funnel`, `retention`, `distribution`, `heatmap`, `table`, `log_stream`, `entity_list`, `entity_timeline`, `alert_list`, `note` (no pie chart).
  - 5 named rollup shorthands (`$defs/BuiltinRollupQuery`): `log_count`, `error_count`, `error_rate`, `event_count`, `active_actors`.
- **Single-document structural coherence**:
  - `count` and `rate` forbid `field`; `count_distinct` requires `field`; numeric aggregations (`sum`, `avg`, `min`, `max`, `p50`, `p90`, `p95`, `p99`) require a `fld_...` `FieldId` on an event source.
  - Formula measures are mutually exclusive with `agg`/`field`/`where` and limited to arithmetic over measure names, constants, `+`, `-`, `*`, `/`, and parentheses (rejecting function calls and SQL syntax).
  - `source: { "scope": "project" }` forbids `FieldId` references in `group_by`, `filters`, `measures[].field`, `measures[].where`, and `sort.by`.
  - `breakdown` requires 1 or 2 unique `group_by` dimensions; `bar` enforces exactly 1 and `heatmap` enforces exactly 2.
  - `logs` aligns with [`services/api/logs_input.mpl`](../../../services/api/logs_input.mpl) and [`lib/query/logs.mpl`](../../logs.mpl): half-open `[from, until)` RFC 3339 instants or signed Int64 nanosecond decimal strings (`from_ns`/`until_ns`), UInt64 decimal `rec_seq`/`template_id`, keyset `page_after` cursors allowed only with resolved nanosecond bounds, max 16 filters, max 16 `in` values, max 256-char text, and `limit` 1..200. Persisted `log_stream` `ItemSpec` items forbid `page_after` cursors and `template_id` filters.
  - Every `ItemSpec` enforces the exact primitive-to-`query.kind` table (`alert_list` and `note` forbid top-level `query`; `note.config.bindings` values must be `scalar` queries) and validates `config` against that primitive's closed schema.

### Owned by Compiler, Registry & Execution (Out of Schema Scope)

- **Cross-references & registry types (check 2)**: existence and non-retirement of `evt_`, `fld_`, `ent_`, `pg_`, and `alr_` IDs in the project's registry; numeric field type compatibility for `sum`/`avg`/`min`/`max`/`p50`–`p99`/`distribution`; shared entity compatibility across `funnel`/`retention` steps; uniqueness of sibling measure names; formula measure references and balanced parenthesis parsing; `table`/`entity_list` column keys matching query output columns; `heatmap` `x`/`y` matching `query.group_by`.
- **Time ordering & span limits (check 3)**: `from < until` / `from_ns < until_ns`, 30-day logs span limit, cursor inside `[from_ns, until_ns)`, UTF-8 byte length <= 256 and HTTP parameter budget <= 6000 bytes, and hot/long-range window routing.
- **Compilation, execution, health & budget (checks 3–6)**: ClickHouse SQL generation, tenant predicate and visibility injection, query limits, empty/flat-line health checks, and page refresh budgets.
