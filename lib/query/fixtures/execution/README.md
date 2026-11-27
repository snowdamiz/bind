# Scoped query execution and cache

T5.1.3 uses [QueryExecution](../../query_execution.mpl) for compiled dashboard
statements. Start one executor per ClickHouse cluster in each serving
process. Use the cluster's short- and long-range dashboard logins. Their
settings profiles enforce the 500-million-row scan limit, 10,000-result-row
limit, 2 GiB memory limit, and 5- or 15-second server deadline. The executor
sends the authorized project as both the tenant setting and the quota key,
sets readonly mode, and uses a 5-second client deadline for hot reads or
12 seconds for reads that reach past 60 days. It accepts up to 192 KiB of SQL,
6,000 URL-encoded binding bytes, and 8 MiB of response data. Each executor
allows up to six outstanding storage requests per project and 32 in total.

Resolve the project from authorization and provide a fresh `QueryScope` for
each execution. The registry version and deletion epoch must describe the
same visibility and journal inputs used to compile the statement. An epoch
advance makes results from previous epochs unreachable to executions using
the current scope. The caller owns the authoritative read of that scope.
Set `ScopedQuery.from_ns` to the oldest scan bound, including comparison
periods. Pass only trusted compiler output as the `ScopedRelation`.

The cache hashes the compiled SQL and the length-prefixed bindings in name
order. Canonicalize equivalent higher-level filters before compilation when
they would otherwise emit different SQL. For relative windows, use
`query_bucket` and resolve absolute bounds against its UTC bucket start. A
cache hit retains the original query timestamp and reports the elapsed age
in milliseconds. The entry expires at the next aligned boundary. Use
`bucket: None` for reads that require a fresh storage result every time.
Each process keeps up to 64 successful entries of at most 256 KiB each.

## Verification

Run from the Bind checkout with the pinned Mesh compiler and runtime,
Python 3, and Docker Compose.

```sh
MESHC=/path/to/meshc MESH_RT_LIB_PATH=/path/to/libmesh_rt.a \
  python3 -B lib/query/fixtures/execution/verify.py
```

The fixture compiles the Mesh entry point and applies the committed
ClickHouse migrations to a disposable server. It asserts payloads, cache
metadata, and executed SQL counts across repeat, filter, tenant, registry,
epoch, and bucket cases. The deletion case checks that the erased record
is still physically present while the compiled journal predicate hides it.
The transport checks hold six requests open, test a concurrent request for
another project, and force a client deadline. Pass `--transport-only` to run
those checks without a ClickHouse container.

## Observed results

The Mesh compiler and runtime came from Bind's pin
`61f423a8a32eff8ab929df84c10411b17e5ff088` (meshc 0.1.8).

- The final compiled fixture passed against native ClickHouse 26.12.1.691
  with Bind's unmodified schema migrations and read roles. The repeat hit's
  age increased by 66 ms. ClickHouse logged five identity misses, one
  journal read, two bucket reads, one cold read, two failed reads, and one
  10,001-row rejection. The quota keys were 101 and 202. The admin read
  confirmed that the journal-hidden row was still on disk.
- The loopback transport fixture confirmed the six-read project cap and
  slot recovery. The held request timed out in 5,002 ms. Its retry missed
  and populated the cache, and the following call hit.
- An earlier build passed the Mesh payload and freshness assertions on the
  pinned ClickHouse 26.3.72.6 image. Docker Desktop timed out on the final
  pinned-image rerun, including on the Docker API health check. The final
  query-log counts above come from the native server run.
