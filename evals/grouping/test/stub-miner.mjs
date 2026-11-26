#!/usr/bin/env node
// Test-only stub miner that implements the external JSONL miner protocol:
//   stdin:  records.ndjson (RawRecord JSON lines)
//   stdout: predictions.ndjson ({ line_id, cluster_id, template })
// Used exclusively by cli.test.mjs to verify the --miner-cmd subprocess integration.

import { readFileSync } from "node:fs";

const raw = readFileSync(0, "utf8");
const lines = raw.split(/\r?\n/).filter((l) => l.trim().length > 0);

const clusterByTemplate = new Map();
let nextCluster = 1;

for (let lineId = 0; lineId < lines.length; lineId++) {
  const rec = JSON.parse(lines[lineId]);
  const tokens = String(rec.body)
    .trim()
    .split(/\s+/)
    .map((tok) => (/\d/.test(tok) ? "<*>" : tok));
  const template = tokens.join(" ");
  let cid = clusterByTemplate.get(template);
  if (!cid) {
    cid = `stub_${nextCluster++}`;
    clusterByTemplate.set(template, cid);
  }
  process.stdout.write(
    JSON.stringify({ line_id: lineId, cluster_id: cid, template }) + "\n"
  );
}
