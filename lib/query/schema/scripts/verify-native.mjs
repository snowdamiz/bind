import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { createDashboardShapeCheck } from "./dashboard-save.mjs";

const schema = fileURLToPath(new URL("../", import.meta.url));
const repo = path.resolve(schema, "../../..");
const work = fs.mkdtempSync(path.join(os.tmpdir(), "bind-native-shape-"));
const oracle = createDashboardShapeCheck();
const cases = [];

function add(label, items, expected) {
  const body = JSON.stringify(items);
  const valid = oracle(body) === null;
  if (expected !== undefined) assert.equal(valid, expected, "Ajv control " + label);
  cases.push({ label, body, valid });
}

function fixture(section, name) {
  return JSON.parse(fs.readFileSync(path.join(schema, "fixtures", section, name), "utf8"));
}

try {
  execFileSync(process.execPath, [path.join(schema, "scripts/generate-native.mjs"), "--check"],
    { stdio: "inherit" });
  const validDir = path.join(schema, "fixtures/valid");
  for (const name of fs.readdirSync(validDir).filter((file) => file.startsWith("item-"))) {
    const item = fixture("valid", name);
    add(name, [item], true);
    add(name + " unknown key", [{ ...item, unknownField: 1 }], false);
    add(name + " unknown config", [{ ...item, config: { ...item.config, unknownField: 1 } }], false);
    for (const key of Object.keys(item)) {
      for (const value of [null, false, 0, [], {}, "unexpected"]) {
        add(name + " changed " + key, [{ ...item, [key]: value }]);
      }
      const shortened = { ...item };
      delete shortened[key];
      add(name + " missing " + key, [shortened]);
    }
  }
  for (const name of fs.readdirSync(path.join(schema, "fixtures/invalid"))
    .filter((file) => /^\d+-item-/.test(file))) {
    add(name, [fixture("invalid", name)], false);
  }

  const logs = fixture("valid", "item-log-stream.json");
  const timeseries = fixture("valid", "item-section7-timeseries.json");
  const rows = fixture("valid", "item-table-rows.json");
  for (const [from, ok] of [
    ["-9223372036854775808", true], ["9223372036854775808", false],
    ["-9223372036854775809", false], ["09007199254740993", false],
    ["9007199254740993", true], [9007199254740992, false],
  ]) {
    add("signed nanosecond bound " + from, [{ ...logs,
      query: { ...logs.query, time: { from_ns: from, until_ns: "9223372036854775807" } },
    }], ok);
  }
  for (const [from, ok] of [
    ["2028-02-29T00:00:00.123456789Z", true], ["2027-02-29T00:00:00Z", false],
    ["2026-12-31T23:59:60Z", true], ["2026-12-31T20:59:60Z", false],
    ["2026-12-31T20:59:59+24:00", false], ["2026-12-31T20:59:59+10:71", false],
  ]) {
    add("date-time " + from, [{ ...rows,
      query: { ...rows.query, time: { from, until: "2029-01-01T00:00:00Z" } },
    }], ok);
  }
  add("unicode title at cap", [{ ...timeseries, title: "🧪".repeat(160) }], true);
  add("unicode title above cap", [{ ...timeseries, title: "🧪".repeat(161) }], false);
  add("duplicate annotation", [{ ...timeseries,
    config: { ...timeseries.config, annotations: ["deploys", "deploys"] },
  }], false);
  add("invalid schema with one good item", [timeseries, { ...logs, ignored: true }], false);
  add("empty items", [], true);
  add("items must be an array", {}, false);

  const runner = path.join(work, "verify-native-shape");
  const compiler = process.env.MESHC || path.join(repo, ".build/toolchain/bin/meshc");
  execFileSync(compiler, ["build", path.join(schema, "native/test/runner"), "-o", runner],
    { stdio: "inherit", timeout: 120_000 });
  const output = execFileSync(runner, {
    input: cases.map(({ body }) => body).join("\n") + "\n",
    encoding: "utf8",
    timeout: 90_000,
  }).trimEnd().split("\n");
  assert.equal(output.length, cases.length, "native runner emitted one result per candidate");
  cases.forEach(({ label, body, valid }, index) => {
    assert.ok(output[index] === "ok" || output[index].startsWith("error "), output[index]);
    assert.equal(output[index] === "ok", valid,
      label + "\n" + output[index] + "\n" + body + "\n" + oracle(body));
  });
  const allowed = cases.filter(({ valid }) => valid).length;
  console.log("PASS: Mesh and Ajv agree on " + cases.length + " cases (" + allowed + " allowed)");
} finally {
  fs.rmSync(work, { recursive: true, force: true });
}
