import { describe, it } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { loadCallSites } from "../src/callsite.mjs";
import { generateBenchmark } from "../src/generator.mjs";
import { runOtelOracle, runSdkOracle } from "../src/oracle.mjs";
import { loadNdjson, scoreGrouping } from "../src/scorer.mjs";

const __dirname = dirname(fileURLToPath(import.meta.url));
const SMALL_EXACT_DIR = resolve(__dirname, "../fixtures/small-exact");
const ALL_CALLSITES = [
  resolve(__dirname, "../fixtures/callsites/shop-node.callsites.json"),
  resolve(__dirname, "../fixtures/callsites/shop-swift.callsites.json"),
  resolve(__dirname, "../fixtures/callsites/synthetic.callsites.json"),
];

describe("Small exact-score fixture verification", () => {
  const manifest = loadNdjson(resolve(SMALL_EXACT_DIR, "manifest.ndjson"));
  const expected = JSON.parse(
    readFileSync(resolve(SMALL_EXACT_DIR, "expected-scores.json"), "utf8")
  );

  it("matches exact expected scores on predictions-perfect.ndjson", () => {
    const predictions = loadNdjson(
      resolve(SMALL_EXACT_DIR, "predictions-perfect.ndjson")
    );
    const actual = scoreGrouping(manifest, predictions);

    for (const [key, expectedVal] of Object.entries(expected.perfect)) {
      assert.equal(
        actual[key],
        expectedVal,
        `Metric ${key}: expected ${expectedVal}, got ${actual[key]}`
      );
    }
  });

  it("matches exact expected scores on predictions-mixed.ndjson (split + merge + token error)", () => {
    const predictions = loadNdjson(
      resolve(SMALL_EXACT_DIR, "predictions-mixed.ndjson")
    );
    const actual = scoreGrouping(manifest, predictions);

    for (const [key, expectedVal] of Object.entries(expected.mixed)) {
      assert.equal(
        actual[key],
        expectedVal,
        `Metric ${key}: expected ${expectedVal}, got ${actual[key]}`
      );
    }
  });

  it("satisfies section 17 sdk and otel 1.0 grouping invariant end to end", () => {
    const { callsites, repos } = loadCallSites(ALL_CALLSITES);

    const sdkDataset = generateBenchmark({
      callsites,
      repos,
      seed: "oracle-verify",
      condition: "sdk",
      profile: "bare",
      totalLines: 300,
    });
    const sdkScore = scoreGrouping(
      sdkDataset.manifest,
      runSdkOracle(sdkDataset.records)
    );
    assert.equal(sdkScore.ga, 1.0);
    assert.equal(sdkScore.pa, 1.0);
    assert.equal(sdkScore.fga, 1.0);
    assert.equal(sdkScore.fta, 1.0);

    const otelDataset = generateBenchmark({
      callsites,
      repos,
      seed: "oracle-verify",
      condition: "otel",
      profile: "bare",
      totalLines: 300,
    });
    const otelScore = scoreGrouping(
      otelDataset.manifest,
      runOtelOracle(otelDataset.records, callsites)
    );
    assert.equal(otelScore.ga, 1.0);
    assert.equal(otelScore.pa, 1.0);
    assert.equal(otelScore.fga, 1.0);
    assert.equal(otelScore.fta, 1.0);
  });
});
