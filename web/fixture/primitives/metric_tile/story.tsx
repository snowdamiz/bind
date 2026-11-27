import { render } from "@solidjs/web";
import { MetricTile, type MetricResult, type MetricTileConfig } from "../../../src/dashboard/primitives/metric_tile/metric_tile";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

const config: MetricTileConfig = { format: "currency_usd", compare: "previous_period", good_direction: "up" };
const result: Extract<MetricResult, { kind: "series" }> = {
  kind: "series", value: 12480, previous: { kind: "available", value: 10400 },
  points: [1200, 1410, 980, 1920, 1650, 2300, 3020].map((value, i) => ({ label: "Day " + (i + 1), value })),
};
function Story() {
  return (
    <>
      <h1>Metric tile</h1>
      <div class="examples">
        <MetricTile title="Ready" config={config} state={{ kind: "ready", result }} />
        <MetricTile title="Loading" config={config} state={{ kind: "loading" }} />
        <MetricTile title="Empty" config={config} state={{ kind: "empty", filter: "env = staging" }} />
        <MetricTile title="Error" config={config} state={{ kind: "error", message: "Query timed out. Try refreshing the dashboard." }} />
        <MetricTile title="Partial" config={config} state={{ kind: "partial", result: { ...result, points: [{label: "Day 1", value: 1200}, {label: "Day 2", value: null}, {label: "Day 3", value: 980}, {label: "Day 4", value: 1920}] }, message: "One day is missing." }} />
        <MetricTile title="Stale" config={{ ...config, format: "duration_ms", good_direction: "down" }} state={{ kind: "stale", lastFetched: "12:40 UTC", result: { kind: "scalar", value: 360, previous: { kind: "available", value: 300 } } }} />
        <MetricTile title="Zero baseline" config={config} state={{ kind: "ready", result: { kind: "scalar", value: 40, previous: { kind: "available", value: 0 } } }} />
        <MetricTile title="No baseline" config={config} state={{ kind: "ready", result: { kind: "scalar", value: 0, previous: { kind: "unavailable" } } }} />
      </div>
    </>
  );
}
const root = document.getElementById("fixture");
if (!root) throw new Error("Missing metric tile fixture root");
render(() => <Story />, root);
