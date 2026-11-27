import { For } from "solid-js";
import { render } from "@solidjs/web";
import { AlertList } from "../../../src/dashboard/primitives/alert_list/alert-list";
import type { AlertListState, Incident } from "../../../src/dashboard/primitives/alert_list/alert-list";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

const now = Date.UTC(2026, 10, 26, 12);
const incidents: readonly Incident[] = [
  { id: "inc_1", ruleId: "checkout", ruleName: "Checkout error rate", state: "firing", openedAt: now - 12 * 60_000 },
  { id: "inc_2", ruleId: "latency", ruleName: "API latency", state: "acknowledged", openedAt: now - 90 * 60_000 },
  { id: "inc_3", ruleId: "checkout", ruleName: "Checkout error rate", state: "resolved", openedAt: now - 25 * 3600_000 },
  { id: "inc_4", ruleId: "excluded", ruleName: "Excluded rule", state: "firing", openedAt: now },
  { id: "../outside", ruleId: "latency", ruleName: "Invalid incident identifier", state: "resolved", openedAt: now - 48 * 3600_000 },
];
const stories: readonly AlertListState[] = [
  { kind: "loading" },
  { kind: "empty" },
  { kind: "error", message: "Try again when the service is available." },
  { kind: "partial", incidents: incidents.slice(0, 3), message: "Latency rule was unavailable." },
  { kind: "stale", incidents: incidents.slice(0, 3), fetchedAt: now - 15 * 60_000 },
  { kind: "ready", incidents },
];
function Fixture() {
  return <For each={stories}>{(state) =>
    <AlertList title={state.kind} state={state} now={now} project={{ org: "demo", slug: "store" }}
      config={{ rules: ["checkout", "latency"], states: state.kind === "partial" ? ["firing"] : ["firing", "acknowledged", "resolved"] }} />
  }</For>;
}
const root = document.getElementById("fixture");
if (!root) throw new Error("Missing fixture root");
render(() => <Fixture />, root);
