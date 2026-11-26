# Drain grouping gate

T2.3.1 uses GA ≥ 0.85 and FGA ≥ 0.60 on the standalone `mined` condition.
The compiled Mesh adapter receives rendered records from the generator. The
scorer alone receives the manifest. The fixtures, generator, and scorer are
the same for both binaries. [Miner contract](../plan/06-ingest-storage.md#miner) · [Evaluation protocol](../plan/17-testing-evaluation.md#the-miner-comparison-decides-between-drain-and-brain)

## Cause of the splits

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

## Corpus and shuffles

Tuning used only the `shop-node` fixture, with the default generator seed
`bind-eval-v1` and the bare formatter. The candidate was frozen before
scoring the two held-out fixtures, `shop-swift` and `synthetic`. The full
corpus also includes `shop-node` and reproduces the original gate's input.
Every 1,000-record sweep uses shuffle seeds `bind-eval-v1:shuffle:0` through
`bind-eval-v1:shuffle:4`. The candidate and the diagnostic baseline rebuild
use Mesh `61f423a8a32eff8ab929df84c10411b17e5ff088` at `--opt-level 2`.
The baseline source is Bind commit `671a09d`.

## Grouping results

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

## Larger run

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
serialization, and mining. Per-project throughput and memory, the masking
ablation, and the Brain comparison remain open.

## Reproduce the gate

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
