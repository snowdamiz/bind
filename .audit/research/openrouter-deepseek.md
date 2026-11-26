# OpenRouter + DeepSeek V4.1 Flash 1017 fact sheet

Snapshot taken 2026-11-26. Prices and stats on OpenRouter move daily, so re-read before pricing a contract.
`V` = verified (read on the source this session). `U` = unverified. `D` = derived by me from verified numbers.

Source keys: [M] https://openrouter.ai/api/v1/models · [E] https://openrouter.ai/api/v1/models/deepseek/deepseek-v4.1-flash-1017/endpoints · [EU] https://us.openrouter.ai/api/v1/models/deepseek/deepseek-v4.1-flash-1017/endpoints · [Z] https://openrouter.ai/api/v1/endpoints/zdr · [ZU] https://us.openrouter.ai/api/v1/endpoints/zdr · [P] https://openrouter.ai/api/v1/providers · [PG] https://openrouter.ai/deepseek/deepseek-v4.1-flash-1017 (embedded page data) · [R] https://openrouter.ai/docs/guides/routing/provider-selection.md · [ZD] https://openrouter.ai/docs/guides/features/zdr.md · [IR] https://openrouter.ai/docs/guides/features/in-region-routing.md · [DC] https://openrouter.ai/docs/guides/privacy/data-collection.md · [PL] https://openrouter.ai/docs/guides/privacy/provider-logging.md · [IO] https://openrouter.ai/docs/guides/features/input-output-logging.md · [ER] https://openrouter.ai/docs/api_reference/errors-and-debugging.md · [ST] https://openrouter.ai/docs/api_reference/streaming.md · [LM] https://openrouter.ai/docs/api_reference/limits.md · [B] https://openrouter.ai/docs/guides/features/batch-api.md · [PR] https://openrouter.ai/pricing · [FAQ] https://openrouter.ai/docs/faq.md · [DPA] https://openrouter.ai/data-processing-agreement · [HF] https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1017

## 1. The model

| Fact | Value | Src |
| - | - | - |
| Slug to send | `deepseek/deepseek-v4.1-flash-1017` (canonical `deepseek/deepseek-v4.1-flash-20261017`) | V [M] |
| Other listings | `deepseek/deepseek-v4.1-flash` (Sept release, different prices), `deepseek/deepseek-v4.1-flash-1017:batch`, `deepseek/deepseek-v4.1-flash:batch`, alias `~deepseek/deepseek-flash-latest` | V [M] |
| Released | Oct 17, 2026 on OpenRouter. Base V4.1 Flash announced Sept 10, 2026 | V [PG], https://api-docs.deepseek.com/news/news260910 |
| Context / max output | 1,048,576 tokens / 943,718 tokens at the top provider. Some providers cap output at 393,216, 384,000, 262,144, 131,072 or 32,768 | V [M][E] |
| Headline price | $0.025 in, $0.25 out, $0.0015 cached input, per 1M tokens. This is the Ambient endpoint, which retains prompts and is not US-eligible. See section 2 for usable prices | V [M][E][PG] |
| Price range across 56 endpoints | Input $0.025 to $0.60. Output $0.10 to $2.40 | V [E] |
| Tool calling | `tools`, `tool_choice` (none, auto, required, function), `parallel_tool_calls` on all 56 endpoints | V [M][E] |
| Structured outputs | `response_format` and `structured_outputs` (JSON schema) on 49 of 56 endpoints. Missing on Tenstorrent, Ant Digital, Alibaba, DeepSeek, Featherless, and both BaseTen endpoints | V [E] |
| Reasoning | Optional, **on by default**, default effort `high`. Efforts: `max`, `high`, `low`, `none` | V [M] |
| Modalities | Text and image in, text out | V [M] |
| Weights and license | Open weights, MIT. "This repository and the model weights are licensed under the MIT License." | V [HF], HF API tag `license:mit` |
| Vendor inference settings | temperature 1.0, top_p 1.0 | V [HF] |
| Batch variant price | $0.035 in, $0.149 out. Served by Together, Morph, Sail Research. Retains data 30 days | V [M][PG][B] |

## 2. Who serves it

56 endpoints from 43 providers on the global domain [E]. Policy flags come from the model page's per-endpoint `data_policy` and `is_zdr` fields [PG], cross-checked against [Z]. Country comes from [P] (`headquarters`, `datacenters`) and the endpoint `provider_region` [PG].

### 2a. US-hosted and zero retention: the 12 endpoints `us.openrouter.ai` will route to

All 12 show training=false, retainsPrompts=false, is_zdr=true, safety_retention=false, and all support tools and structured outputs. V [EU][ZU][PG][E].
Latency is time to first token in ms. Throughput is tokens/sec and includes time to first token. Both are 30-minute windows read at fetch time.

| Endpoint slug | In $/M | Out $/M | Cache $/M | Quant | Max out | TTFT p50 / p90 | TPS p50 / p90 | Uptime 1d |
| - | - | - | - | - | - | - | - | - |
| `sail-research/fp4/us` | 0.04 | 0.10 | 0.007 | fp4 | 384,000 | no data | no data | **0%** (status -5, down) |
| `wafer/us` | 0.036 | 0.50 | 0.010 | mxfp4 | 943,718 | 814 / 1,479 | 95 / 54 | 100 |
| `particle-ai/us/flex` | 0.035 global, **0.04 on US domain** | 0.45 global, **0.75 on US domain** | 0.003 | unknown | 943,718 | 528 / 8,594 | 110 / 42 | 99.79 |
| `particle-ai/us` | 0.05 | 0.90 | 0.003 | unknown | 943,718 | 491 / 1,857 | 123 / 60 | 100 |
| `morph/fp8` | 0.059 | 0.52 | 0.005 | fp8 | 943,718 | 576 / 1,325 | 95 / 56 | 99.93 |
| `deepinfra/fp8/flex` | 0.0784 | 0.2352 | 0.00235 | fp8 | 393,216 | 1,561 / 3,363 | 92 / 34 | 99.24 |
| `inference-net/us` | 0.08 | 0.666 | 0.008 | fp8 | 393,216 | 243 / 647 | 130 / 81 | 100 |
| `deepinfra/fp8` | 0.098 | 0.294 | 0.00294 | fp8 | 393,216 | 8,789 / 17,421 | 56 / 14 | 96.39 (status -2) |
| `deepinfra/fp8/priority` | 0.147 | 0.441 | 0.00441 | fp8 | 393,216 | 13,693 / 45,651 | 34 / 7 | 90.56 (status -2) |
| `together/us` | 0.375 | 1.50 | 0.0075 | unknown | 943,718 | 851 / 2,290 | 174 / 89 | 99.93 |
| `fireworks/us` | 0.45 | 1.80 | 0.009 | unknown | 943,718 | 639 / 1,342 | 162 / 62 | 100 |
| `morph/fast` | 0.60 | 2.40 | 0.014 | fp8 | 943,718 | 353 / 857 | 249 / 134 | 100 |

Realistic price under both constraints today: about $0.036 to $0.08 in and $0.24 to $0.67 out, not $0.025 / $0.25. D.

### 2b. Everything else

| Group | Endpoints | Why excluded | Src |
| - | - | - | - |
| Retains prompts (not ZDR) | `ambient/fp4` (HQ not listed), `pareto-inference/fp8` (US), `novita/fp8` (US HQ), `siliconflow/fp8` (HQ SG, DC US), `antdigital/fp8` (SG, MY), `alibaba` (SG, CN), `streamlake/fp8` (CN), `baidu/fp8` (CN), `deepseek` (CN) | retainsPrompts=true, absent from [Z] | V [PG][Z][P] |
| Trains on prompts | `deepseek` only (training=true) | training | V [PG] |
| Safety Retention | `google-vertex/global` | May retain flagged prompts up to 90 days. Counts as ZDR only if the account allows Safety Retention | V [Z][ZD] |
| ZDR but not US-region onboarded | `wafer/mxfp4`, `sail-research/fp4`, `inference-net/fp8`, `together`, `together/fast`, `fireworks`, `fireworks/flex`, `fireworks/spot`, `baseten`, `baseten/fast`, `cloudflare`, `tenstorrent/fp8`, `modelrun/fp4`, `coreweave/fp8`, `crusoe/fp8`, `digitalocean`, `ionstream`, `featherless/fp8`, `venice/fp8`, `primalabs`, `modal`, `parasail/fp8`, `cohere/fp8`, `open-inference/fp4`, `primeintellect`, `makora/fp8`, `relace/fp4`, `reka`, `near-ai`, `river` (DC FI, IS), `inceptron/fp4` (FI), `nebius/fp4` (NL HQ), `mistral/fp8` (FR HQ), `pearl-research/fp8` (IL HQ, 7 countries) | ZDR, but location is global, non-US, or not guaranteed. Not returned by [EU] | V [E][EU][P] |

Per-endpoint price, TTFT and TPS for these 44 are in [E] and [PG]. HIPAA eligibility is false on every endpoint of this model. V [PG].

## 3. DeepSeek's own API

| Fact | Value | Src |
| - | - | - |
| Hosting | "we directly collect, process and store your Personal Data in People's Republic of China." OpenRouter lists DeepSeek HQ as CN, datacenters unlisted | V https://cdn.deepseek.com/policies/en-US/deepseek-privacy-policy.html, [P] |
| Retention | No fixed period. Kept "for as long as you have an account", including inputs | V same |
| Training | Inputs used to "train and improve our technology". Opt-out only by emailing privacy@deepseek.com. OpenRouter flags the endpoint training=true, retainsPrompts=true | V same, [PG] |
| API terms | Governed by PRC law. Silent on training and retention, defers to the privacy policy. Effective April 29, 2026 | V https://cdn.deepseek.com/policies/en-US/deepseek-open-platform-terms-of-service.html |
| How to exclude | Any one of: `provider.zdr: true`, `provider.data_collection: "deny"`, `provider.ignore: ["deepseek"]`, an `only` list without it, account-level ignored providers, or sending to `us.openrouter.ai` (not in [EU]) | V [R][Z][EU] |

## 4. Routing controls

All fields live in the `provider` object of the request body. V [R] unless noted.

| Field | Type | Effect |
| - | - | - |
| `only` | string[] | Allow list. Accepts provider slugs (`deepinfra`) or full endpoint slugs (`wafer/us`). A base slug matches all variants and regions of that provider |
| `ignore` | string[] | Deny list. Merged with account-wide ignored providers |
| `order` | string[] | Try in this order. Disables default routing and cache sticky routing |
| `allow_fallbacks` | bool, default true | False stops fallback to providers outside `order` |
| `zdr` | bool | Only ZDR endpoints. ORed with account and guardrail ZDR, so it can only tighten. Safety Retention endpoints stay eligible unless the account is set to "ZDR only" |
| `data_collection` | `"allow"` or `"deny"` | `deny` removes providers that store data non-transiently or may train |
| `require_parameters` | bool, default false | Only endpoints that support every parameter sent. `tools` and `response_format` are already a soft preference |
| `quantizations` | string[] | Filter by `fp4`, `fp8`, `mxfp4`, `unknown`, and so on |
| `sort`, `max_price`, `preferred_min_throughput`, `preferred_max_latency` | | Price, speed and latency steering. The two `preferred_*` fields reorder only and never fail a request |
| Region | **No `provider` field for country.** Region is chosen by hostname: `https://us.openrouter.ai` or `https://eu.openrouter.ai`. Business or Enterprise plan required. V [R][IR][PR] |

| Question | Answer | Src |
| - | - | - |
| No provider satisfies the constraints | HTTP 503 "There is no available model provider that meets your routing requirements". 404 when the account allow list and request `only` do not intersect. Regional domains fail closed with an error and never leave the region | V [ER][R][IR] |
| Wrong hostname under a region guardrail | 403 before any inference | V [IR] |
| Account-level enforcement | Privacy settings: ZDR per model group (DeepSeek falls under "All other models"), "ZDR only" vs "Allow Safety Retention", deny training providers, allowed and ignored providers. Self-serve accounts default to **allowing** Safety Retention | V [ZD][PL][R] |
| Guardrail fields | `enforce_zdr_other`, `allow_safety_retention_other`, `allowed_data_regions: ["us"]`. Settable on the workspace default guardrail, a member, or an API key. Region guardrails need Business or Enterprise | V [ZD][IR] |
| Limits of ZDR | Covers provider inference only. Not plugins or server tools. In-memory prompt caching is not treated as retention | V [ZD] |

## 5. OpenRouter's own handling of prompts

| Fact | Value | Src |
| - | - | - |
| Default | "OpenRouter does not store your prompts or responses, unless you opt in" or content is flagged as potential CSAM | V [DC] |
| Exceptions | CSAM screening of all traffic in flight including ZDR (from Oct 27, 2026). Flagged content may be retained. A small sample of prompts is categorized anonymously by a ZDR model | V [DC][ZD] |
| Opt-in 1: private logging | Off by default. Stored in Google Cloud Storage, AES-256, kept at least 3 months. **Skipped on `us.` and `eu.` domains** | V [IO] |
| Opt-in 2: data discount | Off by default. Lets OpenRouter use prompts, in return for 1% off all model usage | V [DC][IO] |
| Metadata kept | Token counts, latency, model, provider, cost per request. No content | V [DC] |
| Outside the region boundary | Account data, billing, authentication, security logs, abuse-monitoring metadata may be stored or processed in the US (already US, relevant only for EU) | V [IR] |
| Attestation | SOC 2 Type 2 listed on trust center. No date or period shown. Report and pentest are gated behind "Get access". No ISO 27001 or HIPAA shown | V https://trust.openrouter.ai |
| DPA | Applies automatically through the Terms on every plan. Signed copy on request on Business. Customizations on Enterprise. OpenRouter is processor | V [DPA][PR] |
| DPA data terms | "Google Cloud Platform hosting in US regions". Inputs and outputs deleted promptly after generation unless law, abuse handling or opt-in logging applies. EU-only addendum exists. No US-only addendum | V [DPA] |
| Subprocessors named | Customer.io, Coinbase, Cloudflare, ClickHouse, Clerk, plus more behind "View more" | V https://trust.openrouter.ai |
| Privacy policy wording | Says Inputs containing personal data "will also be collected by us". It does not restate the no-storage default. Last updated Aug 31, 2026 | V https://openrouter.ai/privacy |
| Enterprise | Contractual SLAs (no percentage published), SSO/SAML, managed policy enforcement, private endpoints, fee discounts | V [PR] |

## 6. API behaviour

| Topic | Fact | Src |
| - | - | - |
| Endpoints | `POST /api/v1/chat/completions` (OpenAI-compatible), `/api/v1/responses`, `/api/v1/messages` (Anthropic-shaped), `/api/v1/completions`. Bearer key. Same paths on `us.openrouter.ai` | V [M][IR] |
| Streaming | SSE. Comment lines such as `: OPENROUTER PROCESSING` arrive as keep-alives and must be skipped before JSON parsing. Stream ends with `[DONE]` | V [ST] |
| Usage and cost | Always returned, no flag needed. `usage.prompt_tokens`, `completion_tokens`, `prompt_tokens_details.cached_tokens`, `completion_tokens_details.reasoning_tokens`, `cost`, `cost_details.upstream_inference_cost`. In streams, a final chunk carries `usage` and repeats `finish_reason` | V https://openrouter.ai/docs/cookbook/administration/usage-accounting.md, [ST] |
| Errors before commit | Real HTTP status: 400, 401, 402, 403, 408, 429, 502, 503. `Retry-After` may be set on 429, 503 and some 402 | V [ER] |
| Errors after commit | HTTP 200 already sent. Error arrives as a chunk with top-level `error` and `finish_reason: "error"`. No failover after partial output. Typed `error.metadata.error_type` (for example `timeout`, `provider_overloaded`) | V [ER][ST] |
| Empty reply trap | A reasoning model can spend all `max_tokens` on reasoning. Result is 200, `finish_reason: "length"`, empty content. Retrying does not help | V [ER] |
| Structured outputs | Support is per endpoint. Enforcement varies: some providers guarantee the schema, others treat it as a strong hint. Use `require_parameters: true`. Response Healing plugin repairs JSON on non-streaming requests only | V https://openrouter.ai/docs/guides/features/structured-outputs.md |
| Tool calls | One normalized OpenAI-style interface. Auto Exacto reorders providers by tool-call success on every request with `tools`, and can override cache stickiness | V https://openrouter.ai/docs/guides/routing/auto-exacto.md |
| Prompt caching | Implicit on all 56 endpoints, no request change. Cache read prices in section 2. Sticky routing keeps a conversation on one endpoint. Pass `session_id` (max 256 chars) to pin from the first call. Docs disagree on pin lifetime: 60 minutes in one page, 10 minutes best-effort in another | V [E], https://openrouter.ai/docs/guides/best-practices/prompt-caching.md, https://openrouter.ai/docs/guides/best-practices/latency-and-performance.md |
| Rate limits | No published per-minute cap for paid models. Capacity is governed globally and provider 429s are retried on other providers. Low-balance accounts hit an "in-flight spending budget" 402 | V [LM] |
| Timeouts | No fixed server-side request timeout is documented. Only the 408 status and the `timeout` error type (504) | not found. Searched [ER], [ST], api_reference/overview.md |
| Batch / async discount | Batch API, about 50% of sync price, results within 24 hours. **Not usable here**: stores requests and results 30 days, cannot run under ZDR, not available on regional domains | V [B][IR] |

## 7. Fees

| Item | Value | Src |
| - | - | - |
| Inference markup | None. Provider list price on every plan | V [PR][FAQ] |
| Credit purchase fee | 5.5% on Standard ($0.80 minimum). **8% on Business**. 5% for crypto. Fee is non-refundable | V [PR][FAQ] |
| US in-region routing | Business and Enterprise only. Business is self-serve, no contract, no minimum | V [PR][IR] |
| Regional surcharge | Open-weight models carry no fixed surcharge, but one endpoint was priced higher on the US domain (section 2a). Closed models were about 10% higher on the US domain (section 10) | V [EU][ZU] |
| BYOK | First $25,000 per month of list-price inference free, then 5% | V [PR][FAQ] |
| Volume pricing | Enterprise only, and only on OpenRouter fees. "We do not discount inference." | V [PR] |

## 8. Reliability

| Item | Value | Src |
| - | - | - |
| This model, last 3 days | Uptime 100.00% (at least one provider reachable). Availability 99.61% (inference actually served) | V [PG] |
| Per-endpoint uptime | Section 2a column. Three of the twelve US endpoints were degraded or down at fetch time | V [E] |
| OpenRouter platform uptime | not found. https://status.openrouter.ai renders by script and its JSON API returned 403 | not found |
| Published SLA | None public. "Contractual SLAs" on Enterprise | V [PR] |
| 2026 incident with postmortem | Feb 17 (38 min, up to 80-90% of API requests failed) and Feb 19 (35 min, near-total). Cause: third-party caching layer for API key lookups. Wrong 401s were returned, now 503 | V https://openrouter.ai/blog/announcements/openrouter-outages-on-february-17-and-19-2026/ |
| Later 2026 incidents | Jul 23, Aug 28, Sep 4, Oct 14, Oct 25-26 reported by aggregators only | U https://pingoru.io/providers/openrouter/outage-history |

## 9. Quality evidence

Third-party scores as shown on OpenRouter model pages (sources Artificial Analysis and Vals AI). V, each model's page at `https://openrouter.ai/<slug>`.

| Benchmark | DeepSeek V4.1 Flash 1017 | Claude Opus 5.5 | Claude Sonnet 5.5 | GPT-6.2 Sol | Gemini 4 Carbon |
| - | - | - | - | - | - |
| AA Intelligence Index (max effort) | 32.4 (high 28.7, no reasoning 18.5) | 59.1 | 54.7 | 57.3 | 60.1 (high) |
| AA Engineering Index (max) | 37.5 | 65.3 | 58.6 | 61.2 | 65.4 (high) |
| AA Terminal-Bench 4.0 (max) | 33.8% (no reasoning 9.1%) | 59.6% | 63.6% | 60.1% | 65.2% (high) |
| AA FrontierCode-AA 2.0 (max) | 28.2% | 46.9% | 41.9% | 44.4% | 40.6% (high) |
| AA SciCode (max) | 55.9% | 66.9% | 61.0% | not shown | not shown |
| AA AutomationBench-AA (max) | 66.6% | 69.5% | 71.8% | 71.3% | 77.8% (high) |
| Vals Index | 59.7% | 68.7% | 69.4% | 65.1% | 68.8% |
| Vals Code Migration v1.1 | 67.5% | 81.0% | 86.9% | not shown | not shown |
| Vals Vibe Code Bench v1.1.1 | 74.6% | 78.5% | 80.9% | 79.5% | 75.8% |
| Tool-call errors, Nov 12-25 (errored requests / tool calls) | 0.311% of 188M | 0.310% of 30M | 1.903% of 12M | 0.265% of 3.8M (9 days) | 0.379% of 1.9M |

The last row is D: my ratio from the daily counts embedded in each model page, not OpenRouter's displayed per-endpoint metric.

| Other evidence | Value | Src |
| - | - | - |
| Vendor-reported (1017 vs Opus 5 vs GPT-5.6 Sol) | Terminal-Bench 4.0 42.3 / 51.8 / 39.9. DeepSWE v1.1 77.0 / 74.0 / 73.0. ProgramBench 29.1 / 37.0 / 23.0. NL2Repo-Bench 68.2 / 75.3 / 56.8 | V [HF] (vendor's own numbers) |
| Text-to-SQL (BIRD, Spider 2) | not found for V4.1 Flash. Searched "DeepSeek V4.1 Flash text-to-SQL BIRD Spider 2.0" and the two leaderboards by name. The HF card lists no SQL benchmark | not found |
| Nearest SQL datapoint | Predecessor V4 Flash scored 32.7% on BIRD-CRITIC | U https://layerlens.ai/blog/deepseek-v4-flash-bird-critic |

## 10. Escalation tier

Prices are the US-domain ZDR endpoints from [ZU]. Global list price in brackets from [M]. All V.

| Model slug | US ZDR endpoint(s) | In $/M | Out $/M | AA index | Strict ZDR in US |
| - | - | - | - | - | - |
| `anthropic/claude-opus-5.5` | `amazon-bedrock/us-east-1`, `google-vertex/us` | 4.40 (4.00) | 22.00 (20.00) | 59.1 | Yes |
| `anthropic/claude-sonnet-5.5` | `amazon-bedrock/us-east-1`, `google-vertex/us` | 2.20 (2.00) | 11.00 (10.00) | 54.7 | Yes |
| `openai/gpt-6.2-sol` | `azure/us` | 2.20 (2.00) | 11.00 (10.00) | 57.3 | Yes |
| `moonshotai/kimi-k3.1-pro` | `wafer/us`, `sail-research/fp4/us`, `morph/fp8`, `fireworks/us` and 4 more | from 0.253 | from 8.80 | 46.6 | Yes |
| `google/gemini-4-carbon` | `google-vertex/us` | 2.20 (2.00) | 11.00 (10.00) | 60.1 | **No.** Safety Retention only |
| `anthropic/claude-fable-5.2` | none listed | (8.00) | (40.00) | 64.8 | **No US ZDR route** |

## 11. Speed against the 120-second cap

| Item | Value | Src |
| - | - | - |
| Typical TTFT, healthy US endpoints | p50 0.24 to 0.85 s. p90 0.65 to 2.3 s | V [PG] |
| Typical throughput, healthy US endpoints | p50 95 to 174 tok/s (249 on `morph/fast`). p90 54 to 134 tok/s | V [PG] |
| 1,500 output tokens at p50 | 9 to 16 s | D |
| 1,500 output tokens at p90 | 11 to 28 s on healthy endpoints. 36 s on `particle-ai/us/flex`, 44 s on `deepinfra/fp8/flex` | D |
| Endpoints that can breach 120 s | `deepinfra/fp8` (p90 14 tok/s, about 107 s plus 17 s TTFT). `deepinfra/fp8/priority` (p90 7 tok/s, about 214 s, p90 TTFT 46 s) | D from [PG] |
| Reasoning | On by default at `high`. Reasoning tokens are generated before the JSON and count as output for time and cost. Their typical count was not measured here | V [M], count not found |

## Assumptions checked

| Assumption | Verdict |
| - | - |
| Model exists on OpenRouter under $1 per 1M input | **True.** Every endpoint is at or under $0.60 in |
| OpenRouter can restrict per request to no-retention and named providers | **True.** `provider.zdr`, `provider.data_collection`, `provider.only` |
| At least one US-hosted ZDR provider serves it | **True**, 12 endpoints. **But** the US guarantee needs `us.openrouter.ai`, which needs the Business plan (8% credit fee). There is no per-request country field |
| OpenRouter does not store prompt text by default | **Mostly true.** Exceptions: CSAM-flagged content, anonymous sampling for categorization. The privacy policy wording is looser than the docs |
| Headline price $0.025 / $0.25 applies | **False under the constraints.** That endpoint retains prompts |
| Self-serve `zdr: true` means strict zero retention | **Partly.** Self-serve accounts allow Safety Retention unless set to "ZDR only" |
| Batch discount is available | **False for this product.** Batch keeps data 30 days and cannot run under ZDR |
