# Loader matcher gate (T0.3.2)

The target is 50,000 lines per second per core for matching and extraction.
The comparison uses a five-run median and checks extracted values against the
corpus manifest. [Section 6](../plan/06-ingest-storage.md) and
[section 17](../plan/17-testing-evaluation.md).

## Result on macOS

**Below target on this host. Linux x86-64 gate pending.** Five runs on an
Apple M5 Pro with 15 cores and macOS 27.0.1 measured a median of **23,844
lines/s** on one parser thread. The range was 18,974 to 52,571 lines/s.
macOS could schedule that thread on different cores. The throughput used wall
time in the timed region.

| Run | Timed seconds | Lines/s | Whole-process CPU seconds | Replay wall seconds |
| --- | ---: | ---: | ---: | ---: |
| 1 | 52.703 | 18,974 | 5.113 | 58.368 |
| 2 | 49.767 | 20,093 | 5.157 | 57.719 |
| 3 | 34.318 | 29,139 | 5.068 | 37.827 |
| 4 | 41.939 | 23,844 | 5.057 | 45.006 |
| 5 | 19.022 | 52,571 | 5.119 | 23.377 |

All five runs checked 58,269,393 input bytes each. Each run found 990,000
matches, 10,000 expected misses, and zero mismatches. Every run produced the
same output digest as the generator.

```text
4eeeb4849d7aff7ff2633037543a7dc153af2d464c76fe3ffdf6a8d70242a9ea
```

Changing one expected integer in a 10-line control caused one mismatch.
The runner rejected that shard and its digest still matched the original
values. The three Mesh tests passed.

The host's one-minute load average was 490 at the start and 223 after the
runs. Other compiler and VM workloads stayed active. The matcher spent most
of its wall time off CPU. The whole child processes, including startup,
reads, and checking, processed a median of 195,565 lines per CPU second
(range 193,901 to 197,754). Peak shard RSS was 40.8 MiB. A separate
`sample` attempt timed out, so the CPU cost within the parser is unprofiled.

The run used `meshc 0.1.8` built from the candidate SHA below, with
`--opt-level 2` and the release runtime from that same SHA. An exploratory
two-pass version that retained every match before rendering aborted in
string concatenation with the debug runtime. The measured version renders
each match as it is produced.

Use five affinity-pinned runs on native Linux x86-64 to decide the P0
threshold and any T0.3.3 fallback. The macOS result leaves that decision
open. The later section 17 load test also needs results from segment read to
ClickHouse insert on the production loader.

## Corpus and measurement

The P0 benchmark uses 1,000,000 generated text bodies and a catalog of 500
templates. Seed `613021` permutes the record order. Each template accounts for
1,980 expected matches. The corpus also contains 10,000 expected misses.

The Mesh code tokenizes the body, walks a trie with literal and typed edges,
and binds fields during that walk. The typed edges cover signed integers,
finite floats, words, and an `until` hole of one to eight tokens. The tokenizer
recognizes ASCII space, tab, CR, LF, equals, and comma as separators. An
`until` capture preserves the original text between token boundaries. The
matcher selects the successful template with the most literals. For equal
literal counts, the walk prefers literal, integer, float, word, then
`until` edges. Identical paths select the lowest template ID.

The generator writes the manifest from the typed values it used to render each
body. The benchmark times body tokenization, matching, field binding, and
rendering the typed output row. File reads, newline splitting, trie construction,
manifest comparisons, and SHA-256 hashing are outside that interval. Each
run sums the measured intervals for twenty serial 50,000-line shards. The runner
checks counts and digests for every shard. The run digest is SHA-256 over the
twenty binary shard digests in order.

The corpus exercises the text prefix-tree route. The full hole-class catalog,
published-spec transforms, and the segment-read-to-ClickHouse path are part
of later loader work. The benchmark lives in the test-only `evals/` project.

## Reproduce

Use Mesh and the matching runtime from candidate
`61f423a8a32eff8ab929df84c10411b17e5ff088` or the integrated Bind pin. With a
source build, set `MESH_RT_LIB_PATH` to its release `libmesh_rt.a` and
`MESH_TEST_RT_LIB_PATH` to `libmesh_test_rt.a`.

```sh
meshc test evals/gates/loader
meshc fmt --check evals/gates/loader
meshc lint evals/gates/loader
loader_bin="$(mktemp -d)/loader"
meshc build --opt-level 2 --output "$loader_bin" evals/gates/loader
python3 evals/gates/loader/run.py "$loader_bin"
```

The runner uses one parser thread and allows one Mesh scheduler worker. It
runs at nice 10 and uses a 50,000-line shard size, a 30-second timeout per
shard, a 60-second child CPU budget, and a 10-minute overall wall budget.
On Linux it pins the child process to the first allowed logical CPU and
limits its address space to 512 MiB. Use `--cpu N` to pick an isolated CPU
on the Linux x86-64 gate host. For a development check, use `--rounds 1`.
