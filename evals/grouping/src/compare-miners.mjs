// Run each pair sequentially on identical synthetic NDJSON, reversing the order on odd shuffles.
import { spawnSync } from "node:child_process";
import { loadavg } from "node:os";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { loadCallSites } from "./callsite.mjs";
import { generateBenchmark } from "./generator.mjs";
import { aggregateShuffles, scoreGrouping } from "./scorer.mjs";

const seed = "bind-eval-v1";
const training = ["shop-node"];
const heldOut = ["shop-swift", "synthetic"];
const profiles = ["bare", "pino_json", "timestamp_level"];
const windowNs = 60_000_000_000;
const mac = process.platform === "darwin";

function dataset(fixtureNames, profile, totalLines, shuffle) {
  const paths = fixtureNames.map((name) =>
    fileURLToPath(new URL(`../fixtures/callsites/${name}.callsites.json`, import.meta.url))
  );
  const { callsites, repos } = loadCallSites(paths);
  return generateBenchmark({
    callsites, repos, condition: "mined", profile, totalLines, seed,
    shuffleSeed: `${seed}:shuffle:${shuffle}`,
  });
}

function replayShape(records) {
  let start = records[0].observed_ts;
  const windows = [0];
  for (const record of records) {
    if (record.observed_ts - start >= windowNs) {
      start = record.observed_ts;
      windows.push(0);
    }
    windows[windows.length - 1]++;
  }
  return {
    seconds: (records.at(-1).observed_ts - records[0].observed_ts) / 1e9,
    lines_per_window: windows,
  };
}

function measure(binary, input, profile, miner, parameters, mask) {
  const timingArgs = mac ? ["-l"] : ["-f", "%M %U %S"];
  const load = loadavg()[0];
  const start = performance.now();
  const proc = spawnSync("/usr/bin/time", [...timingArgs, binary], {
    input,
    encoding: "utf8",
    timeout: 120_000,
    maxBuffer: 256 * 1024 * 1024,
    env: {
      ...process.env,
      BIND_MINER: miner,
      BIND_PROFILE: profile,
      BIND_MASKING: mask ? "on" : "off",
      BIND_BRAIN_WEIGHT: String(parameters.weight),
      BIND_BRAIN_BRANCHES: String(parameters.branches),
      LC_ALL: "C",
    },
  });
  const seconds = (performance.now() - start) / 1000;
  if (proc.error || proc.status !== 0) {
    throw new Error(`${miner} ${profile}: ${proc.error ?? (proc.stderr || proc.signal)}`);
  }
  const rss = mac
    ? proc.stderr.match(/^\s*(\d+)\s+maximum resident set size$/m)
    : proc.stderr.match(/^\s*(\d+)\s+([\d.]+)\s+([\d.]+)\s*$/m);
  const cpu = mac ? proc.stderr.match(/([\d.]+) user\s+([\d.]+) sys/) : rss?.slice(1);
  if (!rss || !cpu) throw new Error(`Missing time statistics from ${miner}: ${proc.stderr}`);
  const predictions = proc.stdout.trim().split("\n").map((line) => JSON.parse(line));
  return {
    predictions,
    seconds,
    peak_rss_bytes: Number(rss[1]) * (mac ? 1 : 1024),
    cpu_seconds: Number(cpu[1]) + Number(cpu[2]),
    load_1m: load,
  };
}

function run(binary, profile, generated, input, miner, parameters, mask) {
  const { predictions, ...timing } = measure(binary, input, profile, miner, parameters, mask);
  return {
    ...scoreGrouping(generated.manifest, predictions),
    ...timing,
    lines_per_second: predictions.length / timing.seconds,
  };
}

function ndjson(records) {
  return records.map((record) => JSON.stringify(record)).join("\n") + "\n";
}

function tune(binary) {
  const generated = dataset(training, "bare", 1000, 0);
  const input = ndjson(generated.records);
  const drain = run(binary, "bare", generated, input, "drain", {}, true);
  const brain = [];
  for (const weight of [25, 50, 75]) {
    for (const branches of [2, 3, 5]) {
      const parameters = { weight, branches };
      brain.push({
        parameters,
        ...run(binary, "bare", generated, input, "brain", parameters, true),
      });
    }
  }
  return { seed, fixtures: training, drain, brain };
}

function summarize(runs) {
  const { metrics } = aggregateShuffles(runs);
  for (const key of ["lines_per_second", "peak_rss_bytes", "cpu_seconds"]) {
    const values = runs.map((run) => run[key]).sort((a, b) => a - b);
    metrics[key] = {
      median: values[Math.floor(values.length / 2)],
      min: values[0],
      max: values.at(-1),
      range: values.at(-1) - values[0],
    };
  }
  return metrics;
}

function compare(binary, fixtureNames, profile, parameters, { totalLines = 1000, shuffles = 5, mask = true } = {}) {
  const runs = { drain: [], brain: [] };
  const replays = [];
  for (let shuffle = 0; shuffle < shuffles; shuffle++) {
    const generated = dataset(fixtureNames, profile, totalLines, shuffle);
    const input = ndjson(generated.records);
    replays.push({ shuffle, ...replayShape(generated.records) });
    const order = shuffle % 2 === 0 ? ["drain", "brain"] : ["brain", "drain"];
    for (const miner of order) {
      console.error(`${fixtureNames.join("+")} ${profile} ${totalLines} mask=${mask} shuffle=${shuffle} ${miner}`);
      runs[miner].push(run(binary, profile, generated, input, miner, parameters, mask));
    }
  }
  return {
    fixtures: fixtureNames, profile, mask, totalLines, replays, runs,
    drain: summarize(runs.drain),
    brain: summarize(runs.brain),
  };
}

const [binaryArg, mode, weightArg, branchesArg] = process.argv.slice(2);
if (!binaryArg || !["tune", "compare", "scale"].includes(mode)) {
  throw new Error("Usage: node compare-miners.mjs <binary> tune|compare|scale [brain-weight brain-branches]");
}
const binary = resolve(binaryArg);
if (mode === "tune") {
  console.log(JSON.stringify(tune(binary), null, 2));
} else {
  const parameters = { weight: Number(weightArg), branches: Number(branchesArg) };
  if (!Number.isInteger(parameters.weight) || parameters.weight < 0 || parameters.weight > 100 ||
      !Number.isInteger(parameters.branches) || parameters.branches < 2) {
    throw new Error("compare and scale require the frozen Brain weight (0..100) and branch threshold (>=2)");
  }
  const full = [...training, ...heldOut];
  const results = mode === "scale"
    ? [compare(binary, full, "pino_json", parameters, { totalLines: 10_000, shuffles: 1 })]
    : [
        ...profiles.map((profile) => compare(binary, heldOut, profile, parameters)),
        ...profiles.map((profile) => compare(binary, full, profile, parameters)),
        compare(binary, heldOut, "bare", parameters, { shuffles: 1, mask: false }),
      ];
  console.log(JSON.stringify({ seed, parameters, results }, null, 2));
}
