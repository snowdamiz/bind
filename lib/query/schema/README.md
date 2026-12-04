# Query IR and ItemSpec JSON Schemas

Task T5.1.1 implements the declarative shape check in [section 7](../../../docs/plan/07-dashboard-primitives.md). The three schemas use JSON Schema Draft 2020-12. Node and Ajv are development tools only; this package is private and has no runtime dependencies.

| Schema | Purpose |
| --- | --- |
| [query-common](schemas/query-common.schema.json) | Shared IDs, closed source and field catalogs, time and integer encodings, filters, measures and display formats. |
| [query-ir](schemas/query-ir.schema.json) | All ten query kinds and the separate `$defs/BuiltinRollupQuery` shorthand from sections 7 and 12. |
| [item-spec](schemas/item-spec.schema.json) | IR-backed ItemSpec, all thirteen display primitives, primitive/query pairing, closed configuration, layout, links, ownership and provenance. |

## Validate

From this directory:

```sh
npm ci --ignore-scripts --no-audit --no-fund
npm test
npm run validate -- --schema query-ir fixtures/valid/query-section7-series.json
npm run validate -- --schema item-spec fixtures/valid/item-section7-timeseries.json
```

The tests read the actual plan files, validate the series example as written, and validate the ItemSpec by replacing only its literal `{"kind":"series","...":"as in the example above"}` placeholder with that series. They also check the section 12 alert query and named rollup example, all query kinds, all display primitives, the pairing matrix and malformed shapes.

## Contract boundaries

- Registry field IDs follow the [slot allocator's public pattern](../../registry/slots/README.md). Event-backed queries may use field IDs; project-scoped queries cannot use them as dimensions, filter fields, aggregate fields or breakdown sort fields.
- The schemas check the operator/value shape, event versus project source, relative or absolute time encoding, and measure forms. A field's existence, registry type, formula name resolution and arithmetic syntax beyond the shape check are semantic questions.
- The resolved logs read shape preserves the historical canonical decimal-string Int64/UInt64 encodings, cursor and bounds. The stored `log_stream` has neither a pagination cursor nor a physical `template_id` filter. There is no current logs runtime in this checkout; these are schema tests, not evidence of HTTP, WebSocket or Mesh parity. Ordering, span and byte-length budgets remain runtime checks.
- The item schema root accepts the unversioned authored example in section 7; an explicit version must be numeric 1. The schema's `$defs/PersistedItemSpec` requires `spec_version: 1`, as the section 7 versioning rule requires of stored specs. The default annotation does not mutate input. Old-version migration on read, immutable revisions, and saving validation results are later dashboard-storage work.
- The shared ownership vocabulary includes `system` for alert rules (section 12); an ItemSpec admits only `agent` or `user`, matching section 7's rule that only alert rules use `system`. Provenance and ownership fields describe metadata, not authority.
- This schema is for IR-backed items. Sections 7 and 9 separately permit developer-confirmed, saved logical-SQL chat results, but do not specify a JSON representation for that variant. This task does not invent one or admit a raw SQL query form; the logical-SQL and chat-save tasks must establish the further shape and independent validation.
- Shape acceptance is not permission to run or save a query. Registry references, compilation (including trusted project scoping, exact generation visibility, deletion, retention and privacy restrictions), execution, health and the refresh budget remain checks 2–6. The schema does not determine measured cost, result validity, stale-cache eligibility, the origin of an item or whether note text is derived from executed query values.
