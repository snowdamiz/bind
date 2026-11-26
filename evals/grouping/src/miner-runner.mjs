// External miner subprocess runner.
//
// Protocol for integrating any independent miner binary (e.g., Mesh Drain from T2.3.1
// in services/loader, or Mesh Brain from T2.6.4):
//   - stdin:  records.ndjson (one RawRecord JSON object per line, line index = line_id)
//   - env:    BIND_CONDITION, BIND_PROFILE, BIND_TOTAL_LINES
//   - stdout: predictions.ndjson (one JSON object per line:
//             { "line_id": <int>, "cluster_id": <string|int>, "template": <string> })

import { spawnSync } from "node:child_process";

/**
 * Execute an external miner command on a generated records array and parse its predictions.
 *
 * @param {string} minerCmd - shell command string (e.g. "./services/loader/drain-cli --mask")
 * @param {object[]} records
 * @param {{ condition?: string, profile?: string, timeoutMs?: number }} [options]
 * @returns {Array<{ line_id: number, cluster_id: string | number, template: string }>}
 */
export function runExternalMiner(
  minerCmd,
  records,
  { condition = "mined", profile = "bare", timeoutMs = 120_000 } = {}
) {
  if (typeof minerCmd !== "string" || minerCmd.trim().length === 0) {
    throw new Error("minerCmd must be a non-empty command string");
  }

  const input =
    records.length === 0
      ? ""
      : records.map((r) => JSON.stringify(r)).join("\n") + "\n";

  const proc = spawnSync(minerCmd, {
    shell: true,
    input,
    encoding: "utf8",
    timeout: timeoutMs,
    maxBuffer: 256 * 1024 * 1024,
    env: {
      ...process.env,
      BIND_CONDITION: condition,
      BIND_PROFILE: profile,
      BIND_TOTAL_LINES: String(records.length),
    },
  });

  if (proc.error) {
    throw new Error(
      `Failed to invoke external miner (${minerCmd}): ${proc.error.message}`
    );
  }
  if (proc.status !== 0) {
    const stderr = (proc.stderr ?? "").trim();
    throw new Error(
      `External miner exited with code ${proc.status}: ${stderr || "(no stderr)"}`
    );
  }

  const lines = (proc.stdout ?? "").split(/\r?\n/);
  const predictions = [];
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i].trim();
    if (!line) continue;
    try {
      predictions.push(JSON.parse(line));
    } catch (err) {
      throw new Error(
        `External miner stdout line ${i + 1}: invalid JSON (${err.message})`
      );
    }
  }

  return predictions;
}
