# Manual dashboard editing

Project editors open **Edit dashboard** from a published page or from an
empty dashboard. The editor uses the project's registry events, fields,
and entities. The API authorizes catalog reads and saves separately using
project membership. It excludes field samples from the catalog.

The save request carries the full snapshot and an expected revision as a
decimal string, or null for the first publish. A stale save keeps the
draft and shows the current revision. The editor can load that revision
or explicitly replace it with the draft. Unchanged form settings retain
their saved values, including filters and query settings that the form
does not display.

The [browser checks](../../web/e2e/dashboard-editor.spec.ts) cover page and
item creation, permission denial, stale saves with revisions above
`2^53`, and preservation of existing query and filter settings.

```sh
npm --prefix web run test:e2e -- e2e/dashboard-editor.spec.ts e2e/dashboard-builder.spec.ts
MESHC=/path/to/pinned/meshc python3 -B services/api/dashboard/tests/verify_saves.py
```

The API check runs against disposable PostgreSQL and ClickHouse. The
live browser smoke also built a page in each of Chromium and WebKit,
published two revisions through the API, and reloaded the saved items
with their real query values.
