# US hosting fact sheet for a self-hosted ClickHouse logging service

Researched 2026-11-26. Status key: **v** = verified, read on the source in this session. **u** = unverified (secondary source, search snippet, or memory). **nf** = not found. Sources are `[Sn]`, listed at the end. Prices are list prices before tax. Monthly = hourly x 730 where a provider bills hourly.

Market context (v): memory and SSD costs drove large 2026 price rises. Hetzner raised prices on 2026-04-01 and again for new orders on 2026-06-15 [S5][S6]. OVHcloud raised option prices on 2026-07-01, server prices on 2026-08-11, and existing subscriptions from 2026-10-01 [S14]. Any price older than mid-2026 is stale.

## 1. Hetzner in the US (Ashburn `ash`, Hillsboro `hil`)

| Product | In US? | Fact | Status |
|---|---|---|---|
| Shared vCPU (CPX, AMD) | Yes | CPX11 2c/2GB/40GB EUR 17.99, CPX21 3c/4GB/80GB EUR 32.49, CPX31 4c/8GB/160GB EUR 62.99, CPX41 8c/16GB/240GB EUR 120.99, CPX51 16c/32GB/360GB EUR 238.49. Traffic 1/2/3/4/5 TB | v [S2] |
| Dedicated vCPU (CCX, AMD) | Yes | CCX13 2c/8GB/80GB EUR 43.99, CCX23 4c/16GB/160GB EUR 87.99, CCX33 8c/32GB/240GB EUR 141.49, CCX43 16c/64GB/360GB EUR 279.99, CCX53 32c/128GB/600GB EUR 538.99, CCX63 48c/192GB/960GB EUR 860.49. Traffic 1/2/3/4/6/8 TB (EU gets 20 to 60 TB) | v [S3] |
| Arm (CAX) and Intel shared (CX) | No | EU only | v [S1] |
| Volumes | Yes | 10 GB to 10 TB, triple replicated. Limits 5,000 IOPS sustained (7,500 burst), 200 MB/s sustained (300 burst) | v [S4] |
| Volume price | Yes | Not on any primary page fetched. A blog reports EUR 0.0572/GB-month | u [S6] |
| Private networks | Yes | Available. One network cannot span `us-east` and `us-west` zones | v [S1] |
| Load balancers | Yes | LB11 EUR 7.49, LB21 EUR 21.49, LB31 EUR 42.99 | v [S7] |
| Object Storage | **No** | Endpoints exist only for fsn1, nbg1, hel1 | v [S1][S8] |
| Dedicated servers (Robot) | **No** | "you cannot order dedicated root servers" in Ashburn, Hillsboro or Singapore | v [S1] |
| Traffic overage | Yes | Page shows EUR 1.00 per additional TB (the extract garbled the unit, confirm) | u [S2][S3] |

Largest local NVMe in the US is 960 GB (CCX63). A 1 to 2 TB ClickHouse node therefore needs Volumes, capped at 5,000 IOPS. Both plan pages showed "This product is currently unavailable" on every Create button on 2026-11-26 (v [S2][S3]). A status notice on limited cloud capacity has run since 2026-06-26 (u [S6]). Hetzner is not a credible US host for the data nodes.

## 2. US bare metal and low-cost cloud: closest ClickHouse data node

| Provider | Closest server | Price/mo | NVMe | Private net | Bandwidth, overage | US sites | Provisioning | API, Terraform | Status |
|---|---|---|---|---|---|---|---|---|---|
| OVHcloud US, Rise-5 | EPYC 7413 24c/48t, 128 GB DDR4 | $199 + $48 = **$247** | 2x1.92 TB (default 2x960 GB at $199) | vRack free, 1 Gbps (2 Gbps +$23) | 1 Gbps unmetered, no overage | Vint Hill VA, Hillsboro OR | nf | Yes, `ovh/ovh` 2.26.0 (2026-11-25) | v [S10][S11][S18] |
| OVHcloud US, Rise-4 | EPYC 7313 16c/32t, 64 GB DDR4 | $200 + $48 = $248 | 2x1.92 TB | same | same | same | nf | same | v [S10] |
| OVHcloud US, Advance-2 (2024) | EPYC 4344P 8c/16t, 64 GB DDR5 | $198, or $368 with 2x960 GB + 2x1.92 TB | 2x960 GB base | vRack free, 25 Gbps | 3 Gbps unmetered | same | nf | same | v [S12][S13] |
| OVHcloud US, Advance-4 (2024) | EPYC 4584PX 16c/32t, 64 GB DDR5 | $325, or $495 with 2x960 GB + 2x1.92 TB | 2x960 GB base | 25 Gbps | 3 Gbps unmetered | same | nf | same | v [S12][S13] |
| Vultr bare metal `vbm-8c-64gb-amd` | EPYC 4345P 8c/16t, 64 GB | **$365** | 2x1.9 TB | VPC and VPC 2.0 on bare metal (needs 2 NICs, may need a ticket) | 10 TB. Overage $0.01/GB | Chicago, Dallas, Seattle, Atlanta, Silicon Valley for this plan | nf | Yes, `vultr/vultr` 2.33.2 | price v [S19]. VPC and overage u [S20] |
| Latitude.sh `m4.metal.medium` | EPYC 9124 16c, 128 GB | **$456** ($0.62/h) | 2x480 GB + 2x1.9 TB | Private networks exist, price nf | 20 TB out, inbound free. Extra $1.25/TB in 10 TB packs. Page also lists $0.01/GB overage (conflict) | 8 US sites. Per-plan availability nf | nf | Yes, `latitudesh/latitudesh` 4.8.1 | v [S15][S16][S17] |
| Latitude.sh `f4.metal.small` | EPYC 4484PX 12c, 96 GB | $398 | 2x960 GB | same | same | same | nf | same | v [S15] |
| phoenixNAP `s4.c3.medium` | EPYC 4345P, 128 GB | $0.57/h = $416.10 hourly. Reserved price nf | 2x2 TB | nf | 15 TB included. Overage nf | nf on page | nf | Yes, `phoenixnap/pnap` 0.34.3 | v [S21] |
| Hivelocity | Xeon E-2388G 8c/16t, 128 GB | $461 | 7.68 TB NVMe | VLAN self-service | 20 TB at 10 Gbps | nf | "Instant" claimed | API yes. Terraform provider last published 2023-08-21 | v [S22][S18] |
| DigitalOcean Storage-Optimized | 8 vCPU, 64 GiB | $524 | 1,170 GiB | VPC free | 7,000 GiB pooled. Overage $0.01/GiB | region list nf | minutes (u) | Yes, 2.109.0 | v [S23][S24] |
| Akamai (Linode) G8 Dedicated 64x16 | 16 vCPU, 64 GB | $0.84/h = $613.20 | 640 GB only | nf | 0 TB included on G8. $0.005/GB | nf | minutes (u) | Yes, `linode/linode` 4.10.0 | v [S25] |
| Hetzner Cloud CCX43 | 16 vCPU, 64 GB | EUR 279.99 + volume | 360 GB local, rest on Volumes | Yes | 4 TB | Ashburn, Hillsboro | unavailable | Yes, 1.70.2 | v [S3] |

Other finds: Vultr `vbm-8c-132gb-v2` (Xeon E-2388G, 128 GB, 2x1.92 TB NVMe) costs $350 and is offered in New Jersey, Dallas, Atlanta, Silicon Valley, Miami (v [S19]). OVHcloud US Rise-1 (Xeon-E 2386G 6c/12t, 32 GB, 2x512 GB NVMe, vRack) at $70 is the cheapest small node with private networking (v [S10]). No provider outside the list beat OVHcloud Rise on a verified page.

OVHcloud caveats (v): install fee equals one month ($199 for Rise-5) and is waived on a 12-month commitment [S10][S11]. Rise, So You Start and Kimsufi were exempt from the H2 2026 rise [S14]. Rise-LE cards showed "Coming Soon" [S11]. OVHcloud US uses its own account and API host (`us.ovhcloud.com`).

## 3. AWS reference, us-east-1, Linux (price list published 2026-11-24 to 2026-11-26)

| Item | On-demand $/h | Monthly | 1-yr standard RI, no upfront $/h | Monthly | Status |
|---|---|---|---|---|---|
| i4i.2xlarge (8 vCPU, 64 GiB, 1x1,875 GB NVMe) | 0.686 | 500.78 | 0.445 | 324.85 | v [S26][S27] |
| i7ie.2xlarge (8 vCPU, 64 GiB, 2x2,500 GB NVMe) | 1.0396 | 758.91 | nf | nf | v [S26] |
| i8g.2xlarge (Graviton, 8 vCPU, 64 GiB, 1,875 GB) | 0.6864 | 501.07 | nf | nf | v [S26] |
| i4i.4xlarge (16 vCPU, 128 GiB, 3,750 GB) | 1.373 | 1,002.29 | 0.891 | 650.43 | v [S26][S27] |
| t4g.medium (2 vCPU, 4 GiB), Keeper | 0.0336 | 24.53 | 0.0211 | 15.40 | v [S26][S27] |
| c7g.xlarge (4 vCPU, 8 GiB), app | 0.145 | 105.85 | 0.0955 | 69.72 | v [S26][S27] |
| RDS PostgreSQL db.m8g.xlarge Multi-AZ (4 vCPU, 16 GiB) | 0.672 | 490.56 | 0.450 | 328.50 | v [S28] |
| RDS PostgreSQL db.m7g.xlarge Multi-AZ | 0.674 | 492.02 | 0.519 | 378.87 | v [S28] |
| RDS gp3 storage | $0.115/GB-mo Single-AZ, $0.23/GB-mo Multi-AZ | | | | v [S28] |
| S3 Standard | $0.023/GB-mo first 50 TB = $23.55/TB. PUT $0.005 per 1,000. GET $0.0004 per 1,000 | | | | v [S29] |
| Data transfer | In $0. Out $0.09/GB first 10 TB after 100 GB free. Between AZs $0.01/GB each side | | | | v [S30] |

Startup credits (v [S31]): AWS Activate Founders gives $1,000, up to $5,000 for selected self-funded startups. Activate Portfolio gives up to $200,000 and needs an Org ID from an accelerator or investor. Eligibility is pre-Series B and founded within 10 years. Expiry terms nf.

## 4. Compliance

| Provider | SOC 2 Type II | ISO 27001 | HIPAA BAA | Where to get the report | Status |
|---|---|---|---|---|---|
| Hetzner | Not listed | Yes, ISO 27001:2022, scope is Nuremberg, Falkenstein, Helsinki only. US sites not in scope | Not addressed | docs.hetzner.com certificates page | v [S9] |
| OVHcloud US | Yes, SOC 1, 2, 3 Type 2 | Yes, 27001:2022 plus 27017, 27018, 27701 | HIPAA/HITECH listed for US data centers. BAA not mentioned | SOC 3 offered to prospects. SOC 2 process nf | v [S32] |
| Latitude.sh | Trust Center shows a SOC 2 Type II badge and a final report file. An update dated 2025-10-01 says the auditor needed more time | ISO 27001:2013 listed | Not listed | trust.latitude.sh, access request | v [S33], status unclear |
| Vultr | SOC 2+ (HIPAA) Type II, annual | 27001:2022, 27017, 27018 | Request from sales | Console, Trust and Compliance menu | u [S20] (page returned 403) |
| DigitalOcean | Yes, plus SOC 3, auditor Schellman | Data centers only | Not on page | cloud.digitalocean.com/trust/security-reports | v [S34] |
| Akamai (Linode) | nf | nf | nf | trust.akamai.com did not render | nf |
| phoenixNAP | SOC 1 and SOC 2 audited | nf | BAA offered on its HIPAA page | nf | u [S35] |
| Hivelocity | nf | nf | nf | compliance page returned 404 | nf |
| AWS | Yes | Yes | Yes | AWS Artifact | u (not fetched) |
| Neon | SOC 2 on Scale plan | nf | Yes, Scale plan, self-serve | nf | v [S36] |
| Supabase | Team and Enterprise | nf | Paid add-on, Team and Enterprise | nf | v [S37] |
| Crunchy Bridge | SOC 2 Type 2 | nf | HIPAA listed | nf | v [S38] |

Latitude.sh terms now point to the Megaport Global Services Agreement (v [S33b]). Ask for the current SOC 2 Type II report before shortlisting it.

## 5. Postgres (target 4 vCPU, 16 GB, primary plus one replica)

| Option | Price/mo | US regions | Private connectivity | HA terms | Status |
|---|---|---|---|---|---|
| Neon Launch | 4 CU always-on = 2,920 CU-h x $0.106 = $309.52 per compute, plus $0.35/GB-mo. A replica is a second compute | AWS regions, list nf | None on Launch | No SLA on Launch | v [S36] |
| Neon Scale | 2,920 x $0.222 = $648.24 per compute | same | Private networking, $0.01/GB both ways | Uptime SLA included, percentage nf | v [S36] |
| Supabase | Pro $25 + XL compute (4 vCPU, 16 GB) $210 = $235. Replica price nf | nf | PrivateLink on Team ($599) and Enterprise | Uptime SLA on Enterprise only | v [S37] |
| PlanetScale Postgres | No 4 vCPU/16 GB SKU. PS-160 (2 vCPU, 16 GiB, 1 primary + 2 replicas) $286 arm64, $349 x86. PS-320 (4 vCPU, 32 GiB) $570 arm64 | Priced for AWS us-east-1 | nf | 3 nodes by default | v [S39] |
| Crunchy Bridge | Standard-16 $280 on AWS, storage $0.10/GB-mo. HA price nf (a third party says HA doubles it) | AWS, Azure, GCP. Regions nf | "private networking", method nf | nf | v [S38] |
| DigitalOcean Managed PG | 16 GiB/6 vCPU $244.35 per node. 8 GiB/4 vCPU $122.10. Standby assumed same price | DO regions | VPC | Standby nodes 0 to 2 | v [S40], standby price u |
| Akamai Managed PG | Dedicated 16 GB/8 core G6: $273 (1 node), $590 (2), $819 (3) | nf | nf | 2 or 3 nodes | v [S41] |
| Vultr Managed PG | nf (public plan API returned no rows) | | | | nf |
| OVHcloud US, Latitude.sh managed PG | OVHcloud nf. Latitude.sh is quote only | | | | v [S42] |
| AWS RDS Multi-AZ | $490.56 on demand, $328.50 1-yr, plus storage | us-east-1 | VPC only | Multi-AZ standby | v [S28] |

Every third-party service above runs inside AWS, GCP or Azure. From a non-hyperscaler host it is reached over the public internet with TLS, because PrivateLink does not extend outside AWS (inference, u). Self-managed comparison: two OVHcloud Rise-1 servers running Patroni and pgBackRest cost 2 x $70 = $140 with 6 cores and 32 GB each on the same vRack, against $235 to $650 managed, at the price of owning failover, upgrades and restore drills.

## 6. Object storage

| Store | $/TB-month | Egress | Operations | Minimum duration | US placement | Status |
|---|---|---|---|---|---|---|
| Cloudflare R2 Standard | $15 ($0.015/GB) | Free | Class A $4.50/M, Class B $0.36/M. Free 1M A, 10M B, 10 GB | None | `us` jurisdiction, fixed at bucket creation, endpoint `<account>.us.r2.cloudflarestorage.com`. Location hints are best effort only | v [S43][S44] |
| Cloudflare R2 Infrequent Access | $10 | Free, retrieval $0.01/GB | A $9.00/M, B $0.90/M | 30 days | same | v [S43] |
| Backblaze B2 | $6.95 | Free up to 3x stored, then $0.01/GB. Free via Cloudflare | Class A, B, C free. Class D $0.004 per 10,000 | None | regions nf | v [S45] |
| Wasabi | $7.99 | "No charge for egress or API requests" (fair-use ratio policy not on page) | None | 90 days, 1 TB minimum | regions nf | v [S46] |
| OVHcloud US Object Storage Standard | $0.00001111/GB-h x 730 x 1,000 = $8.11 | Outbound listed at $0 | nf | None on Standard | US regions (u) | v [S47] |
| Latitude.sh Object Storage | $8.50 standard, $24 high performance | Free | No retrieval charge | nf | locations nf | v [S48] |
| Vultr Object Storage | $18 base incl. 1 TB and 1 TB transfer, then $0.018/GB. Transfer $0.01/GB | | | nf | nf | u [S20] |
| DigitalOcean Spaces | $5 base incl. 250 GiB and 1 TiB out, then $0.02/GiB = $20/TB. Egress $0.01/GiB. Cold $0.007/GiB | | | nf | US regions | v [S49] |
| Akamai Object Storage | $5 base incl. 250 GB, then $0.02/GB. Egress $0.005/GB after 1 TB | | nf | nf | nf | v [S50] |
| AWS S3 Standard | $23.55 | $0.09/GB | PUT $5/M, GET $0.40/M | None | us-east-1 | v [S29][S30] |
| Hetzner Object Storage | Not offered in the US | | | | | v [S8] |

ClickHouse compatibility with R2. No ClickHouse issue naming R2 as broken for `s3` disks or `BACKUP ... TO S3` was found (searched ClickHouse docs, GitHub issue search terms, Altinity clickhouse-backup). The ClickHouse backup page states no endpoint requirements and shows only AWS (v [S51]). R2 gaps that can matter (v [S52][S53]): no object tagging, no bucket versioning, no object lock, only `STANDARD` and `STANDARD_IA` classes, region must be `auto`, checksums limited (CRC64NVME full-object only, others composite only), 1 write per second to the same key, 10,000 parts, 5 GiB single PUT. Several other tools broke on R2 after AWS SDKs began sending default CRC32 checksums (u [S54]). R2 has required equal-size multipart parts, for which ClickHouse has a strict part size setting (u, from memory). Treat R2 as "works after a test", not as certified. Run a backup, an incremental backup and a full restore of a multi-GB table before relying on it.

## 7. Network path to Cloudflare

| Host | Proxy traffic in (Cloudflare to origin) | Origin responses and uploads to R2 | R2 to host | Status |
|---|---|---|---|---|
| OVHcloud US | Free, unmetered | Free, unmetered at 1 Gbps (Rise) or 3 Gbps (Advance) | Free | v [S12][S10] |
| Vultr | Free (u) | Counts against 10 TB per bare metal server, then $0.01/GB (u) | Free | v [S19], rates u |
| Latitude.sh | Free, "unlimited inbound" | Counts against 20 TB per server | Free | v [S15][S16] |
| DigitalOcean | Free | Counts against pooled allowance, then $0.01/GiB | Free | v [S24] |
| Hetzner US | Free (u) | Counts against 1 to 8 TB per server | Free | v [S3] |
| AWS | $0 | **$0.09/GB** after 100 GB. R2 does not remove this | Free | v [S30] |

R2 charges no egress on its side (v [S43]). The Bandwidth Alliance page fetched named only Oracle, Tencent, Alibaba, Zenlayer and Cherry Servers (v [S55]). No waiver for the candidates above was found.

## 8. Reliability signals

| Provider | SLA | 2025 to 2026 events | Status |
|---|---|---|---|
| Hetzner | nf | Price rises 2026-04-01 (existing and new) and 2026-06-15 (new orders). US cloud rose most, about 158% on average per heise. Capacity limits since 2026-06-26 | v [S5], figures u [S6] |
| OVHcloud | 99.95% on Advance. Rise nf | Three-step 2026 repricing. Reported up to 87% on Gen 2026 servers. Rise exempt | v [S12][S14], percentage u [S56] |
| Latitude.sh | nf (SLA page 404) | Now under Megaport terms. SOC 2 report timing unclear | v [S33][S33b] |
| Vultr | nf (page 403) | None found | nf |
| DigitalOcean, Akamai, phoenixNAP, Hivelocity | nf | Akamai G8 plans include no transfer | v [S25] |
| Equinix Metal | Shut down | Sunset on 2026-06-30. Docs removed 2026-10-01 | u [S57] |
| Cloudflare | nf | BYOIP routing incident on 2026-02-20 | u [S58] |
| AWS | nf | us-east-1 incidents reported in February and May 2026 | u [S58] |

## 9. Worked monthly totals (object storage on R2)

Assumptions, all mine. (a) 730 hours per month. (b) R2 Standard 2 TB = 2,000 GB x $0.015 = **$30.00**, operations inside or near the free tier. (c) Small roles are 3 Keeper, 3 app, 1 proxy, 2 Postgres, self-managed unless stated. (d) Outbound is 0.2 TB of responses plus 1 TB of uploads to R2 per month, inside every non-AWS allowance. (e) No install fees, no tax, no commitment discount. (f) Data nodes use the nearest listed plan, so capacity differs between columns.

| Line | OVHcloud US | Vultr | Latitude.sh | DigitalOcean | AWS on-demand | AWS 1-yr RI |
|---|---|---|---|---|---|---|
| 2 data nodes | Rise-5 + 2x1.92 TB: 2 x $247 = 494.00 | `vbm-8c-64gb-amd`: 2 x $365 = 730.00 | `m4.metal.medium`: 2 x $456 = 912.00 | SO 8 vCPU/64 GiB: 2 x $524 = 1,048.00 | i4i.2xlarge: 2 x 500.78 = 1,001.56 | 2 x 324.85 = 649.70 |
| 3 Keeper | Rise-1: 3 x $70 = 210.00 | `vhp-2c-4gb`: 3 x $24 = 72.00 | `vm.mini` 2c/8GB: 3 x $37 = 111.00 | Basic 2c/4GB: 3 x $24 = 72.00 | t4g.medium: 3 x 24.53 = 73.58 | 3 x 15.40 = 46.21 |
| 3 app | Rise-1: 3 x $70 = 210.00 | `vhp-4c-8gb`: 3 x $48 = 144.00 | `vm.small` 4c/16GB: 3 x $69 = 207.00 | Basic 4c/8GB: 3 x $48 = 144.00 | c7g.xlarge: 3 x 105.85 = 317.55 | 3 x 69.72 = 209.15 |
| Proxy | Rise-1: 70.00 | `vhp-2c-4gb`: 24.00 | `vm.mini`: 37.00 | Basic 2c/4GB: 24.00 | t4g.medium: 24.53 | 15.40 |
| Postgres x2 | Rise-1: 2 x $70 = 140.00 | `voc-g-4c-16gb`: 2 x $120 = 240.00 | `vm.small`: 2 x $69 = 138.00 | Managed 16 GiB: 2 x 244.35 = 488.70 | RDS m8g.xlarge Multi-AZ 490.56 + 100 GB x 0.23 = 513.56 | 328.50 + 23.00 = 351.50 |
| Boot disks | included | included | included | included | 7 nodes x 30 GB gp3 x $0.08 (u) = 16.80 | 16.80 |
| Private network | 0 | 0 (u) | nf, assumed 0 | 0 | cross-AZ 2,000 GB x $0.02 = 40.00 | 40.00 |
| Internet egress | 0 | 0 | 0 | 0 | (1,200 - 100) GB x $0.09 = 99.00 | 99.00 |
| R2, 2 TB | 30.00 | 30.00 | 30.00 | 30.00 | 30.00 | 30.00 |
| **Total** | **$1,154.00** | **$1,240.00** | **$1,435.00** | **$1,806.70** | **$2,116.58** | **$1,457.76** |
| Data node size | 24c, 128 GB, 3.84 TB raw | 8c, 64 GB, 3.8 TB raw | 16c, 128 GB, 3.8 TB raw | 8 vCPU, 64 GiB, 1.17 TB | 8 vCPU, 64 GiB, 1.875 TB | same |
| $ per GB at 2 TB/mo | 0.577 | 0.620 | 0.718 | 0.903 | 1.058 | 0.729 |

Sums. OVHcloud 494 + 210 + 210 + 70 + 140 + 30 = 1,154. Vultr 730 + 72 + 144 + 24 + 240 + 30 = 1,240. Latitude.sh 912 + 111 + 207 + 37 + 138 + 30 = 1,435. DigitalOcean 1,048 + 72 + 144 + 24 + 488.70 + 30 = 1,806.70. AWS on-demand 1,001.56 + 73.58 + 317.55 + 24.53 + 513.56 + 16.80 + 40 + 99 + 30 = 2,116.58. AWS 1-yr 649.70 + 46.21 + 209.15 + 15.40 + 351.50 + 16.80 + 40 + 99 + 30 = 1,457.76.

Consolidated OVHcloud variant: Keeper, app and proxy share three Rise-1 servers (6c/12t and 32 GB each), Postgres on two more. 494 + 5 x 70 + 30 = **$874.00**, or $0.437 per GB at 2 TB/mo.

Margin warning. At 2 TB per month the fixed footprint costs $0.44 to $1.06 per GB, at or above the $0.10 to $0.50 selling price. The footprint is sized for far more than 2 TB. Break-even on the $1,154 build is 1,154 / 0.30 = 3,847 GB per month at $0.30/GB and 11,540 GB at $0.10/GB.

## 10. Ranking for a solo operator automating with agents

1. **OVHcloud US, Rise range.** It wins on price by a wide margin for the hardware (24 cores, 128 GB, 2x1.92 TB for $247), with unmetered traffic, free vRack, a current Terraform provider and SOC 2, ISO 27001 and HIPAA listed for US data centers. It loses points for 1 Gbps private links, older DDR4 EPYC hardware, an install fee or 12-month commitment, unknown delivery time, and three repricing steps in 2026.
2. **Vultr.** It wins on automation, with bare metal, hourly VMs, VPC and managed services behind one public API in nine US metros, and data nodes that ship with 2x1.9 TB NVMe. It loses on price (7% above OVHcloud for a third of the cores), a 10 TB transfer cap per server, and VPC on bare metal that can need a support ticket.

Latitude.sh is third. Its list price is highest of the three and its SOC 2 report status is unclear. Its pricing page claims reserved yearly rates far below hourly, without publishing them (v [S42]), so a quote could change the order.

## Assumptions checked

| Assumption | Verdict | Evidence |
|---|---|---|
| Hetzner has no dedicated servers and no object storage in the US | **True** | [S1][S8] |
| US bare metal from OVHcloud or Latitude.sh costs a small fraction of the AWS build | **Partly true** | Whole build: OVHcloud is 55% of AWS on-demand and 79% of AWS 1-yr. Latitude.sh is 68% and 98%. Per data node OVHcloud is $247 against $500.78 for a third of the cores and half the RAM. The gap widens with egress and scale, but it is not a small fraction at this size |
| R2 works as the S3 store for ClickHouse backups from any host with no egress fee | **Partly true** | R2 charges no egress [S43]. Uploads are the host's egress, which costs $0.09/GB from AWS and is free or inside the allowance elsewhere. Compatibility is undocumented by ClickHouse and R2 lacks tagging, versioning and object lock [S52]. Test before relying on it |

## Sources

- [S1] https://docs.hetzner.com/cloud/general/locations/
- [S2] https://www.hetzner.com/cloud/regular-performance/
- [S3] https://www.hetzner.com/cloud/general-purpose/
- [S4] https://docs.hetzner.com/cloud/volumes/overview/
- [S5] https://www.hetzner.com/pressroom/statement-price-adjustment
- [S6] https://heise.de/-11333037 and https://betterstack.com/community/guides/web-servers/hetzner-cloud-review/ (search summaries). Official table https://docs.hetzner.com/general/infrastructure-and-availability/price-adjustment/ returned 404
- [S7] https://www.hetzner.com/cloud/load-balancer/
- [S8] https://docs.hetzner.com/storage/object-storage/overview/
- [S9] https://www.hetzner.com/unternehmen/zertifizierung/
- [S10] https://us.ovhcloud.com/engine/apiv6/order/catalog/public/eco?ovhSubsidiary=US (public catalog JSON)
- [S11] https://eco.us.ovhcloud.com/rise/
- [S12] https://us.ovhcloud.com/bare-metal/advance/ and https://us.ovhcloud.com/bare-metal/prices/
- [S13] https://us.ovhcloud.com/engine/apiv6/order/catalog/public/baremetalServers?ovhSubsidiary=US
- [S14] https://us.ovhcloud.com/resources/blog/dedicated-servers-price-change-for-the-second-half-of-2026/
- [S15] https://www.latitude.sh/pricing  [S16] https://www.latitude.sh/network/pricing  [S17] https://www.latitude.sh/locations
- [S18] https://registry.terraform.io/v1/providers/{ovh/ovh, vultr/vultr, latitudesh/latitudesh, phoenixnap/pnap, hivelocity/hivelocity, digitalocean/digitalocean, linode/linode, hetznercloud/hcloud}
- [S19] https://api.vultr.com/v2/plans-metal , https://api.vultr.com/v2/plans , https://api.vultr.com/v2/regions (public API)
- [S20] Search summaries of https://www.vultr.com/legal/compliance/ , https://docs.vultr.com/products/compute/bare-metal/networking/vpc-2 , https://www.vultr.com/products/object-storage/ (vultr.com pages returned 403)
- [S21] https://phoenixnap.com/bare-metal-cloud/instances and https://phoenixnap.com/bare-metal-cloud/pricing
- [S22] https://www.hivelocity.net/dedicated-servers/
- [S23] https://www.digitalocean.com/pricing/droplets
- [S24] https://docs.digitalocean.com/platform/billing/bandwidth/
- [S25] https://www.akamai.com/cloud/pricing/cpu
- [S26] https://b0.p.awsstatic.com/pricing/2.0/meteredUnitMaps/ec2/USD/current/ec2-ondemand-without-sec-sel/US%20East%20(N.%20Virginia)/Linux/index.json
- [S27] https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonEC2/current/us-east-1/index.csv
- [S28] https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonRDS/current/us-east-1/index.csv
- [S29] https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonS3/current/us-east-1/index.csv
- [S30] https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AWSDataTransfer/current/us-east-1/index.csv
- [S31] https://aws.amazon.com/startups/credits
- [S32] https://us.ovhcloud.com/compliance/
- [S33] https://trust.latitude.sh  [S33b] https://www.latitude.sh/legal/terms
- [S34] https://www.digitalocean.com/trust/certification-reports
- [S35] Search summary of https://phoenixnap.com/compliance/hipaa-compliant-hosting
- [S36] https://neon.com/pricing
- [S37] https://supabase.com/pricing
- [S38] https://www.crunchydata.com/pricing
- [S39] https://planetscale.com/pricing
- [S40] https://www.digitalocean.com/pricing/managed-databases
- [S41] https://www.akamai.com/cloud/pricing/databases
- [S42] https://www.latitude.sh/pricing/databases and https://www.latitude.sh/pricing/virtual-machines
- [S43] https://developers.cloudflare.com/r2/pricing/  [S44] https://developers.cloudflare.com/r2/reference/data-location/
- [S45] https://www.backblaze.com/cloud-storage/pricing
- [S46] https://wasabi.com/pricing
- [S47] https://us.ovhcloud.com/engine/apiv6/order/catalog/public/cloud?ovhSubsidiary=US
- [S48] https://www.latitude.sh/pricing/storage
- [S49] https://www.digitalocean.com/pricing/spaces-object-storage
- [S50] https://www.akamai.com/cloud/pricing/object-storage
- [S51] https://clickhouse.com/docs/operations/backup/s3_endpoint
- [S52] https://developers.cloudflare.com/r2/api/s3/api/  [S53] https://developers.cloudflare.com/r2/platform/limits/
- [S54] Search summaries: meta.discourse.org R2 multipart threads, https://github.com/Altinity/clickhouse-backup/issues/447
- [S55] https://www.cloudflare.com/bandwidth-alliance/
- [S56] https://theregister.com/off-prem/2026/08/11/ovh-cloud-warns-of-87-price-hikes-to-help-it-cover-rampocalypse-costs/5285867 (search summary)
- [S57] https://docs.equinix.com/releases/end-of-life/recently-completed-eol (search summary)
- [S58] Search summaries: blog.cloudflare.com 2026-02-20 outage post, tech-insider.org us-east-1 2026 articles
