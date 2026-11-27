import { render } from "@solidjs/web";
import { EntityTimeline, type EntityTimelineState, type EntityTimelineConfig } from "../../../src/dashboard/primitives/entity_timeline";
import "../../../src/styles/tokens.css";
import "../../../src/styles/base.css";
import "./story.css";

const config: EntityTimelineConfig = {
  entity: { kind: "account", id: "acct_2048" },
  event_types: [{ id: "signup", name: "account.created" }, { id: "payment", name: "invoice.paid" }, { id: "plan", name: "plan.changed" }],
};

const stateByKind = {
  loading: { kind: "loading" },
  empty: { kind: "empty", filter: "production, Nov 26, 2026 (UTC)" },
  error: { kind: "error", message: "The query timed out. Try refreshing the dashboard." },
  partial: { kind: "partial", reason: "Invoice events are temporarily unavailable.", events: [
    { id: "evt_103", eventType: "plan", timestamp: "2026-11-26T14:32:05Z", summary: "Upgraded to Pro" },
    { id: "evt_101", eventType: "signup", timestamp: "2026-11-26T14:00:00Z", summary: "Account created" },
  ] },
  stale: { kind: "stale", fetchedAt: "2026-11-26T14:05:00Z", events: [
    { id: "evt_101", eventType: "signup", timestamp: "2026-11-26T14:00:00Z", summary: "Account created" },
  ] },
  ready: { kind: "ready", events: [
    { id: "evt_103", eventType: "plan", timestamp: "2026-11-26T14:32:05Z", summary: "Upgraded to Pro" },
    { id: "evt_101", eventType: "signup", timestamp: "2026-11-26T14:00:00Z", summary: "Account created" },
    { id: "evt_102", eventType: "payment", timestamp: "2026-11-26T14:05:12Z", summary: "Invoice INV-104 paid" },
  ] },
} satisfies Record<EntityTimelineState["kind"], EntityTimelineState>;

const root = document.getElementById("fixture");
if (!root) throw new Error("Missing fixture root");
const requested = new URLSearchParams(location.search).get("state");
render(() => <>{Object.values(stateByKind).filter((state) => !requested || requested === state.kind).map((state) =>
  <EntityTimeline title={`Account activity — ${state.kind}`} config={config} state={state} />)}</>, root);
