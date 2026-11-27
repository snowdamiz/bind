import { createSignal, For } from "solid-js";
import { render } from "@solidjs/web";
import { Funnel, type FunnelData, type FunnelState } from "../../../src/dashboard/primitives/funnel/funnel";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

const total: FunnelData = { kind: "total", steps: [
  { label: "Visited", count: 1200 },
  { label: "Signed up", count: 600 },
  { label: "Activated", count: 240 },
] };
const breakdown: FunnelData = { kind: "breakdown", field: "Environment", groups: [
  { label: "Production", steps: total.steps },
  { label: "Staging", steps: [{ label: "Visited", count: 40 }, { label: "Signed up", count: 0 }, { label: "Activated", count: 0 }] },
] };
const stories = {
  ready: { kind: "ready", data: total },
  loading: { kind: "loading" },
  empty: { kind: "empty", filter: "Environment = staging" },
  error: { kind: "error", message: "Query timed out. Try again." },
  partial: { kind: "partial", data: total, message: "One source has not reported yet." },
  stale: { kind: "stale", data: total, lastFetched: "26 Nov 2026, 14:30 UTC" },
  breakdown: { kind: "ready", data: breakdown },
} satisfies Record<string, FunnelState>;

function Story() {
  const [state, setState] = createSignal<FunnelState>(stories.ready);
  return (<>
    <nav aria-label="Funnel stories"><For each={Object.entries(stories)}>{([name, value]) =>
      <button onClick={() => setState(value)}>{name}</button>
    }</For></nav>
    <Funnel title="Signup funnel" window="7 days" state={state()} />
  </>);
}
const root = document.getElementById("fixture");
if (!root) throw new Error("Missing fixture root");
render(() => <Story />, root);
