# Miner grouping gates

## Drain standalone gate (T2.3.1)

T2.3.1 uses GA ≥ 0.85 and FGA ≥ 0.60 on the standalone `mined` condition.
The compiled Mesh adapter receives rendered records from the generator. The
scorer alone receives the manifest. The fixtures, generator, and scorer are
the same for both binaries. [Miner contract](../plan/06-ingest-storage.md#miner) · [Evaluation protocol](../plan/17-testing-evaluation.md#the-miner-comparison-decides-between-drain-and-brain)

### Cause of the splits

The previous Drain route looked up exact token count, then the first token.
On the six-template `shop-node` tuning fixture, two templates split by the
length of their free text. Two more split when an embedded `=` inside one
interpolated value added tokenizer boundaries. The observed splits kept the
same first token. A changing unmasked first word is a separate routing
failure covered by a miner test.

Class masking now recognizes decimal and hex-suffixed identifiers while
retaining their prefixes as matching evidence. This leaves short literals
such as `phase_2` intact. The lexer also checks token shape before invoking
regular expressions and preserves the literal part of attached units.

The matcher keeps the fixed-width Drain comparison and uses first-token
and trailing-token routes to find candidates that can differ by one span.
A span needs three matching non-delimiter tokens, including two literals.
A changed leading word needs three matching trailing literals. A terminal
span needs a shared `:` or `=` boundary and free text on both sides. Field
keys and structured terminal values constrain generalization. One span
cannot account for every record with changes in multiple independently
variable regions.

The miner keeps at most 256 clusters with up to two route references per
cluster. Each candidate is compared once over at most 128 tokens per
message. The existing 4,096-byte body limit, sample cap of 20, and
least-recently-observed eviction also bound retained state.

### Corpus and shuffles

Tuning used only the `shop-node` fixture, with the default generator seed
`bind-eval-v1` and the bare formatter. The candidate was frozen before
scoring the two held-out fixtures, `shop-swift` and `synthetic`. The full
corpus also includes `shop-node` and reproduces the original gate's input.
Every 1,000-record sweep uses shuffle seeds `bind-eval-v1:shuffle:0` through
`bind-eval-v1:shuffle:4`. The candidate and the diagnostic baseline rebuild
use Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` at `--opt-level 2`.
The baseline source is Bind commit `671a09d`.

### Grouping results

The held-out corpus contains nine templates. All three formatter profiles
scored GA **0.9570** and FGA **0.8421** on every shuffle. Each run produced
10 clusters with zero merges. Median PA was 0.9960 and FTA was 0.6316.
PA ranged from 0.9950 to 0.9960. FTA and the cost metrics held constant.

The full corpus contains 15 templates. The original five-shuffle baseline
scored 0.6550 GA, 0.2963 FGA, and 0.1852 FTA on all three profiles. Its
median PA was 0.8970 on bare and timestamp-and-level and 0.7760 on Pino JSON.
It had 2.6000 jobs per template and zero merges. The scorer counts distinct
clusters per ground-truth template as a proxy for new-shape jobs.

| Formatter | GA | PA | FGA | FTA | Jobs per template | Templates per cluster |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Bare | 0.9770 | 0.9920 | 0.9032 | 0.5806 | 1.0667 | 1.0000 |
| Pino JSON | 0.9770 | 0.9920 | 0.9032 | 0.5806 | 1.0667 | 1.0000 |
| Timestamp and level | 0.9770 | 0.9920 | 0.9032 | 0.5806 | 1.0667 | 1.0000 |

The table gives medians. Across all 15 full-corpus runs, PA ranged from
0.9910 to 0.9930 and FTA from 0.5161 to 0.5806. GA, FGA, and both cost
metrics held constant. Each run produced 16 clusters and zero merges.
Both the held-out and full corpora cleared the standalone targets on
every shuffle.

On the bare tuning fixture, the diagnostic baseline scored 0.4890 GA and
0.1739 FGA on shuffle 0. The candidate scored 0.9310 GA and 0.7143 FGA on
all five tuning shuffles.

### Larger run

One 10,000-record Pino JSON run completed in 61.4 seconds on the shared
15-core Apple Silicon Mac within the adapter's 120-second limit. The
scorer validated all 10,000 predictions. The original 10,000-record sweep
hit the limit.

| GA | PA | FGA | FTA | Jobs per template | Templates per cluster |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 0.9349 | 0.9916 | 0.5909 | 0.4091 | 1.9333 | 1.0000 |

Two of the 15 templates split, producing 29 clusters with zero merges.
The larger run passed the GA target and missed the 0.60 FGA target by
0.0091. The elapsed time covers subprocess startup, record and prediction
serialization, and mining. The T2.6.4 comparison below measures standalone replay throughput, process
RSS, and the masking ablation for both miners.

### Reproduce the gate

Use the pinned compiler and runtime. Run these commands from the repo root.

```sh
scratch=$(mktemp -d)
"$MESHC" build evals/grouping/drain --opt-level 2 -o "$scratch/bind-drain"

for profile in bare pino_json timestamp_level; do
	node evals/grouping/src/cli.mjs eval --condition mined --profile "$profile" \
		--lines 1000 --shuffles 5 --miner-cmd "exec '$scratch/bind-drain'" \
		--miner-only-targets --check-targets
	node evals/grouping/src/cli.mjs eval --condition mined --profile "$profile" \
		--callsites evals/grouping/fixtures/callsites/shop-swift.callsites.json \
		--callsites evals/grouping/fixtures/callsites/synthetic.callsites.json \
		--lines 1000 --shuffles 5 --miner-cmd "exec '$scratch/bind-drain'" \
		--miner-only-targets --check-targets
done
```

For the larger case, run the full-corpus command with `--profile pino_json`,
`--lines 10000 --shuffles 1`, and `--shuffle-seed bind-eval-v1:shuffle:0`.
The larger run exits with a failed target check when FGA is 0.5909.

The pinned compiler passed all 12 miner tests and the grouping package
passed all 24 tests. A separate CLI replay of Pino JSON shuffle 0 reproduced
the full and held-out scores.

## Drain and Brain comparison (T2.6.4)

**Keep Drain.** Section 17 requires a median FGA gain greater than 0.05
and greater than the shuffle range, jobs per template at or below Drain,
and throughput that covers the unmatched-line rate. The held-out replay
fails the FGA and jobs gates. The production unmatched-line rate remains
unmeasured. [Section 17 switching rule](../plan/17-testing-evaluation.md#the-miner-comparison-decides-between-drain-and-brain)

### Brain mode and frozen settings

Yu et al. evaluate the offline algorithm in §III. The streaming design in
§V estimates frequencies from historical system logs and leaves effective
cold-start use to future work. The Bind eval adapter runs the evaluated
algorithm on half-open 60-second windows starting at the first unmatched
arrival in each window. It closes the final partial window at EOF. The
miner counts words by position in equal-width groups within each formatter
envelope. It selects the longest eligible equal-frequency pattern, checks
the higher-frequency parent columns, then recursively splits on
low-cardinality child columns. Known masked tokens are variables and do
not contribute to the pattern. Cluster identities start fresh in each
window. [Brain paper, §§III and V](https://doi.org/10.1109/TSC.2023.3270566)

Both miners use the Bind tokenizer and class masking. The ablation
keeps the same token boundaries and retains the original token text.
Each miner receives the same NDJSON. The scorer alone receives the
ground-truth manifest and counts predicted clusters per true template as
a proxy for new-shape jobs. The replay does not enqueue jobs.

The training run uses 1,000 bare `shop-node` records on shuffle zero.
Drain uses the current integration configuration, previously tuned on
`shop-node`. Brain compares weight values 25, 50, and 75 percent with
child branch thresholds 2, 3, and 5. The highest training FGA is 0.1905
at weight 75 percent and threshold 2. That pair is frozen before scoring
`shop-swift` and `synthetic`. [Drain tuning](#corpus-and-shuffles)

The held-out corpus contains nine templates. The full 15-template corpus
adds `shop-node` as a diagnostic for the earlier Drain gate. Each masked
comparison uses 1,000 records in each of three formatter profiles and
five seeds from `bind-eval-v1:shuffle:0` through
`bind-eval-v1:shuffle:4`. Each 1,000-record replay spans one Brain window.
The inputs are synthetic and contain no captured lines.

### Grouping and cost

Each row is the median of five shuffles. Brackets show the minimum and
maximum. A single value held across all five runs.

Held-out corpus

| Formatter | Miner | GA | PA | FGA | FTA | Jobs per template | Templates per cluster |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Bare | Drain | 0.9570 | 0.9960 [0.9950–0.9960] | 0.8421 | 0.6316 | 1.1111 | 1.0000 |
| Bare | Brain | 0.2180 | 0.6050 | 0.1429 | 0.1429 | 2.6667 | 1.2632 |
| Pino JSON | Drain | 0.9570 | 0.9960 [0.9950–0.9960] | 0.8421 | 0.6316 | 1.1111 | 1.0000 |
| Pino JSON | Brain | 0.4090 | 0.7570 | 0.3030 | 0.3030 | 2.6667 | 1.0000 |
| Timestamp and level | Drain | 0.9570 | 0.9960 [0.9950–0.9960] | 0.8421 | 0.6316 | 1.1111 | 1.0000 |
| Timestamp and level | Brain | 0.2670 | 0.6540 | 0.2000 | 0.2000 | 2.6667 | 1.1429 |

Across the held-out profiles, Brain's median FGA trails Drain by 0.5391
to 0.6992. Both miners have an FGA shuffle range of zero. Brain produces
2.6667 jobs per template in each profile against Drain's 1.1111. Brain
has four merged clusters in bare, none in Pino JSON, and three in
timestamp-and-level on every shuffle. Drain has zero merges throughout.

Full corpus

| Formatter | Miner | GA | PA | FGA | FTA | Jobs per template | Templates per cluster |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Bare | Drain | 0.9770 | 0.9920 [0.9910–0.9930] | 0.9032 | 0.5806 [0.5161–0.5806] | 1.0667 | 1.0000 |
| Bare | Brain | 0.3660 | 0.6080 | 0.1277 | 0.1277 | 2.6667 | 1.2500 |
| Pino JSON | Drain | 0.9770 | 0.9920 [0.9910–0.9930] | 0.9032 | 0.5806 [0.5161–0.5806] | 1.0667 | 1.0000 |
| Pino JSON | Brain | 0.6550 | 0.7840 | 0.2963 | 0.2963 | 2.6000 | 1.0000 |
| Timestamp and level | Drain | 0.9770 | 0.9920 [0.9910–0.9930] | 0.9032 | 0.5806 [0.5161–0.5806] | 1.0667 | 1.0000 |
| Timestamp and level | Brain | 0.3660 | 0.6280 | 0.1224 | 0.1224 | 2.6000 | 1.1471 |

### Masking ablation

Both rows for each miner use the held-out bare corpus, shuffle zero.
The masked control is the same shuffle used in the five-run sweep.

| Masking | Miner | GA | PA | FGA | FTA | Jobs per template | Templates per cluster |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| On | Drain | 0.9570 | 0.9950 | 0.8421 | 0.6316 | 1.1111 | 1.0000 |
| On | Brain | 0.2180 | 0.6050 | 0.1429 | 0.1429 | 2.6667 | 1.2632 |
| Off | Drain | 0.4090 | 0.7850 | 0.2273 | 0.0455 | 3.8889 | 1.0000 |
| Off | Brain | 0.2180 | 0.6050 | 0.1429 | 0.1429 | 2.6667 | 1.2632 |

### Standalone Mesh replay throughput and memory

The same native adapter ran with Mesh pin
`61f423a8a32eff8ab929df84c10411b17e5ff088` at `--opt-level 2`.
Each process ran one project's miner actor. Wall time includes startup,
NDJSON parsing, formatter handling, mining, and prediction output.
Peak RSS includes the Mesh runtime and adapter allocations. Isolated
actor heap measurements remain open. All 64 comparison runs, including
the ablation and scale pairs, exited successfully and produced exactly
one scored prediction per record.

The runs alternated miner order between paired shuffles on a shared
15-core Apple M5 Pro with 48 GiB RAM and Node v26.13.1. The per-run
one-minute load average ranged from 28.73 to 34.32. The throughput
ranges overlap for all six comparisons. Elapsed time reflects host
contention and shared adapter work, including Pino JSON parsing.

| Corpus and formatter | Miner | Lines/s median [min–max] | Peak RSS MiB median [min–max] |
| --- | --- | ---: | ---: |
| Held-out, bare | Drain | 3460 [2322–4278] | 18.66 [18.34–18.81] |
| Held-out, bare | Brain | 3163 [1436–3235] | 21.09 [21.00–21.22] |
| Held-out, Pino JSON | Drain | 1036 [811–1103] | 19.03 [18.73–19.13] |
| Held-out, Pino JSON | Brain | 982 [815–1104] | 22.23 [21.97–22.25] |
| Held-out, timestamp and level | Drain | 2444 [1595–2489] | 19.22 [18.86–19.48] |
| Held-out, timestamp and level | Brain | 2019 [1241–2081] | 22.00 [21.98–22.20] |
| Full, bare | Drain | 3891 [3207–4012] | 18.44 [18.28–18.81] |
| Full, bare | Brain | 3092 [2379–3303] | 20.84 [20.59–20.92] |
| Full, Pino JSON | Drain | 997 [502–1044] | 19.13 [18.84–19.23] |
| Full, Pino JSON | Brain | 715 [641–965] | 21.92 [21.80–22.08] |
| Full, timestamp and level | Drain | 1523 [918–1882] | 19.30 [18.95–19.44] |
| Full, timestamp and level | Brain | 802 [548–1879] | 21.53 [21.48–21.80] |

The 1,000-record replays model about 37 to 39 unmatched arrivals per
second. Both miners process that replay faster than the synthetic
arrivals. Section 17's sustained 7,700 lines/s target covers total
ingress. A production unmatched-rate sample and a concurrent-project
test are still needed to qualify the throughput switching gate.
[Section 17 load protocol](../plan/17-testing-evaluation.md#load-tests-measure-the-section-6-targets-and-failure-tests-break-one-part-at-a-time)

### Multi-window scale check

The 10,000-record full Pino JSON replay is one pair on shuffle zero.
It spans 254.85 synthetic seconds. The five Brain windows contain
2,369, 2,364, 2,351, 2,320, and 596 records. Each window assigns fresh
cluster IDs. A template spanning multiple windows therefore appears
split in the scorer. The replay exercises window rollover and EOF
flush. A live implementation would also need a timer to close quiet
windows and a policy for matching clusters across windows.

| Miner | Clusters | GA | PA | FGA | FTA | Jobs per template | Templates per cluster | Lines/s | Peak RSS MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Drain | 29 | 0.9349 | 0.9916 | 0.5909 | 0.4091 | 1.9333 | 1.0000 | 1008 | 19.09 |
| Brain | 196 | 0.0000 | 0.7839 | 0.0000 | 0.0000 | 13.0667 | 1.0000 | 1053 | 27.00 |

### Reproduce the comparison

Run from the repository root with `MESHC` pointing to the pinned Mesh
compiler and runtime. The benchmark command prints progress to stderr
and writes all per-shuffle scores and measurements to stdout.

```sh
scratch=$(mktemp -d)
"$MESHC" fmt --check lib/miner
"$MESHC" fmt --check evals/grouping/drain
"$MESHC" lint lib/miner
"$MESHC" lint evals/grouping/drain
"$MESHC" test lib/miner
make -C evals/grouping test
"$MESHC" build evals/grouping/drain --opt-level 2 -o "$scratch/bind-miner"
node evals/grouping/src/compare-miners.mjs "$scratch/bind-miner" tune > "$scratch/tune.json"
node evals/grouping/src/compare-miners.mjs "$scratch/bind-miner" compare 75 2 > "$scratch/compare.json"
node evals/grouping/src/compare-miners.mjs "$scratch/bind-miner" scale 75 2 > "$scratch/scale.json"
```

To verify the default Drain adapter output, build the integration revision
and compare predictions on the same three formatter inputs.

```sh
mkdir "$scratch/base"
git archive 0cf6041 lib/miner lib/redact lib/record evals/grouping/drain | tar -x -C "$scratch/base"
"$MESHC" build "$scratch/base/evals/grouping/drain" --opt-level 2 -o "$scratch/drain-before"
for profile in bare pino_json timestamp_level; do
	node evals/grouping/src/cli.mjs generate --out "$scratch/$profile" \
		--condition mined --profile "$profile" --lines 1000 \
		--shuffle-seed bind-eval-v1:shuffle:0
	BIND_PROFILE="$profile" "$scratch/drain-before" < "$scratch/$profile/records.ndjson" > "$scratch/before.ndjson"
	env -u BIND_MINER -u BIND_MASKING BIND_PROFILE="$profile" "$scratch/bind-miner" \
		< "$scratch/$profile/records.ndjson" > "$scratch/after.ndjson"
	cmp "$scratch/before.ndjson" "$scratch/after.ndjson" || exit 1
done
```
