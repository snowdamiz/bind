# Drain grouping baseline

The compiled Mesh Drain adapter ran against the deterministic generator in
`mined` mode. Each formatter profile used 1,000 records across 15 templates
and five arrival-order shuffles. Each run passed predictions from the real
miner to the grouping scorer.

| Formatter | GA | PA | FGA | FTA | Jobs per template | Templates per cluster |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Bare | 0.6550 | 0.8970 | 0.2963 | 0.1852 | 2.6000 | 1.0000 |
| Pino JSON | 0.6550 | 0.7760 | 0.2963 | 0.1852 | 2.6000 | 1.0000 |
| Timestamp and level | 0.6550 | 0.8970 | 0.2963 | 0.1852 | 2.6000 | 1.0000 |

The table reports medians. GA, FGA, FTA, and both cost metrics were identical
across shuffles. PA ranged from 0.8950 to 0.8980 for the bare and timestamp
profiles and from 0.7760 to 0.7770 for Pino JSON.

The standalone Drain gate remains open. GA and FGA fell below its 0.85 and
0.60 targets. The scorer saw splits without merges. The 10,000-line sweep
hit the evaluation subprocess's 120-second limit on the shared Mac. This
run provides a reproducible quality baseline. Throughput, the held-out
comparison against Brain, and the miner choice remain open.

```sh
for profile in bare pino_json timestamp_level; do
    make eval-grouping MESHC="$MESHC" PROFILE="$profile" LINES=1000 SHUFFLES=5
done
```
