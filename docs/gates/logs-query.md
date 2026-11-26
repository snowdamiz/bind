# T1.8.4 logs query gate

The standalone gate passed on Linux arm64 ClickHouse 26.3.72.6 with Mesh 0.1.8 at the Bind pin `61f423a8a32eff8ab929df84c10411b17e5ff088`. The fixture applied all five storage migrations from `220aaac639a6465eab7c10b7026df202794aac0c` to a fresh server with embedded Keeper. It ran against the actual replicated `bind.logs` table and its `bind_dash_role` policies.

The gate also passed against the 28 integrated ClickHouse migrations. A dedicated fixture user with `bind_admin_role` seeded the rows so the restrictive policies could remain active during setup. The Mesh queries ran as the separate `bind_dash_role` user.

## Run the gate

From the repository root, with Docker Compose, Python 3, and the pinned Mesh toolchain installed, use this command.

```sh
MESHC=/path/to/meshc \
  STORAGE_REF=220aaac639a6465eab7c10b7026df202794aac0c \
  lib/query/fixtures/clickhouse/run.sh
```

Omit `STORAGE_REF` once the checkout includes the storage fixture and migrations. The runner uses an ephemeral loopback port and removes its Compose resources on exit. [Fixture runner](../../lib/query/fixtures/clickhouse/run.sh)

## Observed results

- The seven Mesh tests passed. Project 101 returned only its four in-range rows. Project 202 and the maximum UInt32 project each returned their own separate row. An unseeded project returned an empty page.
- The cursor preserved nanosecond bounds and tied timestamps with record sequences `18446744073709551615` and `18446744073709551614`. A 201-row result returned 200 rows followed by one row on the next page.
- Bound filters matched a literal containing quotes, a backslash, tabs, a newline, URL delimiters, Unicode, and a NUL byte. ClickHouse accepted the compiled token search with the `idx_body_text` index required. [Mesh tests](../../lib/query/fixtures/clickhouse/mesh/tests/logs.test.mpl)
- ClickHouse recorded `readonly=1` on every successful select from the main fixture login and tracked separate quota keys for each tested tenant. A direct read under project 101 could see only its own rows, even with the compiler's project predicate absent. A direct read explicitly targeting project 202 returned zero rows.
- The read role rejected missing and invalid tenant settings, a missing quota key, settings and role changes, inserts, backups, and reads of an admin-only table. The effective dashboard profile retained the five-second execution limit, the 500-million-row scan limit, the 10,000-row result limit, the 2 GiB memory limit, and the throw-on-overflow modes. [Authorization checks](../../lib/query/fixtures/clickhouse/verify.py)

## Integration boundary

The caller supplies the authorized project ID and an absolute, half-open time range. Reuse the same filters and bounds when passing a cursor to the next page. Pagination uses the storage contract's unique `rec_seq` and reads the rows available at each request.

The gate covers the query package with the standalone and integrated storage migrations. Deployment of the read-role login and service routing remain open.
