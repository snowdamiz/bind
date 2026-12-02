# 15. Reliability and operations

This section sets the service level objectives, then describes how one person and a set of agents keep the service inside them: monitoring, paging, incidents, the server footprint at each launch stage, deploys, database operations, backups, disaster recovery, Mesh-specific operations, cost controls and the status page.

## Service level objectives

Each objective is measured over a rolling 30 days. The numbers are internal targets. No customer contract carries an SLA until a second responder exists.

| Objective | Target | Measured by |
| --- | --- | --- |
| Ingest availability | 99.9% of valid ingest requests get a 200, or a 429 for a project over its limit. That allows 43 minutes of failure per 30 days. | `gateway` response counts on ingest routes, Cloudflare's count of origin errors, and the canary |
| Accept latency | P99 under 1 second and P50 under 400 ms, from request to 200 | `gateway` latency histogram on ingest routes, checked against Cloudflare's origin response time |
| Time to queryable | P95 under 30 seconds and P99 under 120 seconds, from accept to a row in ClickHouse | A loader histogram of insert time minus `observed_ts`, and the canary |
| Dashboard query latency | P50 under 300 ms and P95 under 2 seconds per item query. P95 under 3 seconds for a page's first six items. The hard stop is 5 seconds (section 7). | A `query` module histogram per entry point |
| Chat latency | A complete simple answer at P90 under 14 seconds. A complete multi-step answer at P90 under 45 seconds. These are the targets of section 9. | `api` histograms per thread turn |
| New shape to published parser | P50 under 2 minutes and P95 under 10 minutes, from the first record of a cluster to a published spec, `active` or `provisional` | Registry timestamps, and the hourly canary shape |
| Durability | Target: no eligible accepted record lost on any single-machine failure; not qualified until the metadata and store durability gates pass (section 6) | Replay audits and live primary-loss/failover tests, including missing committed recovery state (section 17) |

Notes on the targets:

- **Ingest depends on two outside systems.** A new batch succeeds only if Cloudflare forwards it, the stream has a qualified durable registration and append authority and the R2 append is confirmed (section 6). An R2 outage is an outage for new batches. The SDK queues absorb a short one. The R2 failure test in section 17 measures how long, and that result decides whether a local spill directory is built.
- **Accept latency and time to queryable** are the design targets of section 6, restated as objectives.
- **Dashboard numbers are starting values.** The storage spike in section 21 confirms them. Section 9 owns the chat targets and the reasoning behind them.
- **The parser objective has a floor.** A cluster becomes a job at 5 records or 60 seconds (section 6). One structured call of 1,500 output tokens takes 9 to 16 seconds at P50 and 11 to 28 seconds at P90 on healthy US endpoints, before reasoning tokens, and the model route served 99.61% of requests over the sampled three days (research: openrouter-deepseek.md). A shape that the call-site index already knows needs no model call and has no delay.
- **Error budget.** When an objective has spent its 30-day budget, feature deploys stop until it recovers. Agents keep working on branches.

## Monitoring the service itself

### A `/metrics` route in every Mesh process

Mesh has no metrics exporter (research: mesh-lang.md), so the project writes one small module.

- Each process serves `GET /metrics` in the Prometheus text format, plus `/healthz` for liveness and `/readyz` for readiness. Each process serves these routes on a second listener bound to its private network address, so they cannot be reached from the internet.
- One `metrics` actor per process owns the counters and histograms. Hot paths add up locally and send one message per batch or per segment, because a mailbox holds 1,024 messages and a full mailbox drops the send (research: mesh-lang.md).
- A durable job attempt is a separate OS process (research: mesh-lang.md), so nothing can scrape it. An attempt writes its model counts to `llm_calls` in Postgres. The `worker` parent exports queue depth, oldest job age and failures from `Jobs.control` with `queue_stats`, and attempt timings from the runner event stream of `Jobs.read_events`.
- The module exports `Http.metrics()`, because a failed streaming callback shows up only there (research: mesh-lang.md).

| Process | Metrics that carry an alert |
| --- | --- |
| `gateway` | Requests by status, accept latency, R2 write failures, scrubber rejects, admission-queue 503s, bytes metered |
| `loader` | Lag per shard in seconds, records by resolution route, segments quarantined, redaction errors, insert failures |
| `api` | Requests by route and status, query latency by entry point, WebSocket connections, chat turn latency, guard blocks |
| `worker` | Queue depth and oldest job age per queue, dead jobs, model calls and cost per purpose, breaker state |

### The metrics store, dashboards and alert routing

Prometheus runs as a single node on the operations host with 30 days of local retention, next to Alertmanager and Grafana. It scrapes every 15 seconds over the private network. ClickHouse exports metrics to Prometheus from its own configuration (https://clickhouse.com/docs/operations/monitoring). Patroni serves `/metrics` (https://patroni.readthedocs.io/en/latest/rest_api.html). A node exporter covers each host.

Grafana holds four boards: ingest, loader and ClickHouse, agents and model cost, and hosts. Alert rules live in the infrastructure repo next to the runbooks they name.

### External checks and the canary

One outside monitoring vendor, hosted on neither OVHcloud nor Cloudflare, provides four things: HTTP checks from US locations every minute, heartbeat monitors, phone-call paging, and the hosted status page. Choosing it and registering the phone number is a founder-only task of size S.

The canary is a systemd timer on the operations host, outside `worker` and `Jobs`, so it still runs when they fail. It sends through the public hostname, so each run crosses Cloudflare, `gateway`, R2, `loader`, ClickHouse, `api` and the `query` module.

1. Every minute it posts one record with a fresh nonce to a canary project. The record matches a known template.
2. It polls an `api` route that looks the nonce up in `logs`. It records accept latency and time to queryable.
3. On success it pings a heartbeat at the vendor. Three missed heartbeats page the founder. A silent canary is covered, because the vendor pages when the heartbeat stops.
4. Once an hour it sends 5 records of a random new shape. It asserts that a spec is published within 10 minutes. This measures the parser objective and costs about 24 model calls per day.

Alertmanager sends a constant watchdog alert to a second heartbeat, so a dead Alertmanager also pages.

### Dogfooding

Every Mesh process writes JSON lines to stdout, and journald keeps 7 days on the host. A small Mesh module also batches the same lines as OTLP JSON to the public ingest endpoint, into an internal project. Mesh is not a language the call-site index supports, so these logs exercise the OpenTelemetry route, the miner and inference from samples.

Two rules keep the loop safe. The internal project is never the primary monitor, because Prometheus and the outside vendor do not depend on Bind. The `loader` logs per segment and never per record, and the internal project has a hard ingest quota, so the service cannot amplify its own logs.

## Paging and on-call for one person

One person cannot answer every page within minutes. The design accepts that. The accept path can keep running on already registered streams while its key cache and qualified registration and append-authority evidence remain valid, without ClickHouse or the model route. Opening a new stream requires durable registration (section 6). Automatic recovery is the target for qualified single failures; uncertain recovery state stays frozen. Agents run the first response.

| Pages the founder | Waits for working hours |
| --- | --- |
| Canary heartbeat missed three times | One ClickHouse replica down |
| Ingest 5xx above 5% for 5 minutes | One host down with its processes moved |
| Loader lag above 5 minutes (section 6) | Model route degraded, queue growing |
| R2 write failures above 10% for 5 minutes | Disk between 60% and 75% |
| Both ClickHouse replicas down, or no Postgres leader for 2 minutes | A segment quarantined |
| Any disk above 85% | A Keeper or etcd follower down |
| Tenant isolation test failed, or a planted secret seen in a model request | Dead jobs in any queue |
| OpenRouter answers 402 or 404 | Cost anomaly below the breaker threshold |
| A unit in a crash loop after automatic rollback | A backup failed once |
| A backup failed twice in a row | A certificate expires within 14 days |

The founder acknowledges a page within 15 minutes when awake and within 60 minutes at night, as a best effort. The trigger for a second responder is the first contract that asks for an SLA.

### Agent-run runbooks with narrow permissions

An operations agent receives each alert with its runbook. It logs in as the `ops-agent` user with a short-lived SSH certificate and a forced command, `bind-runbook <name> --alert <id>`. It gets no shell. Every run needs a firing alert ID, writes an audit record, and counts against a limit of 6 runs per hour.

| Tier | Who acts | Actions |
| --- | --- | --- |
| 0 | No one. The system acts. | systemd restart, Cloudflare load balancer ejection of an unhealthy host, Patroni failover, loader lease takeover, deploy rollback |
| 1 | The agent alone | Restart a unit. Roll back to the previous release. Patroni switchover. Pause or resume a loader shard. Quarantine a segment. Open a model circuit breaker. Pause backfills. Pause the segment janitor. Post a templated status update. |
| 2 | The agent, after the founder approves on the phone | Restore from a backup. Any delete. Secret rotation. A DNS or Cloudflare rule change. A `shard_count` change. Closing a breaker or kill switch that guards cost or privacy. |
| Never | No runbook exists | Read customer rows. Change a redaction rule, the model allow list, or auth configuration. Deploy an unreviewed build. |

The agent reads alert payloads, metrics and runbook output. Its ClickHouse and Postgres roles reach system tables only.

## Incident handling and postmortems

| Severity | Meaning | Examples |
| --- | --- | --- |
| SEV1 | Data loss, cross-tenant exposure, or ingest down for 5 minutes | A failed isolation test in production. R2 writes failing. |
| SEV2 | Degraded for customers | Loader lag, queries or chat down, parsers delayed past the objective |
| SEV3 | Redundancy lost, no customer effect | One replica down |

1. **Declare.** The first responder, agent or founder, opens an incident record. A SEV1 or SEV2 posts to the status page within 5 minutes from a template.
2. **Mitigate first.** The runbook restores service before anyone looks for the cause.
3. **Resolve and notify.** The status page closes the incident. Owners of affected organizations get an email that states the effect on their projects, with record counts taken from the metrics.
4. **Write the postmortem** within 5 business days for SEV1 and SEV2. An agent drafts the timeline from the audit log and the alert history. The founder writes the cause, which is the first place the system went wrong.
5. **Encode each action.** Every action item lands as a test, an alert, a lint rule or a runbook change. A written reminder is not an action item.

A confirmed exposure of customer data is a security incident. The founder notifies affected customers within the period the data processing agreement sets. That notice is a founder-only task.

## The infrastructure footprint in three stages

All servers are OVHcloud US Rise models. A Rise-1 has 6 cores, 32 GB and 2 x 512 GB NVMe for $70 per month. A Rise-5 has 24 cores, 128 GB and, with the disk option, 2 x 1.92 TB NVMe for $247 per month. Traffic is unmetered and the vRack private network is free at 1 Gbps (research: us-hosting.md).

| Role | Design partners | Private beta | Public launch |
| --- | --- | --- | --- |
| ClickHouse replicas, Rise-5 | 2 | 2 | 2 |
| Keeper and etcd, Rise-1 | Shared with core | 3 | 3 |
| Core hosts running all four Mesh processes, Rise-1 | 3 | 3 | None |
| Edge hosts running `gateway`, Rise-1 | Shared with core | Shared with core | 2 |
| App hosts running `api`, `loader` and `worker`, Rise-1 | Shared with core | Shared with core | 3 |
| Sandbox host for `bind-worker-sandbox` (section 14), Rise-1 | Shared with core | Shared with core | 1 |
| Postgres primary and standby, Rise-1 | 2 | 2 | 2 |
| Operations host, Rise-1 | Shared with the Postgres standby | 1 | 1 |
| Recovery seed in Hillsboro, Rise-1 | None | None | 1 |
| R2 at $15 per TB-month | $30 | $30 | $60 |
| **Servers** | **7** | **11** | **15** |
| **Monthly total** | **$874** | **$1,154** | **$1,464** |

- **Design partners.** The research priced this consolidated build at $874, which is 494 + 5 x 70 + 30.
- **Private beta.** This is the research's full build at $1,154. The host that the research assigns to a proxy becomes the operations host, because Bind runs no proxy (D21).
- **Public launch.** The sum is 494 + 13 x 70 + 60. Two data nodes are enough on launch day, because `events` take 13 months to reach full retention.
- **The R2 line is a base, not the R2 bill.** It covers stored segments and backups at a starting size. R2 requests are extra. Section 16 computes $104 per month for segment writes and listings at the maximum flush rate in the first two stages, $142 at public launch, and $33 to $46 when ingest is idle. Section 16's whole-service tables include those requests and price R2 storage per GB ingested.
- **Loader shards.** `shard_count` is 1 for design partners and private beta and 2 at public launch. Section 16 uses the same values.
- **Fixed services are not in these totals.** A Cloudflare plan, uptime monitoring, the email provider and the penetration test have no price in the research. Section 16 assumes $125 per month in the first two stages and $1,350 at public launch, with the penetration test spread over 12 months, and shows every break-even with and without them.
- **Next step up.** A new pair of data nodes is a new ClickHouse cluster, and new projects are placed on it (section 6). No distributed table exists at any size. Section 16 computes that one pair holds 5,884 GB of monthly ingest at full retention with the cold volume, and 3,033 GB without it. The 5,000 GB design target of section 6 therefore fits one pair, or needs two pairs if no object store passes the cold volume gate. Those figures assume that disk limits a node. The load test of section 17 may show that CPU limits it first, which would halve them. Each added pair costs $494. Order a pair when either replica passes 60% of its disk.
- **One-time cost.** OVHcloud charges an install fee of one month's base price unless the server carries a 12-month commitment. For the first stage that is 2 x 199 + 5 x 70 = $748. Whether to commit is the founder's call. The recommendation is to pay the fee in the first stage, while the Mesh gates of section 17 can still change the shape, and to commit at the second.
- **Unknowns.** The research found no delivery time for a Rise server and no SLA for the Rise range. The first order measures delivery time. That number bounds every recovery plan that needs new hardware.
- **Missing price.** Cloudflare Load Balancing is an add-on (https://developers.cloudflare.com/load-balancing/). Its price is not in the research, and section 16 needs it.

## Infrastructure as code and deploys with no orchestrator

- **OpenTofu** creates servers, the vRack, DNS records, R2 buckets with their jurisdiction and lifecycle rules, and Cloudflare rules. The OVHcloud provider is `ovh/ovh` 2.26.0 (research: us-hosting.md). OpenTofu encrypts state and plan files at rest (https://opentofu.org/docs/language/state/encryption/).
- **Ansible** is the configuration tool. It installs packages, writes configuration and systemd units, and delivers secrets as systemd credentials (section 14). Hosts run Ubuntu 24.04, the base image the Mesh starters use (research: mesh-lang.md).
- **TLS ends in the Mesh processes.** `gateway` and `api` terminate TLS from Cloudflare themselves (D21), so no proxy host is a single point of failure and no plaintext crosses the network. Cloudflare reaches the hosts through a load balancer pool with health monitors. gRPC through Cloudflare needs the origin on port 443 with TLS and HTTP/2 offered through ALPN (https://developers.cloudflare.com/network/grpc-connections/), so OTLP/gRPC waits until the Mesh server offers both (M28).
- **A release** is four binaries for `x86_64-unknown-linux-gnu`, a SHA-256 for each, and the Mesh commit that built them. CI builds it from a release tag.

### Rolling out `gateway` and `api`

Each host runs two instances of a process, as the units `bind-gateway@a` and `bind-gateway@b`. Both listen on the same port once the Mesh server can share one (M30). Only one serves at a time.

1. Ansible copies the release to `/opt/bind/releases/<sha>/` and verifies the hashes.
2. It runs database migrations. Every migration must work with the previous binary, so a rollback never needs a down migration.
3. It starts the idle instance on the new release and waits until its `/readyz` returns 200. Until M30 lands, the host instead leaves Cloudflare's load balancer pool first: the old instance's `/readyz` returns 503, the health monitor drains the host, and the host rejoins once the new instance answers 200.
4. When the new instance is healthy, Ansible sends SIGTERM to the old one. The Mesh server stops accepting and drains. The drain has no deadline of its own (research: mesh-lang.md), so the unit sets `TimeoutStopSec=30`.
5. Ansible watches the host for 5 minutes: error rate, accept latency and restarts. A failed watch switches back to the old instance and stops the rollout.
6. The next host follows. One host is always the first, as the production test of the build.

No proxy retries a request. An SDK retries a failed batch with the same `batch_id`, which is safe because the loader selects one durable owner per project and `batch_id` for the project's lifetime, including after hot-cache eviction (section 6). A WebSocket client reconnects after a drain, and a chat thread resumes from Postgres.

### Draining a `loader`

A `loader` cannot run two instances on one shard. On SIGTERM it stops claiming new units and, when safe, settles and finishes the current unit before releasing the lease and exiting. If it cannot finish, the new holder resumes the first unsettled unit only after fencing and draining earlier admitted writes. Lag grows by the restart time.

Every app host runs a loader unit for every shard. The unit that holds the shard's lease in Postgres works, and the others wait. A host failure therefore moves its shards without an orchestrator. Taking the lease raises its epoch, and every loader write to Postgres is conditional on the epoch, so an instance that lost the lease cannot record progress. The fenced insert authority rejects a stale epoch or target incarnation. A successor drains previously admitted writes to terminal outcomes, then verifies exact membership on the authoritative target before repairing missing identities from the pinned manifest. Neither the lease watchdog nor token deduplication alone makes a takeover safe (section 6).

### `worker`

On SIGTERM the worker stops claiming Mesh durable `Jobs` (D22). Running attempts finish or are killed at the timeout, and the queue retries them. Every job handler is idempotent; a stopped job attempt is not evidence that an external write settled (section 6).

## ClickHouse operations

- **Topology.** One cluster is two replicas on `ReplicatedMergeTree` and a three-node Keeper ensemble that tolerates one failure (research: storage.md). No `Distributed` table exists at any size. A second pair of data nodes is a second cluster, a project maps to its cluster through a column on the project row, and the loader and the `query` module connect to that cluster directly (section 6).
- **Version.** The service pins the 26.3 LTS line. The latest build at research time is `v26.3.72.6-lts`, and the `text` index is generally available from 26.2 (research: storage.md).
- **Upgrades.** A patch release goes to one replica, waits until its replication queue is empty, then goes to the other. A new LTS line first runs on a staging node with the production DDL and a day of replayed segments.
- **Schema migrations.** Numbered SQL files in the repo, applied by a worker job and recorded in a migrations table. Online changes are additive: a column, a materialized view, a projection. The slot columns of section 6 already exist, so a new field never needs DDL. A change to an ordering key builds a new table, backfills it with `INSERT SELECT`, and swaps it in.
- **Too many parts.** ClickHouse slows inserts at 1,000 active parts in a partition and rejects them at 3,000 with "Too many parts" (https://clickhouse.com/docs/reference/settings/merge-tree-settings/parts-to). Its guidance is at least 1,000 rows per insert, ideally 10,000 to 100,000, about once per second, and not to raise the limits as the fix (https://clickhouse.com/docs/resources/support-center/knowledge-base/troubleshooting/exception-too-many-parts). The alert fires at 300 parts in any partition. The runbook pauses backfills, checks `system.merges` and free disk, and leaves the limits alone.
- **Small inserts.** One insert per segment per table would mean two small inserts per second per shard, below ClickHouse's guidance. Section 6 therefore has the loader batch a run of segments into a load unit and record the pinned manifest in Postgres before it inserts. The storage spike compares that with asynchronous inserts, `async_insert=1, wait_for_async_insert=1`, which deduplicate since 26.2 (research: storage.md); adopt them only when the section 6 admission, settlement and membership checks remain valid.
- **Late data.** An insert block may touch at most 100 partitions by default (https://clickhouse.com/docs/reference/settings/session-settings/max-partitions). A phone that uploads an old offline queue could exceed that on the daily partitions of `logs`. The loader therefore drops a record older than the smaller of the project's pinned `logs` retention and 90 days, measured against its segment's flush time (section 6).
- **Retention merges.** The TTL of section 6 depends on a per-row column. The research could not verify how that interacts with dropping whole parts (research: storage.md). The storage spike measures the merge load, and the disk forecast assumes physical rows can outlive their TTL by a day. Reads and rollups must obey retention regardless of merge timing, and removals must be fenced or explicitly accounted for during unfinished membership recovery (section 6).
- **Disk growth.** A daily job forecasts each replica's disk from `system.parts`. It opens a ticket at 60% and pages at 85%. Merges need free space, so 75% is the working ceiling. The read cache of the cold volume takes up to 20% of the disk (section 6), so tables may fill 55% of a data node.
- **Replica health.** The `/replicas_status` endpoint returns 503 when a replica lags (https://clickhouse.com/docs/operations/monitoring). The `query` module skips a lagging replica. Promotion or recovery requires the qualified writer and authoritative-read fence of section 6; unresolved writes keep the target frozen.

## Postgres operations

- **Version.** Postgres 18. Mesh tests its driver against 17.11, 18.7 and 19.0 (research: mesh-lang.md).
- **Replication and failover.** Patroni manages a primary and one synchronous standby, with pgBackRest for backups, the pair the research priced (research: us-hosting.md). Patroni needs a consensus store of 3 or 5 nodes (https://patroni.readthedocs.io/en/latest/README.html), so etcd runs on the three Keeper hosts. With `synchronous_mode` on, promotion is restricted to eligible synchronous standbys under normal operation; this is not a blanket no-commit-loss guarantee. When no standby is available the primary can keep accepting writes without that guarantee (https://patroni.readthedocs.io/en/latest/replication_modes.html). A later promotion or older restore may then have lost committed metadata despite surviving R2 and ClickHouse effects. Choose and qualify a durability mechanism meeting section 6 (for example, require qualified synchronous commit/promotion for externally effective metadata, or prove exact recovery from independent durable evidence). No mechanism has been selected or qualified by this plan. Fence affected externally effective commits if that evidence cannot be established; detect loss of qualification immediately for admission/visibility purposes, not only when the missing-standby alert pages after 30 minutes.
- **Finding the leader.** The Mesh pool takes one URL today. Bind adds multi-host URLs with `target_session_attrs=read-write` to the Mesh driver, so the pool follows the Patroni leader by itself (M32). Until then, failover is a runbook: point the URL at the new primary and restart the units. The first failover drill tests both paths. Reconnecting to a writable primary is not authorization to resume writes or reads; establish the metadata completeness boundary, reconcile original state and fence/drain old attempts before reopening (section 6).
- **What survives a Postgres outage.** `gateway` may serve from its cached key table for up to 15 minutes, a starting value, only on already registered streams with still-valid qualified durability and append-authority evidence. If that evidence is unavailable or questionable during failover, it stops appending and acknowledging (including cached successes), returning 503; it cannot open a new stream without Postgres. `loader` stalls, and segments wait in R2. `api` and `worker` are down. Do not resume affected reads, writes, billing, watermark progression or cleanup on an unverified replacement primary.
- **Connection limits.** `max_connections` is 200. The public-launch budget is 174: `api` 96, `gateway` 8, `loader` 16, the `worker` runner 8, job attempts 32, the sandbox unit 4, and 10 for replication and monitoring. Each job attempt is its own OS process with its own connections, so worker concurrency is the number to cap. An alert fires at 140 connections. PgBouncer waits until then, and the job runner would still need direct connections, because it uses LISTEN and NOTIFY (research: mesh-lang.md).
- **Timeouts.** The Mesh driver has no client statement timeout and blocks a scheduler worker while it waits (research: mesh-lang.md). Each role sets `statement_timeout` on the server: 5 seconds for `api`, 30 seconds for `worker`. `idle_in_transaction_session_timeout` is 10 seconds.
- **Queue tables.** The job tables churn. They get aggressive autovacuum settings and the pruning that durable `Jobs` provides (research: mesh-lang.md).

## Backups, restore drills and recovery objectives

| Store | Method | Schedule | Kept |
| --- | --- | --- | --- |
| ClickHouse `events`, `logs`, rollups | `BACKUP ... TO S3(...)` into the `backups` bucket, with `base_backup` for incrementals (https://clickhouse.com/docs/operations/backup/overview) | Monthly full, daily incremental | The current chain, and the previous chain for 7 days after a new full completes |
| Postgres | pgBackRest to the `backups` bucket through its S3 repository type, with client-side encryption (https://pgbackrest.org/configuration.html) | Weekly full, daily differential, continuous WAL archive | 14 days of point-in-time recovery |
| R2 `segments` | The janitor conditionally replaces eligible loaded payloads with retirement markers (section 6) | Continuous | Payloads at least 7 days after unit finish; hold unloaded, quarantined and recovery-needed data; keep markers |
| Infrastructure and configuration | Git | Every change | Forever |

ClickHouse backups and the monthly restore drill run as `Jobs` cron schedules in `worker` (D22). pgBackRest runs from a systemd timer on the Postgres hosts, because it backs up the database that `Jobs` itself lives in.

The research marks ClickHouse backups to R2 as "works after a test", not certified. R2 lacks tagging, versioning and object lock, and has limits on multipart uploads and checksums (research: us-hosting.md). The first-stage gate is a full backup, an incremental backup and a full restore of a multi-GB table. If the gate fails, backups go to OVHcloud US Object Storage at $8.11 per TB-month (research: us-hosting.md). The same gate applies to pgBackRest against R2.

`events` matters most. New corrections reach only eligible source logs at generation open, 30 days by default. A published generation may still need reconstruction after that source expires. Keep its exact replacement membership and the verified frozen inputs or reproducible outputs through the backup chain, and retain load manifests, durable batch ownership, policy pins, watermark and journal state as required by section 6. Qualify source representation and lifetimes against raw-log retention; do not silently extend it.

The full backup is monthly and not weekly for a cost reason. A full backup copies 13 months of cold `events` again. Section 16 computes backups at 23% of storage cost with weekly fulls and 17% with monthly ones. The monthly job that removes deleted rows from disk (section 14) rewrites cold parts, so it runs just before the monthly full. In that order the rewritten parts are uploaded once, and the backup disposal deadline is the 38 days that section 14 states; retained preparation and frozen sources must qualify against it as well.

| Failure | Data loss | Time to recover |
| --- | --- | --- |
| One edge, app or core host | Target: none for eligible accepted data after qualified recovery; depends on intact or provably recoverable metadata and external effects | Target under 5 minutes, automatic where safe; otherwise fail closed |
| One ClickHouse replica | Target: none for eligible data, subject to qualified replication, fencing and replay | Reads continue only on a qualified target. A rebuild copies about 2 TB in about 4.5 hours at 1 Gbps. |
| Postgres primary | Target: no missing externally effective metadata or eligible accepted data under qualified commit/promotion or exact recovery evidence; a lagging standby may lose commits | Under 60 seconds is a starting target for qualified failover; otherwise affected work and reads stay frozen until completeness is established |
| Both ClickHouse replicas, or a bad delete | Target: no loss of eligible data in the last 7 days of accepted data, replayed from R2, with required recovery state intact. Older data returns to the last backup, at most 24 hours old, reconciled with published generations, deletion and retention. | Restore time plus replay, measured in the drill |
| The Virginia site | Postgres up to 60 seconds of WAL is a starting recovery-point target, not proof of the current metadata being intact; ClickHouse as the row above, subject to the completeness gate | Ingest in 30 minutes on the recovery seed is a public-launch target, only when current stream and policy state is established. Full service is bound by OVHcloud's delivery time and safe recovery. |
| R2 | Records that clients could not queue | Ingest returns when R2 does |

Drills produce the evidence that section 14 lists. A monthly job restores Postgres to a point in time on scratch disk and runs integrity queries. A monthly job restores one day of one ClickHouse table, checks exact expected identities and multiplicity, and compares eligible clean rollups with visible base rows. Each quarter, agents rebuild a single-node environment from backups plus segment replay, including generation cutovers newer than the backup and deletions, and record the measured times and visibility checks. The first full drill must pass before the private beta. Include actual Postgres primary loss during normal synchronous operation and during degraded operation with acknowledged local-only commits (or attempts blocked by the qualified mechanism). Force a promoted or restored image missing a registration (including a registered stream with no slots yet and an acknowledged orphan slot), an owner after its original payload or row is retired, an admitted write or finish, and an acknowledged deletion or generation visibility change. Use a test driver outside the failed database to record the committed/externally effective transitions and acknowledgements. Demonstrate the mechanism prevents such loss or detects and reconstructs exact state, with a negative control removing required evidence and requiring fail-closed behavior even when the restored tables look consistent. Section 17 states the acceptance criteria. A freeze alone is not a successful no-loss recovery; qualify both recovery and loss detection before claiming the durability target.

## Disaster recovery

The plan rebuilds the service from the infrastructure repo, the `backups` bucket and the `segments` bucket, plus the recovery evidence required by the qualified metadata durability mechanism of section 6. The three existing inputs live outside OVHcloud. Qualify the durability and availability of any additional evidence required for a site restore; do not assume these three inputs alone establish current metadata completeness.

1. **Freeze the old target and restore ingest as early as safe.** Fence admission to loader, backfill and maintenance writes and block affected visibility at once (section 6). Drain earlier attempts once their required metadata is established; unresolved attempts keep the affected target frozen. Start `gateway` on the recovery seed and point Cloudflare at it only after the affected recovery metadata completeness and current deletion/privacy state are established, with a valid key cache and qualified fresh stream registrations carrying the preserved watermark floor; wait for step 4 and reconciliation if needed.
2. **Hold the replay buffer.** Pause the janitor, reads and watermark consumers on the recovery target. Preserve payloads needed to replay and the published watermark floor. The stream slots have no lifecycle expiration.
3. **Provision** the stack in Hillsboro with OpenTofu and Ansible.
4. **Restore Postgres** with pgBackRest to the latest archived WAL. At public launch the recovery seed already holds an asynchronous replica, and promoting it is faster. Whether the vRack spans both US sites is not in the research. If it does not, the replica connects over TLS on a firewalled public address. Before treating the restored primary as current, establish the independently supported completeness boundary of section 6 and recover all externally effective metadata, including missing stream registrations, batch owners, deletion journal entries and privacy restrictions. Reconcile external effects even for objects outside restored registered prefixes and old owners whose data was retired. Neither a successful PITR nor promotion of the recovery seed proves the journal or owner index complete. If this check cannot pass, keep affected operations and visibility frozen.
5. **Restore ClickHouse.** Apply the schema migrations, then `RESTORE` the last backup chain under a fresh write-target incarnation.
6. **Find the cut.** Pick a time W, 10 minutes before the backup started. For each shard, start with the first load unit that finished after W or an earlier unsettled unit. Confirm the cut covers any possibly partial or missing unit using restored manifests and settlement evidence, and verify that Postgres holds the complete required current recovery state against the qualified boundary from step 4; the time margin alone is not proof.
7. **Make the two stores agree.** In one transaction per shard, reset units from the cut onward and clear their completion marks before discarding the possibly partial restored rows. Preserve the units, original ordinals, durable batch owners, snapshot and policy pins and ledger entries. Rebind their prepared manifests to the fresh target, invalidate affected rollups before any change, and discard rows from the cut onward in the affected units, scoped by affected projects and claimed segment ordinal ranges, including any unexpected identities in those ranges.
8. **Replay.** Rebuild the reset units in ordinal order from their original manifests, using the section 6 settlement and exact-membership checks; do not bill them again. Apply the current journal, retention and privacy restrictions to all restored rows and replayed inputs.
9. **Reconcile generations and deletions.** Reconstruct missing published replacements from their frozen manifests, including cutovers newer than the backup. Keep their exact replacement visibility predicates. Reset marks for discarded pending rows and resume pending fills from the original pinned membership and sources. Apply all current journal entries, not just those newer than the backup, and exclude expired data. Apply pending PII restrictions and do not restore unsafe values from older pinned or frozen work (section 14).
10. **Rebuild rollups.** Invalidate caches and dirty affected event-time ranges of both rollups, including old and new keys and buckets present only in the restored image. Rebuild eligible buckets from visible base rows under the revision and write fence, or keep them dirty so queries fall back or wait (section 6).
11. **Verify before reopening.** Check exact visible membership, multiplicity, current deletion, expiry and privacy restrictions, original ledger charges and the watermark floor. Keep the target frozen if required manifests, sources, settlement evidence, journal entries, restrictions or the completeness boundary are missing or unverified, even when the restored database has no obvious gap. Only then resume reads, watermark consumers, jobs and janitor; run the canary and close the incident.

Steps 6 and 7 rely on `rec_seq` and on the load-unit rows, which section 6 defines.

## Mesh-specific operations

- **The newest toolchain.** `vendor/mesh` follows upstream `main`, and each Bind commit records the exact Mesh commit it built with (D19). CI builds `meshc` from source with Rust and LLVM 21 once per Mesh commit and caches the toolchain by that commit's hash (research: mesh-lang.md). Every release records the Mesh commit.
- **Moving to the newest compiler.** A CI job checks upstream `main` every hour. When `main` has moved, the job opens or updates its single active pull request that moves `vendor/mesh`, using the reserved integration slot or recorded backlog exception in section 18. The pull request must pass the full test suite, `meshc verify` with the preserve check, and the conformance suite of section 5, and then it merges with no human step. Both Mesh throughput gates of section 17 run nightly on the newest `main`. A release that changes the Mesh commit runs for 24 hours on the first host of each role before the rest follow. A bump that fails is fixed forward by the Mesh track rules in section 18. A fix that Bind needs before it merges upstream, such as a higher body cap, follows the same rules. The coordinator merges independently reviewed and qualified in-plan upstream changes under the founder’s standing authority in section 18. The founder retains decisions outside that mandate.
- **What kills a process.** An actor panic ends one actor, and a supervisor restarts it. Three things end the whole process: a stack overflow from deep recursion, any fault in native code, and a panic in `main` (research: mesh-lang.md).
- **Crash loops.** Every unit sets `Restart=always`, a 2-second delay, and a start limit of 10 in 5 minutes. A unit that hits the limit stays down and pages.

| Cause of a crash loop | Defense |
| --- | --- |
| A bad release | The 5-minute watch in the rollout switches back automatically. |
| A poison record or segment | A record that fails to decode or insert goes to a quarantine object, and the rest of its segment loads. A crash never quarantines anything by itself. After three crashes on one unit, the loader narrows the unit to one segment and then to one record (section 6). |
| A poison job | Durable `Jobs` default to 20 attempts (research: mesh-lang.md). Index and fetch queues set 3. A dead job raises a ticket. |
| A poison ingest request | Native decoders catch panics and return an error (section 14). Section 17 fuzzes them. |
| Memory growth | Each unit sets `MemoryMax`, so the kernel kills one process and not the host. Code outside an actor allocates from an arena that is never collected (research: mesh-lang.md), so a lint rule keeps long-running loops inside actors. |

- **Sizing the scheduler.** The Postgres driver and the HTTP server block a scheduler worker (research: mesh-lang.md). Each unit sets `MESH_SCHEDULER_MAX_WORKERS` above its Postgres pool size plus its expected concurrent requests.
- **Known ceilings.** The HTTP server queues 512 connections and then answers 503. A WebSocket process holds 16,384 connections (research: mesh-lang.md). Both have alerts at 70%.
- **Diagnosis.** Mesh has no debugger, no profiler and no coverage tool (research: mesh-lang.md). Diagnosis uses the metrics, the JSON logs in journald, and core dumps. A core dump holds customer data, so dumps stay on the encrypted volume for 7 days.

## Cost controls

| Control | Mechanism |
| --- | --- |
| Ingest quotas | The gateway's token bucket and daily quota per project (section 6), plus the soft and hard caps of section 13. A project over its hard cap gets 429. |
| Model budgets | Three budgets, each read from `llm_calls`: per project per day, per purpose per day, and global per day. Section 16 sets the amounts. A project over budget keeps ingesting. Its new shapes stay provisional and wait for the next day. |
| Model circuit breaker | It opens for background purposes when the global daily budget is spent, or when spend in the last hour exceeds 5 times the trailing 7-day hourly mean. It opens for 60 seconds when more than half of the last 20 calls failed, then lets one probe through. Chat has its own budget and stays up. |
| New-shape storms | At most 60 new-shape jobs per project per hour and 500 per day, starting values. Clusters over the cap wait for the daily batch (section 6). |
| Query limits | The dashboard limits of section 7, the chat limits of section 9, a concurrency cap per project in the `query` module, and a ClickHouse quota keyed by project as a second layer (research: storage.md). |
| R2 operations | A gateway writes a group only when it holds records, plus one heartbeat segment per stream every 30 idle seconds. An alert watches Class A operations per day, because each stream writes up to twice per second and the loader lists each stream every second, at $4.50 per million (section 6). |

Section 13 defines the kill switches, their scopes and the admin console that flips them. Each switch is a Postgres row that every process reads on the key-cache refresh, and the circuit breakers above flip the same rows. This section adds a local override file on each host, for when Postgres is down, and four operational switches.

| Switch | Effect |
| --- | --- |
| `ingest_pause`, `key_revoke`, `llm_off`, `chat_off`, `dashboard_agent_off`, `backfill_pause`, `github_sync_off`, `signups_off` | Defined in section 13. |
| `llm_off` scoped to one purpose, new | No model call for that purpose. The breaker uses it to stop background work while chat stays up. |
| `notifications_off`, new | Pauses the `notify` queue with `Jobs.control`. Notification jobs wait and send when the queue resumes. |
| `loader_pause` per shard, new | Segments wait in R2. |
| `bundle_freeze`, new | The registry publishes no new SDK bundle. SDKs keep their cached one. |

## A status page that does not depend on the service

The outside monitoring vendor hosts the page at a `status` hostname whose DNS record is not proxied. The page stays up when OVHcloud is down.

- **Components.** Ingest API. Queries and dashboards. Chat and agents. GitHub sync. Alert notifications. Web app.
- **Automatic state.** The vendor's HTTP checks and the canary heartbeats set each component's state. No one has to be awake for the page to turn red.
- **Incidents.** A runbook posts the first update from a template within 5 minutes of a SEV1 or SEV2. Later updates are written by the founder or drafted by the agent for approval.
- **Dependencies.** A degraded model route shows as "New log shapes are structured late. Ingest is not affected."
- **History.** The page shows 90 days of uptime per component, and anyone can subscribe by email.
