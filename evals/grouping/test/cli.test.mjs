import { describe, it } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));
const CLI = resolve(__dirname, "../src/cli.mjs");
const SMALL_EXACT_DIR = resolve(__dirname, "../fixtures/small-exact");
const STUB_MINER = resolve(__dirname, "./stub-miner.mjs");

function runCli(args) {
  return spawnSync(process.execPath, [CLI, ...args], {
    encoding: "utf8",
  });
}

describe("CLI end-to-end", () => {
  it("generates deterministic artifacts via `generate`", () => {
    const outDir = mkdtempSync(join(tmpdir(), "bind-cli-gen-"));
    try {
      const res = runCli([
        "generate",
        "--out",
        outDir,
        "--condition",
        "mined",
        "--profile",
        "timestamp_level",
        "--lines",
        "60",
        "--seed",
        "cli-seed",
        "--json",
      ]);
      assert.equal(res.status, 0, res.stderr);
      const out = JSON.parse(res.stdout);
      assert.equal(out.meta.total_lines, 60);
      assert.equal(out.meta.condition, "mined");
      assert.equal(out.meta.profile, "timestamp_level");
      assert.ok(existsSync(join(outDir, "records.ndjson")));
      assert.ok(existsSync(join(outDir, "manifest.ndjson")));
      assert.ok(existsSync(join(outDir, "meta.json")));
      assert.ok(existsSync(join(outDir, "templates.json")));

      const recordLines = readFileSync(join(outDir, "records.ndjson"), "utf8")
        .trim()
        .split("\n");
      assert.equal(recordLines.length, 60);
    } finally {
      rmSync(outDir, { recursive: true, force: true });
    }
  });

  it("scores small-exact fixture via `score --json` and enforces thresholds", () => {
    const res = runCli([
      "score",
      "--manifest",
      resolve(SMALL_EXACT_DIR, "manifest.ndjson"),
      "--predictions",
      resolve(SMALL_EXACT_DIR, "predictions-mixed.ndjson"),
      "--json",
    ]);
    assert.equal(res.status, 0, res.stderr);
    const report = JSON.parse(res.stdout);
    assert.equal(report.ga, 0.6);
    assert.equal(report.pa, 0.5);
    assert.equal(report.fga, 0.4);
    assert.equal(report.fta, 0.2);

    const failThreshold = runCli([
      "score",
      "--manifest",
      resolve(SMALL_EXACT_DIR, "manifest.ndjson"),
      "--predictions",
      resolve(SMALL_EXACT_DIR, "predictions-mixed.ndjson"),
      "--min-ga",
      "0.85",
    ]);
    assert.equal(failThreshold.status, 1);
    assert.match(failThreshold.stderr, /Threshold check failed/);
  });

  it("discloses unavailable independent Drain integration when `eval` runs without a miner", () => {
    const res = runCli(["eval", "--condition", "mined"]);
    assert.equal(res.status, 2);
    assert.match(res.stderr, /Independent Drain miner \(T2\.3\.1/);
  });

  it("executes an external miner via `--miner-cmd` across 5 shuffles", () => {
    const res = runCli([
      "eval",
      "--callsites",
      resolve(SMALL_EXACT_DIR, "callsites.json"),
      "--condition",
      "mined",
      "--profile",
      "bare",
      "--lines",
      "50",
      "--seed",
      "cli-miner-seed",
      "--shuffles",
      "5",
      "--miner-cmd",
      `${process.execPath} ${STUB_MINER}`,
      "--json",
    ]);
    assert.equal(res.status, 0, res.stderr);
    const parsed = JSON.parse(res.stdout);
    assert.equal(parsed.aggregate.shuffles, 5);
    assert.equal(parsed.aggregate.total_lines, 50);
    assert.equal(parsed.aggregate.ng, 5);
    assert.ok(parsed.aggregate.metrics.ga.median >= 0 && parsed.aggregate.metrics.ga.median <= 1);
    assert.ok(parsed.aggregate.metrics.fga.median >= 0 && parsed.aggregate.metrics.fga.median <= 1);
  });

  it("runs sdk oracle eval with --check-targets and passes at 1.0", () => {
    const res = runCli([
      "eval",
      "--condition",
      "sdk",
      "--adapter",
      "oracle",
      "--lines",
      "100",
      "--check-targets",
      "--json",
    ]);
    assert.equal(res.status, 0, res.stderr);
    const parsed = JSON.parse(res.stdout);
    assert.equal(parsed.report.ga, 1.0);
    assert.equal(parsed.report.pa, 1.0);
    assert.equal(parsed.report.fga, 1.0);
    assert.equal(parsed.report.fta, 1.0);
  });
});
