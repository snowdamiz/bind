# 16. Cost model and pricing

This section gives the unit costs of the service, the fixed cost of each launch stage, three candidate price lists, and the margin each list produces. `cost-model.mjs`, in this directory, prints every number below. Run `node cost-model.mjs` to reproduce the tables. Run `node cost-model.mjs --check 16-cost-model-pricing.md` to confirm that this page still matches the output. To test another assumption, change a constant at the top of the script and run it again.

## What the model says

1. **No candidate list meets the pricing rule.** The rule asks for a reference-mix margin before the fixed floor of at least 60% in the planning case and at least 30% in the fallback case. The $0.50 list comes closest, at 50.6% and 35.4%. The $0.40 list reaches 39.9% and 21.1%. The $0.30 list reaches 20.4% and loses money in the fallback case.
2. **The founder chose the $0.50 list (decision D17).** It is revisited when the storage spike reports, and nothing is published before.
3. **Two measurements decide whether the $0.50 list passes.** It passes if the storage spike measures `events` content at 45x and the cold volume gate shows that a read cache of 12.6% of NVMe or less holds the cold-query budget. If they do not, the lowest list that meets the rule is $0.64, $0.51 and $0.38.
4. **A raw GB costs $0.1371 in the planning case and $0.1977 in the fallback case.** The first design cost $0.3195. Dropping the random record ID bought the most. The cold volume buys less than it first did, because `events` stay 67 days on NVMe and the read cache reserves 20% of each disk.
5. **One pair of data nodes holds 5,884 GB of monthly ingest at full retention in the planning case and 3,033 GB in the fallback case.** Section 6's target of 5,000 GB needs 1 pair in the planning case and 2 pairs in the fallback case.
6. **Disk sets that node count, and CPU is unmeasured.** If the load test in section 17 finds that CPU needs twice the data nodes, the $0.50 list makes 28.1% in the planning case and loses money in the fallback case.
7. **The `segments` bucket is the largest R2 request cost.** At the maximum flush rate its writes and listings cost $103.64 per month at the first stage and $141.67 at public launch. Section 15 budgets $30 and $60 for all of R2. Requests that follow parts and files cost $1.87 per pair of data nodes.
8. **Fixed services add $125 per month at the first two stages and $1,350 at public launch.** Every amount is an assumption. With them, the $0.50 list breaks even at public launch at 15,700 GB per month, against 7,950 GB without.
9. **A rate target bounds the LLM bill.** At 0.25 structuring model calls per 1M lines, structuring costs 4.1% of the first price step.
10. **A minimum billable size of 200 bytes keeps small records profitable.** A Medium project that sends 80-byte records keeps a 53% margin with the minimum and loses money without it.

## How to read the tables

- **Three storage cases recur.** "Planning" is section 6 as written. `events` leave NVMe for the cold volume after 67 days, and the read cache takes its full 20% of each disk. "Fallback" keeps every `events` row on NVMe, for the case where no object store passes the cold volume gate. It has no cache, so its tables may fill 75% of a disk against 55%. "First design" is the starting point of table T3d. Every table that needs a price uses the $0.50 list, the candidate closest to the rule.
- **Unit tables are linear.** They charge each GB its share of a server. The whole-service table counts real servers. At 50,000 GB the whole service makes 42%, against 50.6% for the reference mix before the floor.
- **"Once retention is full" is the long-run cost.** A project that is 1 month old costs 45% of its full storage cost per GB, and a project that is 6 months old costs 74%.
- **Inputs carry their source.** Token counts come from sections 8, 9 and 10, server counts from section 15, and the storage design from section 6. The script's comments name the source of each input or mark it as an assumption.

## The LLM bill depends on how much work escalates

The `fast` tier is planned at $0.080 per 1M input tokens and $0.666 per 1M output tokens, and the `strong` tier at $2.200 and $11.000 (table T1a in the script). Table T1b prices each call or request. Tokens are totals over the model calls in the row.

| Call or request | Tier | Model calls | Tokens in | Visible tokens out | Reasoning tokens | Cost |
| --- | --- | --- | --- | --- | --- | --- |
| `enrich`, one batch | `fast` | 1 | 14,000 | 3,000 | 1,000 | $0.00409 |
| `repair`, one shape | `fast` | 1 | 6,000 | 1,500 | 1,000 | $0.00232 |
| `investigate`, one run | `strong` | 6 | 72,000 | 3,600 | 2,400 | $0.2424 |
| Dashboard run | `fast` | 1 | 5,500 | 400 | 1,000 | $0.00148 |
| Chat, simple answer | `fast` | 2 | 14,000 | 400 | 250 | $0.00168 |
| Chat, multi-step answer | `fast` | 5 | 55,000 | 1,250 | 750 | $0.00619 |
| Chat, multi-step answer | `strong` | 5 | 55,000 | 1,250 | 750 | $0.1544 |

- **Prices.** The `fast` price is the `inference-net/us` endpoint, the top of the range the research calls realistic for US zero-retention endpoints. The headline price belongs to an endpoint that retains prompts. The `strong` price is the US-domain price of `anthropic/claude-sonnet-5.5` and `openai/gpt-6.2-sol` (research: openrouter-deepseek.md). Section 17 picks the model by evals.
- **Fee, discounts and reasoning.** OpenRouter charges 8% on credit purchases on the Business plan, which US routing requires. The base case counts no cache reads, as section 9 asks, and the Batch API cannot run under zero retention (research: openrouter-deepseek.md). Reasoning bills as output, and the research did not measure its token count. Sections 8 and 10 set effort `low`. Every value in the reasoning column is an assumption.
- **New template.** It costs $0.0267 at steady state and $0.0252 at onboarding (table T1c in the script). Section 10 batches up to 8 shapes into one `enrich` call, and the model assumes 2 per call at steady state and 8 at onboarding. The `repair` share of 0.2 and the `investigate` share of 0.1 are assumptions. They give 1.30 model calls per new template, the figure in section 17.
- **Dashboard run and chat request.** A dashboard run costs $0.0015 and never uses the `strong` tier (section 8). A chat request costs $0.0109 and uses 31,945 tokens on average. Section 9 assumes that 5% of turns escalate.
- **Escalation.** The `strong` tier is 91% of the cost of a new template and 71% of the cost of a chat request, so the escalation share is the input to reduce.

## The 99.9% target does not bound model cost, so the gate is a rate

Table T2a is the code path in the planning case, at paid plan retention.

| Part | Cost per 1M lines | Cost per GB |
| --- | --- | --- |
| `gateway` hosts | $0.00270 | $0.0108 |
| `loader` hosts | $0.00059 | $0.0023 |
| NVMe on data nodes, both replicas | $0.02099 | $0.0840 |
| Cold volume on R2, both copies | $0.00443 | $0.0177 |
| R2 requests, cold volume and backups | $0.00029 | $0.0011 |
| R2 backups | $0.00515 | $0.0206 |
| R2 segments | $0.00013 | $0.0005 |
| Code path total | $0.03426 | $0.1371 |

Table T2b adds the model path. Its cost follows the count of new templates, not the count of lines.

| New templates per 1M lines | Lines that start a model job | Model path | Blended | Model share of blended | Model path as share of first-step revenue |
| --- | --- | --- | --- | --- | --- |
| 0.1 | 0.000010% | $0.00267 | $0.03694 | 7.2% | 2.1% |
| 1 | 0.000100% | $0.02674 | $0.06101 | 43.8% | 21.4% |
| 10 | 0.001000% | $0.26742 | $0.30168 | 88.6% | 213.9% |

A project can meet the 99.9% target and still cost far more than it pays. If 99.9% of lines match a template and every other line sits in a cluster that starts a job at 5 records, that is 200 jobs per 1M lines and $5.35 of model cost, against first-step revenue of $0.1250 per 1M lines. The model share of blended cost reaches 5% at 0.067 new templates per 1M lines.

- **What 5% of revenue allows.** One structuring model call costs $0.0206 on average. Structuring is 5% of the Medium project's revenue at 115.5 model calls per month, which is 0.289 model calls per 1M lines.
- **The warm-state target is 0.25 structuring model calls per 1M lines.** That is 1.00 call per GB. It costs $0.0206 per GB, which is 4.1% of the first price step and 6.9% of the last. Section 17 carries the target and measures it over all projects older than 30 days, weighted by lines, because a Small project runs at 0.650 with only 10 new templates a month.
- **The assumed use sits inside the target, and a benchmark replay does not.** The reference mix assumes 0.144, and the Medium project 0.130 (table T2c in the script). Section 17's cold replay runs at 80 model calls per 1M lines. In production that rate would be 320 calls per GB, 13.2 times the first price step.

## NVMe is 68% of storage cost, and the read cache is its largest new line

Table T3b gives storage per raw GB ingested on the paid plan, once retention is full.

| Case | NVMe GB per replica | Cold GB per replica | NVMe | Cold volume, two copies | R2 requests | Backups and segments | Storage per raw GB | With `gateway` and `loader` hosts |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Planning | 0.359 | 0.591 | $0.0840 | $0.0177 | $0.0011 | $0.0211 | $0.1239 | $0.1371 |
| Low compression | 0.581 | 1.410 | $0.1360 | $0.0423 | $0.0024 | $0.0437 | $0.2244 | $0.2375 |
| High compression | 0.258 | 0.336 | $0.0604 | $0.0101 | $0.0007 | $0.0134 | $0.0846 | $0.0977 |
| Fallback, `events` on NVMe | 0.950 | 0.000 | $0.1629 | $0.0000 | $0.0006 | $0.0211 | $0.1846 | $0.1977 |

- **`logs` rows.** A planning row is 25.0 bytes of content at 10x, 1 byte for `rec_seq`, and 5.7 bytes for `args`. The research says to plan with 7 to 16x for mixed logs, and it found no published size for the `text` index (research: storage.md). The model adds 30% of the content for the index, an assumption.
- **`args`.** Its size is unmeasured. The planning assumption is that 50% of records come through an SDK template API, and that one `args` value takes 11.4 bytes, the size of one row of `events` content, because it holds the same values. That costs $0.0059 per raw GB. Table T9a prices the range from no `args` to every record at 25 bytes.
- **`events` rows.** A planning row is 11.4 bytes of content, 2 bytes for `rec_seq` and `ingest_ts`, and 0.1 byte for `gen`, which is 0 in almost every row and costs $0.0005 per raw GB. The content is the 22x that ClickHouse measured for a template number and a map of variables. The same experiment measured 45x for typed columns sorted by template, the layout closest to section 6 (research: storage.md). The planning value takes less credit than that layout earned.
- **Rollups.** The model keeps 1.25 bytes per line for both rollups and adds 0.3 for the template, parser version and generation in the key of `event_counts_1m`. Both are assumptions. The wider key costs $0.0041 per raw GB. Rollups stay on NVMe for 396 days.
- **NVMe price.** A data node costs $247 for 3,840 GB of NVMe (research: us-hosting.md). Section 15 sets the working ceiling of a disk at 75%, and section 6 allows the cold volume a read cache of up to 20%. The planning case reserves all of it, so a usable GB costs $0.1170 per month per replica. The fallback has no cache, and a usable GB costs $0.0858. The cache costs $0.0225 per raw GB at 20% and $0.0044 at 5%.
- **Hot window and cold volume.** ClickHouse moves a part only when every row in it has passed the move TTL (https://clickhouse.com/docs/engines/table-engines/mergetree-family/mergetree). With weekly partitions a row stays on NVMe for 60 to 67 days. The model holds 67, because the disk needs room on the day before a part moves. Against 30 days that costs $0.0135 per raw GB. R2 costs $0.015 per GB per month, and each replica keeps its own copy. ClickHouse on an R2 disk is undocumented (research: cloudflare-and-r2.md), so the cold volume gate in section 21 decides whether the planning case exists.
- **Backups.** Section 15 takes a full every 30 days and a daily incremental, and keeps the previous chain 7 days. An incremental is 1% of a full (research: storage.md). The bucket holds 1.446 copies of every table on average and 2.36 at its peak. Backups are 17% of planning storage cost.

Table T3d is the evidence for the design. It starts from the first design and applies each change in the order it was adopted, at the $0.50 list.

| Design | Cost per GB before LLM and fees | Change | One pair of data nodes holds | Mix margin before the floor |
| --- | --- | --- | --- | --- |
| First design, as the first pass costed it | $0.3195 |  | 1,773 GB per month | 4.0% |
| The same design, costed with this model's method | $0.3632 | $0.0437 | 1,689 GB per month | -7.5% |
| No random record ID. `rec_seq` in both tables, `ingest_ts` in `events` | $0.1993 | -$0.1639 | 3,180 GB per month | 35.0% |
| `events` on the cold volume after 60 days, weekly partitions, read cache | $0.1366 | -$0.0627 | 6,613 GB per month | 50.8% |
| A monthly full backup in place of a weekly one | $0.1267 | -$0.0099 | 6,613 GB per month | 53.4% |
| `args` in `logs`, `gen` in `events`, the wider `event_counts_1m` key | $0.1371 | $0.0104 | 5,884 GB per month | 50.6% |

The second row is not a design change. The first pass counted the random ID inside a 10x ratio and charged no R2 requests. A random ID does not compress (section 6), and it was 16 of the 27.4 bytes of an `events` row. With a weekly full the bucket held 2.09 copies, and backups were 23% of storage cost.

## R2 requests follow parts and files, and the `segments` bucket costs the most

A ClickHouse object storage disk writes one object per file. A wide part stores each column in its own file and keeps marks for each column (https://clickhouse.com/docs/engines/table-engines/mergetree-family/mergetree). The model therefore counts one request per object of each part that a step writes or reads, plus one per 16 MB written and one per 8 MB read for the bytes inside large files. Every count in table T3e is an assumption until the cold volume gate (`T0.3.12` in section 21) reports the real requests of each step.

| Step | Parts | Class A, one per object | Class A, one per 16 MB written | Class B, one per object | Class B, one per 8 MB read | Cost |
| --- | --- | --- | --- | --- | --- | --- |
| Move to the cold volume | 69 | 15,771 | 39,613 | 0 | 0 | $0.25 |
| Merge or TTL rewrite on the cold volume | 69 | 15,771 | 39,613 | 15,771 | 79,225 | $0.28 |
| Monthly delete pass on the cold volume | 752 | 172,960 | 434,419 | 172,960 | 868,839 | $3.11 |
| Queries that miss the read cache | 75 | 0 | 0 | 17,296 | 86,884 | $0.04 |
| Full backup, one replica | 693 | 119,931 | 349,210 | 86,480 | 434,419 | $2.30 |
| Daily incremental backups, one replica | 464 | 68,672 | 101,271 | 0 | 0 | $0.76 |
| Total | 2,121 | 393,106 | 964,125 | 292,507 | 1,469,367 | $6.74 |

- **Files per part.** An `events` part is 230 objects. That is 72 columns and 32 null maps at 2 files each, 12 files for dictionaries and the streams of the map, and 10 files of the part itself. A partition settles at 8 parts per replica. The cold volume holds 47.0 weekly partitions.
- **Result.** Requests that follow parts and files cost $1.87 per pair per month, whatever the pair holds. Requests that follow bytes cost $4.87 for a pair that holds 5,884 GB. Together they are $0.0011 per raw GB. At 100 parts per partition the first figure is $23.43.
- **The monthly delete pass.** Section 14 hides deleted rows at once and removes them from disk in one monthly job, which rewrites every part that holds a deleted row. A merged part spans every project, so the model rewrites 100% of the cold parts each month. That is 752 parts and $3.11 of requests per pair. At 10% of the parts the mix margin moves by 0.1 points (table T9a). The network is the limit, not the fee. Each replica reads 3,475 GB from R2 and writes it back. The transfer takes 7.7 hours of a 1 Gbps link in each direction.
- **Order of the pass and the full backup.** The job must run just before the monthly full backup. If the full ran first, the next incremental would upload every rewritten part again, and the planning margin would fall from 50.6% to 47.8%.

Table T4b counts the requests of the `segments` bucket. Each `gateway` writes one stream per shard, and the loader lists each open stream every second and its shard's prefixes every 10 seconds (section 6).

| Stage | Streams | Segment writes at the maximum flush rate | Segment writes when every stream is idle | Stream listings | Prefix listings | Class A at the maximum | Class B at the maximum | Cost at the maximum | Cost when every stream is idle |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Design partners | 3 | 15.55M | 0.26M | 7.78M | 0.26M | 23.59M | 15.55M | $103.64 | $32.82 |
| Public launch | 4 | 20.74M | 0.35M | 10.37M | 0.52M | 31.62M | 20.74M | $141.67 | $46.04 |

- **Listings.** A listing is a Class A operation, at $4.50 per 1M like a write (https://developers.cloudflare.com/r2/pricing/). At public launch the listings are 10.89M operations and $48.99 per month before R2's free operations, whether or not a record arrives.
- **Heartbeats.** An idle stream writes one segment every 30 seconds, 0.35M a month over the 4 streams of public launch. The model prices every stream at the maximum of 2 writes per second, so heartbeats add nothing on top of it.
- **Section 15's R2 line does not cover these requests.** With every stream idle the requests still cost $32.82 at the first stage, more than the $30 line. The whole-service table charges computed R2 storage and requests, not the line. Streams grow with `gateway` hosts, so the cost grows with them.

## The floor is $874 at the first stage and $1,464 at public launch, before fixed services

Table T4a takes the server counts and the R2 line from section 15. The prices are the OVHcloud US Rise-5 at $247 and Rise-1 at $70 (research: us-hosting.md).

| Stage | Rise-5 data nodes | Rise-1 nodes | Servers | R2 line in section 15 | Floor | One-time install fees | Data nodes hold, planning | Data nodes hold, fallback | `gateway` hosts carry | `loader` hosts carry |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Design partners | 2 | 5: 3 core, 2 Postgres | $844 | $30 | $874 | $748 | 5,884 GB per month | 3,033 GB per month | 9,720 GB per month | 59,815 GB per month |
| Private beta | 2 | 9: 3 Keeper, 3 core, 2 Postgres, 1 operations | $1,124 | $30 | $1,154 | $1,028 | 5,884 GB per month | 3,033 GB per month | 9,720 GB per month | 59,815 GB per month |
| Public launch | 2 | 13: 3 Keeper, 2 edge, 3 app, 1 sandbox, 2 Postgres, 1 operations, 1 recovery seed | $1,404 | $60 | $1,464 | $1,308 | 5,884 GB per month | 3,033 GB per month | 12,960 GB per month | 89,723 GB per month |

- **The data-node count comes from disk alone.** A pair that is full in the planning case takes 9,081 lines per second on average. At the published 7,200 rows per second per core (research: storage.md), inserts take 2.5 of a node's 24 cores on average, 8.2 while the loader drains a burst, and 25.2 at the 10x burst itself. That rate is one server's inserts. It leaves out replicated writes, the two materialized views, merges, concurrent dashboard and chat queries, alert evaluation and backfills. The load test in section 17 sets the real count. Table T6b shows each list if CPU needs two data nodes for each one that disk needs.
- **`gateway` and `loader` are sized apart.** Public launch runs them on separate hosts. `gateway` must accept the 10x burst and needs 0.62 cores per 1,000 GB of monthly ingest, at an assumed 25,000 lines per second per core. `loader` has to drain the burst within 30 minutes (section 17), which takes 3.25 times the average rate and 0.10 cores. An edge host gives `gateway` 4 of its 6 cores. An app host gives `loader` 3 and keeps 3 for `api`, `worker` and the OS. The model has no load figure for either, so it reserves those cores and counts no host for query or job load. Section 17's load test has to supply that number.
- **Install fees.** OVHcloud charges one month of the base price per server and waives it on a 12-month commitment (research: us-hosting.md).

Table T4c is the block of fixed services. The research has no price for any of them, so every amount is an assumption to replace with a quote. The block leaves out people, legal counsel, coding agents and a SOC 2 audit. Table T6b gives every break-even with and without it.

| Service | Design partners | Private beta | Public launch |
| --- | --- | --- | --- |
| Cloudflare plan for WAF and rate rules | $25 | $25 | $250 |
| Cloudflare Load Balancing | $25 | $25 | $25 |
| Uptime checks, phone paging and status page | $50 | $50 | $50 |
| Email provider | $20 | $20 | $20 |
| Domains | $5 | $5 | $5 |
| Penetration test, $12,000 spread over 12 months | $0 | $0 | $1,000 |
| Fixed services | $125 | $125 | $1,350 |
| Floor in section 15 | $874 | $1,154 | $1,464 |
| Floor with fixed services | $999 | $1,279 | $2,814 |
| `segments` requests at the maximum flush rate | $103.64 | $103.64 | $141.67 |

## A Medium project costs $19.22 per month and a free project costs $0.64

Table T5 gives the cost of one active project at the $0.50 list in the planning case, once retention is full.

| Line | Small, 5 GB | Medium, 100 GB | Large, 2,000 GB |
| --- | --- | --- | --- |
| Assumed use per month | 10 new templates, 8 dashboard runs, 15 chat requests | 40 new templates, 8 dashboard runs, 200 chat requests | 150 new templates, 8 dashboard runs, 1,500 chat requests |
| NVMe on data nodes | $0.11 | $8.40 | $167.90 |
| Cold volume on R2 | $0.00 | $1.77 | $35.44 |
| R2 requests, cold volume and backups | $0.00 | $0.11 | $2.29 |
| R2 backups and segments | $0.01 | $2.11 | $42.19 |
| `gateway` and `loader` hosts | $0.07 | $1.31 | $26.29 |
| LLM, structuring | $0.27 | $1.07 | $4.01 |
| LLM, chat | $0.16 | $2.19 | $16.42 |
| Stripe fees | $0.00 | $2.25 | $29.31 |
| Total cost | $0.64 | $19.22 | $323.85 |
| Revenue | $0.00 | $47.50 | $707.50 |
| Gross margin | n/a | 60% | 54% |
| Gross margin in the fallback case | n/a | 47% | 37% |
| One-time LLM cost at onboarding | $3.80 (150 templates) | $10.10 (400 templates) | $50.44 (2,000 templates) |

LLM use is $0.44 of a free project's $0.64. The gross profit of one Medium project pays for 44.5 Small free projects. Stripe fees are 2.9% plus $0.30 per charge, 0.7% for Billing, and 0.5% for Tax, 4.1% in total (https://stripe.com/pricing).

## No candidate list meets the rule, and the $0.50 list comes closest

Decision D13 fixes the shape. One meter counts GB ingested, AI use is included, and seats are unlimited. The three candidates start at $0.30, $0.40 and $0.50 per GB for ingest up to 100 GB. They step down to $0.24, $0.32 and $0.40 up to 1,000 GB, and to $0.18, $0.25 and $0.30 above. The first 5 GB are free on every list. The rule recommends the lowest list whose mix margin before the floor is at least 60% in the planning case and at least 30% in the fallback case.

| Measure | $0.30 list | $0.40 list | $0.50 list |
| --- | --- | --- | --- |
| Bill at 100 GB | $28.50 | $38.00 | $47.50 |
| Bill at 2,000 GB | $424.50 | $576.00 | $707.50 |
| Planning: mix margin before the floor | 20.4% | 39.9% | 50.6% |
| Fallback: mix margin before the floor | -5.0% | 21.1% | 35.4% |
| Meets the rule | no | no | no |
| Planning: break-even, Design partners | 33,150 GB, 97.5 paying | 7,400 GB, 21.8 paying | 3,700 GB, 10.9 paying |
| Planning: break-even, Private beta | 46,300 GB, 136.2 paying | 8,800 GB, 25.9 paying | 6,750 GB, 19.9 paying |
| Planning: break-even, Public launch | 40,550 GB, 119.3 paying | 13,700 GB, 40.3 paying | 7,950 GB, 23.4 paying |
| Fallback: break-even, Design partners | none found | 17,700 GB, 52.1 paying | 7,150 GB, 21.0 paying |
| Fallback: break-even, Private beta | none found | 24,700 GB, 72.6 paying | 8,150 GB, 24.0 paying |
| Fallback: break-even, Public launch | none found | 28,050 GB, 82.5 paying | 11,150 GB, 32.8 paying |
| Planning: break-even, Design partners, with fixed services | 34,100 GB, 100.3 paying | 8,050 GB, 23.7 paying | 4,200 GB, 12.4 paying |
| Planning: break-even, Private beta, with fixed services | 47,250 GB, 139.0 paying | 10,000 GB, 29.4 paying | 7,200 GB, 21.2 paying |
| Planning: break-even, Public launch, with fixed services | 80,700 GB, 237.4 paying | 27,100 GB, 79.7 paying | 15,700 GB, 46.2 paying |
| Fallback: break-even, Design partners, with fixed services | none found | 21,150 GB, 62.2 paying | 7,600 GB, 22.4 paying |
| Fallback: break-even, Private beta, with fixed services | none found | 28,150 GB, 82.8 paying | 10,800 GB, 31.8 paying |
| Fallback: break-even, Public launch, with fixed services | none found | 53,550 GB, 157.5 paying | 22,550 GB, 66.3 paying |
| Data nodes doubled for CPU: mix margin, planning and fallback | -17.1% and -75.7% | 12.1% and -31.4% | 28.1% and -7.0% |
| Data nodes doubled for CPU: break-even, Public launch, planning and fallback | none found and none found | 53,500 GB and none found | 14,300 GB and none found |

- **Result.** No candidate meets the rule. The $0.50 list meets the fallback half by 5.4 points and misses the planning half by 9.4 points. The $0.40 list misses both halves, by 20.1 and 8.9 points.
- **The verdict does not rest on the cache assumption.** With a read cache of 5% of NVMe the $0.50 list reaches 55.5% in the planning case, and with no cache 56.6%.
- **What has to be measured.** No single measurement lets the $0.50 list pass (table T9b in the script). `events` content at 45x passes together with one of four other results. With that ratio the read cache may take up to 12.6% of NVMe. With a 5% cache, `events` content has to reach 34.6x, which is a row of 9.3 bytes against the planning 13.5. The storage spike measures the ratio, and the cold volume gate measures the cache a 13-month field query needs.
- **Recommendation.** Take the $0.50 list to design partners and publish no price before the spike and the gate report. If the results fall short, the list starts at $0.64, with bills of $60.80 at 100 GB and $899.80 at 2,000 GB, or the founder accepts a planning margin near 50%.
- **Break-even.** The design partner stage has three to five partners, so it cannot reach the 10.9 paying projects that its break-even needs. Fixed services about double the break-even volume at public launch, and the penetration test is most of that.
- **If CPU doubles the data nodes.** One pair then carries 2,942 GB of monthly ingest in the planning case and 1,517 GB in the fallback case. No candidate keeps a positive margin in the fallback case.
- **Free allowance and free plan.** Keep 5 GB. A free project costs $0.64, and a 1 GB allowance would cut that only to $0.48, because LLM use is most of the cost. Sentry gives 5 GB and PostHog 10 GB (research: market-and-pricing.md). The free plan keeps `logs` for 7 days and `events` for 30 days, and its storage costs $0.0253 per raw GB.

Both retention add-ons are priced per GB ingested, so there is still one meter. The Parquet archive is the nightly export that section 6 defines.

| Add-on | Cost | Price | Margin |
| --- | --- | --- | --- |
| Each extra 30 days of `logs` in ClickHouse | $0.0401 | $0.10 | 60% |
| Each month of Parquet archive in R2 | $0.0019 | $0.01 | 81% |

### The AI allowance is one number for the customer and one budget for the operator

- **Chat allowance, shown to the customer.** The free plan includes 50 chat questions each month. The paid plan includes 100 plus 3 per GB. At the allowance, chat and on-demand dashboard runs pause until the month resets (section 13). Nothing is billed.
- **Structuring budget, kept by the operator.** A free project gets 50 new shapes each month, and a paid project 100 plus 1 per GB. In its first 30 days a project gets 150 on the free plan and 300 plus 1 per GB on the paid plan, which covers the onboarding templates of every project size. Past the budget a new shape keeps its draft spec and waits (sections 10 and 15).
- **Stated margin.** A paying project that spends both limits in full keeps at least 35% in the planning case (table T6d).
- **Other budgets.** Section 10's daily budget stays as the limit on bursts. Spent in full every day it costs $206.71 per month for one project, so the monthly budget is the limit that protects margin. The global budgets per day at the three stages are $60, $180 and $600 for structuring, $10, $30 and $100 for chat, and $5, $15 and $50 for the dashboard agent (table T6e in the script). They are starting values.

| Project | Chat questions, customer-facing | Chat tokens per day at the allowance | New shapes per month, structuring budget | LLM cost at both limits | Share of revenue | Gross margin at both limits | The same in the fallback case |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Small, 5 GB | 50 | 53,242 | 50 | $1.90 | n/a | n/a | n/a |
| Medium, 100 GB | 400 | 425,933 | 200 | $9.74 | 21% | 46% | 33% |
| Large, 2,000 GB | 6,100 | 6,495,483 | 2,100 | $122.93 | 17% | 40% | 23% |

### Where the lists sit in the market

| Vendor | First paid GB | Retention included | 100 GB | 2,000 GB |
| --- | --- | --- | --- | --- |
| PostHog Logs | $0.25 | 14 days | $22.50 | $327.50 |
| ClickStack, list after GA | $0.20 | 30 days | $20.00 | $400.00 |
| SigNoz Cloud | $0.30 | 15 days | $49.00 | $600.00 |
| New Relic, data only | $0.40 | not stated | $0.00 | $760.00 |
| Sentry Logs, Team plan | $0.50 | 30 to 90 days | $76.50 | $1,026.50 |
| Sazabi, Startup plan, ingest only | $0.10 | 30 days | $200.00 | $380.00 |

Table T7 computes monthly bills from list prices (research: market-and-pricing.md). The $0.50 list matches Sentry's price per GB and sits above SigNoz and New Relic. At 2,000 GB its bill is below Sentry's and New Relic's. Table T6b has the bills of the three lists. All three include 396 days of structured history and AI use, which the research shows other vendors sell as credits.

## Public launch breaks even at 7,950 GB per month, and at 15,700 GB with fixed services

The reference mix per 10 paying projects is 9 Medium, 1 Large, and 100 Small free projects. That is 3,400 GB and $1,135.00 of revenue at the $0.50 list. Table T8a is the whole service at the public launch footprint in the planning case. Tables T8b and T8c in the script give the fallback case and the mix's cost by line.

| Total ingest | Paying projects | Free projects | Data nodes | `gateway` and `loader` hosts | Servers | R2 storage | R2 requests | LLM | Stripe | Total cost | Revenue | Gross margin | Gross margin with fixed services |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1,000 GB | 2.9 | 29 | 2 | 2 and 3 | $1,404 | $33 | $144 | $28 | $15 | $1,624 | $334 | -386% | -791% |
| 5,000 GB | 14.7 | 147 | 2 | 2 and 3 | $1,404 | $167 | $147 | $139 | $73 | $1,930 | $1,669 | -16% | -96% |
| 10,000 GB | 29.4 | 294 | 4 | 2 and 3 | $1,898 | $335 | $153 | $277 | $146 | $2,808 | $3,338 | 16% | -25% |
| 50,000 GB | 147.1 | 1,471 | 16 | 8 and 3 | $5,282 | $1,674 | $634 | $1,386 | $728 | $9,705 | $16,691 | 42% | 34% |

R2 storage passes section 15's R2 line of $60 at 1,796 GB of ingest per month, once retention is full. Table T9a ranks 28 inputs by the swing each one causes. These are the top 5 rows and three rows this design added. The ranges are judgment calls, so read the order and not the decimals.

| Rank | Input | Value A | Planning and fallback margin at A | Value B | Planning and fallback margin at B | Swing in planning margin |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | Bytes per line, with the minimum billable size | 120 | 42.5% and 22.1% | 500 | 68.9% and 61.3% | 26.4 points |
| 2 | Data nodes that CPU needs for each one that disk needs | 1 | 50.6% and 35.4% | 2 | 28.1% and -7.0% | 22.5 points |
| 3 | `events` content ratio | 11.9x, only the gain carries over | 38.8% and 9.8% | 45x | 57.7% and 50.8% | 18.9 points |
| 4 | Share escalated to `strong` | half | 53.9% and 38.6% | triple | 37.6% and 22.4% | 16.2 points |
| 5 | New templates per project | half | 52.4% and 37.2% | 5 times | 36.4% and 21.2% | 16.0 points |
| 12 | Records that carry `args` | none | 52.2% and 36.6% | all, at 25 bytes each | 45.4% and 31.4% | 6.8 points |
| 16 | Read cache, share of a data node's NVMe | 5% | 55.5% and 35.4% | 20%, the most section 6 allows | 50.6% and 35.4% | 4.8 points |
| 28 | Parts the monthly delete pass rewrites | 10% | 50.7% and 35.4% | 100% | 50.6% and 35.4% | 0.1 points |

## The limits cover three of the five risks

Table T10a applies each risk to the Medium project.

| Case | LLM cost | Total cost | Gross margin | What changes |
| --- | --- | --- | --- | --- |
| Base | $3.27 | $19.22 | 60% | 200 chat requests, 40 new templates |
| Chat-heavy, no allowance | $55.80 | $71.76 | -51% | 5,000 chat requests |
| Chat-heavy, at the allowance | $5.46 | $21.41 | 55% | 400 chat requests |
| Shapes never stabilize, daily budget only | $208.91 | $224.87 | -373% | section 10's daily budget spent every day |
| Shapes never stabilize, at the monthly budget | $7.55 | $23.50 | 51% | 200 new templates |
| OpenRouter: `fast` at `together/us`, `strong` at Opus 5.5 | $7.99 | $23.94 | 50% | new template $0.0558, chat request $0.0286 |
| OVHcloud raises every server price 87% | $3.27 | $27.67 | 42% | data node $461.89, public launch servers $2,625.48 |

- **A chat-heavy customer.** The allowance holds the margin at 55%. Without it, 5,000 requests turn the project to a loss.
- **Shapes that never stabilize.** The monthly budget holds the margin at 51%. Section 10's daily budget alone would allow $208.91 of LLM cost. Fully dynamic strings and logged exception text cause this case (section 4).
- **Vendor price changes.** Three of the twelve US endpoints were degraded or down when the research read them (research: openrouter-deepseek.md). If the low-price group disappears and the `strong` tier is Opus 5.5, the margin falls to 50%. One report put this year's rise at up to 87% on other server ranges, and the Rise range was exempt (research: us-hosting.md). The Medium project would keep 42%. The only other defense is a change of host.

### A minimum billable size makes revenue follow rows

Cost follows rows, and the meter counts bytes. The planning case stores one record for $0.0343 per 1M records, whatever its size. Table T10b shows the Medium project at three record sizes.

| Bytes per line | Records in 100 GB | Cost before Stripe fees | Bill, no minimum | Margin, no minimum | Billed GB with the minimum | Bill with the minimum | Margin with the minimum | Fallback margin, no minimum | Fallback margin with the minimum |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 80 | 1,250,000,000 | $45.99 | $47.50 | -2% | 250.0 | $107.50 | 53% | -41% | 35% |
| 120 | 833,333,333 | $31.77 | $47.50 | 28% | 166.7 | $74.17 | 53% | 2% | 36% |
| 250 | 400,000,000 | $16.98 | $47.50 | 60% | 100.0 | $47.50 | 60% | 47% | 47% |

- **The rule, and why 200.** The billable size of a record is the larger of its measured size and 200 bytes. Section 13 defines the measured size. With a minimum of 150 bytes the margin at 80 bytes per line is 40%, and with 250 bytes it is 61%. A minimum above the usual record would raise every customer's bill. At 200 bytes a record costs the customer $0.10 per 1M records at the first price step, and Dash0 charges $0.60 (research: market-and-pricing.md).
- **What the model leaves out.** It gives every record of a project the same size. A real project has short records too, so the minimum adds revenue that no table counts.

## What production must measure

Each row replaces an assumption with a measurement. Rerun the script with the measured values every month. The margin page of the admin console in section 13 allocates storage and compute with the unit costs of table T2a.

| Model input | Measurement | Source |
| --- | --- | --- |
| `BYTES_PER_LINE`, and the share of records under the minimum | Bytes and records per project | The usage ledger (section 13) and `template_counts_1m` (section 6) |
| `LOGS_RATIO`, `ARGS_RECORD_SHARE`, `ARGS_BYTES_PER_RECORD`, `EVENTS_CONTENT_RATIO`, `EVENTS_ID_BYTES`, `EVENTS_GEN_BYTES`, both rollup inputs, `TEXT_INDEX_OVERHEAD` | Compressed bytes per row, for each table, column and index | The storage spike (section 21), then `system.parts` and `system.parts_columns` (https://clickhouse.com/docs/operations/system-tables/parts) |
| `READ_CACHE_SHARE` | The cache size at which a 13-month field query meets its 15-second budget | The cold volume gate (section 21) |
| `TABLE_FILES`, `PARTS_PER_PARTITION`, `R2_UPLOAD_PART_MB`, `R2_READ_REQUEST_MB`, `COLD_REWRITES_PER_PART`, `COLD_QUERY_READ_SHARE` | Class A and Class B requests of each step, and parts per partition | The cold volume gate, then the Cloudflare invoice and `system.parts` |
| `DELETE_PASS_PART_SHARE`, `SEGMENT_BUSY_SHARE` | Parts rewritten by each monthly delete job and its run time. Segment writes, listings and reads per stream | The job's audit record (section 14), `gateway` and `loader` counters, and the Class A alert of section 15 |
| `DATA_NODE_CPU_FACTOR`, `HOST_CORES`, `GATEWAY_LINES_PER_CORE_SECOND`, `LOADER_LINES_PER_CORE_SECOND` | CPU per process and per data node at the sustained rate and in the burst | The load tests and Mesh gates of section 17, then `/metrics` (section 15) |
| Model calls per 1M lines, tokens per call, shares escalated, chat requests per project | `llm_calls_total`, `records_total`, and tokens, cost, `tier` and `purpose` for every call | `loader` counters (section 6), `llm_calls` rows (section 10) and `chat_turns` rows (section 9) |
| `FIXED_SERVICES`, `PEN_TEST`, `FREE_PER_PAID`, server prices | Quotes and invoices, projects by plan | The vendors, Postgres, Stripe and OVHcloud |

## Work this section creates

- **Storage spike reports bytes per row.** Size M. It loads real logs into the section 6 schema and reports each column of `logs`, `events` and the rollups, with `args` and `gen`. It blocks the price list.
- **Cold volume gate reports requests and cache size.** Size M. It counts the R2 requests of a move, a merge, a monthly delete pass and a backup, and it finds the smallest cache that holds the cold-query budget. It blocks the price list.
- **Load test reports data-node CPU.** Size M. Depends on section 17. It replaces `DATA_NODE_CPU_FACTOR` and the reserved cores for `api` and `worker`.
- **Delete pass scheduled before the monthly full backup.** Size S. Depends on sections 14 and 15.
- **Minimum billable size in `billable_bytes`, and the chat allowance and structuring budgets in `llm` and `api`.** Size M. Depends on sections 9, 10, 13 and 15.
- **Monthly rerun of the script with measured inputs.** Size S. Depends on the `llm_calls` rows and the margin page.
- **Founder only.** Get quotes for the five fixed services and the penetration test. Choose a list from table T6b once the spike and the gate report. Decide on the 12-month OVHcloud commitment, the one wall-clock item in this section.
