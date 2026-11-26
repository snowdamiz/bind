#!/usr/bin/env node
// CLI for Bind's deterministic grouping benchmark generator and scorer (section 17, T2.6.3).

import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { loadCallSites } from "./callsite.mjs";
import { generateBenchmark, writeBenchmark } from "./generator.mjs";
import {
  aggregateShuffles,
  formatScoreReport,
  formatShuffleReport,
  loadNdjson,
  scoreGrouping,
} from "./scorer.mjs";
import { runOtelOracle, runSdkOracle } from "./oracle.mjs";
import { runExternalMiner } from "./miner-runner.mjs";
import {
  CONDITIONS,
  FORMATTER_PROFILES,
  MINER_ONLY_TARGETS,
  PIPELINE_TARGETS,
} from "./targets.mjs";

const __dirname = dirname(fileURLToPath(import.meta.url));
const DEFAULT_CALLSITES = [
  resolve(__dirname, "../fixtures/callsites/shop-node.callsites.json"),
  resolve(__dirname, "../fixtures/callsites/shop-swift.callsites.json"),
  resolve(__dirname, "../fixtures/callsites/synthetic.callsites.json"),
];

const DRAIN_UNAVAILABLE_NOTICE = [
  "Unavailable integration: Independent Drain miner (T2.3.1, services/loader in Mesh) is not present in this repository yet.",
  "How to run:",
  "  1) Plug in Drain (or Brain) once built via --miner-cmd '<command>' (JSONL stdin -> JSONL stdout).",
  "  2) Score precomputed predictions against a generated manifest via:",
  "       node src/cli.mjs score --manifest <manifest.ndjson> --predictions <predictions.ndjson>",
  "  3) Verify the section 17 sdk/otel 1.0 grouping invariant via:",
  "       node src/cli.mjs eval --condition sdk --adapter oracle",
  "       node src/cli.mjs eval --condition otel --adapter oracle",
].join("\n");

function printUsage() {
  console.log(`Usage: bind-eval-grouping <command> [options]

Commands:
  generate   Generate a deterministic benchmark corpus from CallSite JSON
  score      Score a predictions NDJSON file against a manifest NDJSON file
  eval       Generate benchmark(s), run a miner or oracle, and report grouping metrics

Common options:
  --callsites <path>          CallSite JSON path (repeatable; defaults to P2 demo + synthetic fixtures)
  --condition <name>          One of: ${CONDITIONS.join(", ")} (default: mined)
  --profile <name>            One of: ${FORMATTER_PROFILES.join(", ")} (default: bare)
  --lines <n>                 Total lines to generate (default: 1000)
  --seed <str>                Content generation seed (default: bind-eval-v1)
  --shuffle-seed <str>        Arrival-order shuffle seed (default: same as --seed)
  --zipf-s <float>            Zipf exponent s (default: 1.0)
  --next-literal-rate <float> Rate of next-literal injection on eligible holes (default: 0.02)
  --out <dir>                 Output directory for generate (required for generate)
  --manifest <path>           Manifest NDJSON path (for score)
  --predictions <path>        Predictions NDJSON path (for score or eval)
  --miner-cmd <cmd>           External miner command (stdin records.ndjson -> stdout predictions.ndjson)
  --adapter <oracle>          Built-in oracle adapter for sdk/otel conditions only
  --shuffles <n>              Number of arrival-order shuffles for eval (default: 1; use 5 for miner comparison)
  --no-collapse-wildcards     Disable Loghub-2.0 consecutive <*> collapsing
  --check-targets             Exit non-zero if metrics are below section 17 targets
  --miner-only-targets        Use T2.3.1 standalone miner targets (GA >= 0.85, FGA >= 0.60)
  --min-ga <float>            Custom minimum GA threshold
  --min-pa <float>            Custom minimum PA threshold
  --min-fga <float>           Custom minimum FGA threshold
  --min-fta <float>           Custom minimum FTA threshold
  --json                      Emit machine-readable JSON output
  --help                      Show this message`);
}

function parseArgs(argv) {
  const args = {
    callsites: [],
    flags: new Set(),
    values: {},
  };

  let i = 0;
  while (i < argv.length) {
    const token = argv[i];
    if (!token.startsWith("--")) {
      i += 1;
      continue;
    }
    const key = token.slice(2);
    if (
      key === "json" ||
      key === "help" ||
      key === "no-collapse-wildcards" ||
      key === "check-targets" ||
      key === "miner-only-targets"
    ) {
      args.flags.add(key);
      i += 1;
      continue;
    }
    const next = argv[i + 1];
    if (next === undefined) {
      throw new Error(`Option --${key} requires a value`);
    }
    if (key === "callsites") {
      args.callsites.push(next);
    } else {
      args.values[key] = next;
    }
    i += 2;
  }

  return args;
}

function parseFloatOpt(val, fallback, name) {
  if (val === undefined) return fallback;
  const n = Number(val);
  if (!Number.isFinite(n)) {
    throw new Error(`Invalid numeric value for --${name}: ${val}`);
  }
  return n;
}

function parseIntOpt(val, fallback, name) {
  if (val === undefined) return fallback;
  const n = Number(val);
  if (!Number.isInteger(n) || n < 1) {
    throw new Error(`Invalid positive integer for --${name}: ${val}`);
  }
  return n;
}

function checkThresholds(metricsObj, targets) {
  const failures = [];
  for (const [key, minVal] of Object.entries(targets)) {
    if (typeof minVal !== "number") continue;
    const actual =
      typeof metricsObj[key] === "object" && metricsObj[key] !== null
        ? metricsObj[key].median
        : metricsObj[key];
    if (actual < minVal) {
      failures.push(`${key.toUpperCase()} ${actual.toFixed(4)} < ${minVal.toFixed(4)}`);
    }
  }
  return failures;
}

function handleGenerate(args) {
  const outDir = args.values.out;
  if (!outDir) {
    throw new Error("generate requires --out <dir>");
  }
  const callsitePaths =
    args.callsites.length > 0 ? args.callsites : DEFAULT_CALLSITES;
  const { callsites, repos } = loadCallSites(callsitePaths);

  const condition = args.values.condition ?? "mined";
  const profile = args.values.profile ?? "bare";
  const totalLines = parseIntOpt(args.values.lines, 1000, "lines");
  const seed = args.values.seed ?? "bind-eval-v1";
  const shuffleSeed = args.values["shuffle-seed"];
  const zipfExponent = parseFloatOpt(args.values["zipf-s"], 1.0, "zipf-s");
  const nextLiteralRate = parseFloatOpt(
    args.values["next-literal-rate"],
    0.02,
    "next-literal-rate"
  );

  const dataset = generateBenchmark({
    callsites,
    repos,
    seed,
    shuffleSeed,
    condition,
    profile,
    totalLines,
    zipfExponent,
    nextLiteralRate,
  });

  const paths = writeBenchmark(outDir, dataset);
  if (args.flags.has("json")) {
    console.log(JSON.stringify({ meta: dataset.meta, files: paths }, null, 2));
  } else {
    console.log(
      `Generated ${dataset.meta.total_lines} lines across ${dataset.meta.template_count} templates (condition=${condition}, profile=${profile}, seed=${seed})`
    );
    console.log(`  records:   ${paths.recordsPath}`);
    console.log(`  manifest:  ${paths.manifestPath}`);
    console.log(`  templates: ${paths.templatesPath}`);
    console.log(`  meta:      ${paths.metaPath}`);
  }
}

function handleScore(args) {
  const manifestPath = args.values.manifest;
  const predictionsPath = args.values.predictions;
  if (!manifestPath || !predictionsPath) {
    throw new Error("score requires --manifest <path> and --predictions <path>");
  }

  const manifest = loadNdjson(manifestPath);
  const predictions = loadNdjson(predictionsPath);
  const collapseConsecutiveWildcards = !args.flags.has("no-collapse-wildcards");

  const report = scoreGrouping(manifest, predictions, {
    collapseConsecutiveWildcards,
  });

  const customTargets = {};
  if (args.values["min-ga"] !== undefined) {
    customTargets.ga = parseFloatOpt(args.values["min-ga"], 0, "min-ga");
  }
  if (args.values["min-pa"] !== undefined) {
    customTargets.pa = parseFloatOpt(args.values["min-pa"], 0, "min-pa");
  }
  if (args.values["min-fga"] !== undefined) {
    customTargets.fga = parseFloatOpt(args.values["min-fga"], 0, "min-fga");
  }
  if (args.values["min-fta"] !== undefined) {
    customTargets.fta = parseFloatOpt(args.values["min-fta"], 0, "min-fta");
  }
  const hasTargets = Object.keys(customTargets).length > 0;

  if (args.flags.has("json")) {
    console.log(JSON.stringify(report, null, 2));
  } else {
    console.log(
      formatScoreReport(report, {
        title: "Grouping Score Report",
        targets: hasTargets ? customTargets : null,
      })
    );
  }

  if (hasTargets) {
    const failures = checkThresholds(report, customTargets);
    if (failures.length > 0) {
      console.error(`Threshold check failed: ${failures.join(", ")}`);
      process.exitCode = 1;
    }
  }
}

function handleEval(args) {
  const condition = args.values.condition ?? "mined";
  const profile = args.values.profile ?? "bare";
  const totalLines = parseIntOpt(args.values.lines, 1000, "lines");
  const seed = args.values.seed ?? "bind-eval-v1";
  const shuffles = parseIntOpt(args.values.shuffles, 1, "shuffles");
  const zipfExponent = parseFloatOpt(args.values["zipf-s"], 1.0, "zipf-s");
  const nextLiteralRate = parseFloatOpt(
    args.values["next-literal-rate"],
    0.02,
    "next-literal-rate"
  );
  const collapseConsecutiveWildcards = !args.flags.has("no-collapse-wildcards");

  const minerCmd = args.values["miner-cmd"];
  const predictionsPath = args.values.predictions;
  const adapter = args.values.adapter;

  if (!minerCmd && !predictionsPath && !adapter) {
    console.error(DRAIN_UNAVAILABLE_NOTICE);
    process.exitCode = 2;
    return;
  }

  if (adapter && adapter !== "oracle") {
    throw new Error(
      `Unsupported --adapter ${JSON.stringify(adapter)}; only "oracle" (for sdk/otel) is built in`
    );
  }
  if (adapter === "oracle" && condition !== "sdk" && condition !== "otel") {
    throw new Error(
      `--adapter oracle only supports sdk and otel conditions (section 17). For ${condition}, supply --miner-cmd or --predictions.\n\n${DRAIN_UNAVAILABLE_NOTICE}`
    );
  }
  if (predictionsPath && shuffles > 1) {
    throw new Error("--predictions cannot be combined with --shuffles > 1");
  }

  const callsitePaths =
    args.callsites.length > 0 ? args.callsites : DEFAULT_CALLSITES;
  const { callsites, repos } = loadCallSites(callsitePaths);

  const targets = args.flags.has("miner-only-targets")
    ? MINER_ONLY_TARGETS[condition] ?? null
    : PIPELINE_TARGETS[condition] ?? null;

  const reports = [];
  for (let s = 0; s < shuffles; s++) {
    const shuffleSeed =
      shuffles === 1 ? args.values["shuffle-seed"] ?? seed : `${seed}:shuffle:${s}`;

    const dataset = generateBenchmark({
      callsites,
      repos,
      seed,
      shuffleSeed,
      condition,
      profile,
      totalLines,
      zipfExponent,
      nextLiteralRate,
    });

    let predictions;
    if (predictionsPath) {
      predictions = loadNdjson(predictionsPath);
    } else if (adapter === "oracle") {
      predictions =
        condition === "sdk"
          ? runSdkOracle(dataset.records)
          : runOtelOracle(dataset.records, callsites);
    } else {
      predictions = runExternalMiner(minerCmd, dataset.records, {
        condition,
        profile,
      });
    }

    const score = scoreGrouping(dataset.manifest, predictions, {
      collapseConsecutiveWildcards,
    });
    reports.push(score);
  }

  if (shuffles === 1) {
    const report = reports[0];
    if (args.flags.has("json")) {
      console.log(
        JSON.stringify({ condition, profile, seed, targets, report }, null, 2)
      );
    } else {
      console.log(
        formatScoreReport(report, {
          title: `Grouping Evaluation (condition=${condition}, profile=${profile})`,
          targets,
        })
      );
    }
    if (args.flags.has("check-targets") && targets) {
      const failures = checkThresholds(report, targets);
      if (failures.length > 0) {
        console.error(`Target check failed: ${failures.join(", ")}`);
        process.exitCode = 1;
      }
    }
  } else {
    const agg = aggregateShuffles(reports);
    if (args.flags.has("json")) {
      console.log(
        JSON.stringify(
          { condition, profile, seed, targets, aggregate: agg },
          null,
          2
        )
      );
    } else {
      console.log(
        formatShuffleReport(agg, {
          title: `Grouping Evaluation (condition=${condition}, profile=${profile}, shuffles=${shuffles})`,
          targets,
        })
      );
    }
    if (args.flags.has("check-targets") && targets) {
      const failures = checkThresholds(agg.metrics, targets);
      if (failures.length > 0) {
        console.error(`Target check failed: ${failures.join(", ")}`);
        process.exitCode = 1;
      }
    }
  }
}

export function main(argv = process.argv.slice(2)) {
  const command = argv[0];
  if (!command || command === "--help" || command === "-h") {
    printUsage();
    return;
  }

  const args = parseArgs(argv.slice(1));
  if (args.flags.has("help")) {
    printUsage();
    return;
  }

  switch (command) {
    case "generate":
      handleGenerate(args);
      break;
    case "score":
      handleScore(args);
      break;
    case "eval":
      handleEval(args);
      break;
    default:
      throw new Error(`Unknown command: ${command}`);
  }
}

const isMain =
  process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  try {
    main();
  } catch (err) {
    console.error(`Error: ${err.message}`);
    process.exitCode = 1;
  }
}
