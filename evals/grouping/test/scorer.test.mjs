import { describe, it } from "node:test";
import assert from "node:assert/strict";

import {
  aggregateShuffles,
  normalizeTemplate,
  scoreGrouping,
} from "../src/scorer.mjs";

function closeTo(actual, expected, eps = 1e-12) {
  assert.ok(
    Math.abs(actual - expected) <= eps,
    `Expected ${actual} to equal ${expected} within ${eps}`
  );
}

describe("Grouping scorer (Loghub-2.0 / section 17)", () => {
  it("scores perfect grouping and parsing as 1.0 on all metrics", () => {
    const manifest = [
      { line_id: 0, template_id: "g1", ground_truth_template: "order <*> paid <*>" },
      { line_id: 1, template_id: "g1", ground_truth_template: "order <*> paid <*>" },
      { line_id: 2, template_id: "g2", ground_truth_template: "user <*> logout" },
    ];
    const predictions = [
      { line_id: 0, cluster_id: "p1", template: "order <*> paid <*>" },
      { line_id: 1, cluster_id: "p1", template: "order <*> paid <*>" },
      { line_id: 2, cluster_id: "p2", template: "user <*> logout" },
    ];

    const s = scoreGrouping(manifest, predictions);
    assert.equal(s.total_lines, 3);
    assert.equal(s.ng, 2);
    assert.equal(s.np, 2);
    assert.equal(s.nc, 2);
    assert.equal(s.nc_template, 2);
    assert.equal(s.ga, 1);
    assert.equal(s.pa, 1);
    assert.equal(s.pga, 1);
    assert.equal(s.rga, 1);
    assert.equal(s.fga, 1);
    assert.equal(s.pta, 1);
    assert.equal(s.rta, 1);
    assert.equal(s.fta, 1);
    assert.equal(s.jobs_per_template, 1);
    assert.equal(s.templates_per_cluster, 1);
    assert.equal(s.split_templates, 0);
    assert.equal(s.merged_clusters, 0);
  });

  it("computes exact rational scores when one template is split", () => {
    // g1 has 3 lines, g2 has 2 lines (N=5, Ng=2).
    // g1 is split into p1 (2 lines, exact template) and p2 (1 line, wrong template).
    // g2 is intact in p3 (2 lines, exact template).
    const manifest = [
      { line_id: 0, template_id: "g1", ground_truth_template: "a <*>" },
      { line_id: 1, template_id: "g1", ground_truth_template: "a <*>" },
      { line_id: 2, template_id: "g1", ground_truth_template: "a <*>" },
      { line_id: 3, template_id: "g2", ground_truth_template: "b <*>" },
      { line_id: 4, template_id: "g2", ground_truth_template: "b <*>" },
    ];
    const predictions = [
      { line_id: 0, cluster_id: "p1", template: "a <*>" },
      { line_id: 1, cluster_id: "p1", template: "a <*>" },
      { line_id: 2, cluster_id: "p2", template: "a literal" },
      { line_id: 3, cluster_id: "p3", template: "b <*>" },
      { line_id: 4, cluster_id: "p3", template: "b <*>" },
    ];

    const s = scoreGrouping(manifest, predictions);
    assert.equal(s.ng, 2);
    assert.equal(s.np, 3);
    assert.equal(s.nc, 1);
    assert.equal(s.nc_template, 1);
    closeTo(s.ga, 2 / 5); // only g2 (2 lines) has exact group match
    closeTo(s.pa, 4 / 5); // lines 0,1,3,4 match template
    closeTo(s.pga, 1 / 3);
    closeTo(s.rga, 1 / 2);
    closeTo(s.fga, 2 / 5); // 2 * (1/3) * (1/2) / (1/3 + 1/2) = 2/5
    closeTo(s.pta, 1 / 3);
    closeTo(s.rta, 1 / 2);
    closeTo(s.fta, 2 / 5);
    closeTo(s.jobs_per_template, 3 / 2);
    closeTo(s.templates_per_cluster, 1);
    assert.equal(s.split_templates, 1);
    assert.equal(s.merged_clusters, 0);
  });

  it("computes exact rational scores when two templates are merged", () => {
    const manifest = [
      { line_id: 0, template_id: "g1", ground_truth_template: "start <*>" },
      { line_id: 1, template_id: "g2", ground_truth_template: "stop <*>" },
      { line_id: 2, template_id: "g3", ground_truth_template: "ping <*>" },
    ];
    const predictions = [
      { line_id: 0, cluster_id: "p12", template: "<*> <*>" },
      { line_id: 1, cluster_id: "p12", template: "<*> <*>" },
      { line_id: 2, cluster_id: "p3", template: "ping <*>" },
    ];

    const s = scoreGrouping(manifest, predictions);
    assert.equal(s.ng, 3);
    assert.equal(s.np, 2);
    assert.equal(s.nc, 1);
    assert.equal(s.nc_template, 1);
    closeTo(s.ga, 1 / 3);
    closeTo(s.pa, 1 / 3);
    closeTo(s.pga, 1 / 2);
    closeTo(s.rga, 1 / 3);
    closeTo(s.fga, 2 / 5);
    closeTo(s.fta, 2 / 5);
    closeTo(s.jobs_per_template, 1);
    closeTo(s.templates_per_cluster, 3 / 2);
    assert.equal(s.split_templates, 0);
    assert.equal(s.merged_clusters, 1);
  });

  it("distinguishes GA/FGA = 1.0 from PA/FTA < 1.0 when tokens are misclassified", () => {
    const manifest = [
      { line_id: 0, template_id: "g1", ground_truth_template: "order <*> paid <*> in <*>ms" },
      { line_id: 1, template_id: "g1", ground_truth_template: "order <*> paid <*> in <*>ms" },
    ];
    // Right cluster, but static suffix "ms" was swallowed into "<*>".
    const predictions = [
      { line_id: 0, cluster_id: "p1", template: "order <*> paid <*> in <*>" },
      { line_id: 1, cluster_id: "p1", template: "order <*> paid <*> in <*>" },
    ];

    const s = scoreGrouping(manifest, predictions);
    assert.equal(s.ga, 1);
    assert.equal(s.fga, 1);
    assert.equal(s.pa, 0);
    assert.equal(s.fta, 0);
  });

  it("supports both Loghub-2.0 consecutive wildcard collapse and strict mode", () => {
    assert.equal(
      normalizeTemplate("failed: <*> <*> <*>", { collapseConsecutiveWildcards: true }),
      "failed: <*>"
    );
    assert.equal(
      normalizeTemplate("failed: <*> <*> <*>", { collapseConsecutiveWildcards: false }),
      "failed: <*> <*> <*>"
    );

    const manifest = [
      { line_id: 0, template_id: "g1", ground_truth_template: "failed: <*>" },
      { line_id: 1, template_id: "g1", ground_truth_template: "failed: <*>" },
    ];
    const predictions = [
      { line_id: 0, cluster_id: "p1", template: "failed: <*> <*> <*>" },
      { line_id: 1, cluster_id: "p1", template: "failed: <*> <*> <*>" },
    ];

    const collapsed = scoreGrouping(manifest, predictions, {
      collapseConsecutiveWildcards: true,
    });
    assert.equal(collapsed.pa, 1);
    assert.equal(collapsed.fta, 1);

    const strict = scoreGrouping(manifest, predictions, {
      collapseConsecutiveWildcards: false,
    });
    assert.equal(strict.ga, 1);
    assert.equal(strict.fga, 1);
    assert.equal(strict.pa, 0);
    assert.equal(strict.fta, 0);
  });

  it("validates missing, duplicate, and unknown line_ids", () => {
    const manifest = [
      { line_id: 0, template_id: "g1", ground_truth_template: "a <*>" },
      { line_id: 1, template_id: "g1", ground_truth_template: "a <*>" },
    ];

    assert.throws(
      () =>
        scoreGrouping(manifest, [
          { line_id: 0, cluster_id: "p1", template: "a <*>" },
        ]),
      /missing 1 line_id/
    );

    assert.throws(
      () =>
        scoreGrouping(manifest, [
          { line_id: 0, cluster_id: "p1", template: "a <*>" },
          { line_id: 0, cluster_id: "p1", template: "a <*>" },
        ]),
      /duplicate line_id 0/
    );

    assert.throws(
      () =>
        scoreGrouping(manifest, [
          { line_id: 0, cluster_id: "p1", template: "a <*>" },
          { line_id: 99, cluster_id: "p1", template: "a <*>" },
        ]),
      /unknown line_id 99/
    );
  });

  it("aggregates median and range across 5 shuffles", () => {
    const runs = [0.80, 0.90, 0.85, 0.95, 0.82].map((ga) => ({
      total_lines: 100,
      ng: 10,
      ga,
      pa: ga - 0.1,
      fga: ga - 0.05,
      fta: ga - 0.15,
      pga: ga,
      rga: ga,
      pta: ga,
      rta: ga,
      jobs_per_template: 1.2,
      templates_per_cluster: 1.0,
    }));

    const agg = aggregateShuffles(runs);
    assert.equal(agg.shuffles, 5);
    closeTo(agg.metrics.ga.median, 0.85);
    closeTo(agg.metrics.ga.min, 0.8);
    closeTo(agg.metrics.ga.max, 0.95);
    closeTo(agg.metrics.ga.range, 0.15);
  });
});
