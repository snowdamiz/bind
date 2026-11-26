# 6. Ingest and storage pipeline

This section covers the path from a log call in customer code to a queryable row: SDKs, the OpenTelemetry endpoint, the gateway, the durable buffer, the loader and its matcher, the ClickHouse schema, multi-tenancy, retention, and re-parsing.

## Design targets

The pipeline is designed for these numbers. Each one is a gate in section 17, measured before public launch. Storage is separate. Section 16 computes how much ingest one pair of data nodes holds at full retention, and storage grows by adding pairs (see "Multi-tenancy" and section 15).

| Target | Value | Basis |
| --- | --- | --- |
| Sustained ingest | 5 TB of raw logs per month, about 7,700 lines per second on average | Assumes 250 bytes per line. |
| Burst | 10 times the average for 10 minutes without rejecting a client | The R2 buffer absorbs it. Loader lag grows, then recovers. |
| Accept latency | P99 under 1 second from request to 200 | Includes the grouped R2 write. |
| Time to queryable | P95 under 30 seconds from accept to a row in ClickHouse | |
| Loader throughput | 50,000 lines per second per core for match plus extract | Decides pure Mesh or the `mesh-logkernel` native package (A6). |
| Durability | No accepted record is lost if any single machine fails | The record is in R2 before the client sees 200. |
| Delivery | At least once at the gateway, once per batch at the loader | A client retries when it did not learn that a write succeeded: a lost acknowledgement, or a PUT that timed out at the gateway after it landed. The loader selects one durable copy per project and batch ID. |

## SDKs

Both SDKs are thin. They capture, batch and send. They do not block the caller, and they do not throw into customer code.

### Shared behavior

- **Batching.** A record enters an in-memory queue. A flush fires at 500 records, 256 KiB compressed, or 5 seconds, whichever comes first. Bodies are gzip-compressed JSON.
- **Retry.** A failed flush retries with exponential backoff and jitter. The SDK honors `Retry-After`. Each batch carries a `batch_id`, the only ID an SDK generates. A gateway node drops a `batch_id` it saw in the last 10 minutes, which saves a write. The loader makes a retry safe by keeping the selected copy for each project and `batch_id`. The seven-day cache saves lookups. The durable owner also covers copies that spend more than seven days waiting to load.
- **Bounded memory.** The queue has a byte limit. When it is full, the SDK drops the oldest debug-level records first and counts the drops. The count is sent with the next batch, so data loss is visible in the product.
- **Setup.** One call starts the SDK: `init({ key, service, env, release })` in Node and `Bind.start(key:service:env:release:)` in Swift. `service`, `env` and `release` have defaults read from the environment and the app bundle.
- **Identity.** Every batch carries the ingest key in an `Authorization: Bearer` header, plus `service`, `env`, and `release`. OpenTelemetry exporters send the same header.
- **Edge mode.** When the project enables it, the SDK loads the signed parser bundle and parses and redacts locally (section 5).
- **Size.** The 1 MiB request cap in today's Mesh HTTP server is the reason for the 256 KiB compressed limit. The limit rises when the Mesh fix for a configurable body cap lands.

### Node SDK (`@bind/node`)

| Capture route | What the SDK receives | Template known | Call site known |
| --- | --- | --- | --- |
| `log.info\`order ${id} paid ${cents}\`` (tagged template) | Literal parts and typed values, separately | Yes | Yes, captured once per call site |
| `log.info("order.paid", { orderId, cents })` | Event name and an object | Yes | Yes |
| Patched `console.*` | The argument list. A format string and its arguments stay separate. A pre-built template literal arrives as one string. | Sometimes | Sampled |
| pino transport, winston transport | The log object: message, merged fields, bindings | Message only | No |

Call-site capture reads a stack trace. That is too slow to do on every call, so the SDK does it for the first few records of each distinct shape and caches the result by shape key. Stack positions map to TypeScript source through Node's source-map support when source maps are deployed. When they are not, the record ships without a call site and the service finds it by static alignment (section 4).

The SDK supports Node 20 and later, Bun and Deno. Browser capture is not in the launch scope.

### Swift SDK (`Bind` package)

The package is Swift source only, so the same code builds for iOS, macOS and Linux servers (D1a).

| Capture route | What the SDK receives | Template known | Call site known |
| --- | --- | --- | --- |
| `Bind.log.info("order \(id) paid \(cents)")` with the SDK's own interpolation type | Literal parts and typed values, plus `#fileID`, `#line`, `#function` | Yes | Yes, at no run-time cost |
| swift-log `LogHandler` backend | A finished string, metadata, and `file`, `function`, `line` through `LogEvent` | No | Yes, unless a wrapper hides it |
| `OSLogStore` poller, Apple platforms only | `formatString` and typed components for the app's own `os.Logger` entries | Yes | No |
| `#log("...")` macro, optional | Everything in the first row, plus the source text of each interpolated expression | Yes | Yes |

Device-specific behavior:

- **Offline queue.** Batches persist to a size-capped directory in the app's caches folder. They upload when the network returns.
- **Lifecycle.** The SDK flushes when the app moves to the background and uses a background `URLSession` upload for the final batch.
- **Budgets.** Uploads pause in Low Power Mode and on constrained networks unless the developer overrides it. A daily byte cap per device is configurable.
- **Privacy.** The package ships its own `PrivacyInfo.xcprivacy`. It collects no device identifier by default. The developer supplies a user ID if they want one.
- **Keys.** Device apps use a public write-only ingest key, as every comparable vendor does (`.audit/research/swift.md`). Section 14 covers abuse controls.
- **`OSLogStore` limits.** The poller is opt-in. It re-reads all entries on each poll for the current-process scope, low levels may not persist, and redacted arguments arrive as placeholders. The SDK polls on a slow timer and deduplicates by entry date and position.

## OpenTelemetry endpoint

- **OTLP over HTTP.** `POST https://ingest.<domain>/otlp/v1/logs` accepts binary protobuf and JSON, with gzip. The `mesh-codec` native package decodes protobuf.
- **OTLP over gRPC.** Envoy bridges the `LogsService/Export` call to the same HTTP handler, because Mesh has no HTTP/2.
- **Responses.** Full success returns 200. A batch with some rejected records returns 200 with `partial_success`, and the client must not retry it. Overload returns 429 or 503 with `Retry-After`. Only 429, 502, 503 and 504 are retryable (`.audit/research/platform-facts.md`).
- **Mapping.** The log body becomes `RawRecord.body`, as a string or an object. Resource attributes supply `service` (`service.name`), `release` (`service.version`) and `env` (`deployment.environment.name`). `code.file.path` and `code.line.number` supply the call site when present. Everything else lands in `attrs`.

## RawRecord

The gateway turns every input into this shape. Segments store it as one JSON object per line.

| Field | Type | Notes |
| --- | --- | --- |
| `project_id`, `env`, `service`, `release` | Identity | `project_id` comes from the ingest key, never from the payload. |
| `ts`, `observed_ts` | Nanoseconds | Event time and receive time. |
| `severity` | 0 to 24 | OTel severity numbers. |
| `body` | String or JSON value | The unstructured payload. |
| `tpl` | `{strings, args}` or absent | Present when an SDK captured the template. |
| `callsite` | `{file, line, column, function}` or absent | |
| `attrs` | Map of string to string | Transport attributes. |
| `trace_id`, `span_id` | Optional | |
| `edge` | `{template, parser_version, fields}` or absent | Present when the SDK parsed the record in edge mode. |

## Gateway

The gateway does the least work that makes a batch safe.

1. **Authenticate.** Hash the ingest key and look it up in an in-memory copy of the key table, refreshed from Postgres every 5 seconds. If Postgres is unreachable, the gateway keeps using its copy for up to 15 minutes, then answers 503. A revoked key therefore stops working within 5 seconds normally and within 15 minutes in the worst case.
2. **Limit.** Apply the project's token bucket for bytes per second and its daily quota. Over the limit, answer 429 with `Retry-After`.
3. **Decode.** Decompress and decode into `RawRecord` values. Reject a record over 64 KiB and count it.
4. **Scrub.** Run the pre-durable scrubber over every customer-controlled value in the record: bodies, the string leaves of an object body, `tpl.args`, `attrs` values, and `edge.fields` values. It masks secrets and the PII patterns the project enabled (section 14). An edge-parsed record must name a template and a parser version that exist for the key's project and service, or the gateway rejects it. Nothing unscrubbed is written to durable storage.
5. **Group and write.** Append the batch to the open group for its shard. Each gateway keeps one active stream per shard. Register it in Postgres through `lib/loadmeta` before the first PUT. Registration returns its initial flush-time floor. Use a unique `boot_id` for each stream incarnation and write compressed NDJSON to `segments/<shard>/<gateway_id>/<boot_id>/<n>.slot`. Start at 1 and zero-pad the stream-local number to 19 digits. Sign each PUT with `If-None-Match: *`. Advance the cursor only after confirming the current logical append. A group flushes at 500 ms, at 8 MB, or when the node holds 350 waiting requests across all shards, whichever comes first.
6. **Acknowledge.** Answer 200 after confirming that the gateway's append committed. Retry a failed or timed-out PUT once with the same slot, write ID, and bytes. On 412, read the exact key and confirm the data kind, write ID, declared SHA-256, and computed SHA-256 of the returned bytes. If confirmation fails after retry, answer 503, abandon the stream, and register a new one for later appends. A timed-out PUT on the old stream can still win its slot before closure.
7. **Count.** Add the batch's billable bytes to an in-memory counter per project. The gateway uses that counter, plus usage totals it reads from Postgres, to enforce quotas. It is not the bill. The gateway also counts rejected requests per project by reason: unknown key, rate limit, quota, and oversize. Each segment ends with a trailer record that holds the flush time, the record count, the `batch_id` of every batch in it, and these accept and reject counts. The gateway uses the trailer to report usage counts.
8. **Heartbeat.** A stream with nothing to write for 30 seconds writes an empty segment that holds only a trailer. On a clean stop, the gateway writes a final segment marked `closed`. Heartbeats let the loader tell a quiet shard from a dead gateway.

Backpressure is explicit at each step. The Mesh server queues up to 512 connections, then answers 503 with `Retry-After`. Envoy caps concurrent requests per gateway node at 400, below that queue size, so overload is rejected at the proxy with a proper response. A held request is one that waits for its group to flush or for the PUT to finish. The number of held requests is the request rate times the hold time. At a hold of 0.3 seconds, one node carries about 1,300 requests per second under the cap. The node-wide budget of 350 held requests forces a flush before the cap is reached. The gateway gate in section 17 measures the real rate, and the node count follows from it.

Quotas enforced this way are approximate. Each node counts on its own and reads shared totals a few seconds late, so several nodes can each accept a little past a limit. Section 13 states the tolerance and never bills usage above a hard cap.

Any gateway node can be killed and replaced. Postgres preserves its stream registration. The loader resolves the last attempted append through the stream-end protocol below.

## Why R2 is the buffer and not Kafka

- ClickHouse's own guidance is to avoid Kafka unless replay is required (`.audit/research/storage.md`). This design gets replay from R2 without running a broker.
- One R2 write per group costs about $4.50 per million writes at list price. A stream that flushes twice per second makes about 5.2 million writes per month, and a gateway node has one stream per shard. The loader's listings are Class A operations too. Section 16 prices both.
- A segment is a plain compressed text file. An operator or an agent can read one with standard tools.
- The Mesh file API cannot yet append large files (`File.write_bytes` reaches only the first 16 MiB), so a local-disk write-ahead log would depend on new runtime work. An HTTP PUT uses parts of Mesh that exist today.

The cost is latency. A client waits up to 500 ms plus one R2 round trip for its acknowledgement. Log SDKs flush in the background, so callers do not feel it.

## Loader

One loader instance owns one shard. A shard is a fixed set of projects, chosen by `hash(project_id) mod shard_count`. The gateway writes each shard's records to that shard's streams, so a loader reads only its own data. This layout is rule 7 in section 2: one writer per project, no shared matcher state.

### Executable protocol model

Three independent review rounds found cases where a crash, pause, or retry could leave a record missing, doubled, or wrongly counted. The first loader task in section 21 checks the protocol's invariants after every step in named and randomized simulations. Real-loader CI replay and store-specific qualification are separate work. [Loader protocol evaluation](../../evals/loader-protocol/README.md)

The invariants:

1. After load or recovery drains, each acknowledged record has exactly one row in `logs`. A record has zero rows if deletion, retention, quarantine, or another stated drop rule applies. Retries of one batch represent the same records.
2. Every record has at most one visible row in `events`.
3. Every loaded batch is billed exactly once, and no skipped batch is billed.
4. The watermark never passes an unloaded segment and never moves back.
5. After the dirty ranges are drained, each rollup equals the same query on its base table.
6. A deleted record never becomes visible again.

### The loader is the only sequencer

Several gateway nodes write streams for one shard, and no gateway can see another's. The loader therefore creates the one order that everything else relies on.

- **Discovery.** The loader polls Postgres every 10 seconds for its shard's registered, unretired streams using `open_streams` in `lib/loadmeta`. For each registered prefix it lists slots after the last claimed position every second and claims consecutive data slots. The MinIO gate observed successful PUTs in the first listing. Live R2 listing and closure qualification remain open. [Object-store gate](../../evals/gates/objectstore/README.md) · [Stream-fence gate](../../evals/gates/stream-fence/README.md)
- **Claim.** The loader claims segments in the order it discovers them and gives each one the next value of an ordinal that comes from one Postgres sequence shared by all shards. From then on the ordinal is the segment's identity. A slow PUT from one gateway simply gets a later ordinal. Order across streams carries no meaning, because every record has its own timestamp.
- **`rec_seq`.** A record's sequence number is its segment's ordinal in the high 40 bits and its index in the segment in the low 24 bits. It is unique across the whole service, so a project keeps unique record identities when it moves to another shard, and it rises steadily within a shard.
- **Stream end.** A loaded `closed` trailer supports clean retirement in Postgres. Four missed heartbeats trigger a closure check. The loader attempts a zero-byte close sentinel at the next slot after the last durably loaded data slot. Its signed `If-None-Match: *` PUT competes atomically with data and retries on that same key. If data wins, settle it and try the following slot. If the sentinel wins, list with `max-keys=1` and `start-after` set to the last loaded key, using slot 0 for an empty stream. Require exactly the sentinel key and `IsTruncated=false`. An empty listing leaves closure pending. Keep the stream in the watermark calculation until the `retire_stream` transaction commits. Terminal retirement passes the last loaded data position and an evidence reference to `lib/loadmeta`. The MinIO gate exercises the object-store race. Service wiring must enforce cursor serialization and submit the evidence to Postgres.
- **Watermark.** Registration and loader updates serialize on the same Postgres shard row. Registration sets the initial floor to the greater of the database clock in Unix nanoseconds and the shard's published watermark. Every trailer uses a timestamp at or above that floor and the previous trailer's timestamp. The shard publishes the minimum floor across unretired streams, using each stream's latest loaded flush time or its initial floor before the first load. The watermark is exclusive. An unresolved segment may share its timestamp. When the last stream ends, retain the last watermark. Heartbeats advance the bound on a quiet shard. Alert evaluation, billing close, and the canary read it (sections 12 and 13).

### Load units

The loader works in load units. A load unit is a run of claimed segments, in ordinal order, that holds up to 100,000 records or whatever arrived in 2 seconds. One insert per small segment would create too many small parts in ClickHouse, so the loader never inserts a lone small segment when more are waiting.

For each load unit, in order:

1. **Claim.** In one Postgres transaction, assign ordinals to the unit's segments, insert the unit row keyed by shard and first ordinal with `ON CONFLICT DO NOTHING`, and pin the registry snapshot and load policy, including the retention used for timestamp drops. The transaction is conditional on the loader's lease epoch. Work on the first unsettled unit of each shard before claiming the next one.
2. **Read and deduplicate batches.** Read and decompress the segments. For each batch, in ordinal order, insert its project and `batch_id` into `batches_seen` in Postgres with `ON CONFLICT DO NOTHING`, together with the segment ordinal and the batch's position in that segment. A copy of a batch is loaded only if the stored row names that exact copy. Any other copy is skipped whole and is not billed, whether it sits in an earlier unit or in the same one. A replay reads the same owner and makes the same choice. Keep the selected `(project_id, batch_id, ordinal, batch position)` as a durable key for the project's lifetime. A seven-day hot index may expire, but a cache miss must consult the durable owner. This covers both a replay of an unfinished unit and a retry already in R2 when the hot entry expires. Size the durable owner index before rollout. Route each remaining record to its project's in-process actor.
3. **Drop out-of-window records.** Drop a record whose `ts` is older than the smaller of the project's `logs` retention and 90 days, or more than 24 hours ahead, both measured against its segment's flush time and not against the clock. The 90-day limit holds even for a project that bought longer retention, because one insert may touch at most 100 partitions by default and `logs` has one partition per day. Count the drops. Late device logs would otherwise spread one insert across more partitions than ClickHouse allows.
4. **Parse.** Match (see the next heading), run the parser specs of the pinned snapshot, and apply field redaction. For an edge-parsed record, validate the field types and apply the current PII transforms to its fields.
5. **Insert.** Cut chunks every 50,000 original record positions, including positions skipped by batch selection or the drop rules. Persist the expected identities for each chunk, table, and partition before submitting any part. Use a distinct token per unit, chunk, table, and partition. Include the target's restore incarnation and the identities being written when repairing a part.
6. **Mark.** Once every expected partition of a chunk and table is present, record its completion mark in Postgres, conditional on the lease epoch.
7. **Finish.** In one Postgres transaction, conditional on the lease epoch, mark the unit's segments `done`, write each segment's billable bytes per project to `usage_ledger`, keyed by segment and project, store the gateway's counts from the trailers, and advance the watermark. The first finish charges records that passed the drop rules and the deletion journal. Recovery preserves that charge, even if a later deletion hides a record. The ledger is the billing meter, and a replayed segment cannot bill twice (section 13).

### Why a replay is safe

- **A unit is fully recorded before any insert.** Its ordinals, snapshot and load policy are pinned. The prepared manifest records deterministic drops and the expected membership of each part. Persist the payload or the frozen inputs needed to reproduce it. A replay uses the same output, identities, and chunk boundaries.
- **The lease fences Postgres and the insert path fences admission.** Lease ownership changes raise the epoch. Every loader write to Postgres checks the epoch. The insert path must also reject an old epoch at admission, including a request prepared before a pause. Before each insert, the loader checks that it confirmed the lease less than 30 seconds ago. The systemd watchdog kills a loader after 60 seconds without confirmation. The insert path also fences a request resumed after those checks.
- **Takeover drains admitted writes.** A successor waits until all previously admitted requests for its shard have committed or reached a terminal outcome where they can never commit. A lost response leaves the request unresolved. Run recovery probes after that barrier, with reads that see the predecessor's commits. Serialize the probe and admission for each part. On an uncertain result, resolve the outstanding request and probe again before retrying.
- **ClickHouse writer fence remains open.** The local insert-replay gate verifies same-token deduplication on one replica. Live recovery still requires proof of stale-epoch rejection at insert admission, predecessor drain after a lost response, and recovery reads that see every settled write despite replica lag and token eviction. [ClickHouse insert gate](../gates/clickhouse-insert.md)
- **Recovery checks exact partition membership.** A crash can leave some partitions written and others missing. For each unmarked chunk and table, compare each partition's `rec_seq` membership with the manifest on the authoritative write target. Repair only the missing identities after the writer fence. Treat extra or duplicated identities as a repair error. A surviving row alone cannot show that a whole part is present. Keep physical removals from changing membership during recovery, or account for those removals explicitly in the manifest check. The eight-day ClickHouse token window is a second guard. Safety still holds when a token expires or is evicted.
- **A daily job looks for duplicates.** A `rec_seq` may appear at most once in `logs`, and at most once per generation in `events`. A daily job scans the `rec_seq` ranges of the last 8 days for a value that appears more often, removes the extra copies, and marks the affected rollup ranges dirty. It does not compare row counts, because deletions, retention and backfills change counts on purpose.
- **A segment outlives its load.** The janitor can retire a payload 7 days after its unit is `done`. Replace the data in place with a zero-byte retirement marker using `If-Match` against the data ETag. Keep the slot key occupied so delayed conditional PUTs still lose. Preserve close sentinels and retirement markers indefinitely unless a separate gate proves outstanding requests have drained. Exclude stream slots from lifecycle expiration and bulk deletion. Preserve unloaded and quarantined payloads and pause the janitor while a restore needs its replay range. An alert fires when the oldest unclaimed segment is 10 minutes old and pages at 1 hour.

The storage spike also measures the alternative to load units, asynchronous inserts with `async_insert=1, wait_for_async_insert=1`, and keeps whichever gives fewer parts at low volume.

Failure handling:

- **Crash mid-unit.** The next holder of the lease replays the load unit. Completed chunks are skipped by their marks, and the per-partition recovery check covers the rest.
- **A bad record.** A record that fails to decode or to insert is a deterministic error. The loader writes that record to a quarantine object, counts it, raises an alert, and loads every other record of the segment. A quarantined record is not billed.
- **An unreadable segment.** An object that cannot be decompressed at all is quarantined whole, since none of its records can be read. The janitor never deletes a quarantined object. An operator resolves it.
- **Repeated crashes.** A crash is not a parse error and never quarantines anything by itself. After three crashes on one unit, the loader loads that unit's segments one at a time, and then record by record, until it isolates the record that kills it.
- **ClickHouse unavailable or too many parts.** The loader backs off. Segments queue in R2. The lag metric rises and pages the operator past 5 minutes.
- **Scaling.** Raising `shard_count` is a planned operation. Gateways open new streams under the new mapping at a stated time, and the old streams end. Each project's matcher state rebuilds from the registry on its new loader.

## The matcher

The matcher answers one question per record. Which template is this?

### Resolution order

1. **Edge-parsed.** The record names its template. Validate and accept.
2. **SDK template hash.** Look up the hash of `tpl.strings`. A miss registers a new `sdk_template` shape at once. The literal parts are already known, so no mining is needed.
3. **Call-site key.** Look up `callsite` plus `release`. A hit narrows the candidates to the templates of that call site. Section 4 defines how a reported file path maps to a repo path.
4. **Object shape.** For an object body, look up the sorted key-path signature.
5. **Prefix tree.** For a string body, walk the tree.
6. **Miner.** No match. Cluster the record with other unknown records.

### Prefix tree

The tree follows the parsing cache described in the LILAC paper, which is the best-documented deterministic matcher for this job (`.audit/research/prior-art-and-benchmarks.md`).

- A body is split into tokens on whitespace and a fixed set of delimiters.
- Each tree edge is a literal token or a typed wildcard. The wildcard types are the hole classes from section 5.
- Lookup prefers a literal edge, then the narrowest wildcard class that accepts the token, then `until`, which may consume a bounded run of tokens.
- When two templates match, the one with more literal tokens wins.
- The walk binds each hole to its text, so extraction needs no second pass.

The tree is built from the registry's templates. Most of those come from call-site skeletons, which exist before any log arrives.

### Miner

The miner handles only records that nothing else matched.

- It is a from-scratch implementation of Drain from the paper. Drain3 is dormant, and reusing it is not needed (`.audit/research/prior-art-and-benchmarks.md`).
- Before clustering, it masks tokens that a hole class recognizes: numbers, UUIDs, hex strings, IP addresses and timestamps. Masking removes most of Drain's known weakness with variable first tokens.
- Each cluster keeps a count, a first-seen time and up to 20 samples.
- A cluster becomes a new-shape job when it reaches 5 records, or when it holds at least 2 records and its first is 60 seconds old. A one-off line therefore does not cost a model call until it repeats. A cluster that never repeats is reviewed in a daily batch.
- Section 17 compares Drain against Brain on the project's own benchmark. Brain scores higher on rare shapes in published results, so the miner sits behind an interface that allows the swap.

The loader counts every record by resolution route and by whether its template had a published spec when the record was loaded. `records_total`, `records_with_spec`, `records_by_route` and `llm_calls_total` per project give the share of lines handled by code and the model call rate (section 17).

## ClickHouse schema

The schema below is a design sketch. Exact index syntax and codec choices are fixed in the first-two-weeks storage spike (section 21) on the pinned ClickHouse version, 26.2 or later.

### `logs`

```sql
CREATE TABLE logs
(
    project_id      UInt32,
    env             LowCardinality(String),
    service         LowCardinality(String),
    release         LowCardinality(String),
    ts              DateTime64(9, 'UTC') CODEC(Delta, ZSTD(1)),
    ingest_ts       DateTime64(3, 'UTC') CODEC(Delta, ZSTD(1)),
    severity        UInt8,
    template_id     UInt64,
    event_id        UInt64,
    parser_version  UInt32,
    body            String CODEC(ZSTD(3)),
    args            String CODEC(ZSTD(3)),
    src             UInt8,
    attrs           Map(LowCardinality(String), String) CODEC(ZSTD(1)),
    callsite_id     UInt64,
    trace_id        String,
    span_id         String,
    rec_seq         UInt64 CODEC(Delta, ZSTD(1)),
    retention_days  UInt16
    -- plus a text index on body and a set index on template_id
)
ENGINE = ReplicatedMergeTree
PARTITION BY toDate(ts)
ORDER BY (project_id, env, service, ts)
TTL toDateTime(ts) + toIntervalDay(retention_days);
```

- The table serves the log viewer, live tail, search, and re-parsing.
- `body` holds the scrubbed text. A structured body is stored as its JSON text.
- Full-text search uses the `text` index, which is generally available from ClickHouse 26.2 and replaces the bloom-filter indexes (`.audit/research/storage.md`).
- `template_id` is 0 for a record no template matched. Provisional clusters get real IDs.
- `callsite_id` holds the `site_id` of section 4, or 0 when the record's call site is unknown.
- `ingest_ts` is the time the gateway accepted the record.
- `args` holds the SDK-captured arguments as a JSON array when the record carried `tpl`, and is empty otherwise. `body` then holds the rendered message for search. Without `args`, a spec of kind `args` could not be run again over history.
- `src` says what a re-parse can read: 0 for a body, 1 for SDK arguments, 2 for a record that an SDK parsed in strict edge mode and sent without a body. A record with `src` 2 cannot be re-parsed, by the customer's own choice, and the web app says so when a spec changes.
- `rec_seq` is the loader's ordinal for the segment in the high bits and the record's index in the segment in the low bits (see "The loader is the only sequencer"). A replay assigns the same value. It is unique across the service, it links an `events` row to its `logs` row, and it compresses to about a byte per row because it rises steadily. Backfills and disaster recovery cut by it (section 15).
- No table stores a random record ID. A random 128-bit ID does not compress. The cost model in section 16 found that its 16 bytes would be most of an `events` row and two thirds as large as the 25 bytes of compressed text in a `logs` row. A record's identity is its `rec_seq`. Tests that must find one record again put a marker in `attrs`.

### `events`

```sql
CREATE TABLE events
(
    project_id      UInt32,
    event_id        UInt64,
    template_id     UInt64,
    parser_version  UInt32,
    ts              DateTime64(3, 'UTC') CODEC(Delta, ZSTD(1)),
    ingest_ts       DateTime64(3, 'UTC') CODEC(Delta, ZSTD(1)),
    env             LowCardinality(String),
    service         LowCardinality(String),
    release         LowCardinality(String),
    severity        UInt8,
    actor           String,
    account         String,
    s01 String, /* ... */ s24 String,
    i01 Nullable(Int64), /* ... */ i12 Nullable(Int64),
    f01 Nullable(Float64), /* ... */ f12 Nullable(Float64),
    b01 Nullable(Bool), /* ... */ b04 Nullable(Bool),
    t01 Nullable(DateTime64(3, 'UTC')), /* ... */ t04 Nullable(DateTime64(3, 'UTC')),
    extra           Map(LowCardinality(String), String),
    rec_seq         UInt64 CODEC(Delta, ZSTD(1)),
    gen             UInt32,
    edge            UInt8,
    retention_days  UInt16
)
ENGINE = ReplicatedMergeTree
PARTITION BY toMonday(ts)
ORDER BY (project_id, event_id, ts)
TTL toDateTime(ts) + INTERVAL 60 DAY TO VOLUME 'cold',
    toDateTime(ts) + toIntervalDay(retention_days) DELETE
SETTINGS storage_policy = 'hot_cold';
```

`edge` is 1 for a row that an SDK parsed in edge mode. `gen` is the generation that wrote the row. The loader writes generation 0. Each backfill or re-parse job writes under its own generation, which stays hidden until the job finishes (see "Backfill and re-parsing").

Why slot columns:

- **A shared table cannot use named columns.** Field names differ per project.
- **The JSON type does not fit a shared table.** Its default limit is 1,024 dynamic paths per table, and paths past the limit fall into slower shared storage (`.audit/research/storage.md`). Thousands of projects exceed that at once.
- **A single map column is slow.** Reading one key loads the whole map.
- **Slots are real typed columns.** Rows are sorted by `event_id`, so each slot holds one field's values in long runs. ClickHouse's own experiment got about twice the compression from typed, template-ordered storage compared with a map of variables.

The `query` module is the only code that knows slot names. It translates field IDs to slots when it compiles a query.

`actor` and `account` hold the primary user-like and account-like entity IDs. A projection ordered by `(project_id, actor, ts)` is added when per-user drill-down latency needs it. That is measured, not assumed. Lightweight deletes are off by default on a table that has a projection, so adding one also means setting `lightweight_mutation_projection_mode` for the deletion jobs (`.audit/research/storage.md`).

### Hot and cold storage

Thirteen months of `events` on replicated NVMe would be the largest cost in the service. Section 16 computes that design at about $0.32 per raw GB ingested before any model or payment cost, which is more than most competitors charge for ingest. Object storage costs a sixth to an eighth as much per GB. The `events` table therefore uses two volumes.

| Volume | Medium | Holds |
| --- | --- | --- |
| `hot` | Local NVMe on the data nodes | `logs` for its whole retention. `events` for the newest 60 days. Rollups for their whole retention. |
| `cold` | An S3-compatible object storage disk with a local read cache of up to 20% of each data node's NVMe | `events` older than 60 days |

- **Why 60 days.** The default item range is 30 days, and a comparison with the previous period reads 60. Both stay on NVMe. A 13-month chart of a count reads rollups, which stay hot. Only a query over field values beyond 60 days reads the cold volume. Such a query runs under the long-range limits, 15 seconds in dashboards and in chat alike, with a notice in the item. Cache closed-bucket results against the registry snapshot, the deletion epoch, and the dirty-range revision. Late arrivals, re-parses, deletions, and repairs can change closed buckets.
- **Weekly partitions.** ClickHouse moves a part only when every row in it has passed the move TTL. `events` is partitioned by week, so a part moves between 60 and 67 days after its rows were written. Monthly partitions would keep rows hot for up to 90 days.
- **Each replica keeps its own copy.** ClickHouse's zero-copy replication is not used, so the cold volume holds two copies.
- **Which object store.** R2 is the first choice, in the `us` jurisdiction, because it charges no egress. ClickHouse documents no R2 compatibility (`.audit/research/us-hosting.md`), so the storage spike tests an `events` table with a cold volume on R2: moves, merges, reads through the cache, a lightweight delete, and a restore. If R2 fails the test, the spike repeats it on OVHcloud object storage, then on Backblaze B2.
- **If no object store passes.** `events` stays on NVMe, and the price list or the 13-month default has to change. Section 16 prices both outcomes. That choice is the founder's.
- **Re-parsing is unaffected.** A re-parse reaches back 30 days, which is inside the hot window.
- **Deletes are batched.** Removing rows from disk rewrites every part that holds one, and a project's rows sit in every weekly partition. A deletion request hides its rows at once with a lightweight delete. One monthly job then removes hidden rows from disk for all requests together (section 14).

### Rollups

| Table | Key | Values | Fed by |
| --- | --- | --- | --- |
| `template_counts_1m` | project, env, service, template, event, severity, minute | count, bytes | Materialized view on `logs` |
| `event_counts_1m` | project, event, env, minute | count, distinct actors (HyperLogLog state) | A worker job that reads visible `events` rows |

Rollups answer volume charts, error-rate tiles, new-shape detection and most alert rules without touching the large tables. `template_counts_1m` is a materialized view, because `logs` is written once per record. It carries the event type, so it also answers event counts within a minute.

`event_counts_1m` is not a materialized view. A materialized view only ever adds, and `events` changes after the fact: a backfill adds a generation, a cutover hides a version, a cleanup deletes rows, a retry writes a chunk twice. A worker job fills `event_counts_1m` from visible rows, for minutes that the watermark passed 3 minutes ago. Every operation that changes history makes the affected ranges dirty in both rollups where applicable. Record dirty intent before a base-table change can be read and keep it dirty until the write settles. Commit visibility changes and their dirty ranges together. Include both the old and new bucket keys when a re-parse changes a key. Recompute dirty buckets from their visible base rows. Publish the refreshed result and clear the dirty marker only if no newer change invalidated the read. Queries read the base table for dirty buckets or wait for the rebuild. Alert rules on distinct actors use a delay of 5 minutes (section 12). Per-item rollups for expensive dashboard tiles are a later optimization, added when a tile's P95 exceeds its budget.

## Multi-tenancy

- **Layout.** Every table is shared, with `project_id` first in the ordering key. ClickHouse documents this as the recommended layout, good for a very large number of tenants (`.audit/research/storage.md`).
- **Identities.** Four ClickHouse users exist, and each process holds only its own. `bind_load` belongs to the loader and can insert into `logs` and `events`, and can run the recovery check on `rec_seq`. `bind_backfill` belongs to the worker's backfill, verification and deletion jobs. It can select from `logs` and `events`, insert into `events`, and run lightweight deletes, under the same row policy as a read user, one project per statement. `bind_chat` and `bind_dash` belong to the `query` module and can only select. `bind_admin` runs migrations and the disaster recovery runbooks, and no service process holds it.
- **Read path.** Only the `query` module reads on behalf of a user, through users whose row policy compares `project_id` with a custom setting. The module sends that setting and `readonly=1` as request parameters on every statement, so the statement text cannot change the project or a limit. Limits are constants in each user's settings profile, and `throw_on_unmatched_row_policies` is on. Section 9 gives the full rules for model-written SQL. The storage spike proves this mechanism on the pinned version before anything depends on it.
- **Noisy neighbors.** Per-query limits on time, rows read and memory apply to every read. Per-project concurrency is capped in the `query` module. Ingest limits are per project at the gateway.
- **Isolation tests.** A standing test tries to read another project's rows through every query entry point and must fail (section 17).
- **Growth by placement.** One pair of ClickHouse replicas is one storage cluster. When a pair fills, the operator adds another pair, and new projects are placed on it. Each project lives on exactly one cluster, recorded in Postgres. The loader and the `query` module connect to that cluster directly, so no distributed table and no rebalancing exist. Moving a project is a copy followed by a pointer change. Section 16 computes how much ingest one pair holds at full retention.

## Retention

- Each row carries `retention_days`, set at insert time from the project's plan. The table TTL uses that column, so one shared table serves every plan.
- Defaults are 30 days for `logs` and 396 days (13 months) for `events` and rollups (D16). `events` rows move to the cold volume after 60 days and stay queryable.
- A plan upgrade applies to new rows at once. Extending rows already stored is a lightweight update of `retention_days`, which is allowed because the column is not part of any key.
- The janitor retains the segment payload for 7 days after its load unit is done, then can replace it with a retirement marker. See [Why a replay is safe](#why-a-replay-is-safe).
- The paid long-retention archive is a nightly export of scrubbed `logs` partitions to Parquet in the `exports` bucket.
- Every deletion request is first a row in a deletion journal in Postgres: the project, what to delete (the whole project, an `actor`, or a field value), and when. The journal outlives restores.
- Committing the journal entry hides matching rows on every read path, including rollup rebuilds. The project's deletion epoch invalidates cached results. Use stable record identity or stable filter data that the read path can apply to logs and every event generation. Preserve that information across parser changes. Physical cleanup uses lightweight deletes by project or by the resolved person or field filter. It also removes matching chat messages and stored results in Postgres (section 9). The monthly job removes hidden rows from disk within 30 days.
- The loader and backfill job read the journal when they prepare work. Keep the query-time journal filter active for writes admitted before a deletion. On restore, apply the current journal before exposing any restored data (section 15).
- A deletion runs twice. The first pass hides rows at once. The second pass removes rows written by work already in flight. For each affected unit and generation, wait for its outstanding writes to reach terminal outcomes before the second pass. Only then is the request complete.

## Backfill and re-parsing

Three jobs change what is in `events`. All three are durable worker jobs that run as `bind_backfill`, chunked by day, and throttled so they yield to live queries.

### Visibility is by generation and by superseded version

A row in `events` carries the template, the parser version that produced it, and a generation. The loader writes generation 0. Pending generations and published replacement memberships in the registry decide what a query sees.

- **Pending generations.** A backfill job writes under a new generation. Its rows are hidden until the job finishes.
- **Superseded versions.** A cutover records the exact `rec_seq` membership replaced by its generation and hides older parses of those identities. Keep rows outside that membership visible, including edge rows, rows whose logs had expired when the generation opened, and other live versions. A newer correction supersedes a previous correction only for identities it replaces.

The `query` module applies both visibility predicates to every query on `events`. The job that fills `event_counts_1m` uses the same predicates. Templates of one event type can stay visible together. Versions that serve different releases can also stay visible together (section 5).

### The frontier between the loader and a backfill

When a spec publishes, the loader starts using it at the next load unit it claims after it has the new snapshot. The registry snapshot version is one counter for the whole registry, and each unit pins one value of it, so the switch is exact. A loader always pins the newest version it has, so it can skip a version. The frontier for version V is therefore the first `rec_seq` of the first unit that pinned a version at or above V, whether or not that unit holds any records. The loader records it at claim time. Heartbeat segments form units at least every 30 seconds, so a quiet shard records a frontier within a minute.

A backfill for a spec published in snapshot version V waits for every unit below V's frontier to settle. It then reads only eligible `logs` rows with a `rec_seq` below that frontier. The loader has parsed every row at or above the frontier with the new spec. No record is written twice, and none is missed, including a late device record, because the frontier follows load order and not event time. A project lives on one shard, so the job waits only for that shard's frontier.

### Two kinds of spec change, and only one is backfilled

- **A first spec or a correction.** The code did not change. The template had no spec, a draft spec, or a spec that was wrong. Every record of the template in range is parsed again, and the old version is superseded.
- **A version that starts at a commit.** The code changed what a hole means, such as cents to dollars, and the new version carries `valid_from_commit` (section 5). Old releases still emit the old meaning. Nothing is backfilled and nothing is superseded. Each record takes the version that fits its release, and both versions stay visible.

### Fill events for a first or corrected spec

1. Open a pending generation. Serialize corrections to the same project and template. Record the eligible input identities at generation start and preserve the source data needed to fill and retry those chunks. Log expiry after that point leaves the selected identities eligible. Apply the deletion journal throughout. Keep the data needed to rebuild a published generation for the lifetime of the backup chain.
2. For each day chunk, insert the parsed rows of that template with `rec_seq` below the frontier, under the new generation. Then record a completion mark for the chunk in Postgres. Before retrying an unmarked chunk, drain any earlier write for it. Delete that chunk's hidden rows, then write the chunk again.
3. Verify the row count against `template_counts_1m`, and field null rates against the version being replaced, if one exists.
4. In one Postgres transaction, remove the generation from the pending list, publish its replacement membership, and mark the affected rollup ranges dirty.
5. A later job can remove superseded rows after the write fence and the restore policy make their deletion safe. Keep the published generation manifest through the backup chain.

No partition is swapped, and no in-place mutation sits on the critical path. Partition swaps would rewrite every tenant's data for the affected days, which the research flags as the main hazard of daily partitions.

The range is limited to what `logs` holds when the generation starts, 30 days by default. Older events keep their previous parse. The web app says so when a developer edits a spec.

### Two ways to run the parse

- **In ClickHouse.** The SQL compiler turns the spec into one `INSERT INTO events SELECT ...` statement over the chunk's pinned inputs. A `text` spec becomes an `extractGroups` expression. An `object` spec and an `args` spec read JSON paths from `body` and `args`. The data never leaves ClickHouse.
- **In the worker.** A spec with a `json` hole cannot be compiled, because a fixed regular expression cannot match balanced brackets. For such a spec, the job pages through the pinned inputs, runs the Mesh runtime, and inserts the results under the same generation.

Rows with `src` 2 are skipped, because nothing remains to parse.

### Restore and replay

During the section 15 runbook, fence writes to the old target and wait for outstanding writes to settle. Keep queries, the janitor, and watermark consumers paused on the recovery target. Preserve the published watermark as a floor for reopening. Clear completion marks and rebuild the cut and later units in ordinal order. Retain their ordinals, batch owners, pinned manifests, and original ledger entries. Apply the live deletion journal to the restore and replay before opening reads.

Postgres may also contain a cutover newer than the ClickHouse backup. Rebuild published generations from their manifests and reset marks for pending generations whose partial rows were discarded. Verify that the restored base tables contain all visible rows before reopening. Rebuild affected rollups or keep their ranges dirty so queries use the restored base tables.

A loader bug can write wrong rows. Within 7 days, the operator names the affected projects and a first ordinal. A replay job fences the affected writes, deletes those projects' rows from that `rec_seq` on, and rebuilds them with the corrected parser. Reuse the original `rec_seq` values and selected batch owners. Keep the original ledger entries, apply the deletion journal, and reconcile generations and rollups before exposing the repair.

## Compaction and housekeeping

- ClickHouse merges parts on its own. The loader inserts blocks of 10,000 to 100,000 rows, the range ClickHouse recommends, so part counts stay low.
- A daily job deletes the rows of superseded parser versions and expired provisional clusters. It deletes a registry snapshot only when every load unit that pins it finished more than 45 days ago, which is longer than any backup chain lives, so a disaster replay can always parse a unit as it was first parsed.
- A weekly job checks every project's slot use and reports event types that spilled into `extra`.

## Local development

A single-node ClickHouse container runs the same DDL (A5). Local R2 is MinIO, or a directory behind the same interface. `make dev` starts ClickHouse, Postgres, MinIO, Envoy and the four Mesh processes.
