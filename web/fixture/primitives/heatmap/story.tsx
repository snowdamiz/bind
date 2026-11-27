import { render } from "@solidjs/web";
import { Heatmap, type HeatmapData, type HeatmapProps, type HeatmapState } from "../../../src/dashboard/primitives/heatmap/heatmap";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

const data: HeatmapData = {
  dimensions: [
    { field: "hour", label: "Hour", values: ["00:00", "06:00", "12:00", "18:00"] },
    { field: "weekday", label: "Weekday", values: ["Mon", "Tue", "Wed", "Thu", "Fri"] },
  ],
  rows: [
    { keys: ["00:00", "Mon"], value: 0 },
    { keys: ["06:00", "Mon"], value: 12 },
    { keys: ["12:00", "Mon"], value: 90 },
    { keys: ["18:00", "Mon"], value: 48 },
    { keys: ["06:00", "Tue"], value: 24 },
    { keys: ["12:00", "Tue"], value: 110 },
    { keys: ["18:00", "Wed"], value: 60 },
    { keys: ["12:00", "Thu"], value: 140 },
    { keys: ["18:00", "Fri"], value: 82 },
  ],
};
const states: Record<string, HeatmapState> = {
  loading: { kind: "loading" },
  empty: { kind: "empty", filter: "environment = staging" },
  error: { kind: "error", message: "The breakdown query timed out. Try again." },
  partial: { kind: "partial", data, reason: "One service has not finished reporting." },
  stale: { kind: "stale", data, fetchedAt: "26 Nov, 14:00 UTC" },
  ready: { kind: "ready", data },
  log: { kind: "ready", data: { ...data, rows: data.rows.filter(row => row.value !== 0) } },
  invalid: { kind: "ready", data },
};
const key = new URLSearchParams(location.search).get("state") ?? "ready";
const config: HeatmapProps["config"] = { x: "hour", y: "weekday", scale: key === "log" || key === "invalid" ? "log" : "linear", format: "number" };
const root = document.getElementById("fixture");
if (!root) throw new Error("Missing fixture root");
render(() => <Heatmap title="Requests by hour" config={config} state={states[key] ?? states.ready ?? { kind: "loading" }} />, root);
