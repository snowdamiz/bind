# Query catalog

`Catalog.QueryCatalog.read_query_catalog` takes the organization and project
from the caller's authorization decision. Use it for §7 reference validation
before saving and again before running a saved query. The result preserves
reference order and belongs to the same project as the event visibility and
deletion inputs. The PostgreSQL read uses a repeatable-read snapshot under RLS.

Event and template storage IDs are exact integers. Field and entity IDs retain
their stable registry strings. Project-scoped template references can include
dormant templates. An event-scoped template must belong to a selected event.
A retired template or field is unavailable as a direct reference. A retired
template's published rows still contribute to reads of its event type.

For a field, the catalog checks the parser declaration against the exact
Storage v1 entry for its template and version. The slot can be a numbered
column, an overflow key, or an entity column. A parser that omitted the field
contributes no binding, so the relation returns null for that era. A legacy
specs-only bundle can resolve once a publication supplies exact Storage v1
metadata for the same parser version. Missing or conflicting storage metadata
fails resolution. The mutable registry slot is never used for historical reads.

`relation_fields` adapts numbered and overflow slots to the existing relation
compiler. Save validation for a kind that projects fields should also call
this adapter. Entity kinds use the resolved `actor` or `account` column.
Each selected event must have a non-retired binding for that entity, and
historical eras must agree on what the column represents.

## Verification

```sh
MESHC=.build/toolchain/bin/meshc python3 -B lib/query/catalog/fixtures/verify.py
```

The fixture uses disposable PostgreSQL and ClickHouse instances. It runs the
real publisher and uses the resolved catalog to execute the scoped ClickHouse
relation. It checks two tenants with shared stable IDs, exact bigint handling,
reused slot numbers on different events, absent fields, slot moves, overflow,
retirement, and invalid publication metadata. Set `PG_BINDIR` to run a local
PostgreSQL installation in place of the pinned fixture image.
