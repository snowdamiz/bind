# Prior art and benchmarks for source-grounded log parsing

Compiled 2026-11-26. Status tags: **V** = verified (read on the source page or in the source PDF this session), **U** = unverified (memory, a search-engine summary, or a secondary source), **D** = derived by me from verified numbers. "Not found" lists what was searched.

Source keys used below:

| Key | Source |
|---|---|
| DRAIN | He et al., "Drain: An Online Log Parsing Approach with Fixed Depth Tree", ICWS 2017. https://pinjiahe.github.io/files/pdf/research/ICWS17.pdf |
| DRAIN-DAG | He et al., journal/DAG version of Drain. https://arxiv.org/abs/1806.04356 |
| DRAIN3 | https://github.com/logpai/Drain3 (README, LICENSE.txt, GitHub API, PyPI) |
| LH2 | Jiang et al., "A Large-Scale Evaluation for Log Parsing Techniques: How Far Are We?", ISSTA 2024. https://arxiv.org/abs/2308.10828 and https://github.com/logpai/loghub-2.0 |
| LILAC | Jiang et al., "LILAC: Log Parsing using LLMs with Adaptive Parsing Cache", FSE 2024. https://arxiv.org/abs/2310.01796 |
| LUNAR | Huang et al., "LUNAR: Unsupervised LLM-based Log Parsing". https://arxiv.org/abs/2406.07174 |
| LOGBATCHER | Xiao, Le, Zhang, "Stronger, Cheaper and Demonstration-Free Log Parsing with LLMs". https://arxiv.org/abs/2406.06156 |
| LIBRELOG | Ma, Kim, Chen, "LibreLog". https://arxiv.org/abs/2408.01585 |
| EFPARSER | Wang, Huo, "Small is Beautiful", Jan 2026. https://arxiv.org/abs/2601.22590 |
| SCOPE | Fan et al., "SCOPE: Tree-based Self-Correcting Online Log Parsing", ICPC 2026. https://arxiv.org/abs/2603.27247 |
| MICLOG | Yu et al., "MicLog", AAAI 2026. https://arxiv.org/abs/2601.07005 |
| SOK | Beck et al., "SoK: LLM-based Log Parsing" (v2 title "System Log Parsing with Large Language Models: A Review"). https://arxiv.org/abs/2504.04877 |
| SRCLOG | Sun et al., "LLM-SrcLog". https://arxiv.org/abs/2512.04474 |
| MATRY | Piet et al., "Semantic-Aware Parsing for Security Logs". https://arxiv.org/abs/2506.17512 |
| DEEPPARSE | Shetaia, Kauffman, "DeepParse: Hybrid Log Parsing with LLM-Synthesized Regex Masks". https://arxiv.org/abs/2604.20553 |
| VALB | Li et al., "Did We Miss Something Important? Studying and Exploring Variable-Aware Log Abstraction", ICSE 2023. https://arxiv.org/abs/2304.11391 |
| LOGPTR | Wu et al., "LogPTR: Variable-Aware Log Parsing with Pointer Network". https://arxiv.org/abs/2401.05986 |
| LU-STUDY | Chen, Jiang, "Studying the Use of Java Logging Utilities in the Wild", ICSE 2020. https://www.eecs.yorku.ca/~zmjiang/publications/icse2020_chen.pdf |

## 1. Drain and Drain3

Algorithm (DRAIN, **V**):

1. Preprocess: user regexes strip known variables (IPs, block IDs) before the tree sees the line.
2. Layer 1 routes by token count. Assumption stated in the paper: lines of one event "probably have the same log message length".
3. Next `depth - 2` layers route by the first `depth - 2` tokens. Assumption: leading tokens are more likely constants.
4. A token containing a digit routes to a wildcard child `*`. A node that already has `maxChild` children sends new tokens to `*` too.
5. The leaf holds a list of log groups. `simSeq` = share of positions where the line's token equals the group template's token.
6. If the best `simSeq` >= `st`, join that group and wildcard every differing position. Otherwise create a new group.
7. Cost is O((d + c·m)·n): depth d, c candidate groups in the leaf, m tokens per line, n lines.

| Tunable | Drain paper (**V**) | Drain3 default (**V**, README) |
|---|---|---|
| Similarity threshold | `st` 0.3 to 0.5, tuned per dataset | `sim_th` 0.4 |
| Tree depth | `depth` 3 or 4 per dataset | `depth` 4, minimum 3 |
| Max children | `maxChild` 100 | `max_children` 100 |
| Max clusters | none | `max_clusters` unlimited; LRU eviction when set |
| Masking | "at most two" regexes per dataset | `masking` JSON list of `regex_pattern` / `mask_with`; default empty; `mask_prefix`/`mask_suffix` `<` `>` |
| Other | | `extra_delimiters` (none), `parametrize_numeric_tokens` (added v0.9.8), `full_search_strategy` on `match()` |

| Drain3 fact | Value | Status |
|---|---|---|
| License | MIT, "Copyright (c) 2020-2022 International Business Machines and the Drain3 project contributors" (LICENSE.txt). PyPI metadata also says MIT | V |
| License of original Drain in logpai/logparser | Apache-2.0 (https://github.com/logpai/logparser LICENSE.md) | V |
| Persistence | Snapshot of cluster state to Kafka topic, Redis key, file, in-memory buffer, or none. Serialized with jsonpickle, optional compression (`compress_state`), `snapshot_interval_minutes` default 1 | V |
| Inference mode | `match()` creates no cluster; "Match to existing cluster has to be perfect, otherwise None is returned". Parameter extraction builds a regex from the template | V |
| Latest PyPI release | 0.9.11, uploaded 2022-07-17 | V |
| Maintenance | Last commit 2025-02-04 ("Remove Python 3.7 from the test matrix"), before that 2024-04-24. Not archived, 914 stars, 25 open issues, 5 open PRs. No release in 4+ years, so treat as dormant (D) | V |
| Published Drain3 throughput | Not found. README has none. Searched the README and repo page | |

Failure modes:

| Failure | Evidence | Status |
|---|---|---|
| Variable-length messages split into separate templates | Length is layer 1. Paper says different lengths for one event need "simple postprocessing". DRAIN-DAG adds an LCS merge step (threshold 0.95, used only on Proxifier) for this over-splitting | V |
| Variable first token | Only digit-bearing tokens go to `*`. A non-numeric variable in the first `depth-2` positions creates one branch per value until `maxChild`. DRAIN-DAG adds a first-or-last-token split to cope | V (mechanism), D (consequence) |
| Over-merging | Low `sim_th` merges distinct events of equal length and prefix. No published rate found | U |
| Duplicate clusters for short messages | Bug in original Drain, fixed in Drain3 v0.9.7 | V |
| Accuracy collapse at scale | Drain FGA drops from 0.75 on Loghub-2k to about 0.55 on Loghub-2.0 (LH2) | V |

Throughput (all Python implementations):

| Source | Measurement | Lines/s | Status |
|---|---|---|---|
| DRAIN Table IV | BGL "4m" lines in 115.96 s; HDFS "10m" in 325.7 s. Xeon E5-2670v2 | ~34k and ~31k | V numbers, D rate |
| LILAC, LUNAR, SCOPE | Drain 425.4 s, 488.5 s, 497.6 s per dataset, ~3.6M lines average | ~8.5k, ~7.4k, ~7.2k | V numbers, D rate |
| LIBRELOG | Drain 1.60 h total for all 14 datasets (~50.4M lines) | ~8.8k | V numbers, D rate |

The 4x gap between the 2017 figure and the Loghub-2.0 figures is unexplained by the sources. Per-dataset averages weight small datasets equally, so the derived rates are rough.

## 2. Other deterministic parsers

| Parser | Venue (**V**, logparser README) | Idea | Online? | Note |
|---|---|---|---|---|
| Spell | ICDM 2016 | Longest common subsequence against stored events in a prefix tree | Yes (V, DRAIN) | LCS is O(m1·m2); 447 s on BGL vs Drain 116 s (V, DRAIN) |
| IPLoM | KDD 2009 | Iterative partitioning heuristics | No, offline; loads all lines in memory (V, DRAIN) | One of 6 or 7 parsers that finished all Loghub-2.0 datasets in 12 h (V, LH2) |
| AEL | QSIC 2008 | Heuristic anonymize, tokenize, categorize | U | Highest average GA among non-LLM parsers (85.6) |
| Brain | TSC 2023 | Groups by longest common pattern, then a bidirectional tree adds constants back | U (search summary) | Best non-LLM FGA and FTA on Loghub-2.0 |
| ULP | ICSME 2022 | Not read this session | U | Fastest parser on HDFS and BGL in SOK, but lowest accuracy of the conventional set |
| LILAC parsing cache | FSE 2024 | Prefix tree of templates. Node = token, `<*>` matches a bounded variable-length run, leaf = template. Several matches: pick the one with most constant tokens. Miss: LLM template is compared by LCS to "relevant" subtree templates; similarity < 0.8 inserts, otherwise the two are merged by wildcarding differences | Yes | V. Cache ops were 376.5 s of LILAC's 569.6 s per dataset (66.1%) |

Non-LLM accuracy on Loghub-2.0, average of 14 datasets, percent (V; LILAC Table 1, LUNAR Table 1, EFPARSER Table 3 agree):

| Parser | GA | PA | FGA | FTA |
|---|---|---|---|---|
| AEL | 85.6 | 44.2 | 55.5 | 25.2 |
| Drain | 84.3 | 46.8 | 55.4 | 28.2 |
| Brain | 84.3 | 41.6 | 71.8 | 35.4 |

Answer: **Brain** leads on the template-level metrics by 16.4 FGA points and 7.2 FTA points over Drain. Drain leads on PA by 5.2 points. GA is a tie; AEL is 1.3 higher. LH2 itself names Drain as best statistical parser, but LH2 did not evaluate Brain. Spell, IPLoM and ULP Loghub-2.0 averages: not found in text (LH2 shows them only in a box plot). On corrected Loghub-2k, SOK reports GA/FTA/PA: Brain 0.84/0.41/0.39, Drain 0.79/0.34/0.41, AEL 0.74/0.29/0.35, Spell 0.71/0.19/0.24, ULP 0.69/0.25/0.22 (V).

## 3. Loghub and Loghub-2.0

| Fact | Value | Status |
|---|---|---|
| Loghub-2k | 16 systems, 2,000 labelled lines each | V (VALB, SOK) |
| Loghub-2.0 | 14 systems, 3,601,187 lines and 249.1 templates on average; about 50.4M lines total | V (repo README), D total |
| "LogPub" | Name used by MATRY for a 14-file, 3M+ line wildcard-template benchmark. Equivalence with Loghub-2.0 not confirmed on a primary page | U |
| License | Not an OSI license. "freely available for research or academic work" with a cite-and-link condition. Commercial use is not granted in the text | V (LICENSE files of loghub and loghub-2.0) |
| Ground truth | Template per line only. Repo documents "heuristic roles used in our annotation of templates". No field names, types or semantics mentioned | V |

Loghub-2.0 sizes (V, repo README), lines / templates: Hadoop 179,993 / 236. HDFS 11,167,740 / 46. OpenStack 207,632 / 48. Spark 16,075,117 / 236. Zookeeper 74,273 / 89. BGL 4,631,261 / 320. HPC 429,987 / 74. Thunderbird 16,601,745 / 1,241. Linux 23,921 / 338. Mac 100,314 / 626. Apache 51,977 / 29. OpenSSH 638,946 / 38. HealthApp 212,394 / 156. Proxifier 21,320 / 11.

Metric definitions (V, LH2 section 4.2):

| Metric | Level | Definition |
|---|---|---|
| GA | message | Share of lines whose predicted group equals the ground-truth group of that line's template |
| PA | message | Share of lines where every static and dynamic token is identified correctly |
| PGA, RGA | template | Nc/Np and Nc/Ng. Np = templates produced, Ng = ground-truth templates, Nc = produced templates whose line set is exactly right |
| FGA | template | Harmonic mean of PGA and RGA |
| PTA, RTA | template | Ĉc/Np and Ĉc/Ng. Ĉc = templates with the right line set **and** token-for-token equal to ground truth |
| FTA | template | Harmonic mean of PTA and RTA |

GA and PA are dominated by high-volume templates. FGA and FTA weight each template equally, so they are the ones that reflect long-tail shapes.

LLM-based results on Loghub-2.0, 14-dataset average, percent:

| Parser | LLM | Labels needed | GA | PA | FGA | FTA | Reported in | Status |
|---|---|---|---|---|---|---|---|---|
| LILAC | gpt-3.5-turbo-0613 | Yes (ICL demos) | 92.7 | 84.2 | 92.4 | 81.0 | LILAC | V |
| LILAC | (as rerun) | Yes | 92.0 | 80.9 | 92.6 | 74.1 | SCOPE | V |
| LILAC w/o ICL | gpt-3.5 | No | 83.3 | 58.5 | 76.2 | 54.7 | LUNAR | V |
| LUNAR | gpt-3.5-turbo-0613 | No | 93.3 | 88.4 | 91.4 | 81.6 | LUNAR | V |
| LogBatcher | GPT-3.5 | No | 87.2 | 82.9 | 88.1 | 75.2 | EFPARSER | V |
| LogBatcher | (as rerun) | No | 94.3 | 72.5 | 92.8 | 70.8 | SCOPE | V |
| EFParser | Gemini-1.5-Flash-8B | No | 92.2 | 88.9 | 89.9 | 78.0 | EFPARSER | V |
| SCOPE | Qwen3-235B-A22B | No | 96.8 | 90.4 | 93.5 | 83.4 | SCOPE | V |
| LibreLog | Llama3-8B | No | 87.2 | 85.4 | n/r | n/r | LIBRELOG | V |
| MicLog | Qwen2.5-3B | Yes (~326 labelled lines per dataset) | n/r | 97.6 | PTA 95.3 | RTA 90.5 | MICLOG | V |
| AdaParser | gpt-3.5-turbo-0125 | not stated | n/r | 88.5 | PTA 84.6 | RTA 85.3 | MICLOG | V |

Cautions. Every number is self-reported or a rerun by a competitor, and reruns differ: LILAC's PA is 84.2 in its own paper, 80.9 in SCOPE, 85.8 in MICLOG and 67.8 in LIBRELOG. LogBatcher's own paper covers only 4 Loghub-2.0 datasets. MICLOG's text claims margins that do not match its own table. SOK found that only 7 of 29 LLM parser papers had runnable code, and that conventional parsers beat every LLM parser except LogBatcher and LILAC on corrected Loghub-2k.

LLM cost:

| Parser | LLM calls per dataset (avg, ~3.6M lines) | Tokens | Time per dataset | Status |
|---|---|---|---|---|
| LILAC | 279.7 (vs 249 ground-truth templates); about 0.008% of lines | BGL 86,968 total; HDFS 16,128 (LOGBATCHER Table 5) | 569.6 s (LILAC), 620.1 s (LUNAR) | V, fraction D |
| LogBatcher | 258.2 (SCOPE Table 3) | BGL 47,428; HDFS 11,646; OpenStack 15,050; Zookeeper 10,132 | n/r | V |
| LUNAR | 268.5 (SCOPE Table 3) | n/r | 1191.4 s serial, 532.9 s with 8 workers | V |
| SCOPE | 41.7 | n/r | ~483 s | V |
| LibreLog | n/r | n/r | 5.94 h total for 14 datasets, 4.28 h of it LLM time | V |

All of these already satisfy "more than 99.9% of lines never reach a model". LLM calls scale with template count, not line count.

## 4. LLM-SrcLog

| Item | Finding | Status |
|---|---|---|
| Citation | Jiaqi Sun, Wei Li, Heng Zhang, Chutong Ding, Shiyou Qian, Jian Cao, Guangtao Xue. "LLM-SrcLog: Towards Proactive and Unified Log Template Extraction via Large Language Models". arXiv:2512.04474, 4 Dec 2025. SJTU and Alibaba. No peer-reviewed venue listed | V |
| What it does | Extracts templates from source before deployment ("white-box"), and uses Drain3 for lines with no source ("black-box") | V |
| Languages | Claims multi-language ASTs. Only Java is implemented and evaluated, via the `javalang` library. No tree-sitter | V |
| Static extraction | Finds log calls in the AST. Inter-procedural, path-sensitive data-flow traces message arguments through the call graph to helper return expressions and enumerates feasible paths. An LLM then turns code context plus the static report into a template; a second LLM call verifies; post-processing filters degenerate outputs | V |
| Wrappers | Handled by the cross-function analysis above. No wrapper-specific accuracy reported | V |
| Dynamic messages | Concatenation kept as literals plus `<.*>` placeholders. Built-in calls such as `toUpperCase()` end the trace with a marker. `logger.error(e.getMessage(), e)` cannot be reconstructed and goes to Drain3. `StringBuilder` is not discussed | V |
| LLMs, data | Qwen3-8B, Qwen3-32B, Qwen3-Max, temperature 0.1. Hadoop 2,000 lines, Zookeeper 2,000 lines, Alibaba "Sunfire-Compute" 6,433 lines | V |
| Accuracy | Template-level F1 (strict). Hadoop 0.707 / 0.657 / 0.710, Zookeeper 0.872 / 0.884 / 0.925, Sunfire 1.000 / 0.889 / 1.000 for 8B / 32B / Max. Drain on the same data: 0.257, 0.527, 0.273. Best per-line LLM baseline DivLog-Max: 0.752, 0.906, 0.857 | V |
| Ablation (Max) | Without static analysis: Hadoop 0.673, Zookeeper 0.854, Sunfire 0.842. Without the Drain3 fallback Hadoop F1 **rises** to 0.737 but coverage falls from 101 to 72 templates | V |
| Speed | Offline extraction 18.5 to 41.9 minutes per system. Online matching 0.62 to 2.16 s for the test set, against 518 to 19,672 s for per-line LLM baselines. Drain: 0.09 to 0.79 s. MacBook Pro M2, 16 GB | V |
| Cost | No token, call or dollar figures. Share of lines resolved from source vs Drain3 is not reported | V (absence) |
| Limitations | Java only. Exception-built and third-party lines fall to Drain3, which lowers precision. Hadoop is hardest for that reason. No threats-to-validity section. Per-application template partitioning is future work | V |
| Code | https://github.com/ottoSJTU/LLM-SrcLog. Contains `static_ana.py`, two notebooks, datasets. **No license file** (GitHub API reports none), 0 stars, last push 2026-04-03. No license means no reuse rights by default | V |

## 5. Matryoshka

| Item | Finding | Status |
|---|---|---|
| Citation | Julien Piet, Vivian Fang, Rishi Khare, Vern Paxson, Raluca Ada Popa, David Wagner. "Semantic-Aware Parsing for Security Logs". arXiv:2506.17512, 20 Jun 2025. UC Berkeley and Corelight. No venue on the arXiv page | V |
| Method | Three stages: syntax parser, variable naming and clustering into a schema, mapping to OCSF. Templates are token sequences where each variable has its own regex, stored in a prefix tree. Unmatched lines are buffered, clustered by longest matching prefix, then by DBSCAN on embeddings of LLM-written descriptions (cosine, eps 0.05), then confirmed by the LLM on 5 samples. Candidates are validated and repaired by rules or a self-correction prompt. The chosen candidate matches the fewest already-parsed lines while covering the most of the new cluster | V |
| Run time | "we use LLMs only to create parsers, not to parse data at run time". Ingestion is regex matching only, reported at "over 200 lines per second". Construction used Gemini-1.5-Pro (Flash for LogPub) | V |
| Syntax results | LogPub average: Matryoshka PGS 0.97, TS 0.91; LILAC PGS 0.90, TS 0.82. Bug-tracker logs (SSHD, Cron, DHCP, Audit, Puppet): PGS 0.98 to 1.00, TS 0.98 to 0.99; LILAC drops to PGS 0.13 on Audit. Metrics are the paper's own (Parser Group Similarity, Template Similarity), not GA/PA/FGA/FTA | V |
| Semantic results | Query precision/recall 0.96 / 0.95 on created fields. OCSF mapping accuracy only 0.42 to 0.76; OCSF-attribute queries 0.66 / 0.69 | V |
| Cost | Construction wall-clock 26 minutes (Cron, 13K lines) to 19 h 3 m (Audit, 77K lines). No token or dollar figures. LLM calls are sequential | V |
| Limits | Slow construction. Assumes ingested data matches construction data; no online template discovery. Single-line events only. 8 user inputs were needed across 5 files to resolve template overlaps. Mapping to a fixed taxonomy is weak | V |
| Code | https://github.com/julien-piet/matryoshka, **GPL-3.0**, last push 2026-06-28. Includes the bug-tracker benchmark with hand-built ground-truth parsers | V |

## 6. Other source-code and log-to-code work

| Work | Finding | Status |
|---|---|---|
| Xu, Huang, Fox, Patterson, Jordan, "Detecting Large-Scale System Problems by Mining Console Logs", SOSP 2009. https://www.sigops.org/s/conferences/sosp/2009/slides/xu-slides-sosp09.pdf | First well-known use of source analysis to recover message templates as the log schema. Claims accurate parsing of rarely seen message types | U (search summary) |
| Schipper, Aniche, van Deursen, "Tracing Back Log Data to its Log Statement: From Research to Practice", MSR 2019, pp. 545-549. https://repository.tudelft.nl/record/uuid:9fc4a63c-57bf-4a80-aca2-48f5a8fb08a3 | Industrial (Adyen) static extraction of templates and matching of lines to statements. Abstract: static analysis "reaches the highest accuracy". A search summary gives 97.6% accuracy over 30,000+ statements (U; full text returned 404) | V |
| DEEPPARSE (Apr 2026) | Closest published analogue of "LLM offline, deterministic online": an LLM writes regex masks once from 50 sampled lines, Drain3 does the parsing. Loghub-2k GA 0.9413, PA 0.9763 vs Drain3 0.8605 / 0.3353. Uses a LoRA fine-tuned DeepSeek-R1 8B with labelled shots. No Loghub-2.0 run. Code https://github.com/NightBaRron1412/DeepParse, Apache-2.0 | V |
| log2src. https://github.com/ttiimm/log2src | Open-source Rust tool that maps log lines to source statements and recovers variable values. Supports "Rust, Java, C++, and Python". Depends on tree-sitter grammars. MIT, last push 2026-11-10. **No JavaScript or TypeScript** | V |
| Open-source extractor of log call sites for JS/TS | Not found. Searched: log-to-source mapping tools, static extraction of logging statements, docs.rs log2src | |
| Chen and Jiang, LU-STUDY (Java, 11,194 GitHub projects, 3,856 logging utilities) | Share of projects that implement their own internal logging utility: small 12.7%, medium 34.6%, large 75.8%, very large 92.0%, overall 26.7%. Median utilities per very large project: 4 | V |
| Share of **call sites** that go through a wrapper | Not found for any language. LU-STUDY counts projects, not calls | |
| Share of log messages built dynamically (f-string, concatenation, template literal) in Python or JS/TS | Not found. Searched: Python logging practice studies, ML-application logging study (arXiv:2301.04234), ad-hoc logging study (arXiv:2501.09892), SBES 2021 container study | |

The call-site resolution ceiling for TypeScript and Python is unmeasured in the literature found. It has to be measured on the test repos in section 8.

## 7. Variable-type and field-semantics labels

| Item | Finding | Status |
|---|---|---|
| Labelled benchmark | VALB authors annotated all 2,000 lines in each of the 16 Loghub-2k datasets with a category per dynamic variable. Categories were derived from 2,188 variables in the ground-truth templates, two annotators, Cohen's kappa 0.79 | V |
| Data and scope | https://github.com/ginolzh/Variable_Aware_Log_Abstraction, MIT, last push 2023-07-17. Loghub-2k only; no variable labels for Loghub-2.0 were found | V |
| Field names, units | No benchmark found that labels field names or units. VALB labels a coarse category only. MATRY's bug-tracker benchmark has hand-built parsers with named fields and an OCSF mapping for 5 security log types | V |

VALB categories and counts out of 2,188 (V):

Object ID (OID) 739. Location Indicator (LOI; path, URI, IP) 419. Object Amount (OBA) 340. Object Name (OBN) 255. Computing Resources (CRS) 143. Time/Duration of an Action (TDA) 137. Status Code (STC) 93. Other Parameters (OTP) 28. Type Indicator (TID) 27. Switch Indicator (SID) 7.

| Method | General PA | Variable-aware PA | Setup | Status |
|---|---|---|---|---|
| VALB | 0.961 | 0.955 | Supervised, 20% train / 20% validation / 60% test per dataset | V |
| LogPTR | 0.972 (GA 0.989) | 0.972 | Same split | V |
| Prior parsers per VALB | 0.745 to 0.825 | not applicable | | V |

These are supervised in-distribution scores on 2,000-line samples. No zero-shot or LLM result on variable categories was found.

## 8. Candidate evaluation repos

All pushed on 2026-11-26 and not archived (GitHub API, V). Logger verified by reading the named file.

| Repo | Lang | License (V) | Logger | Evidence (V) |
|---|---|---|---|---|
| https://github.com/backstage/backstage | TS | Apache-2.0 | winston | `packages/backend-defaults/package.json`: `"winston": "^3.2.1"` |
| https://github.com/payloadcms/payload | TS | MIT | pino | `packages/payload/package.json`: `"pino": "10.3.1"`, `pino-pretty` |
| https://github.com/strapi/strapi | TS | MIT for Community Edition, separate terms under `ee/` | winston | `packages/utils/logger/package.json`: `"winston": "3.10.0"` |
| https://github.com/n8n-io/n8n | TS | Sustainable Use License, `.ee.` files under an enterprise license. Not OSI | winston | `packages/@n8n/backend-common/package.json`: `"winston": "3.14.2"` |
| https://github.com/directus/directus | TS | Monospace Sustainable Core License 1.0 (MSCL-1.0-GPL). Not OSI | pino, pino-http | `api/package.json` |
| https://github.com/home-assistant/core | Python | Apache-2.0 | stdlib `logging` | `homeassistant/core.py` uses `logging.getLogger` |
| https://github.com/apache/airflow | Python | Apache-2.0 | structlog | `airflow-core/pyproject.toml`: `structlog>=26.1.0` |
| https://github.com/PrefectHQ/prefect | Python | Apache-2.0 | stdlib `logging` behind its own wrapper module | `src/prefect/logging/loggers.py` |
| https://github.com/paperless-ngx/paperless-ngx | Python | GPL-3.0 | stdlib `logging` | `src/documents/consumer.py` |
| https://github.com/getsentry/sentry | Python | FSL-1.1-Apache-2.0. Not OSI | structlog | `pyproject.toml`: `structlog>=22.1.0` |
| https://github.com/open-webui/open-webui | Python backend | "Open WebUI License", custom | loguru | `backend/requirements.txt`: `loguru==0.7.3` |

Gaps. No heavy `console.*` TypeScript app was verified. Each row confirms one logger; mixed use inside a repo (stdlib next to structlog, console next to winston) was not measured. Strapi, n8n, Backstage and Prefect all wrap their logger in an internal package, so they exercise the wrapper-resolution path.

## Assumptions checked

| Assumption | Verdict |
|---|---|
| Drain3 is MIT and usable as reference for a from-scratch reimplementation | **True.** MIT, IBM copyright. The original Drain code is Apache-2.0. The algorithm is published. Drain3 itself looks dormant |
| No published system generates parsers from customer source and commits them as reviewed code | **Not contradicted.** Nearest are LLM-SrcLog (templates from Java source, no parser code, no review loop) and Matryoshka and DeepParse (regex parsers from log samples, not from source). Search covered arXiv-indexed work and one generic web query. Commercial products were not surveyed, so this is absence of evidence |
| Loghub-2.0 has no ground truth for field names or semantics | **True for Loghub-2.0.** But variable-category labels exist for Loghub-2k (VALB, MIT). Also: Loghub is licensed for "research or academic work" only |
