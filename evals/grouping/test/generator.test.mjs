import { describe, it } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { loadCallSites, validateCallSite } from "../src/callsite.mjs";
import {
  allocateZipfCounts,
  generateBenchmark,
  writeBenchmark,
} from "../src/generator.mjs";
import { HOLE_CLASSES } from "../src/targets.mjs";

const __dirname = dirname(fileURLToPath(import.meta.url));
const CALLSITE_FIXTURES = [
  resolve(__dirname, "../fixtures/callsites/shop-node.callsites.json"),
  resolve(__dirname, "../fixtures/callsites/shop-swift.callsites.json"),
  resolve(__dirname, "../fixtures/callsites/synthetic.callsites.json"),
];

describe("CallSite loader and validator", () => {
  it("loads all P2 hand-written CallSite fixtures pinned to commit SHAs", () => {
    const { callsites, repos } = loadCallSites(CALLSITE_FIXTURES);
    assert.equal(repos.length, 3);
    assert.ok(callsites.length >= 15);
    for (const repo of repos) {
      assert.match(repo.commit_sha, /^[0-9a-f]{40}$/);
    }
  });

  it("rejects malformed CallSite JSON", () => {
    assert.throws(
      () =>
        validateCallSite({
          repo_id: "github.com/bind/bad",
          commit_sha: "not-a-sha",
          path: "src/a.ts",
          line: 1,
          symbol: "fn",
          language: "ts",
          logger: "pino.info",
          skeleton: [{ lit: "hi" }],
          holes: [],
        }),
      /40-character hex/
    );

    assert.throws(
      () =>
        validateCallSite({
          repo_id: "github.com/bind/bad",
          commit_sha: "0123456789abcdef0123456789abcdef01234567",
          path: "src/a.ts",
          line: 1,
          symbol: "fn",
          language: "ts",
          logger: "pino.info",
          skeleton: [{ lit: "order " }, { hole: 0 }],
          holes: [],
        }),
      /missing from holes/
    );
  });
});

describe("Deterministic benchmark generator (section 17)", () => {
  it("produces byte-for-byte identical output files for the same seed", () => {
    const { callsites, repos } = loadCallSites(CALLSITE_FIXTURES);
    const tmpA = mkdtempSync(join(tmpdir(), "bind-gen-a-"));
    const tmpB = mkdtempSync(join(tmpdir(), "bind-gen-b-"));
    try {
      const dsA = generateBenchmark({
        callsites,
        repos,
        seed: "determinism-seed-42",
        condition: "mined",
        profile: "bare",
        totalLines: 250,
      });
      const dsB = generateBenchmark({
        callsites,
        repos,
        seed: "determinism-seed-42",
        condition: "mined",
        profile: "bare",
        totalLines: 250,
      });

      writeBenchmark(tmpA, dsA);
      writeBenchmark(tmpB, dsB);

      for (const file of [
        "meta.json",
        "records.ndjson",
        "manifest.ndjson",
        "templates.json",
      ]) {
        const a = readFileSync(join(tmpA, file), "utf8");
        const b = readFileSync(join(tmpB, file), "utf8");
        assert.equal(a, b, `Mismatch in ${file}`);
      }
    } finally {
      rmSync(tmpA, { recursive: true, force: true });
      rmSync(tmpB, { recursive: true, force: true });
    }
  });

  it("renders all four conditions according to section 17 and section 6 RawRecord", () => {
    const { callsites, repos } = loadCallSites(CALLSITE_FIXTURES);

    const sdk = generateBenchmark({
      callsites,
      repos,
      seed: "cond-seed",
      condition: "sdk",
      profile: "bare",
      totalLines: 80,
    });
    for (let i = 0; i < sdk.records.length; i++) {
      const rec = sdk.records[i];
      assert.ok(rec.tpl && Array.isArray(rec.tpl.strings) && Array.isArray(rec.tpl.args));
      assert.equal(rec.tpl.strings.length, rec.tpl.args.length + 1);
      assert.ok(rec.callsite && typeof rec.callsite.file === "string");
      assert.equal(sdk.manifest[i].index_available, true);
    }

    const otel = generateBenchmark({
      callsites,
      repos,
      seed: "cond-seed",
      condition: "otel",
      profile: "bare",
      totalLines: 80,
    });
    for (let i = 0; i < otel.records.length; i++) {
      const rec = otel.records[i];
      assert.equal(rec.tpl, undefined);
      assert.equal(rec.callsite, undefined);
      assert.equal(rec.attrs["code.file.path"], otel.manifest[i].path);
      assert.equal(rec.attrs["code.line.number"], String(otel.manifest[i].line));
      assert.equal(otel.manifest[i].index_available, true);
    }

    const text = generateBenchmark({
      callsites,
      repos,
      seed: "cond-seed",
      condition: "text",
      profile: "bare",
      totalLines: 80,
    });
    for (let i = 0; i < text.records.length; i++) {
      const rec = text.records[i];
      assert.equal(rec.tpl, undefined);
      assert.equal(rec.callsite, undefined);
      assert.deepEqual(rec.attrs, {});
      assert.equal(text.manifest[i].index_available, true);
    }

    const mined = generateBenchmark({
      callsites,
      repos,
      seed: "cond-seed",
      condition: "mined",
      profile: "bare",
      totalLines: 80,
    });
    for (let i = 0; i < mined.records.length; i++) {
      const rec = mined.records[i];
      assert.equal(rec.tpl, undefined);
      assert.equal(rec.callsite, undefined);
      assert.deepEqual(rec.attrs, {});
      assert.equal(mined.manifest[i].index_available, false);
    }
  });

  it("renders text and mined bodies through all three formatter profiles", () => {
    const { callsites, repos } = loadCallSites(CALLSITE_FIXTURES);

    const pino = generateBenchmark({
      callsites,
      repos,
      seed: "fmt-seed",
      condition: "mined",
      profile: "pino_json",
      totalLines: 100,
    });
    for (let i = 0; i < pino.records.length; i++) {
      const parsed = JSON.parse(pino.records[i].body);
      assert.equal(typeof parsed.level, "number");
      assert.equal(typeof parsed.time, "number");
      assert.equal(typeof parsed.msg, "string");
      assert.ok(pino.manifest[i].ground_truth_template.includes('"msg":"'));
    }

    const tsLevel = generateBenchmark({
      callsites,
      repos,
      seed: "fmt-seed",
      condition: "text",
      profile: "timestamp_level",
      totalLines: 100,
    });
    for (let i = 0; i < tsLevel.records.length; i++) {
      assert.match(
        tsLevel.records[i].body,
        /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z (TRACE|DEBUG|INFO|WARN|ERROR|FATAL) /
      );
      assert.match(
        tsLevel.manifest[i].ground_truth_template,
        /^<\*> (TRACE|DEBUG|INFO|WARN|ERROR|FATAL) /
      );
    }

    assert.throws(
      () =>
        generateBenchmark({
          callsites,
          repos,
          condition: "sdk",
          profile: "pino_json",
          totalLines: 20,
        }),
      /only to text and mined/
    );
  });

  it("covers all 11 hole classes, multi-token values, and skips opaque call sites", () => {
    const { callsites, repos } = loadCallSites(CALLSITE_FIXTURES);
    const ds = generateBenchmark({
      callsites,
      repos,
      seed: "coverage-seed",
      condition: "mined",
      profile: "bare",
      totalLines: 600,
    });

    assert.equal(ds.meta.skipped_opaque_count, 1);

    const seenClasses = new Set();
    let multiTokenValues = 0;
    const tokenCountsForRest = new Set();

    for (const m of ds.manifest) {
      for (const field of Object.values(m.fields)) {
        seenClasses.add(field.class);
        if (field.class === "rest" || field.class === "until") {
          const toks = field.raw.trim().split(/\s+/).filter(Boolean).length;
          if (toks > 1) multiTokenValues += 1;
          if (field.class === "rest") tokenCountsForRest.add(toks);
        }
        if (field.class === "int") {
          assert.match(field.raw, /^-?\d+$/);
        } else if (field.class === "float") {
          assert.match(field.raw, /^-?\d+\.\d+$/);
        } else if (field.class === "uuid") {
          assert.match(
            field.raw,
            /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
          );
        } else if (field.class === "hex") {
          assert.match(field.raw, /^[0-9a-f]+$/);
        } else if (field.class === "json") {
          assert.doesNotThrow(() => JSON.parse(field.raw));
        }
      }
    }

    for (const cls of HOLE_CLASSES) {
      assert.ok(seenClasses.has(cls), `Missing hole class in generated corpus: ${cls}`);
    }
    assert.ok(multiTokenValues > 10, "Expected multi-token free-text values");
    assert.ok(
      tokenCountsForRest.size >= 2,
      "Expected variable token counts for multi-token rest holes"
    );
  });

  it("injects the next literal into ~2% of eligible hole values and 0% when disabled", () => {
    const { callsites } = loadCallSites([
      resolve(__dirname, "../fixtures/callsites/shop-node.callsites.json"),
    ]);

    // Filter to site 1006 which has word, quoted, and until holes followed by literals.
    const site1006 = callsites.filter((c) => c.site_id === "1006");

    const ds = generateBenchmark({
      callsites: site1006,
      seed: "next-lit-seed",
      condition: "mined",
      profile: "bare",
      totalLines: 2000,
      nextLiteralRate: 0.02,
    });

    // 3 eligible holes per line => 6000 eligible hole draws.
    // Expected ~120 injected lines (~5.9% of lines since 1 - 0.98^3 ≈ 0.0588).
    const injectedLines = ds.manifest.filter((m) => m.injected_next_literal).length;
    assert.ok(
      injectedLines >= 70 && injectedLines <= 170,
      `Expected ~118 injected lines for 3 eligible holes x 2000 lines at 2%, got ${injectedLines}`
    );

    const dsZero = generateBenchmark({
      callsites: site1006,
      seed: "next-lit-seed",
      condition: "mined",
      profile: "bare",
      totalLines: 500,
      nextLiteralRate: 0,
    });
    assert.equal(
      dsZero.manifest.filter((m) => m.injected_next_literal).length,
      0
    );
  });

  it("allocates Zipf-distributed volumes and preserves multiset across shuffle seeds", () => {
    const counts = allocateZipfCounts(5, 100, 1.0);
    assert.equal(
      counts.reduce((a, b) => a + b, 0),
      100
    );
    assert.ok(counts[0] > counts[1] && counts[1] > counts[4]);
    assert.ok(counts.every((c) => c >= 1));

    const { callsites, repos } = loadCallSites(CALLSITE_FIXTURES);
    const s0 = generateBenchmark({
      callsites,
      repos,
      seed: "same-content",
      shuffleSeed: "order-0",
      condition: "mined",
      profile: "bare",
      totalLines: 200,
    });
    const s1 = generateBenchmark({
      callsites,
      repos,
      seed: "same-content",
      shuffleSeed: "order-1",
      condition: "mined",
      profile: "bare",
      totalLines: 200,
    });

    const bodies0 = s0.records.map((r) => r.body);
    const bodies1 = s1.records.map((r) => r.body);
    assert.notDeepEqual(bodies0, bodies1, "Different shuffle seeds should change arrival order");
    assert.deepEqual(
      bodies0.slice().sort(),
      bodies1.slice().sort(),
      "Different shuffle seeds must replay the exact same multiset of lines"
    );
  });

  it("collapses identical skeletons from distinct call sites into one ground-truth template", () => {
    const { callsites } = loadCallSites([
      resolve(__dirname, "../fixtures/callsites/synthetic.callsites.json"),
    ]);
    const healthSites = callsites.filter(
      (c) => c.site_id === "3004" || c.site_id === "3005"
    );
    const ds = generateBenchmark({
      callsites: healthSites,
      seed: "dup-skel",
      condition: "mined",
      profile: "bare",
      totalLines: 20,
    });

    assert.equal(ds.meta.callsite_count, 2);
    assert.equal(ds.meta.template_count, 1);
    const uniqueSiteIds = new Set(ds.manifest.map((m) => m.site_id));
    assert.equal(uniqueSiteIds.size, 2);
  });
});
