import { For } from "solid-js";
import { render } from "@solidjs/web";
import { Distribution, type DistributionData, type DistributionState } from "../../../src/dashboard/primitives/distribution";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

const data: DistributionData = {
  buckets: [18, 83, 156, 94, 32, 7].map((count, index) => ({ lower: index * 100, upper: (index + 1) * 100, count })),
  quantiles: [{ percentile: 50, value: 260 }, { percentile: 95, value: 470 }, { percentile: 99, value: 560 }],
};
const states: DistributionState[] = [
  { kind: "ready", data },
  { kind: "loading" },
  { kind: "empty", filter: "No requests in production during the selected hour." },
  { kind: "error", message: "The query timed out. Try a shorter time range." },
  { kind: "partial", data, message: "One service has not reported yet." },
  { kind: "stale", data, lastFetched: "14:32 UTC" },
];
const root = document.getElementById("fixture");
if (!root) throw new Error("Missing distribution fixture root");
render(() => <For each={states}>{state =>
  <Distribution title={`Request latency · ${state.kind}`} field="Latency" format="duration_ms" state={state} />
}</For>, root);
