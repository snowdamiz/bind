# Live dashboard distributions

The dashboard API resolves the selected numeric field and all filter fields
through the project registry. It runs one bounded ClickHouse query over the
visible records. Dashboard saves use the same compiler and store sample
histograms with their validation evidence.

A distribution reports visible rows, numeric samples, rows without a numeric
value, adaptive buckets, and approximate quantiles in the requested order.
The previous period has its own buckets. A page without a time control keeps
the item's saved time window and comparison.

```sh
MESHC=/path/to/pinned/meshc python3 -B lib/query/kinds/distribution/verify.py
MESHC=/path/to/pinned/meshc python3 -B services/api/dashboard/tests/verify_saves.py
npm --prefix web run test:e2e -- e2e/dashboard-live.spec.ts e2e/primitive-distribution.spec.ts
```

The API gate exercises a 200-bucket request, typed filters across parser eras,
closed query input, invalid field references, empty windows, and immutable
save evidence on PostgreSQL 17.11 and ClickHouse 26.3.72.6.
Chromium and WebKit also rendered both periods from that live API.
